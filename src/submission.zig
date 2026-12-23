//! Resolve a batch before manager startup, then start the selected tasks.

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
    /// Absolute caller directory for relative task files, YAML cwd and temporary watches.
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
    id: Id,
    has_trigger: bool,
    has_remote_jobs: bool,
    remote_attach: bool,
};

pub fn find(tasks: []const ResolvedTask, task_id: u64) ?*const ResolvedTask {
    for (tasks) |*task| {
        if (task.id.value == task_id) return task;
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
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const caller = options.cwd orelse blk: {
        const n = std.Io.Dir.cwd().realPathFile(tm.io, ".", &buf) catch return error.CwdUnavailable;
        break :blk buf[0..n];
    };
    const load_options: manager.TaskManager.LoadOptions = .{
        .caller_cwd = caller,
        .diagnostics = options.diagnostics,
    };
    const task = switch (select) {
        .id => |id| try tm.loadTaskWithId(id, load_options),
        .path => |path| try tm.loadOrCreateWithPath(path, load_options),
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
        .cwd = caller,
        .diagnostic = if (options.context) |ctx| &ctx.trigger else null,
    });

    return .{ .selected = .{
        .id = task.id,
        .has_trigger = task.hasTriggers(),
        .has_remote_jobs = has_remote_jobs,
        .remote_attach = if (attached) |job| job.run_on == .remote else false,
    } };
}

pub const StartOptions = struct {
    attach_job: ?manager.AttachJob = null,
    retrigger: bool = false,
    verbose_events: bool = false,
};

pub const StartFailure = struct {
    id: Id,
    err: anyerror,
    diagnostics: GenericDiagnostics,
};

pub const StartResult = struct {
    started: std.ArrayList(ResolvedTask) = .empty,
    failed: std.ArrayList(StartFailure) = .empty,
    has_triggers: bool = false,

    /// Release the result and all diagnostics with the manager's allocator.
    pub fn deinit(self: *StartResult, gpa: std.mem.Allocator) void {
        for (self.failed.items) |*failure| failure.diagnostics.deinit(gpa);
        self.failed.deinit(gpa);
        self.started.deinit(gpa);
    }
};

/// Start a resolved batch on a running manager. Each task is attempted once
/// in order. A successful start includes tasks waiting for their first trigger.
pub fn start(
    tm: *manager.TaskManager,
    tasks: []const ResolvedTask,
    options: StartOptions,
) !StartResult {
    if (options.attach_job != null and tasks.len != 1) return error.AttachRequiresSingleTask;

    var result: StartResult = .{};
    errdefer result.deinit(tm.gpa);
    try result.started.ensureTotalCapacity(tm.gpa, tasks.len);
    try result.failed.ensureTotalCapacity(tm.gpa, tasks.len);

    for (tasks) |*task| {
        var diagnostics: GenericDiagnostics = .{};
        tm.beginTask(task.id.fmt(), .{
            .attach_job = options.attach_job,
            .retrigger = options.retrigger,
            .verbose_events = options.verbose_events,
            .diagnostics = &diagnostics,
        }) catch |err| {
            result.failed.appendAssumeCapacity(.{
                .id = task.id,
                .err = err,
                .diagnostics = diagnostics,
            });
            continue;
        };
        result.started.appendAssumeCapacity(task.*);
        if (task.has_trigger) result.has_triggers = true;
    }
    return result;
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

    try testing.expectError(error.InvalidCallerCwd, tm.loadOrCreateWithPath(path, .{ .caller_cwd = "." }));
    const options: Options = .{ .cwd = env.path, .triggers = &.{.{ .watch = "." }} };
    const first = (try resolve(tm, .{ .path = "local.yml" }, &.{}, options)).selected;
    try testing.expectEqualStrings("local-task", first.id.fmt());
    try testing.expectError(error.InvalidCallerCwd, tm.loadTaskWithId(first.id.fmt(), .{ .caller_cwd = "." }));
    try testing.expect(first.has_trigger and !first.has_remote_jobs);
    const duplicate = try resolve(tm, .{ .id = first.id.fmt() }, &.{first}, options);
    try testing.expectEqualStrings("Local", duplicate.duplicate);
    const task = try tm.loadTaskWithId(first.id.fmt(), .{});
    try testing.expect(task.cwd == null);
    try testing.expectEqualStrings(env.path, task.workingDir().?);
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
    try testing.expectEqualStrings((try tm.loadTaskWithId(valid.id.fmt(), .{})).id.fmt(), valid.id.fmt());
}

test "local job runs in the caller's relative YAML cwd" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var env = try TestEnv.init();
    defer env.deinit();
    try env.dir.createDirPath(env.io, "work");
    const path = try env.createTaskFile("job.yml",
        \\name: Local
        \\id: job
        \\cwd: work
        \\jobs:
        \\  run:
        \\    steps:
        \\      - command: "touch caller-cwd-marker"
    );
    defer env.gpa.free(path);
    const tm = try manager.TaskManager.initWithOptions(env.io, env.gpa, 1, .{ .data_dir = env.data_dir });
    defer tm.deinit();
    _ = try resolve(tm, .{ .path = "job.yml" }, &.{}, .{ .cwd = env.path });
    try tm.startWithOptions(.{ .remote = false });
    try tm.beginTask("job", .{});
    try tm.waitUntilIdle(.{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    _ = try env.dir.statFile(env.io, "work/caller-cwd-marker", .{});
}

test "absolute YAML cwd stays independent of the caller" {
    var env = try TestEnv.init();
    defer env.deinit();
    try env.dir.createDirPath(env.io, "caller");
    const caller = try env.dir.realPathFileAlloc(env.io, "caller", env.gpa);
    defer env.gpa.free(caller);
    const yaml = try std.fmt.allocPrint(env.gpa, "name: Absolute\ncwd: '{s}'\n", .{env.path});
    defer env.gpa.free(yaml);
    const path = try env.createTaskFile("absolute.yml", yaml);
    defer env.gpa.free(path);
    const tm = try manager.TaskManager.initWithOptions(env.io, env.gpa, 1, .{ .data_dir = env.data_dir });
    defer tm.deinit();
    const task = try tm.loadOrCreateWithPath(path, .{ .caller_cwd = caller });
    try testing.expectEqualStrings(env.path, task.cwd.?);
    try testing.expectEqualStrings(env.path, task.workingDir().?);
}
