const std = @import("std");
const data = @import("storage/data.zig");
const snap = @import("snapshot.zig");
const scheduler = @import("scheduler/scheduler.zig");
const remotemanager = @import("remote/remote_manager.zig");
const parse = @import("task/parse.zig");
const watcher_zig = @import("watcher/watcher.zig");
const task_zig = @import("task/task.zig");
const MutexQueue = @import("util/queue.zig").MutexQueue;
const SharedBytes = @import("util/shared_value.zig").SharedBytes;
const event_hub = @import("util/event_hub.zig");
const Task = task_zig.Task;
const localrunner = @import("runner/localrunner.zig");
const RunnerPool = @import("runner/runnerpool.zig").RunnerPool;
const Scheduler = scheduler.Scheduler;
const TriggerRegistration = scheduler.TriggerRegistration;
const Watcher = watcher_zig.Watcher;
const ParseDiag = parse.ParseDiag;
const GenericDiagnostics = @import("diagnostics.zig").GenericDiagnostics;

const log = std.log.scoped(.taskmanager);

const WATCH_DEDUPE_NS = 50 * std.time.ns_per_ms;
/// Max amount of control events processed per loop pass.
const MAX_CONTROL_EVENTS_PER_BATCH = 128;
/// Max time spent processing the control events per loop pass.
const CONTROL_BATCH_BUDGET_NS = 2 * std.time.ns_per_ms;
/// Max disk time spent loading the run history cache per loop pass.
const PREFETCH_BUDGET_NS = 5 * std.time.ns_per_ms;

test {
    _ = scheduler;
}

pub const AttachJob = union(enum) {
    first,
    name: []const u8,

    /// Resolve to a job owned by the task, even for a caller-supplied name.
    pub fn resolve(
        self: AttachJob,
        task: *Task,
        gpa: std.mem.Allocator,
        diagnostics: ?*GenericDiagnostics,
    ) !?*const task_zig.Job {
        switch (self) {
            .first => return if (task.jobs.count() == 0) null else &task.jobs.values()[0],
            .name => |name| {
                if (task.findJob(name)) |job| return job;
                const d = diagnostics orelse return error.UnknownAttachJob;
                return d.failf(gpa, error.UnknownAttachJob, "Unknown job to attach to: '{s}'", .{name});
            },
        }
    }
};

pub const BeginTaskOptions = struct {
    /// Job name to run in attached mode
    attach_job: ?AttachJob = null,
    /// Retrigger the task if trigger event occurs while the task is running
    retrigger: bool = false,
    /// Emit additional events into the event queue.
    verbose_events: bool = false,
    /// Optional diagnostics to pass error messages.
    diagnostics: ?*GenericDiagnostics = null,
};

const WatchEntry = struct {
    direct: std.ArrayList(*Scheduler) = .empty,
    recursive: std.ArrayList(*Scheduler) = .empty,
};

const ControlEvent = union(enum) {
    watcher: watcher_zig.WatchEvent,
    remote: remotemanager.RemoteEvent,

    fn deinit(self: ControlEvent, gpa: std.mem.Allocator) void {
        switch (self) {
            .watcher => |event| switch (event) {
                .fileEvent => |file_event| file_event.deinit(gpa),
                .timeEvent => {},
            },
            .remote => |event| event.deinit(gpa),
        }
    }
};

/// Manages all tasks and triggers
pub const TaskManager = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    /// Protects the work condition predicate independently from task state.
    work_mutex: std.Io.Mutex = .init,
    work_cond: std.Io.Condition = .init,
    work_pending: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    running: std.atomic.Value(bool) = .init(false),
    /// Condition for tasks currently running
    idle_cond: std.Io.Condition = .init,

    event_hub: *EventHub,
    verbose_events: bool = false,
    datastore: data.DataStore,
    pool: RunnerPool,

    /// Active schedulers
    schedulers: std.AutoHashMapUnmanaged(*Task, *Scheduler),
    /// Tasks that are currently loaded
    loaded_tasks: std.StringArrayHashMapUnmanaged(*Task),
    /// Tasks to unload from memory
    to_unload: std.ArrayList(*Task),

    remote_manager: *remotemanager.RemoteManager,

    watcher: *Watcher,
    /// Maps paths to active schedulers by their watch scope.
    watch_map: std.StringHashMapUnmanaged(WatchEntry),

    /// Maps time watcher registration ids to active schedulers.
    time_registrations: std.AutoHashMapUnmanaged(u64, *Scheduler),
    /// Source of new time watcher registration ids. Ids are unique for the
    /// lifetime of the process and never reused.
    next_registration_id: std.atomic.Value(u64) = .init(1),

    control_events: MutexQueue(ControlEvent),

    /// The current revision number of the task state.
    tasks_revision: std.atomic.Value(u64) = .init(0),

    /// Run history cache warming is enabled
    prefetch_enabled: bool = false,
    /// Run history cache needs warming for some tasks
    prefetch_pending: std.atomic.Value(bool) = .init(false),

    /// Last finished run per task from the current session.
    last_finished: std.StringHashMapUnmanaged(snap.LastRun) = .empty,

    pub const Event = union(enum) {
        run_finished: struct {
            task_id: u64,
            status: data.TaskRunStatus,
        },
        info: struct {
            task_id: u64,
            msg: *SharedBytes,
        },
        err: struct {
            scope: ErrorScope,
            err: anyerror,
            msg: ?*SharedBytes = null,
        },
        /// Workspace transfer progress of a remote job dispatch.
        sync_progress: struct {
            task_id: u64,
            dispatch_id: u64,
            /// Workspace mode of the transfer.
            mode: task_zig.SyncMode,
            /// Direction of the transfer.
            direction: task_zig.SyncDirection,
            leg: remotemanager.LegKind,
            /// Lifecycle stage of the transfer.
            phase: remotemanager.SyncPhase,
            /// Files transferred so far.
            files_done: usize,
            /// File payload bytes transferred so far.
            bytes_done: u64,
            /// Totals of the planned transfer if known.
            files_total: ?usize = null,
            bytes_total: ?u64 = null,
            /// Elapsed time since the transfer started.
            duration_ms: i64,
        },
        wake,

        pub const Kind = std.meta.Tag(Event);

        pub const CoalesceKey = struct {
            task_id: u64,
            dispatch_id: u64,
            direction: task_zig.SyncDirection,
            leg: remotemanager.LegKind,
        };

        /// Lifecycle events keep their place and start a fresh replacement window.
        pub fn coalesceAction(self: *const Event) event_hub.CoalesceAction(CoalesceKey) {
            const progress = switch (self.*) {
                .sync_progress => |e| e,
                .run_finished, .wake, .info, .err => return .none,
            };
            const key: CoalesceKey = .{
                .task_id = progress.task_id,
                .dispatch_id = progress.dispatch_id,
                .direction = progress.direction,
                .leg = progress.leg,
            };
            return switch (progress.phase) {
                .progress => .{ .replace = key },
                .started, .finished, .failed => .{ .invalidate = key },
            };
        }

        /// Match any selected kind and, when specified, only the given task.
        /// An empty kind set accepts nothing.
        pub const Filter = struct {
            kinds: std.EnumSet(Kind) = .full,
            task_id: ?u64 = null,

            pub fn matches(self: *const Filter, event: *const Event) bool {
                if (!self.kinds.contains(event.*)) return false;
                const id = self.task_id orelse return true;
                return switch (event.*) {
                    .run_finished => |e| e.task_id == id,
                    .info => |e| e.task_id == id,
                    .sync_progress => |e| e.task_id == id,
                    .err, .wake => false,
                };
            }
        };

        pub const ErrorScope = enum {
            task_manager,
            watcher,
            remote_manager,
            scheduler,
        };

        pub fn clone(self: @This(), _: std.mem.Allocator) std.mem.Allocator.Error!@This() {
            switch (self) {
                .info => |e| _ = e.msg.retain(),
                .err => |e| if (e.msg) |msg| {
                    _ = msg.retain();
                },
                .run_finished, .sync_progress, .wake => {},
            }
            return self;
        }

        pub fn deinit(self: @This(), _: std.mem.Allocator) void {
            switch (self) {
                .info => |e| e.msg.release(),
                .err => |e| if (e.msg) |msg| msg.release(),
                .run_finished, .sync_progress, .wake => {},
            }
        }
    };

    pub const EventHub = event_hub.EventHub(Event);

    pub const StartOptions = struct {
        /// Borrowed until shutdown. Required only for remote attached jobs.
        terminal: ?@import("terminal/Terminal.zig") = null,
        /// Listen address for the remote manager.
        listen_addr: []const u8 = remotemanager.DEFAULT_ADDR,
        /// Listen port for the remote manager.
        listen_port: u16 = remotemanager.DEFAULT_PORT,
        /// Start the remote manager.
        remote: bool = true,
        /// Emit extra status events.
        verbose_events: bool = false,
        /// Load the run history cache of all tasks in the background on
        /// start.
        prefetch_runs: bool = false,
    };

    pub fn init(io: std.Io, gpa: std.mem.Allocator, runners_n: u16) !*TaskManager {
        return initWithOptions(io, gpa, runners_n, .{});
    }

    /// Initialize `TaskManager` with init options.
    pub fn initWithOptions(
        io: std.Io,
        gpa: std.mem.Allocator,
        runners_n: u16,
        options: data.DataStore.InitOptions,
    ) !*TaskManager {
        // Always load tasks
        var data_opts = options;
        data_opts.load.tasks = true;
        var datastore = try data.DataStore.init(io, gpa, data_opts);
        errdefer datastore.deinit(gpa);

        var control_events = MutexQueue(ControlEvent).init(io);
        errdefer control_events.deinit(gpa);

        const hub = try gpa.create(EventHub);
        hub.* = EventHub.init(io, gpa);
        errdefer {
            hub.deinit();
            gpa.destroy(hub);
        }
        var pool = try RunnerPool.init(io, gpa, runners_n);
        errdefer pool.deinit();

        var to_unload = try std.ArrayList(*Task).initCapacity(gpa, 1);
        errdefer to_unload.deinit(gpa);

        const remote_manager = try remotemanager.RemoteManager.init(io, gpa);
        errdefer remote_manager.deinit();

        const watcher = try Watcher.init(io, gpa);
        errdefer watcher.deinit();

        const self = try gpa.create(TaskManager);
        errdefer gpa.destroy(self);
        self.* = .{
            .io = io,
            .gpa = gpa,
            .control_events = control_events,
            .event_hub = hub,
            .datastore = datastore,
            .pool = pool,
            .schedulers = .{},
            .loaded_tasks = .{},
            .to_unload = to_unload,
            .watch_map = .{},
            .time_registrations = .{},
            .remote_manager = remote_manager,
            .watcher = watcher,
        };
        self.remote_manager.setEventSink(.{ .ptr = self, .emit = submitRemoteEvent });
        self.watcher.setEventSink(.{ .ptr = self, .emit = submitWatcherEvent });
        return self;
    }

    pub fn deinit(self: *TaskManager) void {
        self.stop() catch |err|
            log.debug("Task manager stop during deinit: {s}", .{@errorName(err)});
        self.drainControlEvents();
        self.event_hub.deinit();
        self.gpa.destroy(self.event_hub);
        var it = self.schedulers.valueIterator();
        while (it.next()) |s| s.*.deinit();
        var lt_it = self.loaded_tasks.iterator();
        while (lt_it.next()) |e| e.value_ptr.*.deinit(self.gpa);
        self.loaded_tasks.deinit(self.gpa);
        self.to_unload.deinit(self.gpa);
        self.schedulers.deinit(self.gpa);
        self.time_registrations.deinit(self.gpa);
        self.pool.deinit();
        self.remote_manager.deinit();
        self.watcher.deinit();

        var w_it = self.watch_map.iterator();
        while (w_it.next()) |e| {
            self.gpa.free(e.key_ptr.*);
            e.value_ptr.direct.deinit(self.gpa);
            e.value_ptr.recursive.deinit(self.gpa);
        }
        self.watch_map.deinit(self.gpa);

        var lf_it = self.last_finished.iterator();
        while (lf_it.next()) |e| self.gpa.free(e.key_ptr.*);
        self.last_finished.deinit(self.gpa);

        self.datastore.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    /// Delivery totals for events published to the hub during its lifetime.
    pub fn eventStats(self: *TaskManager) EventHub.Stats {
        return self.event_hub.stats();
    }

    /// Subscribe to future events. The caller owns the handle and
    /// must deinit it once all users finish.
    pub fn subscribeEvents(self: *TaskManager) !*EventHub.Subscriber {
        return self.event_hub.subscribe();
    }

    /// Subscribe to future events with an independent queue and a fixed
    /// Event.Filter. The caller owns the handle.
    pub fn subscribeEventsWithOptions(
        self: *TaskManager,
        options: EventHub.SubscribeOptions,
    ) !*EventHub.Subscriber {
        return self.event_hub.subscribeWithOptions(options);
    }

    pub const TaskListSubscription = struct {
        subscriber: *EventHub.Subscriber,
        snapshot: snap.TaskList,

        /// Release the subscription.
        pub fn deinit(self: @This()) void {
            self.subscriber.deinit();
        }
    };

    /// Subscribe to future events. Build and copy the
    /// current task list revision.
    pub fn subscribeWithSnapshot(
        self: *TaskManager,
        arena: std.mem.Allocator,
        options: EventHub.SubscribeOptions,
    ) !TaskListSubscription {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        const subscriber = try self.subscribeEventsWithOptions(options);
        errdefer subscriber.deinit();
        return .{
            .subscriber = subscriber,
            .snapshot = try self.buildTaskListLocked(arena),
        };
    }

    /// Close delivery and wake readers.
    pub fn unsubscribeEvents(self: *TaskManager, subscriber: *EventHub.Subscriber) void {
        self.event_hub.unsubscribe(subscriber);
    }

    fn publishEvent(self: *TaskManager, event: Event) void {
        self.event_hub.publish(event);
    }

    fn drainControlEvents(self: *TaskManager) void {
        while (self.control_events.pop()) |event| event.deinit(self.gpa);
        self.control_events.deinit(self.gpa);
    }

    /// Handle error and push it to the event queue.
    /// Allocate a custom error message to the event.
    fn emitErrorFmt(
        self: *TaskManager,
        scope: Event.ErrorScope,
        err: anyerror,
        comptime fmt: []const u8,
        args: anytype,
    ) void {
        const custom_msg = SharedBytes.print(self.gpa, fmt, args) catch return;
        log.err("{any}: error: {any} - '{s}'", .{ scope, err, custom_msg.get() });
        self.publishEvent(.{ .err = .{
            .scope = scope,
            .msg = custom_msg,
            .err = err,
        } });
    }

    /// Handle error and push it to the event queue.
    fn emitError(
        self: *TaskManager,
        scope: Event.ErrorScope,
        err: anyerror,
    ) void {
        log.err("{any}: error: {any}", .{ scope, err });
        self.publishEvent(.{ .err = .{
            .scope = scope,
            .err = err,
        } });
    }

    /// Add an info event to the event queue.
    fn emitInfo(
        self: *TaskManager,
        task_id: u64,
        comptime fmt: []const u8,
        args: anytype,
    ) void {
        const msg = SharedBytes.print(self.gpa, fmt, args) catch return;
        log.info("task={d} {s}", .{ task_id, msg.get() });
        self.publishEvent(.{
            .info = .{ .task_id = task_id, .msg = msg },
        });
    }

    /// Callback for the scheduler for adding info events.
    fn onSchedulerEvent(opq: *anyopaque, ev: scheduler.EventSink.Event) void {
        const self: *TaskManager = @ptrCast(@alignCast(opq));
        switch (ev) {
            .task_started => |e| self.emitInfo(e.task_id, "task_started", .{}),
            .task_interrupted => |e| self.emitInfo(
                e.task_id,
                "task_interrupted: reason={s}",
                .{@tagName(e.reason)},
            ),
            .task_failed => |e| self.emitInfo(
                e.task_id,
                "task_failed: job='{s}'",
                .{e.job_name},
            ),
            .task_completed => |e| self.emitInfo(
                e.task_id,
                "task_completed: status={s} jobs={d}/{d} duration_ms={any} run_id={any}",
                .{ @tagName(e.status), e.jobs_completed, e.jobs_total, e.duration_ms, e.run_id },
            ),
            .job_started => |e| self.emitInfo(
                e.task_id,
                "job_started: '{s}'",
                .{e.job_name},
            ),
            .job_finished => |e| self.emitInfo(
                e.task_id,
                "job_finished: '{s}' success={} message='{?s}' duration_ms={any}",
                .{ e.job_name, e.success, e.message, e.duration_ms },
            ),
            .job_phase => |e| self.emitInfo(
                e.task_id,
                "job_{s}: '{s}' ({s})",
                .{
                    @tagName(e.status),
                    e.job_name,
                    if (e.activity) |activity| activity.label() else switch (e.status) {
                        .syncing => "Syncing workspace",
                        else => "Waiting for post-job work to settle",
                    },
                },
            ),
            .job_error => |e| self.emitInfo(
                e.task_id,
                "job_error: '{s}' ({s})",
                .{ e.job_name, if (e.msg) |m| m else e.err_name },
            ),
        }
    }

    fn submitWatcherEvent(opq: *anyopaque, event: watcher_zig.WatchEvent) void {
        const self: *TaskManager = @ptrCast(@alignCast(opq));
        self.control_events.append(self.gpa, .{ .watcher = event }) catch {
            (ControlEvent{ .watcher = event }).deinit(self.gpa);
            return;
        };
        self.signalWork();
    }

    fn submitRemoteEvent(opq: *anyopaque, event: remotemanager.RemoteEvent) void {
        const self: *TaskManager = @ptrCast(@alignCast(opq));
        self.control_events.append(self.gpa, .{ .remote = event }) catch {
            (ControlEvent{ .remote = event }).deinit(self.gpa);
            return;
        };
        self.signalWork();
    }

    fn notifyWork(opq: *anyopaque) void {
        const self: *TaskManager = @ptrCast(@alignCast(opq));
        self.signalWork();
    }

    fn signalWork(self: *TaskManager) void {
        self.work_mutex.lockUncancelable(self.io);
        defer self.work_mutex.unlock(self.io);
        self.work_pending.store(true, .seq_cst);
        self.work_cond.signal(self.io);
    }

    /// Amount of tasks currently running.
    pub fn tasksRunning(self: *TaskManager) u32 {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        return self.schedulers.count();
    }

    /// Check if the task is still running or waiting to run.
    pub fn isTaskActive(
        self: *TaskManager,
        task_id: []const u8,
    ) error{Canceled}!bool {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const sched = self.getScheduler(task_id) orelse return false;
        return switch (sched.status) {
            .inactive, .completed, .interrupted => false,
            .running, .waiting => true,
        };
    }

    /// True while the remote attachment owns the foreground terminal.
    pub fn terminalActive(self: *const TaskManager) bool {
        return self.remote_manager.terminal_active.load(.acquire);
    }

    /// Start task manager thread.
    pub fn start(self: *TaskManager) !void {
        return self.startWithOptions(.{});
    }

    /// Start task manager thread with configured options.
    pub fn startWithOptions(self: *TaskManager, options: StartOptions) !void {
        self.running.store(true, .seq_cst);
        errdefer self.running.store(false, .seq_cst);

        self.verbose_events = options.verbose_events;
        self.prefetch_enabled = options.prefetch_runs;
        if (options.prefetch_runs) {
            self.prefetch_pending.store(true, .seq_cst);
        }

        try self.watcher.start();
        errdefer {
            // A failed manager thread spawn must not leave the remote worker
            // using a terminal whose owner can now go out of scope.
            self.remote_manager.stop();
            self.remote_manager.endpoint = null;
            self.watcher.stop() catch {};
        }
        if (options.remote) {
            const addr: std.Io.net.IpAddress = try .parseIp4(
                options.listen_addr,
                options.listen_port,
            );
            self.remote_manager.endpoint = options.terminal;
            try self.remote_manager.start(addr);
        }
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    /// Main run loop.
    fn run(self: *TaskManager) void {
        while (self.running.load(.seq_cst)) {
            self.processControlEvents() catch |err| {
                self.emitError(.task_manager, err);
            };
            const schedulers_pending = self.updateSchedulers() catch |err| blk: {
                self.emitError(.scheduler, err);
                break :blk false;
            };
            self.prefetchTaskRuns() catch |err| {
                self.emitError(.task_manager, err);
            };

            if (schedulers_pending) {
                self.work_pending.store(true, .seq_cst);
                // Yield the mutex before continuing work
                self.io.sleep(.fromMilliseconds(1), .awake) catch {};
            }

            // Wait until there is work to do
            self.work_mutex.lockUncancelable(self.io);
            while (self.running.load(.seq_cst) and !self.work_pending.swap(false, .seq_cst)) {
                self.work_cond.wait(self.io, &self.work_mutex) catch {};
            }
            self.work_mutex.unlock(self.io);
        }
    }

    /// Warm the run history cache for tasks that are not loaded yet.
    ///
    /// Only runs when enabled via `StartOptions.prefetch_runs`.
    /// Processes at most `PREFETCH_BUDGET_NS` worth of disk work per call.
    /// If work remains, the loop is re-signaled to continue on the next pass.
    fn prefetchTaskRuns(self: *TaskManager) !void {
        if (!self.prefetch_enabled) return;
        if (!self.prefetch_pending.swap(false, .seq_cst)) return;
        const started = std.Io.Timestamp.now(self.io, .awake);

        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        var it = self.datastore.tasks.iterator();
        while (it.next()) |e| {
            const task_id = e.key_ptr.*;
            if (self.datastore.hasTaskRuns(task_id)) continue;
            self.datastore.loadTaskRuns(self.gpa, task_id, .{}) catch |err| {
                log.err("Failed to prefetch runs of task '{s}': {}", .{ task_id, err });
                continue;
            };
            if (started.untilNow(self.io, .awake).toNanoseconds() <
                PREFETCH_BUDGET_NS) continue;
            self.prefetch_pending.store(true, .seq_cst);
            break;
        }

        if (self.prefetch_pending.load(.seq_cst)) self.signalWork();
    }

    /// Stop the task manager thread.
    pub fn stop(self: *TaskManager) error{Canceled}!void {
        _ = self.running.swap(false, .seq_cst);
        self.mutex.lockUncancelable(self.io);
        self.signalWork();
        self.mutex.unlock(self.io);
        try self.watcher.stop();
        self.stopSchedulers();
        self.remote_manager.stop();
        if (self.thread) |t| t.join();
        self.thread = null;
        self.remote_manager.endpoint = null;
    }

    /// End all running schedulers
    fn stopSchedulers(self: *TaskManager) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var it = self.schedulers.valueIterator();
        while (it.next()) |s| {
            self.stopScheduler(s.*) catch continue;
        }
    }

    /// Set scheduler to inactive
    fn stopScheduler(self: *TaskManager, s: *Scheduler) error{Canceled}!void {
        switch (s.*.status) {
            .running => {
                s.*.forceStop(.user_interrupt);
                self.markTasksChanged();
                self.unregisterAll(s);
            },
            .waiting, .completed => {
                s.*.status = .inactive;
                self.unregisterAll(s);
                _ = s.update(true);
                self.markTasksChanged();
            },
            else => {},
        }
    }

    /// Get a unique registration id.
    fn nextRegistrationId(self: *TaskManager) u64 {
        return self.next_registration_id.fetchAdd(1, .monotonic);
    }

    /// Unregister all trigger registrations of the scheduler.
    fn unregisterAll(self: *TaskManager, s: *Scheduler) void {
        for (s.registrations.items) |reg| switch (reg) {
            .watch => |w| {
                const e = self.watch_map.getEntry(w.path) orelse continue;

                // Remove the scheduler from the scope list of the entry.
                const list_ptr = if (w.recursive)
                    &e.value_ptr.recursive
                else
                    &e.value_ptr.direct;
                var removed_scheduler = false;
                for (0..list_ptr.items.len) |i| {
                    if (@intFromPtr(list_ptr.items[i]) == @intFromPtr(s)) {
                        _ = list_ptr.orderedRemove(i);
                        removed_scheduler = true;
                        break;
                    }
                }
                if (!removed_scheduler) continue;

                self.watcher.removeFileWatch(e.key_ptr.*, .{
                    .recursive = w.recursive,
                });

                // No more schedulers that have the same watch path.
                if (e.value_ptr.direct.items.len == 0 and
                    e.value_ptr.recursive.items.len == 0)
                {
                    if (self.watch_map.fetchRemove(w.path)) |kv| {
                        var entry = kv.value;
                        entry.direct.deinit(self.gpa);
                        entry.recursive.deinit(self.gpa);
                        self.gpa.free(kv.key);
                    }
                }
            },
            .time => |registration_id| {
                _ = self.time_registrations.remove(registration_id);
                self.watcher.removeTimeWatch(registration_id);
            },
        };
        s.registrations.clearRetainingCapacity();
    }

    /// Add a file or directory path to the watch list.
    /// Allocates the paths in `TaskManager.watch_map`.
    ///
    /// Exact duplicate registrations of the same scheduler are
    /// skipped, so the same trigger registered twice is watched once.
    fn addWatchPath(
        self: *TaskManager,
        s: *Scheduler,
        path: []const u8,
        recursive: bool,
        diagnostics: ?*GenericDiagnostics,
    ) !void {
        const normalized_path = try task_zig.normalizePath(
            self.io,
            self.gpa,
            path,
            .{},
        );

        // Skip exact duplicate (path, scope) registrations of the scheduler.
        for (s.registrations.items) |reg| switch (reg) {
            .watch => |w| if (w.recursive == recursive and
                std.mem.eql(u8, w.path, normalized_path))
            {
                self.gpa.free(normalized_path);
                return;
            },
            else => {},
        };

        const gop = blk: {
            errdefer self.gpa.free(normalized_path);
            break :blk try self.watch_map.getOrPut(self.gpa, normalized_path);
        };
        const new_entry = !gop.found_existing;
        if (new_entry) {
            gop.key_ptr.* = normalized_path;
            gop.value_ptr.* = .{};
        } else self.gpa.free(normalized_path);
        const key = gop.key_ptr.*;

        self.watcher.addFileWatch(key, .{ .recursive = recursive }) catch |err| {
            defer if (new_entry) if (self.watch_map.fetchRemove(key)) |kv| {
                var entry = kv.value;
                entry.direct.deinit(self.gpa);
                entry.recursive.deinit(self.gpa);
                self.gpa.free(kv.key);
            };
            return switch (err) {
                error.InvalidWatchPath => {
                    var d = diagnostics orelse return err;
                    const fmt = "Watch path must be a file or directory: {s}";
                    return d.failf(self.gpa, err, fmt, .{key});
                },
                error.WatchPathNotFound => {
                    var d = diagnostics orelse return err;
                    const fmt = "Watch path not found: {s}";
                    return d.failf(self.gpa, err, fmt, .{key});
                },
                else => err,
            };
        };
        // Undo the whole registration on any failure below
        errdefer {
            self.watcher.removeFileWatch(key, .{ .recursive = recursive });
            if (new_entry) if (self.watch_map.fetchRemove(key)) |kv| {
                var entry = kv.value;
                entry.direct.deinit(self.gpa);
                entry.recursive.deinit(self.gpa);
                self.gpa.free(kv.key);
            };
        }

        const list = if (recursive)
            &gop.value_ptr.recursive
        else
            &gop.value_ptr.direct;
        try list.append(self.gpa, s);
        errdefer _ = list.pop();
        try s.registrations.append(self.gpa, .{ .watch = .{
            .path = key,
            .recursive = recursive,
        } });
    }

    /// Register a single trigger for the scheduler.
    fn registerTrigger(
        self: *TaskManager,
        s: *Scheduler,
        trigger: task_zig.Trigger,
        diagnostics: ?*GenericDiagnostics,
    ) !void {
        switch (trigger) {
            .watch => |w| {
                try self.addWatchPath(s, w.path, w.recursive, diagnostics);
            },
            .interval, .time => {
                const registration_id = self.nextRegistrationId();
                try switch (trigger) {
                    .interval => |interval| self.watcher.addIntervalWatch(
                        registration_id,
                        interval,
                    ),
                    .time => |time| self.watcher.addTimeWatch(
                        registration_id,
                        time,
                    ),
                    else => unreachable,
                };
                errdefer self.watcher.removeTimeWatch(registration_id);
                try self.time_registrations.put(self.gpa, registration_id, s);
                errdefer _ = self.time_registrations.remove(registration_id);
                try s.registrations.append(self.gpa, .{ .time = registration_id });
            },
        }
    }

    /// Register all triggers of the task for the scheduler.
    ///
    /// If any trigger fails to register, all registrations
    /// made by this call are undone.
    fn registerTriggers(
        self: *TaskManager,
        s: *Scheduler,
        task: *Task,
        diagnostics: ?*GenericDiagnostics,
    ) !void {
        self.unregisterAll(s);
        errdefer self.unregisterAll(s);
        for (task.triggers.items) |trigger| {
            try self.registerTrigger(s, trigger, diagnostics);
        }
    }

    /// Handle a bounded batch of incoming control events.
    fn processControlEvents(self: *TaskManager) !void {
        const started = std.Io.Timestamp.now(self.io, .awake);
        var processed: usize = 0;

        while (processed < MAX_CONTROL_EVENTS_PER_BATCH and
            started.untilNow(self.io, .awake).toNanoseconds() <
                CONTROL_BATCH_BUDGET_NS)
        {
            const event = self.control_events.pop() orelse break;
            processed += 1;
            switch (event) {
                .watcher => |watcher_event| try self.handleWatcherEvent(watcher_event),
                .remote => |remote_event| try self.handleRemoteEvent(remote_event),
            }
        }

        if (!self.control_events.empty()) self.signalWork();
    }

    /// Handle a watcher event by triggering the schedulers it targets.
    fn handleWatcherEvent(self: *TaskManager, event: watcher_zig.WatchEvent) !void {
        defer switch (event) {
            .fileEvent => |fe| fe.deinit(self.gpa),
            .timeEvent => {},
        };

        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        switch (event) {
            .fileEvent => |fe| {
                const entry = self.watch_map.get(fe.watched_path) orelse return;
                const schedulers = switch (fe.scope) {
                    .direct => entry.direct.items,
                    .recursive => entry.recursive.items,
                };
                const now_ns = std.Io.Timestamp.now(self.io, .awake).toNanoseconds();
                for (schedulers) |s| {
                    // Suppress rapid re-triggers of the same scheduler
                    if (s.last_trigger_event_ns != 0 and
                        now_ns - s.last_trigger_event_ns < WATCH_DEDUPE_NS)
                        continue;
                    s.last_trigger_event_ns = now_ns;

                    try self.triggerScheduler(s);
                }
            },
            .timeEvent => |te| {
                const s = self.time_registrations.get(te.registration_id) orelse return;
                try self.triggerScheduler(s);
            },
        }
    }

    /// Queue one log event of a remote job.
    fn queueSchedulerLog(
        self: *TaskManager,
        sched: *Scheduler,
        event: localrunner.LogEvent,
    ) error{OutOfMemory}!void {
        sched.log_queue.append(self.gpa, event) catch |err| switch (err) {
            error.Full => unreachable, // This queue is unbounded.
            error.OutOfMemory => return error.OutOfMemory,
            error.Closed => {},
        };
    }

    /// Handle a remote manager event.
    ///
    /// Events for tasks or dispatches that no longer exist are dropped.
    fn handleRemoteEvent(self: *TaskManager, event: remotemanager.RemoteEvent) !void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        var owned = true;
        defer if (owned) event.deinit(self.gpa);
        switch (event) {
            .agent_changed => {},
            .job_started => |e| {
                const sched = self.getScheduler(e.task_id) orelse return;
                const node = sched.remoteJobNode(e.dispatch_id) orelse return;
                try queueSchedulerLog(self, sched, .{
                    .job_started = .{
                        .job_id = node.id,
                        .name = null,
                        .timestamp_ms = e.timestamp_ms,
                    },
                });
            },
            .job_output => |e| {
                const sched = self.getScheduler(e.task_id) orelse return;
                const node = sched.remoteJobNode(e.dispatch_id) orelse return;
                try queueSchedulerLog(self, sched, .{
                    .job_output = .{
                        .job_id = node.id,
                        .step = e.step,
                        .data = e.data,
                    },
                });
                self.gpa.free(e.task_id);
                owned = false;
            },
            .job_finished => |e| {
                const sched = self.getScheduler(e.task_id) orelse return;
                const node = sched.remoteJobNode(e.dispatch_id) orelse return;
                if (!e.success) if (sched.attach_job) |name| {
                    if (std.mem.eql(u8, node.ptr.name, name)) self.emitErrorFmt(
                        .remote_manager,
                        error.TerminalFailed,
                        "Remote job '{s}' failed ({s})",
                        .{ name, e.result.msg orelse "unknown error" },
                    );
                };
                try queueSchedulerLog(self, sched, .{
                    .job_finished = .{
                        .job_id = node.id,
                        .name = null,
                        .success = e.success,
                        .message = if (e.result.msg) |message|
                            self.gpa.dupe(u8, message) catch null
                        else
                            null,
                        .timestamp_ms = e.timestamp_ms,
                    },
                });
                try sched.result_queue.putOneUncancelable(
                    self.io,
                    .{
                        .node = node,
                        .result = e.result,
                    },
                );
                self.gpa.free(e.task_id);
                owned = false;
            },
            .post_job_finished => |e| {
                const sched = self.getScheduler(e.task_id) orelse return;
                const was_finalizing = sched.isFinalizing();
                sched.onRemotePostJobFinished(e.dispatch_id, e.success, e.workspace);
                if (was_finalizing != sched.isFinalizing()) self.markTasksChanged();
                self.gpa.free(e.task_id);
                owned = false;
            },
            .sync_progress => |e| {
                const sched = self.getScheduler(e.task_id) orelse return;
                if (e.phase == .started) sched.onRemoteTransferStarted(
                    e.dispatch_id,
                    e.direction,
                    e.leg,
                );
                self.publishEvent(.{ .sync_progress = .{
                    .task_id = sched.task.id.value,
                    .dispatch_id = e.dispatch_id,
                    .mode = e.mode,
                    .direction = e.direction,
                    .leg = e.leg,
                    .phase = e.phase,
                    .files_done = e.files_done,
                    .bytes_done = e.bytes_done,
                    .files_total = e.files_total,
                    .bytes_total = e.bytes_total,
                    .duration_ms = e.duration_ms,
                } });
            },
        }
    }

    /// Start a run of the scheduler for a trigger event.
    fn triggerScheduler(self: *TaskManager, s: *Scheduler) !void {
        if (s.status != .waiting) {
            if (!s.retrigger) return;
            s.forceStop(.retrigger);
        }
        defer self.markTasksChanged();
        try s.trigger();
    }

    /// Advance the schedulers. Returns true when some schedulers still have
    /// unprocessed events left.
    fn updateSchedulers(self: *TaskManager) !bool {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        // No tasks running or waiting
        if (self.schedulers.count() == 0) {
            self.idle_cond.broadcast(self.io);
            return false;
        }

        var needs_followup = false;
        var pending_events = false;
        var it = self.schedulers.valueIterator();
        while (it.next()) |s| switch (s.*.status) {
            .running => {
                const was_finalizing = s.*.isFinalizing();
                if (s.*.update(false)) pending_events = true;
                if (s.*.status != .running or was_finalizing != s.*.isFinalizing()) self.markTasksChanged();
                if (s.*.status != .running) needs_followup = true;
            },
            .completed => {
                // Drain the remaining events fully before the task is unloaded
                _ = s.*.update(true);
                if (s.*.task.hasTriggers()) {
                    s.*.status = .waiting;
                } else s.*.status = .inactive;

                self.publishEvent(.{ .run_finished = .{
                    .task_id = s.*.task.id.value,
                    .status = s.*.task_meta.status,
                } });
                if (s.*.finished_run_id) |run_id| {
                    self.recordLastFinished(
                        s.*.task.id.fmt(),
                        run_id,
                        s.*.task_meta.status,
                    );
                }
                self.markTasksChanged();
                needs_followup = true;
            },
            .inactive => try self.to_unload.append(self.gpa, s.*.task),
            .interrupted => {
                s.*.status = .inactive;

                self.publishEvent(.{ .run_finished = .{
                    .task_id = s.*.task.id.value,
                    .status = .interrupted,
                } });
                if (s.*.finished_run_id) |run_id| {
                    self.recordLastFinished(
                        s.*.task.id.fmt(),
                        run_id,
                        .interrupted,
                    );
                }
                self.markTasksChanged();
                needs_followup = true;
            },
            .waiting => {},
        };

        // Unload any tasks
        for (self.to_unload.items) |task| self.unloadTask(task) catch {};
        self.to_unload.clearRetainingCapacity();
        if (self.schedulers.count() == 0) {
            self.idle_cond.broadcast(self.io);
        } else if (needs_followup) self.signalWork();
        return pending_events;
    }

    /// Unload a task and its scheduler from memory
    fn unloadTask(self: *TaskManager, t: *Task) error{Canceled}!void {
        _ = self.loaded_tasks.swapRemove(t.id.fmt());
        if (self.schedulers.fetchRemove(t)) |kv| {
            var s = kv.value;
            if (s.status != .inactive) self.markTasksChanged();
            self.unregisterAll(s);
            s.deinit(); // Free scheduler
        }
        t.deinit(self.gpa); // Free task
    }

    /// Wait until no tasks are running or waiting.
    ///
    /// Returns `error.Timeout` if the tasks don't finish within `timeout`.
    /// Passing `.none` waits forever.
    pub fn waitUntilIdle(
        self: *TaskManager,
        timeout: std.Io.Timeout,
    ) error{ Canceled, Timeout }!void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        const deadline = timeout.toDeadline(self.io);
        while (self.schedulers.count() > 0) {
            try self.idle_cond.waitTimeout(self.io, &self.mutex, deadline);
        }
    }

    /// Find task file and initialize a scheduler to run the task
    pub fn beginTask(
        self: *TaskManager,
        task_id: []const u8,
        options: BeginTaskOptions,
    ) !void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        const diagnostics = options.diagnostics;

        const task = try self.loadTask(task_id, .{ .diagnostics = diagnostics });
        var unload_on_error = true;
        errdefer if (unload_on_error) self.unloadTask(task) catch {};

        const task_scheduler = blk: {
            if (self.schedulers.get(task)) |s| switch (s.status) {
                .running, .waiting => {
                    unload_on_error = false;
                    return error.TaskRunning;
                },
                else => break :blk s,
            };
            const attached = if (options.attach_job) |attach|
                try attach.resolve(task, self.gpa, diagnostics)
            else
                null;
            const s = try Scheduler.init(
                self.io,
                self.gpa,
                task,
                &self.pool,
                self.remote_manager,
                &self.datastore,
                if (options.verbose_events or self.verbose_events)
                    .{ .ptr = self, .emit = TaskManager.onSchedulerEvent }
                else
                    null,
                .{ .ptr = self, .callback = TaskManager.notifyWork },
            );
            s.attach_job = if (attached) |job| job.name else null;
            s.retrigger = options.retrigger;
            try self.schedulers.put(self.gpa, task, s);
            break :blk s;
        };

        // Register the triggers
        if (task.hasTriggers()) {
            task_scheduler.status = .waiting;
            try task.resolveWatchPaths(self.io, self.gpa);
            // Drop stale registrations from a previous begin of the task
            self.unregisterAll(task_scheduler);
            try self.registerTriggers(task_scheduler, task, diagnostics);
        } else try task_scheduler.trigger();

        self.markTasksChanged();
        self.signalWork();
    }

    /// Stop task.
    /// Interrupts the task if currently running.
    pub fn stopTask(self: *TaskManager, task_id: []const u8) error{Canceled}!void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const sched = self.getScheduler(task_id) orelse return;
        try self.stopScheduler(sched);
        self.signalWork();
    }

    /// Force stop all active tasks
    pub fn stopAllTasks(self: *TaskManager) void {
        self.stopSchedulers();
        // Wake the control loop so the interrupted tasks are processed
        self.signalWork();
    }

    pub const LoadOptions = struct {
        caller_cwd: ?[]const u8 = null,
        diagnostics: ?*GenericDiagnostics = null,

        fn validate(self: LoadOptions) !void {
            if (self.caller_cwd) |cwd| {
                if (!std.fs.path.isAbsolute(cwd)) return error.InvalidCallerCwd;
            }
        }
    };

    /// Load a task from file path or create the meta file.
    pub fn loadOrCreateWithPath(
        self: *TaskManager,
        file_path: []const u8,
        options: LoadOptions,
    ) !*Task {
        try options.validate();
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const cwd = std.Io.Dir.cwd();
        const joined = if (options.caller_cwd != null and !std.fs.path.isAbsolute(file_path))
            try std.fs.path.join(self.gpa, &.{ options.caller_cwd.?, file_path })
        else
            null;
        defer if (joined) |path| self.gpa.free(path);
        const real_path = try cwd.realPathFileAlloc(self.io, joined orelse file_path, self.gpa);
        defer self.gpa.free(real_path);
        const meta = self.datastore.findTaskMetaPath(real_path) orelse blk: {
            const count = self.datastore.tasks.count();
            defer if (self.datastore.tasks.count() != count) self.markTasksChanged();
            const added = try self.datastore.addTask(self.gpa, real_path, .{
                .diagnostics = options.diagnostics,
                .caller_cwd = options.caller_cwd,
            });
            // Warm the run history cache for the new task
            if (self.prefetch_enabled) {
                self.prefetch_pending.store(true, .seq_cst);
                self.signalWork();
            }
            break :blk added;
        };
        return self.loadTask(meta.id, options);
    }

    /// Adopt ownership of a parsed task and load it into memory.
    ///
    /// Returns an allocated ID of the task on success.
    pub fn adoptTask(self: *TaskManager, task: *Task) ![]u8 {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const id = task.id.fmt();
        if (self.loaded_tasks.contains(id)) return error.TaskAlreadyLoaded;
        const id_copy = try self.gpa.dupe(u8, id);
        errdefer self.gpa.free(id_copy);
        try self.loaded_tasks.put(self.gpa, id, task);
        return id_copy;
    }

    /// Load task with ID
    pub fn loadTaskWithId(
        self: *TaskManager,
        task_id: []const u8,
        options: LoadOptions,
    ) !*Task {
        try options.validate();
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        return self.loadTask(task_id, options);
    }

    /// Parse task file and load the task to memory
    fn loadTask(
        self: *TaskManager,
        task_id: []const u8,
        options: LoadOptions,
    ) !*Task {
        const diagnostics = options.diagnostics;
        if (self.loaded_tasks.get(task_id)) |loaded| {
            // A loaded task can already own watches or be running.
            if (options.caller_cwd) |caller| {
                const expected = try task_zig.resolveCwd(self.io, self.gpa, loaded.cwd, caller);
                defer self.gpa.free(expected);
                if (!std.mem.eql(u8, expected, loaded.workingDir() orelse ""))
                    return error.TaskCwdConflict;
            }
            return loaded;
        }

        var parse_diag: ?ParseDiag = if (diagnostics != null) .{} else null;
        defer if (parse_diag) |*d| d.deinit(self.gpa);
        const pd: ?*ParseDiag = if (parse_diag) |*pd| pd else null;

        const task = self.datastore.loadTask(self.gpa, task_id, options.caller_cwd, pd) catch |err| {
            const d = diagnostics orelse return err;
            try d.extractParseError(self.gpa, pd);
            return err;
        } orelse return error.TaskNotFound;

        const id = task.id.fmt();
        try self.loaded_tasks.put(self.gpa, id, task);

        if (task.file_path) |path| {
            defer self.markTasksChanged();
            try self.datastore.updateTaskMeta(self.gpa, id, .{
                .id = id,
                .name = task.name,
                .file_path = path,
            });
        }
        return task;
    }

    /// Delete a task with the given `task_id`.
    pub fn deleteTask(self: *TaskManager, task_id: []const u8) !void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        // Prevent deleting if task is active
        if (self.loaded_tasks.get(task_id)) |task| {
            if (self.schedulers.get(task)) |s| switch (s.status) {
                .running, .waiting => return error.TaskActive,
                else => {},
            };
            self.unloadTask(task) catch {};
        }

        defer self.markTasksChanged();
        try self.datastore.deleteTask(self.gpa, task_id);
        self.clearLastFinished(task_id);
    }

    /// Get and allocate the task file path of the task with the given ID.
    pub fn getTaskFilePath(self: *TaskManager, task_id: []const u8) !?[]u8 {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const meta = self.datastore.tasks.get(task_id) orelse return null;
        return try self.gpa.dupe(u8, meta.file_path);
    }

    /// Apply the metadata changes of an externally edited task file.
    pub fn applyEditedTask(
        self: *TaskManager,
        old_id: []const u8,
        new_id: []const u8,
        new_name: []const u8,
    ) !void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        // Prevent saving while the task is active
        if (self.loaded_tasks.get(old_id)) |task| {
            if (self.schedulers.get(task)) |s| switch (s.status) {
                .running, .waiting => return error.TaskActive,
                else => {},
            };
            self.unloadTask(task) catch {};
        }

        defer self.markTasksChanged();
        _ = try self.datastore.applyEditedTaskMeta(self.gpa, old_id, new_id, new_name);
        self.moveLastFinished(old_id, new_id);
    }

    /// Move the last finished run summary of a task to a new task ID.
    fn moveLastFinished(
        self: *TaskManager,
        old_id: []const u8,
        new_id: []const u8,
    ) void {
        if (std.mem.eql(u8, old_id, new_id)) return;
        const kv = self.last_finished.fetchRemove(old_id) orelse return;
        self.gpa.free(kv.key);

        const gop = self.last_finished.getOrPut(self.gpa, new_id) catch return;
        gop.value_ptr.* = kv.value;
        if (!gop.found_existing) {
            const key = self.gpa.dupe(u8, new_id) catch {
                _ = self.last_finished.remove(new_id);
                return;
            };
            gop.key_ptr.* = key;
        }
    }

    /// Get a scheduler for a task based on task id if loaded
    fn getScheduler(self: *TaskManager, task_id: []const u8) ?*Scheduler {
        const task = self.loaded_tasks.get(task_id) orelse
            return null;
        return self.schedulers.get(task) orelse null;
    }

    /// Record the last finished run of a task. Not thread safe.
    fn recordLastFinished(
        self: *TaskManager,
        task_id: []const u8,
        run_id: u64,
        status: data.TaskRunStatus,
    ) void {
        const gop = self.last_finished.getOrPut(self.gpa, task_id) catch return;
        gop.value_ptr.* = .{ .run_id = run_id, .status = status };
        if (!gop.found_existing) {
            const key = self.gpa.dupe(u8, task_id) catch {
                _ = self.last_finished.remove(task_id);
                return;
            };
            gop.key_ptr.* = key;
        }
    }

    /// Forget the last finished run of a task. Not thread safe.
    fn clearLastFinished(self: *TaskManager, task_id: []const u8) void {
        if (self.last_finished.fetchRemove(task_id)) |kv| self.gpa.free(kv.key);
    }

    fn markTasksChanged(self: *TaskManager) void {
        _ = self.tasks_revision.fetchAdd(1, .release);
    }

    /// Compare for equality with a list from this manager.
    pub fn tasksRevision(self: *const TaskManager) u64 {
        return self.tasks_revision.load(.acquire);
    }

    /// Build the current state of the task based on ID
    pub fn buildTaskState(
        self: *TaskManager,
        arena: std.mem.Allocator,
        task_id: []const u8,
        options: snap.TaskStateOptions,
    ) !snap.TaskDetail {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        var selected_run: ?*const snap.RunSnapshot = null;

        // Build past runs for the task
        const runs: []snap.RunSnapshot = blk: {
            const cache = try self.datastore.getTaskRuns(self.gpa, task_id);
            const run_entries = cache.runs.values();
            var runs = try arena.alloc(snap.RunSnapshot, run_entries.len);

            for (run_entries, 0..) |*entry, offset| {
                const meta = &entry.meta;
                const idx = run_entries.len - 1 - offset;
                runs[idx] = .{ .state = .{ .completed = try meta.copy(arena) } };

                // Get data for selected run
                const selected_run_id = options.selected_run_id orelse continue;
                const cur_id = meta.run_id orelse continue;
                if (selected_run_id != cur_id) continue;
                const job_metas = try self.datastore.getRunJobMetas(
                    self.gpa,
                    task_id,
                    selected_run_id,
                );
                const jobs = try arena.alloc(snap.JobSnapshot, job_metas.len);
                for (jobs, job_metas) |*job, job_meta| job.* = try .fromMeta(arena, job_meta);
                runs[idx].jobs = jobs;
                selected_run = &runs[idx];
            }
            break :blk runs;
        };

        // Build the current run if task is running
        const active_run: ?snap.RunSnapshot = blk: {
            const sched = self.getScheduler(task_id) orelse break :blk null;
            const run_meta = sched.task_meta;
            if (run_meta.run_id == null and sched.status != .waiting) break :blk null;

            // Get job snapshots
            const jobs: []snap.JobSnapshot = jobs: {
                const job_nodes = sched.nodes;
                var jobs = try arena.alloc(snap.JobSnapshot, job_nodes.len);

                for (job_nodes, 0..) |*node, i| {
                    const job = sched.job_states.get(node.id) orelse unreachable;
                    jobs[i] = try .fromMeta(arena, job.meta);
                    if (sched.status == .waiting) jobs[i].status = .pending;
                    jobs[i].post_job_activity = job.post_job_activity;
                }
                break :jobs jobs;
            };

            if (sched.status == .waiting) break :blk .{
                .state = .{ .wait = {} },
                .jobs = jobs,
            };

            break :blk .{
                .state = .{ .run = .{
                    .run_id = run_meta.run_id orelse unreachable,
                    .start_time = run_meta.start_time,
                    .status = if (sched.isFinalizing()) .finalizing else .running,
                } },
                .jobs = jobs,
            };
        };

        return .{
            .task_id = try arena.dupe(u8, task_id),
            .past_runs = runs,
            .total_runs = self.datastore.totalRuns(task_id),
            .runs_version = self.datastore.runsVersion(task_id),
            .active_run = active_run,
            .selected_run = selected_run,
        };
    }

    /// Load the next batch of older past runs of a task from disk.
    /// Returns the number of runs added to memory.
    pub fn loadOlderTaskRuns(
        self: *TaskManager,
        task_id: []const u8,
        batch: usize,
    ) !usize {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        return self.datastore.loadOlderRuns(self.gpa, task_id, batch);
    }

    /// Check if the state of a task's run history changed since
    /// `built_version`, or if the task is currently active and its state can
    /// change at any moment.
    pub fn taskHasChanged(
        self: *TaskManager,
        task_id: []const u8,
        built_version: u64,
    ) error{Canceled}!bool {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        if (self.datastore.runsVersion(task_id) != built_version) return true;
        const sched = self.getScheduler(task_id) orelse return false;
        return switch (sched.status) {
            .inactive, .completed => false,
            else => true,
        };
    }

    /// Copy the task list and its revision under one lock.
    pub fn buildTaskList(self: *TaskManager, arena: std.mem.Allocator) !snap.TaskList {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        return self.buildTaskListLocked(arena);
    }

    /// Caller holds the manager mutex.
    fn buildTaskListLocked(self: *TaskManager, arena: std.mem.Allocator) !snap.TaskList {
        const tasks = blk: {
            var tasks = try arena.alloc(
                snap.TaskSnapshot,
                self.datastore.tasks.count(),
            );
            var idx: usize = 0;
            var it = self.datastore.tasks.iterator();
            while (it.next()) |e| {
                const task_meta = e.value_ptr.*;
                tasks[idx] = .{
                    .meta = try task_meta.copy(arena),
                    .last_run = if (self.last_finished.get(task_meta.id)) |last| .{
                        .run_id = last.run_id,
                        .status = last.status,
                    } else null,
                    .status = status: {
                        const s = self.getScheduler(task_meta.id) orelse
                            break :status .inactive;
                        break :status switch (s.status) {
                            .inactive => .inactive,
                            .waiting => .waiting,
                            .running => if (s.isFinalizing()) .finalizing else .running,
                            .interrupted => .interrupted,
                            .completed => switch (s.taskStatus()) {
                                .success => .success,
                                .failed => .failed,
                                .interrupted => .interrupted,
                                .running => unreachable,
                            },
                        };
                    },
                };
                idx += 1;
            }
            break :blk tasks;
        };

        return .{ .tasks = tasks, .revision = self.tasksRevision() };
    }

    pub fn getStatus(self: *TaskManager) error{Canceled}!snap.ManagerStatus {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        return .{
            .active_tasks = self.schedulers.count(),
            .connected_remote_runners = self.remote_manager.agent_count.load(.seq_cst),
            .free_local_runners = self.pool.free_idx.items.len,
        };
    }
};

fn testProgress(dispatch: u64, phase: remotemanager.SyncPhase) TaskManager.Event {
    return .{ .sync_progress = .{
        .task_id = 1,
        .dispatch_id = dispatch,
        .direction = .push,
        .mode = .persistent,
        .leg = .workspace,
        .phase = phase,
        .files_done = 0,
        .bytes_done = 0,
        .duration_ms = 0,
    } };
}

test "coalescing is per subscriber and preserves sequence across unrelated events and transfers" {
    const gpa = std.testing.allocator;
    var hub = TaskManager.EventHub.init(std.testing.io, gpa);
    defer hub.deinit();
    const latest = try hub.subscribeWithOptions(.{ .coalesce = true });
    defer latest.deinit();
    const all = try hub.subscribe();
    defer all.deinit();
    const original = testProgress(1, .progress);
    hub.publish(original);
    hub.publish(.wake);
    hub.publish(testProgress(2, .progress));
    var other = original;
    other.sync_progress.task_id = 2;
    hub.publish(other);
    other = original;
    other.sync_progress.leg = .artifacts;
    hub.publish(other);
    other = original;
    other.sync_progress.direction = .pull;
    hub.publish(other);
    var updated = original;
    updated.sync_progress.files_done = 12;
    hub.publish(updated);

    for (1..8) |seq| {
        const every = all.tryReceive().?.delivery;
        defer every.event.deinit(gpa);
        try std.testing.expectEqual(seq, every.sequence);
        if (seq == 1) continue;
        const item = latest.tryReceive().?.delivery;
        defer item.event.deinit(gpa);
        try std.testing.expectEqual(seq, item.sequence);
        if (seq == 7) try std.testing.expectEqual(12, item.event.sync_progress.files_done);
    }
    try std.testing.expectEqual(0, all.stats().coalesced);
    try std.testing.expectEqual(1, latest.stats().coalesced);
    try std.testing.expectEqual(0, latest.lossCount());
    try std.testing.expectEqual(14, hub.stats().delivered);
    try std.testing.expectEqual(1, hub.stats().coalesced);
}

test "transfer boundaries preserve pending progress and isolate reused keys" {
    const gpa = std.testing.allocator;
    var hub = TaskManager.EventHub.init(std.testing.io, gpa);
    defer hub.deinit();
    const sub = try hub.subscribeWithOptions(.{ .coalesce = true });
    defer sub.deinit();
    for ([_]remotemanager.SyncPhase{ .started, .finished, .failed }) |boundary| {
        const base = hub.currentSequence();
        hub.publish(testProgress(1, .progress));
        hub.publish(testProgress(1, boundary));
        hub.publish(testProgress(1, .progress));
        const first = sub.tryReceive().?.delivery;
        defer first.event.deinit(gpa);
        try std.testing.expectEqual(base + 1, first.sequence);
        hub.publish(testProgress(1, .progress));
        const marker = sub.tryReceive().?.delivery;
        defer marker.event.deinit(gpa);
        try std.testing.expectEqual(boundary, marker.event.sync_progress.phase);
        const last = sub.tryReceive().?.delivery;
        defer last.event.deinit(gpa);
        try std.testing.expectEqual(base + 4, last.sequence);
        try std.testing.expect(sub.tryReceive() == null);
    }
    try std.testing.expectEqual(3, hub.stats().coalesced);
}
