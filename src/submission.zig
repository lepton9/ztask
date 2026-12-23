//! Resolve tasks for one submission before starting the manager.
const std = @import("std");
const manager = @import("taskmanager.zig");
const temp_triggers = @import("temp_triggers.zig");
const GenericDiagnostics = @import("diagnostics.zig").GenericDiagnostics;
const Id = @import("types/task.zig").Id;

pub const TaskSelect = union(enum) {
    path: []const u8,
    id: []const u8,
};

pub const Options = struct {
    /// Absolute caller directory for relative task files and temporary watches.
    cwd: ?[]const u8 = null,
    triggers: []const temp_triggers.TempTrigger = &.{},
    no_remote: bool = false,
    attach_job: ?manager.AttachJob = null,
    diagnostics: ?*GenericDiagnostics = null,
    context: ?*ErrorContext = null,
};

/// Borrowed from the manager and request.
pub const ErrorContext = struct {
    task_name: []const u8 = "",
    trigger: temp_triggers.Diagnostic = .none,
};

/// Owns its ID so clients can match events after the task is unloaded.
pub const ResolvedTask = struct {
    id_value: u64,
    id_buf: [Id.MAX_LEN]u8 = undefined,
    id_len: u8,
    has_trigger: bool,
    has_remote_jobs: bool,
    remote_attach: bool,

    pub fn id(self: *const ResolvedTask) []const u8 {
        return self.id_buf[0..self.id_len];
    }
};

pub fn find(tasks: []const ResolvedTask, task_id: u64) ?*const ResolvedTask {
    for (tasks) |*task| {
        if (task.id_value == task_id) return task;
    }
    return null;
}

pub const Resolution = union(enum) {
    selected: ResolvedTask,
    /// Task name borrowed from the manager.
    duplicate: []const u8,
};

/// Resolve one request against the successful selections in this batch.
/// Requires exclusive access to the manager's loaded tasks. Temporary triggers
/// are applied to the loaded instance and never written to the task file.
pub fn resolve(
    tm: *manager.TaskManager,
    select: TaskSelect,
    previous: []const ResolvedTask,
    options: Options,
) !Resolution {
    if (options.context) |ctx| ctx.* = .{};
    const task = switch (select) {
        .id => |id| try tm.loadTaskWithId(id, options.diagnostics),
        .path => |path| blk: {
            if (options.cwd != null and !std.fs.path.isAbsolute(path)) {
                const joined = try std.fs.path.join(tm.gpa, &.{ options.cwd.?, path });
                defer tm.gpa.free(joined);
                break :blk try tm.loadOrCreateWithPath(joined, options.diagnostics);
            }
            break :blk try tm.loadOrCreateWithPath(path, options.diagnostics);
        },
    };
    if (options.context) |ctx| ctx.task_name = task.name;
    if (find(previous, task.id.value) != null) return .{ .duplicate = task.name };

    const has_remote_jobs = for (task.jobs.values()) |job| {
        if (job.run_on == .remote) break true;
    } else false;
    if (options.no_remote and has_remote_jobs) return error.RemoteJobsWithNoRemote;

    const attached = if (options.attach_job) |attach|
        try attach.resolve(task, tm.gpa, options.diagnostics)
    else
        null;
    try temp_triggers.apply(tm.io, tm.gpa, task, options.triggers, .{
        .cwd = options.cwd,
        .diagnostic = if (options.context) |ctx| &ctx.trigger else null,
    });

    const id = task.id.fmt();
    var result: ResolvedTask = .{
        .id_value = task.id.value,
        .id_len = @intCast(id.len),
        .has_trigger = task.hasTriggers(),
        .has_remote_jobs = has_remote_jobs,
        .remote_attach = if (attached) |job| job.run_on == .remote else false,
    };
    @memcpy(result.id_buf[0..id.len], id);
    return .{ .selected = result };
}

const TestEnv = @import("testing/utils.zig").TestEnv;
const testing = std.testing;

test "resolve relative path and skip the same ID before applying triggers twice" {
    var env = try TestEnv.init();
    defer env.deinit();
    const path = try env.createTaskFile("local.yml",
        \\name: Local
        \\id: local-task
    );
    defer env.gpa.free(path);
    const tm = try manager.TaskManager.initWithOptions(env.io, env.gpa, 1, .{ .data_dir = env.data_dir });
    defer tm.deinit();

    const options: Options = .{ .cwd = env.path, .triggers = &.{.{ .watch = "." }} };
    const first = (try resolve(tm, .{ .path = "local.yml" }, &.{}, options)).selected;
    try testing.expectEqualStrings("local-task", first.id());
    try testing.expect(first.has_trigger and !first.has_remote_jobs);
    const duplicate = try resolve(tm, .{ .id = first.id() }, &.{first}, options);
    try testing.expectEqualStrings("Local", duplicate.duplicate);
    const task = try tm.loadTaskWithId(first.id(), null);
    try testing.expectEqual(1, task.triggers.items.len);
    try testing.expectEqualStrings(env.path, task.triggers.items[0].watch.path);
}

test "resolve validates remote and attached jobs before applying triggers" {
    var env = try TestEnv.init();
    defer env.deinit();
    const path = try env.createTaskFile("mixed.yml",
        \\name: Mixed
        \\id: mixed
        \\jobs:
        \\  build:
        \\    steps: []
        \\  deploy:
        \\    run_on: remote:runner1@127.0.0.1
        \\    steps: []
    );
    defer env.gpa.free(path);
    const tm = try manager.TaskManager.initWithOptions(env.io, env.gpa, 1, .{ .data_dir = env.data_dir });
    defer tm.deinit();

    var ctx: ErrorContext = .{};
    const triggers = &[_]temp_triggers.TempTrigger{.{ .time = "12:30" }};
    try testing.expectError(error.RemoteJobsWithNoRemote, resolve(tm, .{ .path = path }, &.{}, .{
        .no_remote = true,
        .triggers = triggers,
        .context = &ctx,
    }));
    try testing.expectEqualStrings("Mixed", ctx.task_name);
    const select: TaskSelect = .{ .id = "mixed" };
    try testing.expectError(error.UnknownAttachJob, resolve(tm, select, &.{}, .{
        .attach_job = .{ .name = "missing" },
        .triggers = triggers,
    }));
    const first = (try resolve(tm, select, &.{}, .{ .attach_job = .first })).selected;
    try testing.expect(first.has_remote_jobs and !first.remote_attach and !first.has_trigger);
    const named = (try resolve(tm, select, &.{}, .{ .attach_job = .{ .name = "deploy" } })).selected;
    try testing.expect(named.remote_attach);
}

test "resolution recovers after missing IDs and invalid triggers" {
    var env = try TestEnv.init();
    defer env.deinit();
    const path = try env.createTaskFile("task.yml", "name: Example\n");
    defer env.gpa.free(path);
    const tm = try manager.TaskManager.initWithOptions(env.io, env.gpa, 1, .{ .data_dir = env.data_dir });
    defer tm.deinit();
    var ctx: ErrorContext = .{};
    try testing.expectError(error.TaskNotFound, resolve(tm, .{ .id = "missing" }, &.{}, .{}));
    try testing.expectError(error.InvalidTriggerHour, resolve(tm, .{ .path = path }, &.{}, .{
        .triggers = &.{.{ .interval = "25:00" }},
        .context = &ctx,
    }));
    try testing.expectEqualStrings("25:00", ctx.trigger.invalid_time.value);
    const valid = (try resolve(tm, .{ .path = path }, &.{}, .{ .context = &ctx })).selected;
    try testing.expect(ctx.trigger == .none);
    try testing.expect(!valid.has_trigger);
    try testing.expectEqualStrings((try tm.loadTaskWithId(valid.id(), null)).id.fmt(), valid.id());
}
