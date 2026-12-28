const std = @import("std");
const builtin = @import("builtin");
const data = @import("../storage/data.zig");
const task_zig = @import("../task/task.zig");
const dag = @import("dag.zig");
const localrunner = @import("../runner/localrunner.zig");
const remote = @import("../remote/remote_manager.zig");
const queue_zig = @import("../util/queue.zig");
const RunLogger = @import("../storage/RunLogger.zig");
const artifacts = @import("../artifacts.zig");

const Queue = queue_zig.Queue;
const RunnerPool = @import("../runner/runnerpool.zig").RunnerPool;
const LocalRunner = localrunner.LocalRunner;
const ExecResult = localrunner.ExecResult;
const Job = task_zig.Job;
const Task = task_zig.Task;
const Node = dag.Node;
const ExecMode = localrunner.LocalRunner.ExecMode;

const ErrorDAG = dag.ErrorDAG;

const log = std.log.scoped(.scheduler);

/// Max time spent handling events per scheduler update pass.
const DRAIN_BUDGET_NS = 2 * std.time.ns_per_ms;
/// Max job results fetched from the result queue per `get` call.
const RESULT_BATCH_SIZE = 32;

test {
    _ = dag;
    _ = queue_zig;
}

const JobNode = localrunner.JobNode;
const Result = localrunner.Result;
const LogEvent = localrunner.LogEvent;
const LogQueue = localrunner.LogQueue;

const JobState = struct {
    meta: data.JobRunMetadata,
    post_job_activity: ?data.PostJobActivity = null,
};

/// Work to store the artifacts of a finished job.
const CollectionRequest = struct {
    node: *JobNode,
    source: union(enum) {
        local: []u8,
        downloaded: remote.ArtifactWorkspace,
    },
    /// Artifact store directory of the job in the current run.
    store: []u8,
    /// Declared artifacts.
    specs: []const task_zig.ArtifactSpec,
    success: bool,
};

/// The outcome of one artifact collection.
const CollectionDone = struct {
    node: *JobNode,
    records: ?[]data.ArtifactRecord = null,
    publication: ?struct {
        stage: []u8,
        store: []u8,
    } = null,

    fn deinit(self: CollectionDone, io: std.Io, gpa: std.mem.Allocator) void {
        if (self.records) |records| data.ArtifactRecord.freeSlice(gpa, records);
        if (self.publication) |publication| {
            std.Io.Dir.cwd().deleteTree(io, publication.stage) catch {};
            gpa.free(publication.stage);
            gpa.free(publication.store);
        }
    }
};

/// Move the artifact from the staging directory to the store.
fn publishArtifactStore(
    io: std.Io,
    dir: std.Io.Dir,
    stage: []const u8,
    store: []const u8,
) !void {
    if (comptime builtin.os.tag != .linux) {
        return dir.renamePreserve(stage, dir, store, io);
    }

    try dir.createDir(io, store, .default_dir);
    errdefer {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        dir.deleteDir(io, store) catch {};
    }
    try dir.rename(stage, dir, store, io);
}

test "artifact publication preserves an existing store and releases a failed reservation" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try std.testing.expectError(error.FileNotFound, publishArtifactStore(io, tmp.dir, "stage", "store"));
    try tmp.dir.createDir(io, "store", .default_dir);
    try tmp.dir.createDir(io, "stage", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "stage/out.txt", .data = "report" });

    try std.testing.expectError(error.PathAlreadyExists, publishArtifactStore(io, tmp.dir, "stage", "store"));
    try tmp.dir.deleteDir(io, "store");
    try publishArtifactStore(io, tmp.dir, "stage", "store");
    try tmp.dir.access(io, "store/out.txt", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "stage", .{}));
}

/// Scheduler -> TaskManager event sink.
pub const EventSink = struct {
    ptr: *anyopaque,
    emit: *const fn (ptr: *anyopaque, ev: Event) void,

    pub const Event = union(enum) {
        task_started: struct { task_id: u64 },
        task_interrupted: struct { task_id: u64, reason: InterruptReason },
        task_failed: struct { task_id: u64, job_name: []const u8 },
        task_completed: struct {
            task_id: u64,
            run_id: ?u64,
            status: data.TaskRunStatus,
            jobs_completed: usize,
            jobs_total: usize,
            duration_ms: ?i64,
        },
        job_started: struct { task_id: u64, job_name: []const u8 },
        job_finished: struct {
            task_id: u64,
            job_name: []const u8,
            /// Whether all steps matched their expected exit codes.
            success: bool,
            /// Explains why the job failed, if available.
            message: ?[]const u8 = null,
            duration_ms: ?i64,
        },
        job_phase: struct {
            task_id: u64,
            job_name: []const u8,
            status: data.JobRunStatus,
            activity: ?data.PostJobActivity,
        },
        job_error: struct {
            task_id: u64,
            job_name: []const u8,
            err_name: []const u8,
            msg: ?[]const u8 = null,
        },
    };
};

/// A single registered trigger of a scheduler.
pub const TriggerRegistration = union(enum) {
    /// Registered file watch.
    watch: struct {
        path: []const u8,
        recursive: bool,
    },
    /// Time watcher registration id.
    time: u64,
};

pub const InterruptReason = enum { user_interrupt, retrigger };

/// Scheduler for executing one task
pub const Scheduler = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    /// The current status of the scheduler.
    status: SchedulerTaskStatus,
    /// The task the scheduler is executing.
    task: *Task,
    /// Shared runner pool for running task jobs.
    pool: *RunnerPool,
    /// Referenced datastore to write task metadata.
    datastore: *data.DataStore,
    /// Referenced remote manager to dispatch remote jobs.
    remote_manager: *remote.RemoteManager,
    /// The DAG nodes in order.
    nodes: []JobNode = undefined,
    /// Job to run in attached mode
    attach_job: ?[]const u8 = null,
    /// Option to retrigger while running
    retrigger: bool = false,

    /// Ready queue of jobs that can run
    queue: Queue(*JobNode),
    /// Runners currently running jobs
    active_runners: std.AutoHashMapUnmanaged(*JobNode, *LocalRunner),
    /// Remote jobs dispatched in the current run, keyed by the
    /// unique dispatch id.
    remote_jobs: std.AutoHashMapUnmanaged(u64, *JobNode) = .{},
    /// Pulls awaiting a terminal event, including after the job result.
    remote_post_jobs: std.AutoHashMapUnmanaged(u64, *JobNode) = .{},
    /// Queue for completed jobs
    result_queue: std.Io.Queue(Result),
    /// Buffer for the `result_queue`.
    result_buffer: []Result,
    /// Queue for job logs
    log_queue: LogQueue,

    /// Queue of settled artifact collections.
    collection_done: queue_zig.MutexQueue(CollectionDone),
    /// Number of enqueued artifact collections whose outcome was not
    /// drained yet.
    pending_collections: usize = 0,
    collection_group: std.Io.Group = .init,

    /// Logger to write metadata files and job logs.
    run_logger: RunLogger,
    /// Metadata for the current task run.
    task_meta: data.TaskRunMetadata,
    /// Live state and metadata for jobs in the current run.
    job_states: std.AutoHashMapUnmanaged(u64, JobState),

    /// Task starting timestamp.
    task_start_ts: ?std.Io.Timestamp = null,
    /// Id of the run completed by this scheduler.
    /// Cleared when a new run starts.
    finished_run_id: ?u64 = null,

    event_sink: ?EventSink = null,
    work_notify: ?queue_zig.Notify = null,
    last_trigger_event_ns: i96 = 0,
    /// Active trigger registrations of the task.
    /// Managed and allocated by `TaskManager`.
    /// Used to keep track of the registrations connected to this scheduler.
    registrations: std.ArrayListUnmanaged(TriggerRegistration) = .empty,

    const SchedulerTaskStatus = enum {
        running,
        completed,
        waiting,
        inactive,
        interrupted,
    };

    pub fn init(
        io: std.Io,
        gpa: std.mem.Allocator,
        task: *Task,
        pool: *RunnerPool,
        remote_manager: *remote.RemoteManager,
        datastore: *data.DataStore,
        event_sink: ?EventSink,
        work_notify: ?queue_zig.Notify,
    ) !*Scheduler {
        const scheduler = try gpa.create(Scheduler);
        errdefer scheduler.deinit();
        const node_n = task.jobs.count();

        const nodes = try gpa.alloc(JobNode, node_n);
        errdefer gpa.free(nodes);
        const result_buffer = try gpa.alloc(Result, node_n);
        errdefer gpa.free(result_buffer);

        const task_meta: data.TaskRunMetadata = .{
            .task_id = try gpa.dupe(u8, task.id.fmt()),
            .start_time = std.Io.Timestamp.now(io, .real).toSeconds(),
            .jobs_total = node_n,
        };
        const tasks_path = try datastore.tasksDataPath(gpa);
        defer gpa.free(tasks_path);

        scheduler.* = .{
            .io = io,
            .gpa = gpa,
            .datastore = datastore,
            .task = task,
            .pool = pool,
            .remote_manager = remote_manager,
            .nodes = nodes,
            .active_runners = .{},
            .queue = try .initCapacity(gpa, node_n),
            .result_queue = .init(result_buffer),
            .result_buffer = result_buffer,
            .log_queue = .init(io),
            .collection_done = try .initCapacity(io, gpa, node_n),
            .status = .inactive,
            .run_logger = try .init(io, gpa, tasks_path, task_meta.task_id),
            .task_meta = task_meta,
            .job_states = .{},
            .event_sink = event_sink,
            .work_notify = work_notify,
        };

        if (work_notify) |notify| {
            scheduler.log_queue.setNotify(notify);
            scheduler.collection_done.setNotify(notify);
        }

        // Build the job node DAG
        try scheduler.buildDAG();
        try scheduler.validateDAG();

        try scheduler.active_runners.ensureTotalCapacity(gpa, @intCast(node_n));
        try scheduler.job_states.ensureTotalCapacity(gpa, @intCast(node_n));
        try scheduler.remote_jobs.ensureTotalCapacity(gpa, @intCast(node_n));
        try scheduler.remote_post_jobs.ensureTotalCapacity(gpa, @intCast(node_n));
        for (scheduler.nodes) |*node| {
            node.id = @intFromPtr(node); // Set temporary ID for job node
            scheduler.job_states.putAssumeCapacity(node.id, .{
                .meta = .{ .job_name = node.ptr.name },
            });
        }

        return scheduler;
    }

    pub fn deinit(self: *Scheduler) void {
        if (self.status == .running) return;

        self.collection_group.cancel(self.io);
        while (self.collection_done.pop()) |done| {
            self.pending_collections -= 1;
            done.deinit(self.io, self.gpa);
        }
        self.collection_done.deinit(self.gpa);

        self.registrations.deinit(self.gpa);
        for (self.nodes) |*node| node.deinit(self.gpa);
        self.gpa.free(self.nodes);
        self.queue.deinit(self.gpa);
        self.active_runners.deinit(self.gpa);
        self.remote_jobs.deinit(self.gpa);
        self.remote_post_jobs.deinit(self.gpa);

        self.result_queue.close(self.io);
        while (true) {
            var pending: [4]Result = undefined;
            const n = self.result_queue.get(self.io, &pending, 0) catch break;
            if (n == 0) break;
            for (pending[0..n]) |*res| res.result.deinit(self.gpa);
        }
        self.gpa.free(self.result_buffer);

        while (self.log_queue.pop()) |event| event.deinit(self.gpa);
        self.log_queue.deinit(self.gpa);
        self.run_logger.deinit(self.gpa);
        self.task_meta.deinit(self.gpa);
        var job_it = self.job_states.valueIterator();
        while (job_it.next()) |job| job.meta.reset(self.gpa);
        self.job_states.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    /// Build directed acyclic graph from the job nodes
    fn buildDAG(self: *Scheduler) (error{OutOfMemory} || ErrorDAG)!void {
        const count = self.task.jobs.count();

        // Hashmap of the jobs
        var jobs = std.StringHashMap(*JobNode).init(self.gpa);
        defer jobs.deinit();
        try jobs.ensureTotalCapacity(@intCast(count));
        var it = self.task.jobs.iterator();
        var idx: usize = 0;

        // Initialize the job node array and the hashmap
        while (it.next()) |entry| : (idx += 1) {
            self.nodes[idx] = .{
                .ptr = entry.value_ptr,
                .status = .pending,
                .dependents = try std.ArrayList(*JobNode).initCapacity(self.gpa, 3),
                .dependencies = 0,
                .remaining_deps = 0,
            };
            jobs.putAssumeCapacity(entry.key_ptr.*, &self.nodes[idx]);
        }

        // Link the dependencies
        idx = 0;
        it.reset();
        while (it.next()) |entry| : (idx += 1) {
            var node = &self.nodes[idx];
            const job = entry.value_ptr;
            if (job.deps) |deps| for (deps) |dep_name| {
                if (std.mem.eql(u8, dep_name, job.name))
                    return error.SelfDependency;
                const dep_node = jobs.get(dep_name) orelse
                    return error.UnknownDependency;
                try dep_node.dependents.append(self.gpa, node);
                node.dependencies += 1;
                node.remaining_deps += 1;
            };
        }
    }

    /// Validate if the scheduler graph is a DAG
    fn validateDAG(self: *Scheduler) !void {
        if (try dag.detectCycle(Job, self.gpa, self.nodes)) {
            return ErrorDAG.CycleDetected;
        }
    }

    /// Trigger the scheduler and start executing the jobs
    pub fn trigger(self: *Scheduler) !void {
        try self.start();
        self.tryScheduleJobs();
    }

    /// Begin running the task
    pub fn start(self: *Scheduler) !void {
        if (self.status == .running) return error.SchedulerRunning;
        const run_id = try self.datastore.nextRunId(self.gpa, self.task_meta.task_id);
        // A new run supersedes the recorded finished run
        self.finished_run_id = null;
        try self.run_logger.startTask(self.gpa, &self.task_meta, run_id);
        self.task_start_ts = .now(self.io, .awake);

        self.emitEvent(.{ .task_started = .{ .task_id = self.task.id.value } });

        // Task has no jobs
        if (self.nodes.len == 0) {
            self.completeTask();
            return;
        }
        self.status = .running;

        self.cancelAllRemoteJobs();
        self.cancelRemotePostJobs();

        // Clear stale artifact collections
        while (self.collection_done.pop()) |done| {
            self.pending_collections -= 1;
            done.deinit(self.io, self.gpa);
        }

        // Reset job nodes
        for (self.nodes) |*node| {
            node.reset();
            const job = self.job_states.getPtr(node.id) orelse unreachable;
            job.post_job_activity = null;
            self.run_logger.initJobMeta(self.gpa, &job.meta) catch {};
        }

        // Find nodes without dependencies
        for (self.nodes) |*node| {
            if (node.readyToRun()) {
                node.status = .ready;
                self.queue.appendAssumeCapacity(node);
            }
        }
        // Queue should have at least one node
        std.debug.assert(!self.queue.empty());
    }

    /// Try to run more jobs from the queue
    fn tryScheduleJobs(self: *Scheduler) void {
        while (self.queue.peek()) |node| switch (node.ptr.run_on) {
            .local => if (!self.requestRunner()) break,
            .remote => self.runNextJobRemote(),
        };
    }

    /// Run the next job from queue with the provided local runner
    fn runNextJobLocal(self: *Scheduler, runner: *LocalRunner) void {
        const node = self.queue.pop() orelse {
            self.pool.release(runner);
            return;
        };
        node.status = .running;

        self.active_runners.putAssumeCapacity(node, runner);
        const job_meta = &(self.job_states.getPtr(node.id) orelse unreachable).meta;
        job_meta.status = .running;
        self.run_logger.logJobMetadata(self.gpa, job_meta) catch {};
        const exec_mode: ExecMode = if (self.attach_job) |attach_name|
            (if (std.mem.eql(u8, attach_name, node.ptr.name)) .attached else .piped)
        else
            .piped;
        runner.runJobWithMode(
            self.gpa,
            node,
            &self.result_queue,
            &self.log_queue,
            exec_mode,
            self.task.workingDir(),
            self.work_notify,
        );
    }

    /// Run the next job in the queue with a remote runner
    fn runNextJobRemote(self: *Scheduler) void {
        const node = self.queue.pop() orelse return;
        node.status = .running;

        // A job-level sync spec overrides the task-level one
        var sync_spec: ?task_zig.SyncSpec = null;
        defer if (sync_spec) |*s| s.deinit(self.gpa);
        sync_spec = resolveSyncSpec(
            self.io,
            self.gpa,
            self.task.workingDir(),
            node.ptr.sync orelse self.task.sync,
        ) catch |err| {
            log.warn(
                "Failed to prepare workspace sync for job '{s}': {s}",
                .{ node.ptr.name, @errorName(err) },
            );
            self.onJobCompleted(node, .{
                .success = false,
                .runner = .remote,
                .err = localrunner.ResultError.SyncFailed,
            });
            return;
        };

        const store = if (node.ptr.artifacts.len == 0)
            null
        else
            self.run_logger.jobArtifactsPath(self.gpa, node.ptr.name) catch |err| blk: {
                log.warn("Failed to prepare artifact directory of job '{s}': {s}", .{
                    node.ptr.name,
                    @errorName(err),
                });
                break :blk null;
            };
        defer if (store) |path| self.gpa.free(path);

        const dispatch_id = self.remote_manager.pushDispatchWithMode(
            self.task_meta.task_id,
            node.ptr.name,
            node.ptr.run_on.remote,
            node.ptr.steps,
            sync_spec,
            if (store) |path| .{ .specs = node.ptr.artifacts, .store = path } else null,
            if (self.attach_job) |name| std.mem.eql(u8, name, node.ptr.name) else false,
        ) catch |err| {
            log.warn(
                "Failed to queue remote dispatch of job '{s}': {s}",
                .{ node.ptr.name, @errorName(err) },
            );
            self.onJobCompleted(node, .{
                .success = false,
                .runner = .remote,
                .err = if (err == error.FrameTooLarge)
                    localrunner.ResultError.MessageTooLarge
                else
                    localrunner.ResultError.RunnerNotConnected,
            });
            return;
        };
        self.remote_jobs.putAssumeCapacity(dispatch_id, node);
        if (store != null or (sync_spec != null and sync_spec.?.pullsWorkspace())) {
            self.remote_post_jobs.putAssumeCapacity(dispatch_id, node);
        }
    }

    /// Request a runner from the pool
    fn requestRunner(self: *Scheduler) bool {
        if (self.pool.tryAcquire()) |runner| {
            self.runNextJobLocal(runner);
            return true;
        }
        self.pool.waitForRunner(
            .{ .ptr = self, .callback = &Scheduler.onRunnerAvailable },
        );
        return false;
    }

    /// Callback to receive a runner
    fn onRunnerAvailable(opq: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(opq));
        if (self.status == .running and !self.queue.empty()) _ = self.requestRunner();
    }

    /// Force stop if scheduler is running and skip remaining jobs
    pub fn forceStop(self: *Scheduler, reason: InterruptReason) void {
        self.pool.cancelWaiter(self);
        self.status = if (self.status == .running) .interrupted else .inactive;

        self.emitEvent(.{ .task_interrupted = .{
            .task_id = self.task.id.value,
            .reason = reason,
        } });

        self.cancelAllRemoteJobs();
        self.cancelRemotePostJobs();
        self.cancelCollections();
        for (self.nodes) |*node| {
            const job = self.job_states.getPtr(node.id) orelse unreachable;
            if (job.meta.status == .finalizing) self.skipJob(node);
        }

        // Force stop running local runners
        var it = self.active_runners.iterator();
        while (it.next()) |e| {
            const runner = e.value_ptr.*;
            const node = e.key_ptr.*;
            runner.forceStop();
            self.pool.release(runner);
            self.skipJob(node);
        }
        self.active_runners.clearRetainingCapacity();

        self.skipRemainingJobs();
        _ = self.handleResults(true);
        _ = self.handleLogs(true);

        // Log task metadata
        self.task_meta.status = .interrupted;
        self.task_meta.jobs_completed = self.successfulJobs();

        self.emitEvent(.{ .task_completed = .{
            .task_id = self.task.id.value,
            .run_id = self.task_meta.run_id,
            .status = .interrupted,
            .jobs_completed = self.task_meta.jobs_completed,
            .jobs_total = self.task_meta.jobs_total,
            .duration_ms = self.taskDurationMs(),
        } });

        self.endTask() catch {};
    }

    /// Skip the rest of the jobs that are pending
    fn skipRemainingJobs(self: *Scheduler) void {
        while (self.queue.pop()) |node| {
            self.skipJob(node);
        }

        for (self.nodes) |*node| switch (node.status) {
            .pending, .ready => self.skipJob(node),
            .running => {
                if (node.ptr.run_on == .local) continue;
                self.cancelRemoteJob(node);
                self.skipJob(node);
            },
            else => {},
        };
    }

    /// Get the job node tracked for a remote dispatch id.
    pub fn remoteJobNode(self: *Scheduler, dispatch_id: u64) ?*JobNode {
        return self.remote_jobs.get(dispatch_id);
    }

    /// Cancel the remote dispatches of a job node and untrack them.
    fn cancelRemoteJob(self: *Scheduler, node: *JobNode) void {
        var it = self.remote_jobs.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* != node) continue;
            const dispatch_id = entry.key_ptr.*;
            self.remote_manager.cancelJob(dispatch_id) catch {};
            _ = self.remote_jobs.remove(dispatch_id);
            _ = self.remote_post_jobs.remove(dispatch_id);
            break;
        }
    }

    /// Cancel all the pending remote dispatches.
    fn cancelAllRemoteJobs(self: *Scheduler) void {
        var remote_it = self.remote_jobs.iterator();
        while (remote_it.next()) |entry| {
            self.remote_manager.cancelJob(entry.key_ptr.*) catch {};
            _ = self.remote_post_jobs.remove(entry.key_ptr.*);
        }
        self.remote_jobs.clearRetainingCapacity();
    }

    /// Cancel all the pending remote post-job transfers.
    fn cancelRemotePostJobs(self: *Scheduler) void {
        var it = self.remote_post_jobs.keyIterator();
        while (it.next()) |dispatch_id| {
            self.remote_manager.cancelJob(dispatch_id.*) catch {};
        }
        self.remote_post_jobs.clearRetainingCapacity();
    }

    /// Update the live phase when the remote manager starts a transfer.
    pub fn onRemoteTransferStarted(
        self: *Scheduler,
        dispatch_id: u64,
        direction: task_zig.SyncDirection,
        leg: remote.LegKind,
    ) void {
        if (direction == .push) {
            const node = self.remoteJobNode(dispatch_id) orelse return;
            self.setJobPhase(node, .syncing, null);
        } else {
            const node = self.remote_post_jobs.get(dispatch_id) orelse return;
            const job = self.job_states.getPtr(node.id) orelse unreachable;
            const activity: data.PostJobActivity = switch (leg) {
                .workspace => .workspace_pull,
                .artifacts => .artifact_pull,
            };
            if (job.meta.status == .finalizing) {
                self.setJobPhase(node, .finalizing, activity);
            } else {
                job.post_job_activity = activity;
            }
        }
    }

    /// Take ownership of a settled download only if it belongs to this run.
    pub fn onRemotePostJobFinished(
        self: *Scheduler,
        dispatch_id: u64,
        success: bool,
        downloaded: ?remote.ArtifactWorkspace,
    ) void {
        var workspace: ?remote.ArtifactWorkspace = downloaded;
        defer if (workspace) |*owned| owned.deinit();
        const entry = self.remote_post_jobs.fetchRemove(dispatch_id) orelse return;
        if (self.status != .running) return;

        const node = entry.value;
        const source = workspace orelse return self.finishPostJob(node);
        const store = self.run_logger.jobArtifactsPath(self.gpa, node.ptr.name) catch |err| {
            log.warn("Failed to resolve artifact directory of job '{s}': {s}", .{
                node.ptr.name,
                @errorName(err),
            });
            return self.finishPostJob(node);
        };
        workspace = null;
        self.queueCollection(.{
            .node = node,
            .source = .{ .downloaded = source },
            .store = store,
            .specs = node.ptr.artifacts,
            .success = success,
        });
    }

    /// Mark the job as skipped and log the metadata
    fn skipJob(self: *Scheduler, node: *JobNode) void {
        node.status = .skipped;
        // Log job metadata
        const job = self.job_states.getPtr(node.id) orelse unreachable;
        const job_meta = &job.meta;
        job_meta.status = .interrupted;
        job.post_job_activity = null;
        job_meta.end_time_ms = std.Io.Timestamp.now(self.io, .real).toMilliseconds();
        self.run_logger.logJobMetadata(self.gpa, job_meta) catch {};
    }

    /// Update the scheduler and handle pending events.
    ///
    /// Unless `full_drain` is set, only a bounded amount of time is spent
    /// handling events per call. Returns true when events were left
    /// unprocessed and another pass is needed.
    pub fn update(self: *Scheduler, full_drain: bool) bool {
        var pending = self.handleLogs(full_drain);
        if (self.handleResults(full_drain)) pending = true;
        if (self.handleCollections(full_drain)) pending = true;
        if (self.status == .running) self.tryCompleteTask();
        return pending;
    }

    /// Handle the completed job results. Returns true when there are more
    /// results left to handle.
    fn handleResults(self: *Scheduler, full_drain: bool) bool {
        var results: [RESULT_BATCH_SIZE]Result = undefined;
        const started = std.Io.Timestamp.now(self.io, .awake);
        while (true) {
            if (!full_drain and
                started.untilNow(self.io, .awake).toNanoseconds() >= DRAIN_BUDGET_NS)
                return true;

            const n = self.result_queue.get(self.io, &results, 0) catch return false;
            if (n == 0) return false;

            for (results[0..n]) |*res| {
                defer res.result.deinit(self.gpa);
                switch (res.result.runner) {
                    .local => {
                        if (self.active_runners.fetchRemove(res.node)) |kv| {
                            const runner = kv.value;
                            runner.finishJob();
                            self.pool.release(runner);
                        }
                        self.onJobCompleted(res.node, res.result);
                    },
                    .remote => {
                        self.onJobCompleted(res.node, res.result);
                    },
                }
            }
        }
    }

    /// Handle the settled artifact collections. Returns true when there
    /// are more collections left to handle.
    fn handleCollections(self: *Scheduler, full_drain: bool) bool {
        const started = std.Io.Timestamp.now(self.io, .awake);
        while (true) {
            if (!full_drain and
                started.untilNow(self.io, .awake).toNanoseconds() >= DRAIN_BUDGET_NS)
                return !self.collection_done.empty();

            var done = self.collection_done.pop() orelse return false;
            self.pending_collections -= 1;
            defer done.deinit(self.io, self.gpa);
            defer self.finishPostJob(done.node);
            if (done.publication) |publication| publishArtifactStore(
                self.io,
                .cwd(),
                publication.stage,
                publication.store,
            ) catch |err| {
                log.warn("Failed to publish artifacts of job '{s}': {s}", .{
                    done.node.ptr.name,
                    @errorName(err),
                });
                continue;
            };
            self.attachJobArtifacts(done.node, done.records);
            done.records = null;
        }
    }

    /// Handle the job log events in the queue. Returns true when there are
    /// more log events left to handle.
    fn handleLogs(self: *Scheduler, full_drain: bool) bool {
        const started = std.Io.Timestamp.now(self.io, .awake);
        while (true) {
            if (!full_drain and
                started.untilNow(self.io, .awake).toNanoseconds() >= DRAIN_BUDGET_NS)
                return !self.log_queue.empty();

            const event = self.log_queue.pop() orelse return false;
            defer event.deinit(self.gpa);
            switch (event) {
                .job_started => |e| {
                    const job_meta = &(self.job_states.getPtr(e.job_id) orelse unreachable).meta;
                    job_meta.start_time_ms = e.timestamp_ms;
                    switch (job_meta.status) {
                        .pending, .syncing => job_meta.status = .running,
                        else => {},
                    }
                    self.run_logger.logJobMetadata(self.gpa, job_meta) catch {};

                    self.emitEvent(.{ .job_started = .{
                        .task_id = self.task.id.value,
                        .job_name = job_meta.job_name,
                    } });
                },
                .job_output => |e| {
                    const job_meta = &(self.job_states.getPtr(e.job_id) orelse unreachable).meta;
                    self.run_logger.appendJobLog(self.gpa, job_meta, e.data) catch {};
                },
                .job_finished => |e| {
                    const job_meta = &(self.job_states.getPtr(e.job_id) orelse unreachable).meta;
                    job_meta.end_time_ms = e.timestamp_ms;
                    self.run_logger.logJobMetadata(self.gpa, job_meta) catch {};

                    self.emitEvent(.{ .job_finished = .{
                        .task_id = self.task.id.value,
                        .job_name = job_meta.job_name,
                        .success = e.success,
                        .message = e.message,
                        .duration_ms = blk: {
                            const start_ms = job_meta.start_time_ms orelse break :blk null;
                            break :blk if (e.timestamp_ms >= start_ms)
                                e.timestamp_ms - job_meta.start_time_ms.?
                            else
                                null;
                        },
                    } });
                },
            }
        }
    }

    /// Handle a completed job
    fn onJobCompleted(self: *Scheduler, node: *JobNode, result: ExecResult) void {
        if (node.status != .running) return;
        var post_job_pending = false;

        // Untrack the remote dispatch of the job if there is one
        if (result.runner == .remote) {
            var it = self.remote_jobs.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.* != node) continue;
                const dispatch_id = entry.key_ptr.*;
                _ = self.remote_jobs.remove(dispatch_id);
                if (result.err != null) _ = self.remote_post_jobs.remove(dispatch_id);
                post_job_pending = self.remote_post_jobs.contains(dispatch_id);
                break;
            }
        }

        var status: dag.Status = if (result.success) .success else .failed;
        if (result.err) |err| {
            status = .failed;
            log.info("job '{s}' failed with error {}", .{ node.ptr.name, err });

            self.emitEvent(.{ .job_error = .{
                .task_id = self.task.id.value,
                .job_name = node.ptr.name,
                .err_name = @errorName(err),
                .msg = result.msg,
            } });
        }
        if (status == .failed) {
            // Only send the task failed event once
            if (!self.hasAnyFailedJobs()) self.emitEvent(.{ .task_failed = .{
                .task_id = self.task.id.value,
                .job_name = node.ptr.name,
            } });
            node.status = status;
            self.skipRemainingJobs();
        }
        node.status = status;

        if (result.runner == .local) self.collectArtifacts(node, result.success);
        const job = self.job_states.getPtr(node.id) orelse unreachable;
        if (post_job_pending or job.post_job_activity == .artifact_publish) {
            self.setJobPhase(node, .finalizing, job.post_job_activity);
        } else {
            self.settleJob(node);
        }
        if (self.status == .running) {
            self.tryScheduleJobs();
            self.tryCompleteTask();
        }
    }

    fn setJobPhase(
        self: *Scheduler,
        node: *const JobNode,
        status: data.JobRunStatus,
        activity: ?data.PostJobActivity,
    ) void {
        const job = self.job_states.getPtr(node.id) orelse unreachable;
        const status_changed = job.meta.status != status;
        if (!status_changed and job.post_job_activity == activity) return;
        job.meta.status = status;
        job.post_job_activity = activity;
        if (status_changed) self.run_logger.logJobMetadata(self.gpa, &job.meta) catch {};
        self.emitEvent(.{ .job_phase = .{
            .task_id = self.task.id.value,
            .job_name = job.meta.job_name,
            .status = status,
            .activity = activity,
        } });
    }

    fn finishPostJob(self: *Scheduler, node: *JobNode) void {
        const job = self.job_states.getPtr(node.id) orelse unreachable;
        job.post_job_activity = null;
        if (job.meta.status != .finalizing) return;
        self.settleJob(node);
        if (self.status == .running) self.tryScheduleJobs();
    }

    fn settleJob(self: *Scheduler, node: *JobNode) void {
        const job = self.job_states.getPtr(node.id) orelse unreachable;
        job.post_job_activity = null;
        job.meta.status = if (node.status == .success) .success else .failed;
        self.run_logger.logJobMetadata(self.gpa, &job.meta) catch {};

        if (node.status != .success or self.status != .running) return;
        for (node.getDependents()) |dep| {
            dep.dependencyDone();
            if (dep.readyToRun()) {
                dep.status = .ready;
                self.queue.appendAssumeCapacity(dep);
            }
        }
    }

    /// Return if the scheduler has ran every job and is in the finalizing phase.
    pub fn isFinalizing(self: *const Scheduler) bool {
        if (self.pending_collections == 0 and self.remote_post_jobs.count() == 0)
            return false;
        for (self.nodes) |node| switch (node.status) {
            .pending, .ready, .running => return false,
            else => {},
        };
        return true;
    }

    /// Queue collection of the declared artifacts of a finished local
    /// job into the run's artifact directory.
    fn collectArtifacts(self: *Scheduler, node: *JobNode, success: bool) void {
        for (node.ptr.artifacts) |spec| {
            if (artifacts.isActive(spec, success)) break;
        } else return;
        if (self.status != .running) return;

        const workspace = task_zig.normalizePath(
            self.io,
            self.gpa,
            self.task.workingDir() orelse ".",
            .{},
        ) catch |err| {
            log.warn(
                "Failed to resolve artifact workspace of job '{s}': {s}",
                .{ node.ptr.name, @errorName(err) },
            );
            return;
        };

        const store = self.run_logger.jobArtifactsPath(
            self.gpa,
            node.ptr.name,
        ) catch |err| {
            self.gpa.free(workspace);
            log.warn(
                "Failed to resolve artifact directory of job '{s}': {s}",
                .{ node.ptr.name, @errorName(err) },
            );
            return;
        };

        self.queueCollection(.{
            .node = node,
            .source = .{ .local = workspace },
            .store = store,
            .specs = node.ptr.artifacts,
            .success = success,
        });
    }

    /// Run artifact collection concurrently. Runs on the caller thread if
    /// concurrency is unavailable.
    fn queueCollection(self: *Scheduler, request: CollectionRequest) void {
        const job = self.job_states.getPtr(request.node.id) orelse unreachable;
        if (job.meta.status == .finalizing) {
            self.setJobPhase(request.node, .finalizing, .artifact_publish);
        } else {
            job.post_job_activity = .artifact_publish;
        }
        self.pending_collections += 1;
        self.collection_group.concurrent(self.io, runCollection, .{
            self, request,
        }) catch runCollection(self, request) catch {};
    }

    /// Body of one artifact collection task of `collection_group`.
    fn runCollection(self: *Scheduler, request: CollectionRequest) std.Io.Cancelable!void {
        var source = request.source;
        var done: CollectionDone = .{ .node = request.node };
        defer {
            const protection = self.io.swapCancelProtection(.blocked);
            defer _ = self.io.swapCancelProtection(protection);
            switch (source) {
                .local => |path| self.gpa.free(path),
                .downloaded => |*workspace| workspace.deinit(),
            }
            if (done.publication == null) self.gpa.free(request.store);
            // The queue is unlimited and stays open until collection workers finish.
            self.collection_done.appendAssumeCapacity(done) catch unreachable;
        }

        switch (source) {
            .local => |path| {
                done.records = artifacts.collect(
                    self.io,
                    self.gpa,
                    path,
                    request.store,
                    request.specs,
                    request.success,
                ) catch |err| blk: {
                    logCollectionFailure(request.node, err);
                    break :blk null;
                };
            },
            .downloaded => |workspace| {
                self.stageCollection(request, workspace.root(), &done) catch |err|
                    logCollectionFailure(request.node, err);
            },
        }
    }

    /// Collect an artifact from a scratch workspace to the artifact store.
    fn stageCollection(
        self: *Scheduler,
        request: CollectionRequest,
        scratch: []const u8,
        done: *CollectionDone,
    ) !void {
        const stage = try std.fmt.allocPrint(self.gpa, "{s}.stage", .{scratch});
        var handed_off = false;
        defer if (!handed_off) self.gpa.free(stage);
        const cwd = std.Io.Dir.cwd();
        try cwd.createDir(self.io, stage, .default_dir);
        defer if (!handed_off) {
            const protection = self.io.swapCancelProtection(.blocked);
            defer _ = self.io.swapCancelProtection(protection);
            cwd.deleteTree(self.io, stage) catch {};
        };

        done.records = try artifacts.collectDownloaded(
            self.io,
            self.gpa,
            scratch,
            stage,
            request.specs,
            request.success,
        ) orelse return;
        done.publication = .{ .stage = stage, .store = request.store };
        handed_off = true;
    }

    fn logCollectionFailure(node: *const JobNode, err: anyerror) void {
        if (err != error.Canceled) log.warn(
            "Failed to collect artifacts of job '{s}': {s}",
            .{ node.ptr.name, @errorName(err) },
        );
    }

    /// Cancel the artifact collections of the current run.
    fn cancelCollections(self: *Scheduler) void {
        self.collection_group.cancel(self.io);
        while (self.collection_done.pop()) |done| {
            self.pending_collections -= 1;
            done.deinit(self.io, self.gpa);
        }
    }

    /// Attach collected artifact records to the metadata of a finished
    /// job and rewrite the metadata file.
    pub fn attachJobArtifacts(
        self: *Scheduler,
        node: *JobNode,
        records: ?[]data.ArtifactRecord,
    ) void {
        const job_meta = &(self.job_states.getPtr(node.id) orelse unreachable).meta;
        if (job_meta.artifacts) |old| data.ArtifactRecord.freeSlice(self.gpa, old);
        job_meta.artifacts = records;
        if (records != null) self.run_logger.logJobMetadata(self.gpa, job_meta) catch |err|
            log.warn("Failed to save artifact metadata for job '{s}': {s}", .{
                node.ptr.name,
                @errorName(err),
            });
    }

    /// Emit an event to the sink if it is set.
    inline fn emitEvent(self: *Scheduler, ev: EventSink.Event) void {
        const sink = self.event_sink orelse return;
        sink.emit(sink.ptr, ev);
    }

    /// Check if task is being executed
    fn allJobsCompleted(self: *Scheduler) bool {
        if (self.pending_collections != 0 or self.remote_post_jobs.count() != 0) return false;
        for (self.nodes) |node| switch (node.status) {
            .pending, .running, .ready => return false,
            else => continue,
        };
        return true;
    }

    /// Complete the task if all jobs and artifact collections settled.
    fn tryCompleteTask(self: *Scheduler) void {
        if (self.allJobsCompleted()) self.completeTask();
    }

    /// Check if the task has any failed jobs.
    fn hasAnyFailedJobs(self: *Scheduler) bool {
        for (self.nodes) |n| {
            if (n.status == .failed) return true;
        }
        return false;
    }

    /// Return the task running duration until now in milliseconds.
    fn taskDurationMs(self: *const Scheduler) ?i64 {
        const start_time = self.task_start_ts orelse return null;
        return start_time.untilNow(self.io, .awake).toMilliseconds();
    }

    /// Mark task as completed and log the final metadata
    fn completeTask(self: *Scheduler) void {
        self.task_meta.status = self.taskStatus();
        self.task_meta.jobs_completed = self.successfulJobs();

        self.emitEvent(.{ .task_completed = .{
            .task_id = self.task.id.value,
            .run_id = self.task_meta.run_id,
            .status = self.task_meta.status,
            .jobs_completed = self.task_meta.jobs_completed,
            .jobs_total = self.task_meta.jobs_total,
            .duration_ms = self.taskDurationMs(),
        } });

        self.endTask() catch {};
        self.status = .completed;
    }

    /// Log the end of task and add the new task run to datastore
    fn endTask(self: *Scheduler) !void {
        self.finished_run_id = self.task_meta.run_id;
        try self.run_logger.endTask(self.gpa, &self.task_meta);
        try self.datastore.addTaskRun(self.gpa, self.task_meta);
        // Reset run id
        self.task_meta.run_id = null;
    }

    /// Get total number of successfully completed jobs.
    fn successfulJobs(self: *Scheduler) usize {
        var completed: usize = 0;
        for (self.nodes) |node| {
            if (node.status == .success) completed += 1;
        }
        return completed;
    }

    /// Get status of the task
    pub fn taskStatus(self: *Scheduler) data.TaskRunStatus {
        var status: data.TaskRunStatus = .success;
        for (self.nodes) |node| switch (node.status) {
            .failed => return .failed,
            .skipped => return .interrupted,
            .success => {},
            else => status = .running,
        };
        return status;
    }
};

/// Resolve the effective sync spec of a remote job dispatch.
fn resolveSyncSpec(
    io: std.Io,
    gpa: std.mem.Allocator,
    base_dir: ?[]const u8,
    config: ?task_zig.SyncSpec,
) error{ OutOfMemory, CwdUnavailable }!?task_zig.SyncSpec {
    var spec: task_zig.SyncSpec = blk: {
        const spec = config orelse return null;
        if (spec.mode == .none) return null;
        break :blk try spec.dupe(gpa);
    };
    errdefer spec.deinit(gpa);

    // Resolve the path based on the task cwd
    const absolute = try task_zig.normalizePath(io, gpa, spec.root, .{
        .base = base_dir,
    });
    gpa.free(spec.root);
    spec.root = absolute;
    return spec;
}

test "resolves_root_and_dupes_exclude" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    const spec = try resolveSyncSpec(io, gpa, base, .{
        .root = "src",
        .mode = .persistent,
        .exclude = &.{ ".zig-cache", "**/*.o" },
    });
    try std.testing.expect(spec != null);
    defer spec.?.deinit(gpa);

    const expected_root = try std.fs.path.join(gpa, &.{ base, "src" });
    defer gpa.free(expected_root);
    try std.testing.expectEqualStrings(expected_root, spec.?.root);
    try std.testing.expectEqual(task_zig.SyncMode.persistent, spec.?.mode);
    try std.testing.expectEqual(task_zig.SyncDirection.push, spec.?.direction);
    try std.testing.expectEqualStrings(".zig-cache", spec.?.exclude[0]);
    try std.testing.expectEqualStrings("**/*.o", spec.?.exclude[1]);
}

test "none_and_null_disable_sync" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    try std.testing.expect((try resolveSyncSpec(io, gpa, null, null)) == null);
    try std.testing.expect((try resolveSyncSpec(io, gpa, null, .{ .mode = .none })) == null);
}

test "sync_spec_resolve_defaults" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const spec = try resolveSyncSpec(io, gpa, null, .{});
    try std.testing.expect(spec != null);
    defer spec.?.deinit(gpa);
    try std.testing.expect(std.fs.path.isAbsolute(spec.?.root));
    try std.testing.expectEqual(task_zig.SyncMode.ephemeral, spec.?.mode);
    try std.testing.expectEqual(task_zig.SyncDirection.push, spec.?.direction);
    try std.testing.expect(spec.?.exclude.len == 0);
}
