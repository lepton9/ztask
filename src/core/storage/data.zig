const std = @import("std");
const parse = @import("../task/parse.zig");
const task = @import("../task/task.zig");

const GenericDiagnostics = @import("../diagnostics.zig").GenericDiagnostics;
const ParseDiag = parse.ParseDiag;

pub const PROJECT_MARKER_DIR: []const u8 = ".ztask";
pub const APP_DATA_SUBDIR: []const u8 = "ztask";
const RUN_COUNTER_FILE: []const u8 = "run_counter";
const DATA_DIR_NAME: []const u8 = "data";
const TASKS_DIR_NAME: []const u8 = "tasks";
const AGENT_DIR_NAME: []const u8 = "agent";
const TMP_TASK_BASE_NAME: []const u8 = ".ztask-tmp";
const EDIT_TASK_BASE_NAME: []const u8 = ".ztask-edit";
const DATA_DIR_ENV_VAR: []const u8 = "ZTASK_DATA_DIR";

pub const TaskRunStatus = enum {
    running,
    success,
    failed,
    interrupted,
};

pub const JobRunStatus = enum {
    pending,
    syncing,
    running,
    finalizing,
    success,
    failed,
    interrupted,
};

pub const PostJobActivity = enum {
    workspace_pull,
    artifact_pull,
    artifact_publish,

    pub fn label(self: PostJobActivity) []const u8 {
        return switch (self) {
            .workspace_pull => "Pulling workspace",
            .artifact_pull => "Downloading artifacts",
            .artifact_publish => "Publishing artifacts",
        };
    }
};

pub const TaskMetadata = struct {
    id: []const u8,
    file_path: []const u8,
    name: []const u8,

    pub fn init(gpa: std.mem.Allocator, meta: TaskMetadata) !TaskMetadata {
        return meta.copy(gpa);
    }

    pub fn deinit(self: *TaskMetadata, gpa: std.mem.Allocator) void {
        gpa.free(self.id);
        gpa.free(self.file_path);
        gpa.free(self.name);
    }

    fn update(self: *TaskMetadata, gpa: std.mem.Allocator, meta: TaskMetadata) !void {
        const replacement = try meta.copy(gpa);
        self.deinit(gpa);
        self.* = replacement;
    }

    pub fn copy(self: *const TaskMetadata, gpa: std.mem.Allocator) !@This() {
        const id = try gpa.dupe(u8, self.id);
        errdefer gpa.free(id);
        const path = try gpa.dupe(u8, self.file_path);
        errdefer gpa.free(path);
        return .{ .id = id, .file_path = path, .name = try gpa.dupe(u8, self.name) };
    }

    pub fn idDerivedFromPath(self: *const TaskMetadata) bool {
        const from_path = task.Id.fromPath(self.file_path);
        return std.mem.eql(u8, self.id, from_path.fmt());
    }
};

pub const TaskRunMetadata = struct {
    task_id: []const u8,
    run_id: ?u64 = null,
    start_time: i64,
    end_time: ?i64 = null,
    status: TaskRunStatus = .running,
    jobs_total: usize,
    jobs_completed: usize = 0,

    pub fn init(gpa: std.mem.Allocator, meta: TaskRunMetadata) !TaskRunMetadata {
        return meta.copy(gpa);
    }

    pub fn deinit(self: *TaskRunMetadata, gpa: std.mem.Allocator) void {
        gpa.free(self.task_id);
    }

    pub fn copy(self: *const TaskRunMetadata, gpa: std.mem.Allocator) !@This() {
        return .{
            .task_id = try gpa.dupe(u8, self.task_id),
            .run_id = self.run_id,
            .start_time = self.start_time,
            .end_time = self.end_time,
            .status = self.status,
            .jobs_total = self.jobs_total,
            .jobs_completed = self.jobs_completed,
        };
    }
};

pub const JobRunMetadata = struct {
    job_name: []const u8,
    start_time_ms: ?i64 = null,
    end_time_ms: ?i64 = null,
    status: JobRunStatus = .pending,
    /// Artifacts collected for the job, when any were declared.
    artifacts: ?[]ArtifactRecord = null,

    pub fn init(gpa: std.mem.Allocator, meta: JobRunMetadata) !JobRunMetadata {
        var self = meta;
        self.job_name = try gpa.dupe(u8, meta.job_name);
        errdefer gpa.free(self.job_name);
        if (meta.artifacts) |records| {
            self.artifacts = try ArtifactRecord.dupeSlice(gpa, records);
        }
        return self;
    }

    pub fn deinit(self: *JobRunMetadata, gpa: std.mem.Allocator) void {
        self.reset(gpa);
        gpa.free(self.job_name);
    }

    pub fn reset(self: *JobRunMetadata, gpa: std.mem.Allocator) void {
        if (self.artifacts) |records| ArtifactRecord.freeSlice(gpa, records);
        self.* = .{ .job_name = self.job_name };
    }
};

/// One collected artifact of a job run.
pub const ArtifactRecord = struct {
    /// Store name of the artifact.
    name: []const u8,
    /// Number of files the artifact collected.
    files: usize,
    /// Total file bytes the artifact collected.
    bytes: u64,

    pub fn dupe(self: ArtifactRecord, gpa: std.mem.Allocator) !ArtifactRecord {
        return .{
            .name = try gpa.dupe(u8, self.name),
            .files = self.files,
            .bytes = self.bytes,
        };
    }

    pub fn deinit(self: ArtifactRecord, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
    }

    /// Allocate a copy of a record slice.
    pub fn dupeSlice(
        gpa: std.mem.Allocator,
        records: []const ArtifactRecord,
    ) ![]ArtifactRecord {
        const copied = try gpa.alloc(ArtifactRecord, records.len);
        var owned: usize = 0;
        errdefer {
            for (copied[0..owned]) |record| record.deinit(gpa);
            gpa.free(copied);
        }
        for (records, 0..) |record, i| {
            copied[i] = try record.dupe(gpa);
            owned = i + 1;
        }
        return copied;
    }

    /// Free a slice of records.
    pub fn freeSlice(gpa: std.mem.Allocator, records: []ArtifactRecord) void {
        for (records) |record| record.deinit(gpa);
        if (records.len > 0) gpa.free(records);
    }
};

pub const DataStore = struct {
    io: std.Io,
    /// Root directory for saving the data.
    root_dir: []u8,
    /// Map of task_id -> TaskMetadata
    tasks: std.StringArrayHashMapUnmanaged(TaskMetadata),
    /// Map of task_id -> cached run history of the task
    task_runs: std.StringHashMapUnmanaged(TaskRunsCache),

    /// Number of newest runs parsed into memory when a task's run history is
    /// first loaded.
    pub const RUNS_INITIAL_LOAD: usize = 100;
    /// Number of older runs parsed per batch when more run history is needed.
    pub const RUNS_LOAD_BATCH: usize = 200;

    pub const TaskRunEntry = struct {
        meta: TaskRunMetadata,
        /// Lazily loaded job run metadatas for this run
        jobs: ?[]JobRunMetadata = null,
    };

    /// In-memory cache of a task's run history.
    ///
    /// The full listing of run ids found on disk is kept in `all_ids`,
    /// but only a window of the newest runs is parsed into `runs`.
    pub const TaskRunsCache = struct {
        /// Parsed run entries by run id, sorted ascending by run id.
        runs: std.AutoArrayHashMapUnmanaged(u64, TaskRunEntry) = .{},
        /// Owned list of all run ids found on disk at the last listing,
        /// sorted descending (newest first).
        all_ids: []u64 = &.{},
        /// Number of ids consumed from the front of `all_ids`. An id is
        /// consumed when its metadata is parsed into `runs`, or when its
        /// metadata file could not be read.
        loaded_prefix: usize = 0,
        /// Runs added to `runs` after the last listing.
        added_after: usize = 0,
        /// Monotonic counter bumped whenever the run history changes.
        version: u64 = 0,

        fn deinit(cache: *TaskRunsCache, gpa: std.mem.Allocator) void {
            var runs_it = cache.runs.iterator();
            while (runs_it.next()) |re| {
                re.value_ptr.meta.deinit(gpa);
                if (re.value_ptr.jobs) |jobs| deinitJobMetaSlice(gpa, jobs);
            }
            cache.runs.deinit(gpa);
            if (cache.all_ids.len != 0) gpa.free(cache.all_ids);
        }
    };

    pub const InitOptions = struct {
        /// Root data directory.
        data_dir: []const u8,
        /// Options to load metadata on init.
        load: LoadOptions = .{},
    };

    const LoadOptions = struct {
        tasks: bool = false,
        runs: bool = false,
    };

    pub fn init(
        io: std.Io,
        gpa: std.mem.Allocator,
        options: InitOptions,
    ) !DataStore {
        const root_dir = try gpa.dupe(u8, options.data_dir);
        errdefer gpa.free(root_dir);

        var datastore: DataStore = .{
            .io = io,
            .root_dir = root_dir,
            .tasks = .{},
            .task_runs = .{},
        };

        const cwd = std.Io.Dir.cwd();
        const data_path = try datastore.tasksDataPath(gpa);
        defer gpa.free(data_path);
        const tasks_path = try datastore.tasksPath(gpa);
        defer gpa.free(tasks_path);
        try cwd.createDirPath(io, root_dir);
        try cwd.createDirPath(io, data_path);
        try cwd.createDirPath(io, tasks_path);

        if (options.load.tasks) {
            try datastore.loadTaskMetas(gpa, .{ .load_runs = options.load.runs });
        }
        return datastore;
    }

    pub fn deinit(self: *DataStore, gpa: std.mem.Allocator) void {
        // Free task runs
        var it = self.task_runs.iterator();
        while (it.next()) |e| {
            e.value_ptr.deinit(gpa);
            gpa.free(e.key_ptr.*);
        }
        self.task_runs.deinit(gpa);

        // Free tasks
        var tasks_it = self.tasks.iterator();
        while (tasks_it.next()) |e| {
            e.value_ptr.deinit(gpa);
        }
        self.tasks.deinit(gpa);

        gpa.free(self.root_dir);
    }

    pub const DataEnv = struct {
        /// Borrowed slice of the current data directory.
        data_dir: []const u8,
        /// Owned path of the global data directory.
        global_data_dir: []const u8,
        env: struct {
            ZTASK_DATA_DIR: ?[]const u8,
        },

        pub fn deinit(self: *@This(), gpa: std.mem.Allocator) void {
            gpa.free(self.global_data_dir);
            // if (self.env.ZTASK_DATA_DIR) |e| gpa.free(e);
        }
    };

    /// Get environment info.
    pub fn getEnv(
        gpa: std.mem.Allocator,
        env: *std.process.Environ.Map,
        data_dir: []const u8,
    ) !DataEnv {
        const env_data_dir = env.get(DATA_DIR_ENV_VAR);

        return .{
            .data_dir = data_dir,
            .global_data_dir = try getAppDataDir(gpa, env, APP_DATA_SUBDIR),
            .env = .{
                .ZTASK_DATA_DIR = env_data_dir,
            },
        };
    }

    /// Deinitialize a slice of `JobRunMetadata`
    fn deinitJobMetaSlice(gpa: std.mem.Allocator, metas: []JobRunMetadata) void {
        for (metas) |*m| m.deinit(gpa);
        gpa.free(metas);
    }

    /// Get and allocate the tasks data directory path
    pub fn tasksDataPath(self: *const DataStore, gpa: std.mem.Allocator) ![]u8 {
        return std.fs.path.join(gpa, &.{ self.root_dir, DATA_DIR_NAME });
    }

    /// Get and allocate the directory path for task files
    pub fn tasksPath(self: *const DataStore, gpa: std.mem.Allocator) ![]u8 {
        return std.fs.path.join(gpa, &.{ self.root_dir, TASKS_DIR_NAME });
    }

    /// Get and allocate the directory path for remote agent workspaces.
    pub fn agentDataPath(gpa: std.mem.Allocator, root_dir: []const u8) ![]u8 {
        return std.fs.path.join(gpa, &.{ root_dir, AGENT_DIR_NAME });
    }

    /// Get and allocate the directory path for a task data
    pub fn taskDataPath(
        self: *const DataStore,
        gpa: std.mem.Allocator,
        task_id: []const u8,
    ) ![]u8 {
        return std.fs.path.join(gpa, &.{ self.root_dir, DATA_DIR_NAME, task_id });
    }

    /// Get and allocate the path for task metadata file
    pub fn taskMetaPath(
        self: *const DataStore,
        gpa: std.mem.Allocator,
        task_id: []const u8,
    ) ![]u8 {
        return std.fs.path.join(
            gpa,
            &.{ self.root_dir, DATA_DIR_NAME, task_id, "meta.json" },
        );
    }

    /// Get and allocate the path for task runs
    pub fn taskRunsPath(
        self: *const DataStore,
        gpa: std.mem.Allocator,
        task_id: []const u8,
    ) ![]u8 {
        return std.fs.path.join(
            gpa,
            &.{ self.root_dir, DATA_DIR_NAME, task_id, "runs" },
        );
    }

    /// Get and allocate the path for task run metadata file
    pub fn taskRunMetaPath(
        self: *const DataStore,
        gpa: std.mem.Allocator,
        task_id: []const u8,
        run_id: []const u8,
    ) ![]u8 {
        return std.fs.path.join(
            gpa,
            &.{ self.root_dir, DATA_DIR_NAME, task_id, "runs", run_id, "meta.json" },
        );
    }

    /// Find the last run count of a task by iterating the runs on disk.
    fn maxRunIdOnDisk(
        self: *const DataStore,
        gpa: std.mem.Allocator,
        task_id: []const u8,
    ) !u64 {
        const runs_path = try self.taskRunsPath(gpa, task_id);
        defer gpa.free(runs_path);

        var last: u64 = 0;
        var dir = openDir(self.io, runs_path, .{
            .iterate = true,
            .create = false,
        }) catch return 0;
        defer dir.close(self.io);
        var it = dir.iterate();
        while (it.next(self.io) catch null) |e| switch (e.kind) {
            .directory => {
                const run_id_str = std.fs.path.basename(e.name);
                const id = std.fmt.parseInt(u64, run_id_str, 10) catch continue;
                if (id > last) last = id;
            },
            else => continue,
        };
        return last;
    }

    /// Update the task ID and run ID inside the run meta file.
    fn rewriteRunMetaIds(
        self: *const DataStore,
        gpa: std.mem.Allocator,
        task_id: []const u8,
        run_id: u64,
    ) !void {
        var buf: [64]u8 = undefined;
        const run_id_str = try std.fmt.bufPrint(&buf, "{d}", .{run_id});
        const meta_path = try self.taskRunMetaPath(gpa, task_id, run_id_str);
        defer gpa.free(meta_path);

        var file = std.Io.Dir.cwd().openFile(self.io, meta_path, .{ .mode = .read_only }) catch
            return;
        defer file.close(self.io);

        var reader = file.reader(self.io, &.{});
        const bytes = try reader.interface.allocRemaining(gpa, .unlimited);
        defer gpa.free(bytes);

        var parsed = try std.json.parseFromSlice(TaskRunMetadata, gpa, bytes, .{});
        defer parsed.deinit();

        var meta = parsed.value;
        meta.task_id = task_id;
        meta.run_id = run_id;

        const json = try toJson(gpa, meta);
        defer gpa.free(json);
        try writeFile(self.io, meta_path, json, .{ .truncate = true, .make_path = true });
    }

    /// Move run history from `from_id` to `to_id`, renumbering runs if needed.
    pub fn mergeTaskRuns(
        self: *const DataStore,
        gpa: std.mem.Allocator,
        from_id: []const u8,
        to_id: []const u8,
    ) !void {
        if (std.mem.eql(u8, from_id, to_id)) return;
        const cwd = std.Io.Dir.cwd();

        const from_runs_path = try self.taskRunsPath(gpa, from_id);
        defer gpa.free(from_runs_path);
        const to_runs_path = try self.taskRunsPath(gpa, to_id);
        defer gpa.free(to_runs_path);

        var from_dir = openDir(self.io, from_runs_path, .{
            .iterate = true,
            .create = false,
        }) catch return;
        defer from_dir.close(self.io);
        try cwd.createDirPath(self.io, to_runs_path);

        // Collect and sort run IDs from the source task.
        var ids: std.ArrayList(u64) = .empty;
        defer ids.deinit(gpa);

        var it = from_dir.iterate();
        while (it.next(self.io) catch null) |e| switch (e.kind) {
            .directory => {
                const run_id_str = std.fs.path.basename(e.name);
                const id = std.fmt.parseInt(u64, run_id_str, 10) catch continue;
                try ids.append(gpa, id);
            },
            else => continue,
        };

        const Less = struct {
            pub fn lessThan(_: @This(), a: u64, b: u64) bool {
                return a < b;
            }
        };
        std.mem.sort(u64, ids.items, Less{}, Less.lessThan);

        var max_dest = try self.maxRunIdOnDisk(gpa, to_id);
        var next_free: u64 = max_dest + 1;

        for (ids.items) |src_id| {
            var src_buf: [64]u8 = undefined;
            var dst_buf: [64]u8 = undefined;
            const src_id_str = try std.fmt.bufPrint(&src_buf, "{d}", .{src_id});

            // Find the fitting run number for the run to merge.
            var target_id: u64 = src_id;
            while (true) {
                const target_str = if (target_id == src_id)
                    src_id_str
                else
                    try std.fmt.bufPrint(&dst_buf, "{d}", .{target_id});

                // Check if a run exist with the same run ID.
                const dst_path = try std.fs.path.join(gpa, &.{ to_runs_path, target_str });
                defer gpa.free(dst_path);
                _ = cwd.statFile(self.io, dst_path, .{}) catch |err| switch (err) {
                    error.FileNotFound => break,
                    else => return err,
                };
                // The same run exists. Add the run to the end.
                target_id = if (target_id == src_id) next_free else target_id + 1;
            }
            if (target_id > max_dest) {
                max_dest = target_id;
                next_free = target_id + 1;
            }

            // Move the run data to the destination.
            const src_dir = try std.fs.path.join(gpa, &.{ from_runs_path, src_id_str });
            defer gpa.free(src_dir);
            const dst_id_str = if (target_id == src_id)
                src_id_str
            else
                try std.fmt.bufPrint(&dst_buf, "{d}", .{target_id});
            const dst_dir = try std.fs.path.join(gpa, &.{ to_runs_path, dst_id_str });
            defer gpa.free(dst_dir);

            try std.Io.Dir.renameAbsolute(src_dir, dst_dir, self.io);
            try self.rewriteRunMetaIds(gpa, to_id, target_id);
        }

        try self.setRunCounterNextId(gpa, to_id, max_dest + 1);
    }

    /// Get and allocate the path for a task run jobs directory
    pub fn taskRunJobsPath(
        self: *const DataStore,
        gpa: std.mem.Allocator,
        task_id: []const u8,
        run_id: []const u8,
    ) ![]u8 {
        return std.fs.path.join(
            gpa,
            &.{ self.root_dir, DATA_DIR_NAME, task_id, "runs", run_id, "jobs" },
        );
    }

    /// Get and allocate the path for job run metadata file
    pub fn jobRunMetaPath(
        self: *const DataStore,
        gpa: std.mem.Allocator,
        task_id: []const u8,
        run_id: []const u8,
        job_name: []const u8,
    ) ![]u8 {
        return std.fs.path.join(gpa, &.{
            self.root_dir,
            DATA_DIR_NAME,
            task_id,
            "runs",
            run_id,
            "jobs",
            job_name,
            "meta.json",
        });
    }

    /// Get and allocate the path for job run log file
    pub fn jobLogPath(
        self: *const DataStore,
        gpa: std.mem.Allocator,
        task_id: []const u8,
        run_id: []const u8,
        job_name: []const u8,
    ) ![]u8 {
        return std.fs.path.join(gpa, &.{
            self.root_dir,
            DATA_DIR_NAME,
            task_id,
            "runs",
            run_id,
            "jobs",
            job_name,
            "stdout.log",
        });
    }

    /// Returns the next run ID for a task, incrementing it on disk.
    pub fn nextRunId(
        self: *const DataStore,
        gpa: std.mem.Allocator,
        task_id: []const u8,
    ) !u64 {
        const cwd = std.Io.Dir.cwd();
        const task_dir = try self.taskDataPath(gpa, task_id);
        defer gpa.free(task_dir);
        const counter_file_path = try std.fs.path.join(gpa, &.{
            task_dir,
            RUN_COUNTER_FILE,
        });
        defer gpa.free(counter_file_path);

        var buf: [8]u8 = undefined;
        const next_id: u64 = blk: {
            const file = cwd.openFile(self.io, counter_file_path, .{}) catch |err| {
                if (err != error.FileNotFound) return err;
                break :blk try self.findLastRun(gpa, task_id) + 1;
            };
            defer file.close(self.io);
            var reader_buf: [32]u8 = undefined;
            var reader = file.reader(self.io, &reader_buf);
            const read = reader.interface.readSliceShort(&buf) catch break :blk 1;
            break :blk if (read == 8) std.mem.readInt(u64, &buf, .little) else 1;
        };

        std.mem.writeInt(u64, &buf, next_id + 1, .little);
        try writeFile(self.io, counter_file_path, &buf, .{
            .truncate = true,
            .make_path = true,
        });
        return next_id;
    }

    /// Set the run counter for a task.
    fn setRunCounterNextId(
        self: *const DataStore,
        gpa: std.mem.Allocator,
        task_id: []const u8,
        next_id: u64,
    ) !void {
        const task_dir = try self.taskDataPath(gpa, task_id);
        defer gpa.free(task_dir);
        const counter_path = try std.fs.path.join(gpa, &.{
            task_dir,
            RUN_COUNTER_FILE,
        });
        defer gpa.free(counter_path);

        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, next_id, .little);
        try writeFile(self.io, counter_path, &buf, .{
            .truncate = true,
            .make_path = true,
        });
    }

    /// Iterate the runs directory and find the last run id.
    inline fn findLastRun(
        self: *const DataStore,
        gpa: std.mem.Allocator,
        task_id: []const u8,
    ) !u64 {
        const runs_path = try self.taskRunsPath(gpa, task_id);
        defer gpa.free(runs_path);

        var last_id: u64 = 0;
        var dir = openDir(self.io, runs_path, .{ .iterate = true }) catch
            return last_id;
        defer dir.close(self.io);
        var it = dir.iterate();
        while (it.next(self.io) catch null) |e| switch (e.kind) {
            .directory => {
                const run_id = std.fs.path.basename(e.name);
                const id = std.fmt.parseInt(u64, run_id, 10) catch
                    continue;
                if (id >= last_id) last_id = id;
            },
            else => continue,
        };
        return last_id;
    }

    /// Load and parse a task run metadata file.
    fn loadTaskRunMeta(
        self: *const DataStore,
        gpa: std.mem.Allocator,
        task_id: []const u8,
        run_id: u64,
    ) !?TaskRunMetadata {
        var buf: [64]u8 = undefined;
        const task_path = try self.taskRunMetaPath(
            gpa,
            task_id,
            try std.fmt.bufPrint(&buf, "{d}", .{run_id}),
        );
        defer gpa.free(task_path);
        return parseMetaFile(TaskRunMetadata, self.io, gpa, task_path);
    }

    /// Load and parse a task run job metadata file.
    fn loadJobMeta(
        self: *const DataStore,
        gpa: std.mem.Allocator,
        task_id: []const u8,
        run_id: []const u8,
        job_name: []const u8,
    ) !?JobRunMetadata {
        const job_path = try self.jobRunMetaPath(gpa, task_id, run_id, job_name);
        defer gpa.free(job_path);
        return parseMetaFile(JobRunMetadata, self.io, gpa, job_path);
    }

    /// Get metafiles for all task run jobs.
    /// Lazy load jobs if not in memory.
    pub fn getRunJobMetas(
        self: *DataStore,
        gpa: std.mem.Allocator,
        task_id: []const u8,
        run_id: u64,
    ) ![]JobRunMetadata {
        const cache = try self.getTaskRuns(gpa, task_id);
        const entry = cache.runs.getPtr(run_id) orelse return &.{};
        if (entry.jobs) |cached_jobs| return cached_jobs;

        const jobs = try self.loadJobRunMetasFromDisk(gpa, task_id, run_id);
        entry.jobs = jobs;
        return jobs;
    }

    /// Load and parse metafiles for all task run jobs
    fn loadJobRunMetasFromDisk(
        self: *const DataStore,
        gpa: std.mem.Allocator,
        task_id: []const u8,
        run_id: u64,
    ) ![]JobRunMetadata {
        var id_buf: [64]u8 = undefined;
        const run_id_str = try std.fmt.bufPrint(&id_buf, "{d}", .{run_id});

        const jobs_path = try self.taskRunJobsPath(gpa, task_id, run_id_str);
        defer gpa.free(jobs_path);

        var jobs = try std.ArrayList(JobRunMetadata).initCapacity(gpa, 5);
        errdefer {
            for (jobs.items) |*meta| meta.deinit(gpa);
            jobs.deinit(gpa);
        }

        var dir = openDir(self.io, jobs_path, .{ .iterate = true }) catch
            return try jobs.toOwnedSlice(gpa);
        defer dir.close(self.io);
        var it = dir.iterate();
        while (it.next(self.io) catch null) |e| switch (e.kind) {
            .directory => {
                const job_name = std.fs.path.basename(e.name);
                const meta = self.loadJobMeta(gpa, task_id, run_id_str, job_name) catch
                    null orelse continue;
                try jobs.append(gpa, meta);
            },
            else => continue,
        };
        return try jobs.toOwnedSlice(gpa);
    }

    /// Load and parse a task metadata file
    fn loadTaskMeta(
        self: *const DataStore,
        gpa: std.mem.Allocator,
        task_id: []const u8,
    ) !?TaskMetadata {
        const meta_path = try self.taskMetaPath(gpa, task_id);
        defer gpa.free(meta_path);
        return parseMetaFile(TaskMetadata, self.io, gpa, meta_path);
    }

    /// Load all the task metafiles
    pub fn loadTaskMetas(
        self: *DataStore,
        gpa: std.mem.Allocator,
        options: struct { load_runs: bool = false },
    ) !void {
        const tasks_path = try self.tasksDataPath(gpa);
        defer gpa.free(tasks_path);
        const cwd = std.Io.Dir.cwd();
        try cwd.createDirPath(self.io, tasks_path);
        var dir = try openDir(self.io, tasks_path, .{ .iterate = true, .create = true });
        defer dir.close(self.io);
        var it = dir.iterate();
        while (it.next(self.io) catch null) |e| switch (e.kind) {
            .directory => {
                const task_id = std.fs.path.basename(e.name);
                var meta = self.loadTaskMeta(gpa, task_id) catch null orelse
                    continue;

                // Set the task file path to realpath if not already.
                var changed: bool = false;
                var rp_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                const rp_n = cwd.realPathFile(self.io, meta.file_path, &rp_buf) catch null;
                if (rp_n) |n| {
                    const rp = rp_buf[0..n];
                    if (!std.mem.eql(u8, rp, meta.file_path)) {
                        const rp_copy = try gpa.dupe(u8, rp);
                        gpa.free(meta.file_path);
                        meta.file_path = rp_copy;
                        changed = true;
                    }
                }

                // User probably made a manual copy or moved the task data dir.
                if (!std.mem.eql(u8, task_id, meta.id)) {
                    meta.deinit(gpa);
                    continue;
                }

                const gop = try self.tasks.getOrPut(gpa, meta.id);
                if (gop.found_existing) {
                    meta.deinit(gpa);
                    continue;
                }
                gop.value_ptr.* = meta;
                if (changed) try self.writeTaskMeta(gpa, &meta);
                if (options.load_runs) try self.loadTaskRuns(gpa, task_id, .{});
            },
            else => continue,
        };
    }

    /// Sort the run entries of a run map by run id in ascending order.
    fn sortRuns(runs: *std.AutoArrayHashMapUnmanaged(u64, TaskRunEntry)) void {
        const Ctx = struct {
            keys: []u64,

            pub fn lessThan(ctx: @This(), a_index: usize, b_index: usize) bool {
                return ctx.keys[a_index] < ctx.keys[b_index];
            }
        };
        const sort_ctx: Ctx = .{ .keys = runs.keys() };
        runs.sort(sort_ctx);
    }

    /// Get or create the cached run history of a task without checking the
    /// task registry.
    fn getOrCreateTaskRunsCache(
        self: *DataStore,
        gpa: std.mem.Allocator,
        task_id: []const u8,
    ) !*TaskRunsCache {
        const res = try self.task_runs.getOrPut(gpa, task_id);
        if (!res.found_existing) {
            res.key_ptr.* = try gpa.dupe(u8, task_id);
            res.value_ptr.* = .{};
        }
        return res.value_ptr;
    }

    /// Load the run history of a task from disk.
    ///
    /// Lists all runs found on disk and parses only the newest
    /// `options.limit` runs into memory. Runs already parsed in
    /// memory are not re-parsed.
    pub fn loadTaskRuns(
        self: *DataStore,
        gpa: std.mem.Allocator,
        task_id: []const u8,
        options: struct { limit: usize = RUNS_INITIAL_LOAD },
    ) !void {
        if (self.tasks.getPtr(task_id) == null) return error.TaskNotFound;
        const cache = try self.getOrCreateTaskRunsCache(gpa, task_id);
        cache.version += 1;

        const runs_path = try self.taskRunsPath(gpa, task_id);
        defer gpa.free(runs_path);
        var dir = try openDir(self.io, runs_path, .{ .iterate = true, .create = true });
        defer dir.close(self.io);

        // Collect all the run ids from disk, newest first
        var all_ids: std.ArrayList(u64) = .empty;
        defer all_ids.deinit(gpa);
        var it = dir.iterate();
        while (it.next(self.io) catch null) |e| switch (e.kind) {
            .directory => {
                const id = std.fmt.parseInt(
                    u64,
                    std.fs.path.basename(e.name),
                    10,
                ) catch continue;
                try all_ids.append(gpa, id);
            },
            else => continue,
        };
        std.mem.sort(u64, all_ids.items, {}, struct {
            fn gt(_: void, a: u64, b: u64) bool {
                return a > b;
            }
        }.gt);

        // Record the listing and reset the loaded window
        gpa.free(cache.all_ids);
        cache.all_ids = try gpa.dupe(u64, all_ids.items);
        cache.added_after = 0;
        cache.loaded_prefix = 0;

        // Parse the newest runs up to the limit
        const max_loaded = @min(options.limit, cache.all_ids.len);
        while (cache.loaded_prefix < max_loaded) : (cache.loaded_prefix += 1) {
            const run_id = cache.all_ids[cache.loaded_prefix];
            const gop = try cache.runs.getOrPut(gpa, run_id);
            if (gop.found_existing) continue;
            const parsed_meta = self.loadTaskRunMeta(gpa, task_id, run_id);
            const meta = parsed_meta catch null orelse {
                _ = cache.runs.swapRemove(run_id);
                continue;
            };
            gop.key_ptr.* = meta.run_id orelse run_id;
            gop.value_ptr.* = .{ .meta = meta };
        }

        sortRuns(&cache.runs);
    }

    /// Get the cached run history of a task.
    /// Load the runs if not already loaded.
    /// Returns `error.TaskNotFound` if the task is unknown.
    pub fn getTaskRuns(
        self: *DataStore,
        gpa: std.mem.Allocator,
        task_id: []const u8,
    ) !*TaskRunsCache {
        if (self.tasks.getPtr(task_id) == null) return error.TaskNotFound;
        return self.task_runs.getPtr(task_id) orelse {
            try self.loadTaskRuns(gpa, task_id, .{});
            return self.task_runs.getPtr(task_id) orelse unreachable;
        };
    }

    /// Total number of runs recorded on disk for the task, including runs
    /// that are not parsed into memory. Not thread safe.
    pub fn totalRuns(self: *const DataStore, task_id: []const u8) usize {
        const cache = self.task_runs.getPtr(task_id) orelse return 0;
        return cache.all_ids.len + cache.added_after;
    }

    /// Check if the run history of the task is loaded in memory.
    pub fn hasTaskRuns(self: *const DataStore, task_id: []const u8) bool {
        return self.task_runs.contains(task_id);
    }

    /// Current version of the task's cached run history. Not thread safe.
    pub fn runsVersion(self: *const DataStore, task_id: []const u8) u64 {
        const cache = self.task_runs.getPtr(task_id) orelse return 0;
        return cache.version;
    }

    /// Parse the next batch of older runs from disk into memory.
    ///
    /// Returns the number of runs newly added to memory. Returns 0 once
    /// the whole on-disk history is loaded.
    pub fn loadOlderRuns(
        self: *DataStore,
        gpa: std.mem.Allocator,
        task_id: []const u8,
        batch: usize,
    ) !usize {
        if (batch == 0) return 0;
        const cache = try self.getTaskRuns(gpa, task_id);

        var loaded: usize = 0;
        while (loaded < batch and cache.loaded_prefix < cache.all_ids.len) {
            const run_id = cache.all_ids[cache.loaded_prefix];
            cache.loaded_prefix += 1;
            const gop = try cache.runs.getOrPut(gpa, run_id);
            if (gop.found_existing) continue;
            const parsed_meta = self.loadTaskRunMeta(gpa, task_id, run_id);
            const meta = parsed_meta catch null orelse {
                _ = cache.runs.swapRemove(run_id);
                continue;
            };
            gop.key_ptr.* = meta.run_id orelse run_id;
            gop.value_ptr.* = .{ .meta = meta };
            loaded += 1;
        }

        if (loaded > 0) {
            sortRuns(&cache.runs);
            cache.version += 1;
        }
        return loaded;
    }

    /// Get task metadata with ID
    pub fn getTaskMetadata(self: *DataStore, task_id: []const u8) ?*TaskMetadata {
        return self.tasks.getPtr(task_id);
    }

    /// Find task metadata with task file path
    pub fn findTaskMetaPath(self: *DataStore, file_path: []const u8) ?*TaskMetadata {
        // Try to find with id
        const id = task.Id.fromPath(file_path);
        if (self.tasks.getPtr(id.fmt())) |meta| return meta;

        // Find by iterating
        var it = self.tasks.iterator();
        while (it.next()) |e| {
            const m = e.value_ptr;
            if (std.mem.eql(u8, m.file_path, file_path)) return m;
        }
        return null;
    }

    /// Parse and load task from file
    pub fn loadTask(
        self: *DataStore,
        gpa: std.mem.Allocator,
        task_id: []const u8,
        caller_cwd: ?[]const u8,
        diagnostics: ?*parse.ParseDiag,
    ) !?*task.Task {
        const meta = self.tasks.get(task_id) orelse return null;
        return parse.loadTaskAt(self.io, gpa, meta.file_path, caller_cwd, diagnostics);
    }

    const TaskCreateOptions = struct {
        /// Task name
        name: []const u8,
        /// Path for the created task file
        path: ?[]const u8 = null,
        /// Custom task ID
        id: ?[]const u8 = null,
        /// Task jobs
        jobs: ?[]task.Job = null,
        /// Optional diagnostics to report errors.
        diagnostics: ?*GenericDiagnostics = null,
    };

    /// Create a new task from the given content.
    pub fn newTask(
        self: *DataStore,
        gpa: std.mem.Allocator,
        options: TaskCreateOptions,
    ) !*TaskMetadata {
        const name = try parse.parseStringField(options.name);
        const new_task = try task.Task.init(gpa, name);
        defer new_task.deinit(gpa);

        // Set the file path for the new task file
        new_task.file_path = options.path orelse blk: {
            const tasks_path = try self.tasksPath(gpa);
            defer gpa.free(tasks_path);

            var i: usize = 0;
            while (true) : (i += 1) {
                const file_name = if (i == 0)
                    try std.fmt.allocPrint(gpa, "{s}.yml", .{new_task.name})
                else
                    try std.fmt.allocPrint(gpa, "{s}-{d}.yml", .{ new_task.name, i });
                defer gpa.free(file_name);

                const path = try std.fs.path.join(gpa, &.{ tasks_path, file_name });

                const exists: bool = e: {
                    _ = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch |err| switch (err) {
                        error.FileNotFound => break :e false,
                        else => return err,
                    };
                    break :e true;
                };
                if (exists) {
                    gpa.free(path);
                    continue;
                }
                break :blk path;
            }
        };
        const file_path = new_task.file_path orelse unreachable;
        new_task.id = if (options.id) |id|
            task.Id.fromCustom(id) catch |err| {
                const d = options.diagnostics orelse return err;
                return d.failf(
                    gpa,
                    err,
                    "Invalid id value '{s}' ({any})",
                    .{ id, err },
                );
            }
        else
            task.Id.fromPath(file_path);
        if (self.tasks.getPtr(new_task.id.fmt())) |_| return error.TaskExists;

        // Insert jobs
        if (options.jobs) |jobs| for (jobs) |job| {
            try new_task.addJob(gpa, job);
        };

        const file = try new_task.toYaml(gpa);
        defer gpa.free(file);
        try writeFile(self.io, new_task.file_path.?, file, .{
            .make_path = true,
            .truncate = true,
        });
        errdefer std.Io.Dir.deleteFileAbsolute(self.io, file_path) catch {};
        return try self.addTask(gpa, file_path, .{
            .diagnostics = options.diagnostics,
        });
    }

    pub const TaskAddOptions = struct {
        caller_cwd: ?[]const u8 = null,
        /// Add all tasks recursively in the directory.
        /// If the path is a directory.
        recursive: bool = false,
        /// Skip tasks on parse errors.
        skip: bool = false,
        /// Optional diagnostics to report errors.
        diagnostics: ?*GenericDiagnostics = null,
    };

    /// Create a new task and metadata from file path
    pub fn addTask(
        self: *DataStore,
        gpa: std.mem.Allocator,
        path: []const u8,
        options: TaskAddOptions,
    ) !*TaskMetadata {
        const cwd = std.Io.Dir.cwd();
        var file = cwd.openFile(self.io, path, .{}) catch return error.ErrorOpenFile;
        defer file.close(self.io);
        if (!parse.isTaskFile(path)) return error.InvalidTaskFile;

        var parse_diag: ?ParseDiag = if (options.diagnostics != null) .{} else null;
        defer if (parse_diag) |*d| d.deinit(gpa);
        const pd: ?*ParseDiag = if (parse_diag) |*pd| pd else null;

        const parsed = parse.loadTaskAt(self.io, gpa, path, options.caller_cwd, pd) catch |err| {
            const d = options.diagnostics orelse return err;
            try d.extractParseErrorPrefix(gpa, pd, "{s}", .{path});
            return err;
        };
        defer parsed.deinit(gpa);

        // Check for existing task using the task ID
        if (self.tasks.getPtr(parsed.id.fmt())) |_| return error.TaskExists;

        const meta = try TaskMetadata.init(gpa, .{
            .file_path = parsed.file_path orelse unreachable,
            .id = parsed.id.fmt(),
            .name = parsed.name,
        });
        try self.tasks.put(gpa, meta.id, meta);
        const stored = self.tasks.getPtr(meta.id) orelse unreachable;
        try self.writeTaskMeta(gpa, stored);
        return stored;
    }

    /// Add all task files from a given directory.
    /// Recurse all sub directories if the `recursive` flag is `true`.
    pub fn addTasksInDir(
        self: *DataStore,
        gpa: std.mem.Allocator,
        dir_path: []const u8,
        options: TaskAddOptions,
    ) !void {
        var dir = openDir(self.io, dir_path, .{ .iterate = true }) catch
            return error.ErrorOpenDir;
        defer dir.close(self.io);

        var it = dir.iterate();
        while (it.next(self.io) catch null) |entry| switch (entry.kind) {
            .file => {
                if (std.mem.startsWith(u8, entry.name, EDIT_TASK_BASE_NAME) or
                    std.mem.startsWith(u8, entry.name, TMP_TASK_BASE_NAME))
                    continue;

                const path = try std.fs.path.join(gpa, &.{ dir_path, entry.name });
                defer gpa.free(path);
                _ = self.addTask(gpa, path, options) catch |err| switch (err) {
                    error.TaskExists, error.InvalidTaskFile => continue,
                    else => if (options.skip) continue else return err,
                };
            },
            .directory => {
                if (!options.recursive) continue;
                const path = try std.fs.path.join(gpa, &.{ dir_path, entry.name });
                defer gpa.free(path);
                try self.addTasksInDir(gpa, path, options);
            },
            else => continue,
        };
    }

    /// Delete a task with the given `task_id`.
    ///
    /// Deletes the metafile belonging to the task.
    pub fn deleteTask(
        self: *DataStore,
        gpa: std.mem.Allocator,
        task_id: []const u8,
    ) !void {
        const kv = self.tasks.fetchOrderedRemove(task_id) orelse
            return error.TaskNotFound;
        var meta = kv.value;
        defer meta.deinit(gpa);

        // Drop cached runs in memory
        if (self.task_runs.fetchRemove(task_id)) |rkv| {
            var cache = rkv.value;
            cache.deinit(gpa);
            gpa.free(rkv.key);
        }

        const meta_path = try self.taskMetaPath(gpa, task_id);
        defer gpa.free(meta_path);
        std.Io.Dir.cwd().deleteFile(self.io, meta_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }

    pub const MoveTaskOptions = struct {
        /// Update metadata if the source path does not exist but the
        /// destination path does. Restores the data if the task file was
        /// moved by other means.
        repair: bool = false,
    };

    /// Check if some other task uses the same task file path.
    fn checkDuplicateTaskPath(
        self: *const DataStore,
        meta_old: *const TaskMetadata,
        path: []const u8,
    ) !void {
        var it = self.tasks.iterator();
        while (it.next()) |e| {
            const m = e.value_ptr;
            if (m == meta_old) continue;
            if (std.mem.eql(u8, m.file_path, path)) return error.TaskExists;
        }
    }

    /// Ensure that the ID derived from path is not used by an existing task.
    fn ensureIdAvailable(
        self: *const DataStore,
        meta: *const TaskMetadata,
        path: []const u8,
    ) !void {
        const new_id = task.Id.fromPath(path);
        const id_str = new_id.fmt();
        if (std.mem.eql(u8, id_str, meta.id)) return;
        if (self.tasks.get(id_str)) |_| return error.TaskExists;
    }

    /// Change the ID of the task and move all the necessary data to use new ID.
    fn applyIdChange(
        self: *DataStore,
        gpa: std.mem.Allocator,
        meta_old: *TaskMetadata,
        new_id_str: []const u8,
    ) !*TaskMetadata {
        if (std.mem.eql(u8, new_id_str, meta_old.id)) return meta_old;
        if (self.tasks.get(new_id_str)) |_| return error.TaskExists;

        const kv = self.tasks.fetchSwapRemove(meta_old.id) orelse unreachable;
        var meta = kv.value;

        // Rename the old task data dir to have the new id
        const old_data_dir = try self.taskDataPath(gpa, meta.id);
        defer gpa.free(old_data_dir);
        const new_data_dir = try self.taskDataPath(gpa, new_id_str);
        defer gpa.free(new_data_dir);
        std.Io.Dir.renameAbsolute(old_data_dir, new_data_dir, self.io) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };

        // Move cached runs map key if loaded
        if (self.task_runs.fetchRemove(meta.id)) |rkv| {
            const cache = rkv.value;
            gpa.free(rkv.key);
            const gop = try self.task_runs.getOrPut(gpa, new_id_str);
            if (!gop.found_existing) gop.key_ptr.* = try gpa.dupe(u8, new_id_str);
            gop.value_ptr.* = cache;
        }

        // Set the new id and reinsert meta
        gpa.free(meta.id);
        meta.id = try gpa.dupe(u8, new_id_str);
        const gop = try self.tasks.getOrPut(gpa, meta.id);
        gop.value_ptr.* = meta;
        return gop.value_ptr;
    }

    /// Apply task metadata changes after a task file edit.
    pub fn applyEditedTaskMeta(
        self: *DataStore,
        gpa: std.mem.Allocator,
        old_id: []const u8,
        new_id: []const u8,
        new_name: []const u8,
    ) !*TaskMetadata {
        var meta: *TaskMetadata = self.tasks.getPtr(old_id) orelse
            return error.TaskNotFound;

        if (!std.mem.eql(u8, new_id, meta.id)) {
            meta = try self.applyIdChange(gpa, meta, new_id);
        }

        if (!std.mem.eql(u8, new_name, meta.name)) {
            const name = try gpa.dupe(u8, new_name);
            gpa.free(meta.name);
            meta.name = name;
        }

        try self.writeTaskMeta(gpa, meta);
        return meta;
    }

    /// Move a task file to a new directory
    ///
    /// Also moves all associated data linked to the task.
    pub fn moveTask(
        self: *DataStore,
        gpa: std.mem.Allocator,
        from: []const u8,
        to: []const u8,
        options: MoveTaskOptions,
    ) !void {
        const cwd = std.Io.Dir.cwd();
        if (to.len == 0) return error.InvalidTaskFile;

        const from_real = try realpathAllocOrNull(self.io, gpa, from);
        defer if (from_real) |p| gpa.free(p);
        if (from_real == null and !options.repair) return error.FileNotFound;
        const needs_move: bool = from_real != null;

        const to_stat = cwd.statFile(self.io, to, .{}) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        const to_is_dir = blk: {
            if (to_stat) |s| break :blk s.kind == .directory;
            if (to.len != 0 and to[to.len - 1] == std.fs.path.sep) break :blk true;
            break :blk false;
        };
        if (!to_is_dir and !parse.isTaskFile(to)) return error.InvalidTaskFile;

        // Resolve the destination path
        const resolved_dest: []const u8, const dest_owned: bool = blk: {
            if (!to_is_dir) break :blk .{ to, false };
            const base = std.fs.path.basename(from);
            const joined = try std.fs.path.join(gpa, &.{ to, base });
            break :blk .{ joined, true };
        };
        defer if (dest_owned) gpa.free(resolved_dest);

        if (needs_move) {
            // Make path for the file to move
            if (std.fs.path.dirname(resolved_dest)) |dir| try cwd.createDirPath(self.io, dir);
        }
        const real_path_to = try realPathFromParent(self.io, gpa, resolved_dest);
        defer gpa.free(real_path_to);

        const meta_old: *TaskMetadata = if (from_real) |real_from|
            self.findTaskMetaPath(real_from) orelse return error.TaskNotFound
        else blk: {
            if (!options.repair) return error.FileNotFound;
            const found = try self.findTaskMetaPathMissing(gpa, from);
            break :blk found orelse return error.TaskNotFound;
        };

        // Ensure that the file in need of repair is already in target path
        if (!needs_move and options.repair) {
            _ = cwd.statFile(self.io, real_path_to, .{}) catch |err| switch (err) {
                error.FileNotFound => return error.FileNotFound,
                else => return err,
            };
        }
        try self.checkDuplicateTaskPath(meta_old, real_path_to);

        const id_derived = meta_old.idDerivedFromPath();
        if (id_derived) try self.ensureIdAvailable(meta_old, real_path_to);

        // Move task file
        if (needs_move) try std.Io.Dir.renameAbsolute(from_real.?, real_path_to, self.io);

        const real_path_dest = cwd.realPathFileAlloc(self.io, resolved_dest, gpa) catch |err| switch (err) {
            error.FileNotFound => return error.FileNotFound,
            else => return err,
        };
        defer gpa.free(real_path_dest);
        if (id_derived) try self.ensureIdAvailable(meta_old, real_path_dest);

        var meta_new: *TaskMetadata = meta_old;
        if (id_derived) {
            const new_id = task.Id.fromPath(real_path_dest);
            meta_new = try self.applyIdChange(gpa, meta_old, new_id.fmt());
        }

        gpa.free(meta_new.file_path);
        meta_new.file_path = try gpa.dupe(u8, real_path_dest);
        try self.writeTaskMeta(gpa, meta_new);
    }

    /// Find a task meta from a missing task file path.
    fn findTaskMetaPathMissing(
        self: *DataStore,
        gpa: std.mem.Allocator,
        from: []const u8,
    ) !?*TaskMetadata {
        const cwd = std.Io.Dir.cwd();

        const parent = std.fs.path.dirname(from) orelse ".";
        const base = std.fs.path.basename(from);

        const parent_real: ?[]u8 = blk: {
            const real = cwd.realPathFileAlloc(self.io, parent, gpa) catch break :blk null;
            defer gpa.free(real);
            break :blk try std.fs.path.join(gpa, &.{ real, base });
        };
        defer if (parent_real) |p| gpa.free(p);

        // Fallback if no parent_real
        const resolved_path = blk: {
            if (std.fs.path.isAbsolute(from)) break :blk try std.fs.path.resolve(gpa, &.{from});
            const cwd_path = try std.process.currentPathAlloc(self.io, gpa);
            defer gpa.free(cwd_path);
            break :blk try std.fs.path.resolve(gpa, &.{ cwd_path, from });
        };
        defer gpa.free(resolved_path);

        // Find the meta by the file path
        var it = self.tasks.iterator();
        while (it.next()) |e| {
            const m = e.value_ptr;
            if (parent_real) |cr| if (std.mem.eql(u8, m.file_path, cr)) return m;
            if (std.mem.eql(u8, m.file_path, resolved_path)) return m;
        }
        return null;
    }

    /// Add a new task run to the task runs hashmap.
    pub fn addTaskRun(
        self: *DataStore,
        gpa: std.mem.Allocator,
        meta: TaskRunMetadata,
    ) !void {
        const run_id = meta.run_id orelse return error.NoRunId;
        // Record the run even if the task is not registered in the store
        const cache = self.getTaskRuns(gpa, meta.task_id) catch |err| switch (err) {
            error.TaskNotFound => try self.getOrCreateTaskRunsCache(gpa, meta.task_id),
            else => |e| return e,
        };
        var meta_copy = try meta.copy(gpa);
        errdefer meta_copy.deinit(gpa);
        const res = try cache.runs.getOrPut(gpa, run_id);
        if (res.found_existing) {
            res.value_ptr.meta.deinit(gpa);
            if (res.value_ptr.jobs) |jobs| deinitJobMetaSlice(gpa, jobs);
        } else {
            // The run is newer than every listed run and not part of the
            // recorded listing.
            if (cache.all_ids.len == 0 or run_id > cache.all_ids[0]) {
                cache.added_after += 1;
            }
            // Keep ascending order if the new run is not the newest
            const count = cache.runs.count();
            if (count > 1 and run_id < cache.runs.keys()[count - 2]) {
                sortRuns(&cache.runs);
            }
        }
        res.value_ptr.* = .{ .meta = meta_copy };
        cache.version += 1;
    }

    pub const LogReadOptions = struct {
        /// Number of lines to skip from the end
        skip_lines_from_end: usize = 0,
        /// Virtual end of file position
        end_offset: ?u64 = null,
        /// Advance the end offset by lines.
        /// Only if `end_offset` is not null.
        advance_end_by_lines: usize = 0,
        /// Max lines to return
        max_lines: usize,
        /// Max bytes to read from the end
        max_bytes: usize = 256 * 1024,
    };

    /// Read the desired log window from a job log file
    ///
    /// Returns full lines
    pub fn readJobLogWindow(
        self: *const DataStore,
        allocator: std.mem.Allocator,
        task_id: []const u8,
        run_id: u64,
        job_name: []const u8,
        opts: LogReadOptions,
    ) !struct { []u8, u64, usize, u64 } {
        var buf: [64]u8 = undefined;
        const log_path = try self.jobLogPath(
            allocator,
            task_id,
            try std.fmt.bufPrint(&buf, "{d}", .{run_id}),
            job_name,
        );
        defer allocator.free(log_path);

        var file = std.Io.Dir.cwd().openFile(
            self.io,
            log_path,
            .{ .mode = .read_only },
        ) catch |err| switch (err) {
            error.FileNotFound => return .{ &.{}, 0, 0, 0 },
            else => return err,
        };
        defer file.close(self.io);

        const stat = try file.stat(self.io);
        if (stat.size == 0) return .{ &.{}, stat.size, 0, 0 };

        // Set EOF position
        var file_end: u64 = if (opts.end_offset) |end|
            @min(end, stat.size)
        else
            stat.size;
        if (file_end == 0) return .{ &.{}, stat.size, 0, 0 };

        var scratch: [8192]u8 = undefined;

        // Advance the end offset forward
        if (opts.end_offset != null and opts.advance_end_by_lines != 0 and
            file_end < stat.size)
        {
            var remaining_lines: usize = opts.advance_end_by_lines;

            var pos_fwd: u64 = file_end;
            while (pos_fwd < stat.size) {
                const max_read: usize = @intCast(
                    @min(@as(u64, scratch.len), stat.size - pos_fwd),
                );
                const nread = try file.readPositionalAll(self.io, scratch[0..max_read], pos_fwd);
                if (nread == 0) break;

                var i: usize = 0;
                while (i < nread) : (i += 1) {
                    if (scratch[i] != '\n') continue;
                    remaining_lines -= 1;
                    if (remaining_lines == 0) {
                        file_end = pos_fwd + @as(u64, @intCast(i + 1));
                        break;
                    }
                }
                if (remaining_lines == 0) break;
                pos_fwd += @as(u64, @intCast(nread));
            }
            if (remaining_lines != 0) file_end = stat.size;
        }

        const want_lines: usize = opts.skip_lines_from_end + opts.max_lines;
        var pos: u64 = file_end;
        var read: usize = 0;
        var newlines: usize = 0;

        // Find the start position of the log file to read from
        while (pos > 0 and read < opts.max_bytes and newlines <= want_lines) {
            const remaining: usize = @intCast(pos);
            var to_read: usize = @min(remaining, scratch.len);
            to_read = @min(to_read, opts.max_bytes - read);
            if (to_read == 0) break;

            pos -= @as(u64, @intCast(to_read));

            var nread: usize = 0;
            while (nread < to_read) {
                const n = try file.readPositionalAll(
                    self.io,
                    scratch[nread..to_read],
                    pos + @as(u64, @intCast(nread)),
                );
                if (n == 0) break;
                nread += n;
            }
            if (nread == 0) break;

            read += nread;
            newlines += std.mem.count(u8, scratch[0..nread], "\n");
        }

        const read_len: usize = @intCast(file_end - pos);
        if (read_len == 0) return .{ &.{}, stat.size, 0, file_end };

        // Read the file to the buffer
        var bytes_all = try allocator.alloc(u8, read_len);
        defer allocator.free(bytes_all);

        var filled: usize = 0;
        while (filled < read_len) {
            const n = try file.readPositionalAll(
                self.io,
                bytes_all[filled..],
                pos + @as(u64, @intCast(filled)),
            );
            if (n == 0) break;
            filled += n;
        }
        const bytes = bytes_all[0..filled];

        // Trim trailing newlines
        var bytes_end: usize = bytes.len;
        while (bytes_end > 0 and bytes[bytes_end - 1] == '\n') {
            bytes_end -= 1;
            newlines -= 1;
        }
        if (bytes_end == 0) return .{ &.{}, stat.size, 0, file_end };

        const total_lines: usize = newlines + 1;
        const max_skip: usize = if (total_lines > opts.max_lines)
            total_lines - opts.max_lines
        else
            0;
        const skip_from_end: usize = @min(opts.skip_lines_from_end, max_skip);

        var end_pos: usize = bytes_end;
        var start_pos: usize = 0;
        var newlines_seen: usize = 0;
        const max_lines: usize = @max(opts.max_lines, 1);
        const end_line_offset: usize = skip_from_end;
        const start_line_offset: usize = skip_from_end + max_lines;

        // Take `max_lines` amount of lines
        var idx: usize = bytes_end;
        while (idx > 0) {
            idx -= 1;
            if (bytes[idx] != '\n') continue;
            newlines_seen += 1;

            if (end_line_offset != 0 and newlines_seen == end_line_offset) {
                end_pos = idx;
            }
            if (newlines_seen == start_line_offset) {
                start_pos = idx + 1;
                break;
            }
        }

        const out = try allocator.dupe(u8, bytes[start_pos..end_pos]);
        return .{ out, stat.size, max_skip, file_end };
    }

    /// Update the task metafile in disk and the datastore hashmap
    pub fn updateTaskMeta(
        self: *DataStore,
        gpa: std.mem.Allocator,
        task_id: []const u8,
        updated_meta: TaskMetadata,
    ) !void {
        const entry = self.tasks.getEntry(task_id) orelse return error.TaskNotFound;
        var meta = entry.value_ptr;
        try meta.update(gpa, updated_meta);
        entry.key_ptr.* = meta.id;
        try self.writeTaskMeta(gpa, meta);
    }

    /// Save task metadata to a JSON file
    pub fn writeTaskMeta(
        self: *const DataStore,
        gpa: std.mem.Allocator,
        meta: *const TaskMetadata,
    ) !void {
        const path = try self.taskMetaPath(gpa, meta.id);
        defer gpa.free(path);
        const content = try toJson(gpa, meta);
        defer gpa.free(content);
        try writeFile(self.io, path, content, .{ .make_path = true, .truncate = true });
    }
};

pub fn loadTaskFile(
    io: std.Io,
    gpa: std.mem.Allocator,
    path: []const u8,
    diagnostics: ?*parse.ParseDiag,
) !*task.Task {
    return parse.loadTaskDiag(io, gpa, path, diagnostics);
}

/// Parse a file from JSON to type `T`
fn parseMetaFile(
    comptime T: type,
    io: std.Io,
    gpa: std.mem.Allocator,
    path: []const u8,
) !?T {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var reader = file.reader(io, &.{});
    // TODO: add max file size
    const bytes = try reader.interface.allocRemaining(gpa, .unlimited);
    defer gpa.free(bytes);
    // Ignore unknown fields so metadata files written by older or newer
    // versions still parse.
    const json = std.json.parseFromSlice(T, gpa, bytes, .{
        .ignore_unknown_fields = true,
    }) catch
        return error.InvalidMetaDataFile;
    defer json.deinit();
    return try T.init(gpa, json.value);
}

/// Encodes value to a JSON string
pub fn toJson(gpa: std.mem.Allocator, value: anytype) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    try std.json.Stringify.value(value, .{ .whitespace = .indent_2 }, &out.writer);
    return try out.toOwnedSlice();
}

pub const WriteOptions = struct {
    truncate: bool = false,
    make_path: bool = false,
};

/// Write all the content to the file
pub fn writeFile(
    io: std.Io,
    path: []const u8,
    content: []const u8,
    options: WriteOptions,
) !void {
    const cwd = std.Io.Dir.cwd();
    if (options.make_path) if (std.fs.path.dirname(path)) |dir| {
        try cwd.createDirPath(io, dir);
    };
    var file = cwd.createFile(io, path, .{ .truncate = options.truncate }) catch |err|
        blk: {
            if (err != std.Io.File.OpenError.FileNotFound or !options.make_path)
                return err;
            if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(io, dir);
            break :blk try cwd.createFile(io, path, .{ .truncate = options.truncate });
        };
    defer file.close(io);

    var buffer: [1024]u8 = undefined;
    var writer = file.writer(io, &buffer);
    try writer.interface.writeAll(content);
    try writer.interface.flush();
}

/// Open a directory
pub fn openDir(
    io: std.Io,
    path: []const u8,
    options: struct { iterate: bool = false, create: bool = false },
) !std.Io.Dir {
    const cwd = std.Io.Dir.cwd();
    const open_options: std.Io.Dir.OpenOptions = .{ .iterate = options.iterate };
    return cwd.openDir(io, path, open_options) catch |err| switch (err) {
        std.Io.Dir.OpenError.FileNotFound => {
            if (!options.create) return err;
            try cwd.createDirPath(io, path);
            return try cwd.openDir(io, path, open_options);
        },
        else => return err,
    };
}

/// Split path into directory, stem and extension.
fn splitPath(
    path: []const u8,
) struct { dir: []const u8, stem: []const u8, ext: []const u8 } {
    const dir = std.fs.path.dirname(path) orelse ".";
    const stem = std.fs.path.stem(path);
    const ext = std.fs.path.extension(path);
    return .{ .dir = dir, .stem = stem, .ext = ext };
}

/// Return allocated realpath for path or null if not found.
fn realpathAllocOrNull(io: std.Io, gpa: std.mem.Allocator, path: []const u8) !?[:0]u8 {
    const cwd = std.Io.Dir.cwd();
    return cwd.realPathFileAlloc(io, path, gpa) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

/// Resolve the real path based on the parent directory.
/// Assumes that the parent directory exists.
fn realPathFromParent(io: std.Io, gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    const cwd = std.Io.Dir.cwd();
    const parent = std.fs.path.dirname(path) orelse ".";
    const parent_real = try cwd.realPathFileAlloc(io, parent, gpa);
    defer gpa.free(parent_real);
    const base = std.fs.path.basename(path);
    return try std.fs.path.join(gpa, &.{ parent_real, base });
}

/// Allocate a unique temporary task file path.
pub fn allocUniqueTempPath(
    io: std.Io,
    gpa: std.mem.Allocator,
    file_path: []const u8,
) ![]u8 {
    const p = splitPath(file_path);
    const ext = p.ext;
    const is_yaml = std.mem.eql(u8, ext, ".yml") or std.mem.eql(u8, ext, ".yaml");
    const out_ext: []const u8 = if (is_yaml) ext else ".yml";

    const name = try std.fmt.allocPrint(gpa, "{s}.{s}.{d}{s}", .{
        TMP_TASK_BASE_NAME,
        p.stem,
        std.Io.Timestamp.now(io, .real).toNanoseconds(),
        out_ext,
    });
    defer gpa.free(name);
    return std.fs.path.join(gpa, &.{ p.dir, name });
}

/// Allocate a path for a failed edit task file.
pub fn allocResumeEditPath(gpa: std.mem.Allocator, file_path: []const u8) ![]u8 {
    const p = splitPath(file_path);
    const ext = p.ext;
    const is_yaml = std.mem.eql(u8, ext, ".yml") or std.mem.eql(u8, ext, ".yaml");
    const out_ext: []const u8 = if (is_yaml) ext else ".yml";

    const name = try std.fmt.allocPrint(gpa, "{s}.{s}{s}", .{
        EDIT_TASK_BASE_NAME,
        p.stem,
        out_ext,
    });
    defer gpa.free(name);
    return std.fs.path.join(gpa, &.{ p.dir, name });
}

/// Return the hash of the file contents
pub fn fileHash(io: std.Io, gpa: std.mem.Allocator, file_path: []const u8) !u64 {
    var file = try std.Io.Dir.openFileAbsolute(io, file_path, .{});
    defer file.close(io);
    var reader = file.reader(io, &.{});
    const bytes = try reader.interface.allocRemaining(gpa, .unlimited);
    defer gpa.free(bytes);
    return std.hash.Wyhash.hash(0, bytes);
}

/// Check if a file exists at the path
pub fn fileExists(io: std.Io, path: []const u8) bool {
    const cwd = std.Io.Dir.cwd();
    const stat = cwd.statFile(io, path, .{}) catch return false;
    return stat.kind == .file;
}

pub const DataDirMode = union(enum) {
    /// Resolve data dir using project dir -> env var -> global.
    auto,
    /// Force using the global app data dir.
    global,
    /// Explicit data directory.
    path: []const u8,
};

pub const RootDirOptions = struct {
    /// Data directory selection.
    dir: DataDirMode = .auto,
    /// Directory to start searching upwards for `PROJECT_MARKER_DIR`.
    /// Defaults to current working directory.
    start_dir: ?[]const u8 = null,
};

/// Get and allocate the root directory to use for saving and fetching data.
pub fn resolveRootDir(
    io: std.Io,
    gpa: std.mem.Allocator,
    env: *std.process.Environ.Map,
    options: RootDirOptions,
) ![]u8 {
    // Check the data dir mode
    switch (options.dir) {
        .path => |explicit| {
            if (std.fs.path.isAbsolute(explicit)) return try gpa.dupe(u8, explicit);
            const cwd = try std.process.currentPathAlloc(io, gpa);
            defer gpa.free(cwd);
            return try std.fs.path.resolve(gpa, &.{ cwd, explicit });
        },
        .global => return try getAppDataDir(gpa, env, APP_DATA_SUBDIR),
        .auto => {},
    }

    // Try to find project-local data directory
    const start_dir_alloc = blk: {
        if (options.start_dir) |s| break :blk s;
        break :blk ".";
    };
    if (try findProjectDataDir(io, gpa, start_dir_alloc)) |proj| return proj;

    // Override global path with env variable
    const env_data_dir = env.get(DATA_DIR_ENV_VAR);
    if (env_data_dir) |p| if (p.len != 0) return try gpa.dupe(u8, p);

    return try getAppDataDir(gpa, env, APP_DATA_SUBDIR);
}

/// Find a project-local data directory by walking up from `start_dir`.
fn findProjectDataDir(
    io: std.Io,
    gpa: std.mem.Allocator,
    start_dir: []const u8,
) !?[]u8 {
    const cwd = std.Io.Dir.cwd();

    const abs = try cwd.realPathFileAlloc(io, start_dir, gpa);
    defer gpa.free(abs);
    var cur: []const u8 = abs;
    while (true) {
        const marker = try std.fs.path.join(gpa, &.{ cur, PROJECT_MARKER_DIR });
        var dir = cwd.openDir(io, marker, .{}) catch {
            gpa.free(marker);

            const parent = std.fs.path.dirname(cur) orelse break;
            if (std.mem.eql(u8, parent, cur)) break;
            cur = parent;
            continue;
        };
        dir.close(io);
        return marker;
    }

    return null;
}

/// Get the app data directory for the current OS.
fn getAppDataDir(
    gpa: std.mem.Allocator,
    env: *std.process.Environ.Map,
    appname: []const u8,
) error{ OutOfMemory, AppDataDirUnavailable }![]u8 {
    switch (@import("builtin").os.tag) {
        .windows => {
            const local_app_data_dir = env.get("LOCALAPPDATA") orelse
                return error.AppDataDirUnavailable;
            return std.fs.path.join(gpa, &.{ local_app_data_dir, appname });
        },
        .macos => {
            const home_dir = env.get("HOME") orelse
                return error.AppDataDirUnavailable;
            return std.fs.path.join(
                gpa,
                &.{ home_dir, "Library", "Application Support", appname },
            );
        },
        .linux, .freebsd, .netbsd, .dragonfly, .openbsd, .illumos, .serenity => {
            if (env.get("XDG_DATA_HOME")) |xdg| if (xdg.len > 0) {
                return std.fs.path.join(gpa, &.{ xdg, appname });
            };

            const home_dir = env.get("HOME") orelse
                return error.AppDataDirUnavailable;
            return std.fs.path.join(
                gpa,
                &.{ home_dir, ".local", "share", appname },
            );
        },
        else => @compileError("Unsupported OS"),
    }
}

test "move_task" {
    var env: @import("../testing/utils.zig").TestEnv = try .init();
    defer env.deinit();
    const io = env.io;
    const gpa = env.gpa;

    var store = try env.initDataStore(.{});
    defer store.deinit(gpa);

    const tasks_dir = try store.tasksPath(gpa);
    defer gpa.free(tasks_dir);

    const old_path = try std.fs.path.join(gpa, &.{ tasks_dir, "a.yml" });
    defer gpa.free(old_path);
    try writeFile(io, old_path, "name: a\n", .{
        .make_path = true,
        .truncate = true,
    });
    const old_real = try env.dir.realPathFileAlloc(io, old_path, gpa);
    defer gpa.free(old_real);

    const new_path = try std.fs.path.join(gpa, &.{ tasks_dir, "moved", "a.yml" });
    defer gpa.free(new_path);

    _ = try store.addTask(gpa, old_path, .{});
    try std.testing.expect(store.tasks.count() == 1);

    try store.moveTask(gpa, old_path, new_path, .{ .repair = false });
    const new_real = try env.dir.realPathFileAlloc(io, new_path, gpa);
    defer gpa.free(new_real);

    const new_id = task.Id.fromPath(new_real);
    const new_id_str = new_id.fmt();
    const old_id = task.Id.fromPath(old_real);
    const old_id_str = old_id.fmt();

    const moved = store.getTaskMetadata(new_id_str).?;
    try std.testing.expect(std.mem.eql(u8, moved.file_path, new_real));
    try std.testing.expect(std.mem.eql(u8, moved.id, new_id_str));
    try std.testing.expect(store.getTaskMetadata(old_id_str) == null);
}

test "move_task_repair" {
    var env: @import("../testing/utils.zig").TestEnv = try .init();
    defer env.deinit();
    const io = env.io;
    const gpa = env.gpa;

    var store = try env.initDataStore(.{});
    defer store.deinit(gpa);

    const tasks_dir = try store.tasksPath(gpa);
    defer gpa.free(tasks_dir);

    const old_path = try std.fs.path.join(gpa, &.{ tasks_dir, "a.yml" });
    defer gpa.free(old_path);
    try writeFile(io, old_path, "name: a\n", .{
        .make_path = true,
        .truncate = true,
    });

    const meta = try store.addTask(gpa, old_path, .{});
    const old_id = try gpa.dupe(u8, meta.id);
    defer gpa.free(old_id);
    const old_file_path = try gpa.dupe(u8, meta.file_path);
    defer gpa.free(old_file_path);

    const old_id_from_path = task.Id.fromPath(old_file_path);
    try std.testing.expect(std.mem.eql(u8, old_id, old_id_from_path.fmt()));

    const new_dir = try std.fs.path.join(gpa, &.{ env.path, "moved" });
    defer gpa.free(new_dir);
    try env.dir.createDirPath(io, new_dir);
    const new_path = try std.fs.path.join(gpa, &.{ new_dir, "a.yml" });
    defer gpa.free(new_path);

    // Move file
    try std.Io.Dir.renameAbsolute(old_file_path, new_path, io);

    // Repair moved task file
    try store.moveTask(gpa, old_file_path, new_dir, .{ .repair = true });

    const new_real = try env.dir.realPathFileAlloc(io, new_path, gpa);
    defer gpa.free(new_real);
    const new_id_from_path = task.Id.fromPath(new_real);
    const new_id = new_id_from_path.fmt();

    const updated = store.getTaskMetadata(new_id).?;
    try std.testing.expect(std.mem.eql(u8, updated.file_path, new_real));
    try std.testing.expect(std.mem.eql(u8, updated.id, new_id));
    try std.testing.expect(!std.mem.eql(u8, old_id, new_id));
    try std.testing.expect(store.getTaskMetadata(old_id) == null);

    const old_meta_path = try store.taskMetaPath(gpa, old_id);
    defer gpa.free(old_meta_path);
    try std.testing.expectError(error.FileNotFound, env.dir.statFile(io, old_meta_path, .{}));
}

test "edit_task_updates_id" {
    var env: @import("../testing/utils.zig").TestEnv = try .init();
    defer env.deinit();
    const io = env.io;
    const gpa = env.gpa;

    var store = try env.initDataStore(.{});
    defer store.deinit(gpa);

    const tasks_dir = try store.tasksPath(gpa);
    defer gpa.free(tasks_dir);

    const task_path = try std.fs.path.join(gpa, &.{ tasks_dir, "a.yml" });
    defer gpa.free(task_path);
    try writeFile(io, task_path, "name: a\n", .{ .make_path = true, .truncate = true });

    const meta = try store.addTask(gpa, task_path, .{});
    const old_id = try gpa.dupe(u8, meta.id);
    defer gpa.free(old_id);

    const new_name = "b";
    const new_id = "custom-1";

    // Edit task name and ID
    try writeFile(
        io,
        task_path,
        "name: " ++ new_name ++ "\nid: \"" ++ new_id ++ "\"\n",
        .{ .truncate = true },
    );

    const updated = try store.applyEditedTaskMeta(gpa, old_id, new_id, new_name);
    try std.testing.expect(std.mem.eql(u8, updated.id, new_id));
    try std.testing.expect(std.mem.eql(u8, updated.name, new_name));
    try std.testing.expect(store.getTaskMetadata(old_id) == null);
    try std.testing.expect(store.getTaskMetadata(new_id) != null);

    // Data directory of the task should be moved
    const old_data_dir = try store.taskDataPath(gpa, old_id);
    defer gpa.free(old_data_dir);
    const new_data_dir = try store.taskDataPath(gpa, new_id);
    defer gpa.free(new_data_dir);

    try std.testing.expectError(error.FileNotFound, env.dir.statFile(io, old_data_dir, .{}));
    _ = try env.dir.statFile(io, new_data_dir, .{});
}

test "task_runs_pagination" {
    const testutil = @import("../testing/utils.zig");
    var env: testutil.TestEnv = try .init();
    defer env.deinit();
    const io = env.io;
    const gpa = env.gpa;

    var store = try env.initDataStore(.{});
    defer store.deinit(gpa);

    const tasks_dir = try store.tasksPath(gpa);
    defer gpa.free(tasks_dir);

    const task_path = try std.fs.path.join(gpa, &.{ tasks_dir, "a.yml" });
    defer gpa.free(task_path);
    try writeFile(io, task_path, "name: a\n", .{ .make_path = true, .truncate = true });

    const run_count =
        @max(DataStore.RUNS_INITIAL_LOAD, DataStore.RUNS_LOAD_BATCH) +
        @min(DataStore.RUNS_INITIAL_LOAD, DataStore.RUNS_LOAD_BATCH) / 2;
    const meta = try store.addTask(gpa, task_path, .{});
    try testutil.createRunHistory(io, gpa, &store, meta.id, .{ .count = run_count });

    // Initial load: only the newest runs are parsed, total is still known
    try store.loadTaskRuns(gpa, meta.id, .{});
    const cache = try store.getTaskRuns(gpa, meta.id);
    try std.testing.expectEqual(DataStore.RUNS_INITIAL_LOAD, cache.runs.count());
    try std.testing.expectEqual(run_count, store.totalRuns(meta.id));
    try std.testing.expectEqual(1, store.runsVersion(meta.id));

    // Runs are sorted ascending by run id and only the newest are present
    try std.testing.expectEqual(
        @as(u64, run_count - DataStore.RUNS_INITIAL_LOAD + 1),
        cache.runs.keys()[0],
    );
    try std.testing.expectEqual(
        @as(u64, run_count),
        cache.runs.keys()[cache.runs.count() - 1],
    );

    // Stream in the older runs in batches
    var loaded = try store.loadOlderRuns(gpa, meta.id, DataStore.RUNS_LOAD_BATCH);
    try std.testing.expectEqual(@as(usize, run_count - DataStore.RUNS_INITIAL_LOAD), loaded);
    try std.testing.expectEqual(run_count, cache.runs.count());
    try std.testing.expectEqual(2, store.runsVersion(meta.id));
    loaded = try store.loadOlderRuns(gpa, meta.id, DataStore.RUNS_LOAD_BATCH);
    try std.testing.expectEqual(0, loaded);

    // Whole history loaded in ascending order
    try std.testing.expectEqual(1, cache.runs.keys()[0]);
    try std.testing.expectEqual(run_count, cache.runs.keys()[cache.runs.count() - 1]);
    try std.testing.expectEqual(run_count, cache.loaded_prefix);

    // A new run finishing: counted in the total, present in memory, newest
    try store.addTaskRun(gpa, .{
        .task_id = meta.id,
        .run_id = 251,
        .start_time = 999,
        .jobs_total = 1,
    });
    try std.testing.expectEqual(run_count + 1, store.totalRuns(meta.id));
    try std.testing.expectEqual(3, store.runsVersion(meta.id));
    try std.testing.expect(cache.runs.get(run_count + 1) != null);

    // Loading older runs after the new run skips already parsed entries
    loaded = try store.loadOlderRuns(gpa, meta.id, DataStore.RUNS_LOAD_BATCH);
    try std.testing.expectEqual(0, loaded);

    // Deleting the task drops the cache
    try store.deleteTask(gpa, meta.id);
    try std.testing.expect(!store.hasTaskRuns(meta.id));
    try std.testing.expectEqual(0, store.totalRuns(meta.id));
    try std.testing.expectEqual(0, store.runsVersion(meta.id));
}

test "task_runs_pagination_limit_zero" {
    const testutil = @import("../testing/utils.zig");
    var env: testutil.TestEnv = try .init();
    defer env.deinit();
    const io = env.io;
    const gpa = env.gpa;

    var store = try env.initDataStore(.{});
    defer store.deinit(gpa);

    const tasks_dir = try store.tasksPath(gpa);
    defer gpa.free(tasks_dir);

    const task_path = try std.fs.path.join(gpa, &.{ tasks_dir, "b.yml" });
    defer gpa.free(task_path);
    try writeFile(io, task_path, "name: b\n", .{ .make_path = true, .truncate = true });

    const run_count = 10;
    const meta = try store.addTask(gpa, task_path, .{});
    try testutil.createRunHistory(io, gpa, &store, meta.id, .{ .count = run_count });

    // Listing only: nothing is parsed but the total is known
    try store.loadTaskRuns(gpa, meta.id, .{ .limit = 0 });
    const cache = try store.getTaskRuns(gpa, meta.id);
    try std.testing.expectEqual(0, cache.runs.count());
    try std.testing.expectEqual(run_count, store.totalRuns(meta.id));

    // A single batch loads everything
    const loaded = try store.loadOlderRuns(gpa, meta.id, DataStore.RUNS_LOAD_BATCH);
    try std.testing.expectEqual(run_count, loaded);
    try std.testing.expectEqual(run_count, cache.runs.count());

    // Task without any runs
    const other_path = try std.fs.path.join(gpa, &.{ tasks_dir, "c.yml" });
    defer gpa.free(other_path);
    try writeFile(io, other_path, "name: c\n", .{ .make_path = true, .truncate = true });
    const other = try store.addTask(gpa, other_path, .{});
    try store.loadTaskRuns(gpa, other.id, .{});
    try std.testing.expectEqual(0, store.totalRuns(other.id));
    const loaded_other = try store.loadOlderRuns(gpa, other.id, DataStore.RUNS_LOAD_BATCH);
    try std.testing.expectEqual(0, loaded_other);
}

test "task_runs_unknown_task" {
    var env: @import("../testing/utils.zig").TestEnv = try .init();
    defer env.deinit();
    const io = env.io;
    const gpa = env.gpa;

    var store = try env.initDataStore(.{});
    defer store.deinit(gpa);

    const unknown_id = "unknown-id";

    // Unknown task: error instead of creating data directories
    try std.testing.expectError(error.TaskNotFound, store.getTaskRuns(gpa, unknown_id));
    try std.testing.expectError(error.TaskNotFound, store.loadTaskRuns(gpa, unknown_id, .{}));
    try std.testing.expectError(error.TaskNotFound, store.loadOlderRuns(gpa, unknown_id, 10));

    try std.testing.expect(!store.hasTaskRuns(unknown_id));
    try std.testing.expectEqual(0, store.totalRuns(unknown_id));
    try std.testing.expectEqual(0, store.runsVersion(unknown_id));

    // No data directory was created for the unknown task
    const unknown_dir = try std.fs.path.join(gpa, &.{ env.data_dir, "data", unknown_id });
    defer gpa.free(unknown_dir);
    try std.testing.expectError(error.FileNotFound, env.dir.statFile(io, unknown_dir, .{}));
}

test "failed metadata replacement preserves the previous snapshot source" {
    const gpa = std.testing.allocator;
    var meta = try TaskMetadata.init(gpa, .{ .id = "a", .name = "old", .file_path = "a.yml" });
    defer meta.deinit(gpa);
    for (0..3) |index| {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = index });
        try std.testing.expectError(error.OutOfMemory, meta.update(failing.allocator(), .{
            .id = "a",
            .name = "new",
            .file_path = "b.yml",
        }));
        try std.testing.expectEqualStrings("old", meta.name);
        try std.testing.expectEqualStrings("a.yml", meta.file_path);
    }
}
