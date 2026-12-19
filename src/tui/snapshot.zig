const std = @import("std");
const data = @import("../data.zig");

/// Snapshot of the current state
pub const UiSnapshot = struct {
    updated: i64,
    tasks: []UiTaskSnap, // Allocated with gpa
    selected_task: ?UiTaskDetail = null, // Allocated with arena
    status: AppStatus,
};

pub const AppStatus = struct {
    active_tasks: usize,
    free_local_runners: usize,
    connected_remote_runners: usize,
};

pub const UiTaskStatus = enum(u8) {
    inactive,
    waiting,
    running,
    finalizing,
    success,
    failed,
    interrupted,

    pub fn isActiveRun(self: UiTaskStatus) bool {
        return self == .running or self == .finalizing;
    }
};

pub const TaskStateOptions = struct {
    selected_run_id: ?u64 = null,
};

pub const LastRun = struct {
    run_id: u64,
    status: data.TaskRunStatus,
};

pub const UiTaskSnap = struct {
    meta: data.TaskMetadata,
    status: UiTaskStatus,
    /// Last finished run of the task in this session.
    last_run: ?LastRun = null,
};

pub const UiTaskDetail = struct {
    task_id: []const u8,
    /// Loaded list of old task runs.
    past_runs: []UiTaskRunSnap,
    /// Total runs recorded on disk, including runs not loaded in memory.
    total_runs: usize = 0,
    /// Version of the run history when this detail was built.
    runs_version: u64 = 0,
    /// Currently running task run.
    active_run: ?UiTaskRunSnap = null,
    /// Currently show run.
    selected_run: ?*const UiTaskRunSnap = null,
};

pub const UiTaskRunSnap = struct {
    state: union(enum) {
        /// Currently running
        run: struct {
            run_id: u64,
            start_time: i64,
            status: UiTaskStatus = .running,
        },
        /// Currently waiting for a trigger
        wait: void,
        /// Already completed run
        completed: data.TaskRunMetadata,
    },
    jobs: []UiJobSnap = &.{},
};

pub const UiJobSnap = struct {
    job_name: []const u8,
    status: data.JobRunStatus,
    start_time_ms: ?i64,
    end_time_ms: ?i64,
    post_job_activity: ?data.PostJobActivity = null,

    pub fn fromMeta(arena: std.mem.Allocator, meta: data.JobRunMetadata) !UiJobSnap {
        return .{
            .job_name = try arena.dupe(u8, meta.job_name),
            .status = meta.status,
            .start_time_ms = meta.start_time_ms,
            .end_time_ms = meta.end_time_ms,
        };
    }
};
