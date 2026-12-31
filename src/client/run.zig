const std = @import("std");
const core = @import("ztask");
const data = core.data;
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const builtin = @import("builtin");
const parse = core.parse;
const task_types = core.task;

const submission = core.submission;
const temp_triggers = core.temp_triggers;

const ParseDiag = parse.ParseDiag;
const ParseError = parse.ParseError;
const Model = @import("tui/model.zig").Model;
const tui_input = @import("tui/input.zig");
const InputLoop = tui_input.InputLoop;
const RemoteAgent = core.RemoteAgent;
const TaskManager = core.TaskManager;
const LocalConsole = @import("LocalConsole.zig");
const GenericDiagnostics = core.diagnostics.GenericDiagnostics;
const human = @import("human.zig");
const editor = @import("editor.zig");

const EditResult = editor.EditResult;
const editTaskFile = editor.editTaskFile;
const stdinIsTty = editor.stdinIsTty;

pub const BASE_RUNNERS_N = 10;
pub const MAX_RUNNERS_N = 255;
const DEFAULT_TERM = "xterm-256color";

/// General context needed in the run functions
pub const RunCtx = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    env: *std.process.Environ.Map,
    data_dir: []const u8 = "",
};

pub const ConnectOptions = struct {
    addr: []const u8 = core.DEFAULT_ADDR,
    port: u16 = core.DEFAULT_PORT,
};

pub const TuiOptions = struct {
    listen: ConnectOptions = .{},
    runners_n: u8 = BASE_RUNNERS_N,
    verbose: bool = false,
    no_remote: bool = false,
};

pub fn runTui(ctx: RunCtx, options: TuiOptions) !void {
    const io = ctx.io;
    const gpa = ctx.gpa;

    const task_manager: *TaskManager =
        try .initWithOptions(io, gpa, options.runners_n, .{
            .data_dir = ctx.data_dir,
        });
    defer task_manager.deinit();
    try task_manager.startWithOptions(.{
        .listen_addr = options.listen.addr,
        .listen_port = options.listen.port,
        .verbose_events = options.verbose,
        .remote = !options.no_remote,
        .prefetch_runs = true,
    });

    const model = try Model.init(gpa, task_manager);
    defer model.deinit();

    // The app is recreated between task edits so the editor and its
    // prompts can use the terminal while the TUI is not active.
    var buffer: [1024]u8 = undefined;
    while (true) {
        {
            var app = try vxfw.App.init(io, gpa, ctx.env, &buffer);
            defer app.deinit();
            try app.run(model.widget(), .{});
        }

        const edit_task_id = model.takeEditRequest() orelse break;
        defer gpa.free(edit_task_id);
        try editTaskFromTui(ctx, model, edit_task_id);
    }
    try task_manager.stop();
}

/// Edit the file of the task requested by the TUI.
fn editTaskFromTui(
    ctx: RunCtx,
    model: *Model,
    task_id: []const u8,
) !void {
    const gpa = ctx.gpa;
    const io = ctx.io;

    const file_path = (try model.taskmanager.getTaskFilePath(task_id)) orelse {
        try model.setPendingInfo("Task {s} not found", .{task_id});
        return;
    };
    defer gpa.free(file_path);

    const res = editTaskFile(io, gpa, ctx.env, file_path, null, false) catch |err| {
        const desc: []const u8 = switch (err) {
            error.EditorNotFound => "no editor found (set $EDITOR or $VISUAL)",
            else => @errorName(err),
        };
        try model.setPendingInfo("Failed to edit task {s}: {s}", .{
            task_id, desc,
        });
        return;
    };
    switch (res) {
        .success => |s| {
            defer {
                gpa.free(s.id);
                gpa.free(s.name);
            }
            model.taskmanager.applyEditedTask(task_id, s.id, s.name) catch |err| {
                try model.setPendingInfo("Failed to save task {s}: {s}", .{
                    s.id, @errorName(err),
                });
                return;
            };
            try model.setPendingInfo("Saved task {s}", .{s.id});
        },
        .err => |err| {
            if (err.message) |msg| {
                defer gpa.free(msg);
                try model.setPendingInfo("{s}", .{msg});
            } else {
                try model.setPendingInfo(
                    "Invalid task file format: {s}",
                    .{@errorName(err.err)},
                );
            }
        },
    }
}

pub const AgentOptions = struct {
    name: []const u8,
    connect: ConnectOptions = .{},
    runners_n: u8 = BASE_RUNNERS_N,
    compression: task_types.SyncCompression = .none,
    /// Optional diagnostics for errors.
    diagnostics: ?*GenericDiagnostics = null,
};

/// Run the remote runner
pub fn runAgent(ctx: RunCtx, options: AgentOptions) !void {
    const io = ctx.io;
    const gpa = ctx.gpa;
    var stdout_buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buffer);

    const agent_data_dir = try data.DataStore.agentDataPath(gpa, ctx.data_dir);
    defer gpa.free(agent_data_dir);

    var agent_dir = data.openDir(io, agent_data_dir, .{ .create = true }) catch |err| {
        const diag = options.diagnostics orelse return err;
        return diag.failf(
            gpa,
            err,
            "Failed to create agent data directory '{s}': {s}",
            .{ agent_data_dir, @errorName(err) },
        );
    };
    agent_dir.close(io);

    var agent: *RemoteAgent = try .init(
        ctx.io,
        gpa,
        options.name,
        options.runners_n,
        &stdout.interface,
        agent_data_dir,
    );
    defer agent.deinit();
    agent.env = ctx.env;
    agent.requested_compression = options.compression;
    const address: std.Io.net.IpAddress = try .parseIp4(
        options.connect.addr,
        options.connect.port,
    );

    const Event = union(enum) {
        key_press: vaxis.Key,
        exit,
    };

    // Initialize event loop to handle input
    var input_loop = try InputLoop(Event).init(io, gpa, ctx.env);
    defer input_loop.deinit(gpa);

    const agentStart = struct {
        fn start(
            a: *RemoteAgent,
            addr: std.Io.net.IpAddress,
            input: *InputLoop(Event),
        ) void {
            defer input.postEvent(.exit) catch {};
            a.running.store(true, .seq_cst);
            a.connectUntil(addr);
            if (!a.running.load(.seq_cst)) return;
            a.run();
        }
    }.start;

    var agent_thread = try std.Thread.spawn(.{}, agentStart, .{
        agent,
        address,
        input_loop,
    });
    while (true) {
        const event = try input_loop.nextEvent();
        switch (event) {
            .key_press => |key| {
                if (key.matches('c', .{ .ctrl = true })) break;
            },
            .exit => break,
        }
    }

    agent.stop();
    agent_thread.join();
    if (agent.exit_error) |err| return err;
}

pub const RunOptions = struct {
    listen: ConnectOptions = .{},
    /// Tasks to run, selected by path or ID.
    tasks: []const TaskSelect = &.{},
    /// Triggers injected from the command line.
    triggers: []const TempTrigger = &.{},
    no_remote: bool = false,
    attach_job: ?core.AttachJob = null,
    retrigger: bool = false,
    verbose: bool = false,
    runners_n: u8 = BASE_RUNNERS_N,
    /// Optional diagnostics for errors.
    diagnostics: ?*GenericDiagnostics = null,
};

pub const TempTrigger = temp_triggers.TempTrigger;

const SelectedTask = submission.ResolvedTask;

/// Run one or more tasks either with paths or IDs.
///
/// The command exits on its own only when every task is without a trigger
/// and has finished.
pub fn runTask(ctx: RunCtx, options: RunOptions) !void {
    const gpa = ctx.gpa;
    const io = ctx.io;

    if (options.tasks.len == 0) return error.NoTaskFileGiven;
    const single = options.tasks.len == 1;

    // Keep repeated interrupts harmless until the terminal and manager
    // have both finished cleanup.
    const signals = try tui_input.Sig.init();
    defer signals.deinit();

    // The manager borrows the endpoint. Raw mode begins only at job_start.
    var console: LocalConsole = .{};
    var remote_attach = false;

    const task_manager: *TaskManager =
        try .initWithOptions(io, gpa, options.runners_n, .{
            .data_dir = ctx.data_dir,
        });
    defer task_manager.deinit();

    var filter: TaskManager.Event.Filter = .{};
    if (!options.verbose) filter.kinds.remove(.sync_progress);
    const events = try task_manager.subscribeEventsWithOptions(.{
        .filter = filter,
    });
    defer events.deinit();

    // Resolve all the selected tasks
    var selected: std.ArrayList(SelectedTask) =
        try .initCapacity(gpa, options.tasks.len);
    defer selected.deinit(gpa);

    var start_failed = false;
    var any_remote_jobs: bool = false;

    for (options.tasks) |select| {
        var context: submission.ErrorContext = .{};
        const result = submission.resolve(task_manager, select, selected.items, .{
            .triggers = options.triggers,
            .no_remote = options.no_remote,
            .attach_job = options.attach_job,
            .diagnostics = options.diagnostics,
            .context = &context,
        }) catch |cause| {
            const err = if (options.diagnostics) |d| switch (context.trigger) {
                .none => cause,
                .duplicate => d.failf(gpa, cause, "Task '{s}' already has the same trigger", .{context.task_name}),
                .invalid_time => |input| d.failf(
                    gpa,
                    cause,
                    "Invalid --{s} value '{s}' (expected hh:mm[:ss[.ms]])",
                    .{ @tagName(input.kind), input.value },
                ),
            } else cause;
            if (single) return switch (select) {
                .path => switch (err) {
                    error.ErrorOpenFile => error.ErrorOpenFilePath,
                    error.FileNotFound => error.TaskNotFoundPath,
                    else => err,
                },
                .id => if (err == error.TaskNotFound) error.TaskNotFoundId else err,
            };
            if (err == error.RemoteJobsWithNoRemote) {
                fmtWriteErr(io, "Task '{s}' has remote jobs but --no-remote was set\n", .{context.task_name}) catch {};
            } else {
                reportTaskError(io, select, options.diagnostics, err);
            }
            if (options.diagnostics) |d| d.deinit(gpa);
            start_failed = true;
            continue;
        };
        switch (result) {
            .duplicate => |name| if (options.verbose) {
                fmtWrite(io, "Task '{s}' is already selected\n", .{name}) catch {};
            },
            .selected => |task| {
                if (task.remote_attach) {
                    try LocalConsole.validate();
                    remote_attach = true;
                }
                if (task.has_remote_jobs) any_remote_jobs = true;
                selected.appendAssumeCapacity(task);
            },
        }
    }

    const Event = union(enum) {
        key_press: if (builtin.is_test) void else vaxis.Key,
        wake,
    };

    const WakeState = InputWake(InputLoop(Event));

    // Wake an event loop waiting for events.
    const wakeLoop = struct {
        fn f(ptr: *anyopaque) void {
            const state: *WakeState = @ptrCast(@alignCast(ptr));
            state.post();
        }
    }.f;

    var wake_state: WakeState = .{ .input = undefined };

    // Initialize event loop to handle input
    const input_loop: ?*InputLoop(Event) = blk: {
        if (!stdinIsTty(io) or builtin.is_test) break :blk null;
        if (options.attach_job != null) break :blk null;
        const input_loop = try InputLoop(Event).init(io, gpa, ctx.env);
        wake_state.input = input_loop;
        // Set a notification to drain the events
        events.setNotify(.{ .ptr = &wake_state, .callback = wakeLoop });
        break :blk input_loop;
    };
    defer if (input_loop) |il| il.deinit(gpa);
    defer events.setNotify(null);

    if (tui_input.Sig.interrupted()) return;

    // Start task runs
    try task_manager.startWithOptions(.{
        .listen_addr = options.listen.addr,
        .listen_port = options.listen.port,
        .remote = !options.no_remote and any_remote_jobs,
        .terminal = if (remote_attach)
            .init(&console, ctx.env.get("TERM") orelse DEFAULT_TERM)
        else
            null,
    });

    var starts = try submission.start(task_manager, selected.items, .{
        .attach_job = if (single) options.attach_job else null,
        .retrigger = options.retrigger,
        .verbose_events = options.verbose,
    });
    defer starts.deinit(gpa);
    for (starts.failed.items) |*failure| {
        if (single) {
            if (options.diagnostics) |d| std.mem.swap(GenericDiagnostics, d, &failure.diagnostics);
            return failure.err;
        }
        reportBeginTaskError(io, failure);
        start_failed = true;
    }
    const started = starts.started.items;

    var stdout_buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout.interface;

    var stderr_buffer: [256]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &stderr_buffer);
    var stream: RunEvents = .{
        .events = events,
        .out = out,
        .err_out = &stderr.interface,
        .selected = started,
        .verbose = options.verbose,
    };
    const interval: std.Io.Duration = .fromMilliseconds(50);
    const interrupt_interval: std.Io.Timeout = .{
        .duration = .{ .raw = interval, .clock = .awake },
    };

    while (!tui_input.Sig.interrupted()) {
        stream.warnIfReady(task_manager.terminalActive());
        // Completion never depends on delivery of run_finished.
        if (!starts.has_triggers and tasksInactive(task_manager, started)) break;

        if (input_loop) |l| {
            const event = l.nextEventTimeout(interrupt_interval) catch |err| switch (err) {
                error.Timeout => continue,
                else => break,
            };
            switch (event) {
                .key_press => |key| if (key.matches('c', .{ .ctrl = true })) break,
                .wake => {},
            }
            if (!wake_state.consume()) continue;
            // A coalesced wake may cover more than one batch.
            if (try stream.drain(null, false)) wake_state.post();
        } else if (stream.closed) {
            try std.Io.sleep(io, interval, .awake);
        } else {
            const first = events.receiveTimeout(interrupt_interval) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => break,
            };
            _ = try stream.drain(first, task_manager.terminalActive());
        }
        try out.flush();
    }

    // Stop any tasks that might be still running
    task_manager.stopAllTasks();
    task_manager.waitUntilIdle(.none) catch {};
    // Freeze the backlog after the last task settles, then drain it fully.
    events.close();
    while (try stream.drain(null, task_manager.terminalActive())) {}
    try out.flush();
    if (start_failed) return error.TaskStartFailed;
    return;
}

/// Handle a single task event and print the verbose status lines.
fn handleRunEvent(
    ev: TaskManager.Event,
    out: *std.Io.Writer,
    selected: []const SelectedTask,
    verbose: bool,
) !void {
    switch (ev) {
        .run_finished => |e| {
            if (!verbose) return;
            const sel = submission.find(selected, e.task_id) orelse return;
            try out.print(
                "{s:<12} task={s} status={s}\n",
                .{ "run_finished", sel.id.fmt(), @tagName(e.status) },
            );
        },
        .info => |e| {
            if (!verbose) return;
            const sel = submission.find(selected, e.task_id) orelse return;
            try out.print(
                "{s:<12} task={s} {s}\n",
                .{ "info", sel.id.fmt(), e.msg.get() },
            );
        },
        .err => |e| {
            if (!verbose and e.err != error.TerminalFailed) return;
            try out.print("{s:<12} scope={s} ({s})\n", .{
                "error",
                @tagName(e.scope),
                if (e.msg) |msg| msg.get() else @errorName(e.err),
            });
        },
        .sync_progress => |e| {
            if (!verbose) return;
            const sel = submission.find(selected, e.task_id) orelse return;
            var byte_buf: [32]u8 = undefined;
            var dur_buf: [16]u8 = undefined;
            try out.print(
                "{s:<12} task={s} dispatch={x} {s}/{s} {s}: {d} files, {s}, {s}\n",
                .{
                    if (e.leg == .artifacts) "artifacts" else "sync",
                    sel.id.fmt(),
                    e.dispatch_id,
                    @tagName(e.direction),
                    @tagName(e.mode),
                    @tagName(e.phase),
                    e.files_done,
                    human.bytes(&byte_buf, e.bytes_done),
                    human.duration(&dur_buf, e.duration_ms),
                },
            );
        },
        .wake => {},
    }
}

const RunEvents = struct {
    events: *TaskManager.EventHub.Subscriber,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,
    selected: []const SelectedTask,
    verbose: bool,
    closed: bool = false,
    warning: enum { none, pending, shown } = .none,

    const batch_size = 64;

    /// Take ownership of the optional blocking receive result. Return true
    /// when the budget was exhausted and another drain may be necessary.
    fn drain(self: *RunEvents, first: ?TaskManager.EventHub.ReceiveResult, attached: bool) !bool {
        var missed: u64 = 0;
        defer {
            if (missed != 0) {
                std.log.debug("CLI missed {d} task events", .{missed});
                if (self.verbose and self.warning == .none) self.warning = .pending;
            }
            self.warnIfReady(attached);
        }
        for (0..batch_size) |i| {
            const result = (if (i == 0 and first != null)
                first
            else
                self.events.tryReceive()) orelse return false;
            switch (result) {
                .delivery => |item| {
                    defer item.event.deinit(self.events.gpa);
                    try handleRunEvent(item.event, self.out, self.selected, self.verbose and !attached);
                },
                .lost => |count| missed +|= count,
                .closed => |reason| {
                    std.log.debug("CLI event subscription closed ({s})", .{@tagName(reason)});
                    self.closed = true;
                    return false;
                },
            }
        }
        return true;
    }

    fn warnIfReady(self: *RunEvents, attached: bool) void {
        if (attached or self.warning != .pending) return;
        self.warning = .shown;
        self.err_out.writeAll("warning: missed task events\n") catch return;
        self.err_out.flush() catch {};
    }
};

/// Check if all the started tasks are inactive.
fn tasksInactive(task_manager: *TaskManager, selected: []const SelectedTask) bool {
    for (selected) |*sel| {
        const active = task_manager.isTaskActive(sel.id.fmt()) catch continue;
        if (active) return false;
    }
    return true;
}

/// Report a task load error to stderr. Used when running multiple tasks.
fn reportTaskError(
    io: std.Io,
    select: TaskSelect,
    diagnostics: ?*GenericDiagnostics,
    err: anyerror,
) void {
    if (diagnostics) |d| if (d.message) |msg| {
        switch (select) {
            .path => |path| fmtWriteErr(
                io,
                "Task '{s}': {s}\n",
                .{ path, msg },
            ) catch {},
            .id => |id| fmtWriteErr(
                io,
                "Task with ID '{s}': {s}\n",
                .{ id, msg },
            ) catch {},
        }
        return;
    };
    switch (select) {
        .path => |path| switch (err) {
            error.ErrorOpenFile => fmtWriteErr(
                io,
                "Error opening file: '{s}'\n",
                .{path},
            ) catch {},
            error.FileNotFound => fmtWriteErr(
                io,
                "Task file not found: '{s}'\n",
                .{path},
            ) catch {},
            else => fmtWriteErr(
                io,
                "Failed to load task '{s}': {any}\n",
                .{ path, err },
            ) catch {},
        },
        .id => |id| switch (err) {
            error.TaskNotFound => fmtWriteErr(
                io,
                "Task not found with ID: '{s}'\n",
                .{id},
            ) catch {},
            else => fmtWriteErr(
                io,
                "Failed to load task with ID '{s}': {any}\n",
                .{ id, err },
            ) catch {},
        },
    }
}

/// Report a `beginTask` error to stderr. Used when running multiple tasks.
fn reportBeginTaskError(io: std.Io, failure: *const submission.StartFailure) void {
    if (failure.diagnostics.message) |msg| {
        fmtWriteErr(io, "Task '{s}': {s}\n", .{ failure.id.fmt(), msg }) catch {};
        return;
    }
    fmtWriteErr(io, "Failed to start task '{s}': {any}\n", .{
        failure.id.fmt(), failure.err,
    }) catch {};
}

pub const ListOptions = struct {
    pub const SortBy = enum { id, name, runs };
    pub const Order = enum { asc, desc };
    pub const Sort = struct { SortBy, Order };

    sort: []Sort = &.{},
};

/// List all the found tasks
pub fn listTasks(ctx: RunCtx, options: ListOptions) !void {
    const gpa = ctx.gpa;
    var datastore = try data.DataStore.init(ctx.io, gpa, .{
        .data_dir = ctx.data_dir,
        .load = .{ .tasks = true },
    });
    defer datastore.deinit(gpa);

    // List the runs of every task.
    var run_loader = datastore.tasks.iterator();
    while (run_loader.next()) |e| {
        try datastore.loadTaskRuns(gpa, e.key_ptr.*, .{ .limit = 0 });
    }

    try fmtWrite(
        ctx.io,
        "{s:<20}{s:<15}{s:<10}{s}\n\n",
        .{ "ID", "Name", "Runs", "Path" },
    );

    // Sort tasks
    for (options.sort) |sorter| {
        const sort_by: ListOptions.SortBy = sorter.@"0";
        const order = sorter.@"1";
        switch (sort_by) {
            .id => sortByFieldName(&datastore.tasks, "id", order),
            .name => sortByFieldName(&datastore.tasks, "name", order),
            .runs => sortByRuns(&datastore.tasks, &datastore, order),
        }
    }

    // Print all the tasks
    var it = datastore.tasks.iterator();
    while (it.next()) |e| {
        const meta = e.value_ptr.*;
        const task_id = e.key_ptr.*;
        try fmtWrite(
            ctx.io,
            "{s:<20}{s:<15}{d:<10}{s}\n",
            .{
                meta.id,
                meta.name[0..@min(meta.name.len, 15 - 1)],
                datastore.totalRuns(task_id),
                meta.file_path,
            },
        );
    }
}

/// Sort tasks by run amount
fn sortByRuns(
    tasks: *std.StringArrayHashMapUnmanaged(data.TaskMetadata),
    datastore: *const data.DataStore,
    order: ListOptions.Order,
) void {
    const Ctx = struct {
        values: []data.TaskMetadata,
        datastore: *const data.DataStore,
        sort_order: ListOptions.Order,

        pub fn lessThan(ctx: @This(), a_index: usize, b_index: usize) bool {
            const idx_order: struct { usize, usize } = switch (ctx.sort_order) {
                .asc => .{ a_index, b_index },
                .desc => .{ b_index, a_index },
            };
            const a = ctx.datastore.totalRuns(ctx.values[idx_order.@"0"].id);
            const b = ctx.datastore.totalRuns(ctx.values[idx_order.@"1"].id);
            return a < b;
        }
    };
    const sort_ctx: Ctx = .{
        .values = tasks.values(),
        .sort_order = order,
        .datastore = datastore,
    };
    tasks.sort(sort_ctx);
}

/// Sort the values of the array hashmap by the field in the `TaskMetadata`
fn sortByFieldName(
    tasks: *std.StringArrayHashMapUnmanaged(data.TaskMetadata),
    comptime field_name: []const u8,
    order: ListOptions.Order,
) void {
    const FieldType = @FieldType(data.TaskMetadata, field_name);

    const Ctx = struct {
        values: []data.TaskMetadata,
        sort_order: ListOptions.Order,

        pub fn lessThan(ctx: @This(), a_index: usize, b_index: usize) bool {
            const idx_order: struct { usize, usize } = switch (ctx.sort_order) {
                .asc => .{ a_index, b_index },
                .desc => .{ b_index, a_index },
            };
            const a = @field(ctx.values[idx_order.@"0"], field_name);
            const b = @field(ctx.values[idx_order.@"1"], field_name);
            return switch (@typeInfo(FieldType)) {
                .int, .float, .bool => a < b,
                .pointer => |p| std.mem.lessThan(p.child, a, b),
                else => |t| @panic("Sorting not implemented for type " ++ t),
            };
        }
    };
    const sort_ctx: Ctx = .{ .values = tasks.values(), .sort_order = order };
    tasks.sort(sort_ctx);
}

pub const AddOptions = struct {
    /// A task file path or a directory
    path: []const u8,
    /// Only when path is a directory
    recursive: bool = false,
    /// Skip failed tasks. Only if path is a directory.
    skip: bool = false,
    /// Optional diagnostics for errors.
    diagnostics: ?*GenericDiagnostics = null,
};

/// Add one task or a directory
pub fn addTasks(ctx: RunCtx, options: AddOptions) !void {
    const gpa = ctx.gpa;
    var datastore = try data.DataStore.init(ctx.io, gpa, .{
        .data_dir = ctx.data_dir,
        .load = .{ .tasks = true },
    });
    defer datastore.deinit(gpa);

    const old_task_count = datastore.tasks.count();

    const opts: data.DataStore.TaskAddOptions = .{
        .recursive = options.recursive,
        .diagnostics = options.diagnostics,
        .skip = options.skip,
    };

    const cwd = std.Io.Dir.cwd();
    const stat = try cwd.statFile(ctx.io, options.path, .{});
    switch (stat.kind) {
        .directory => try datastore.addTasksInDir(gpa, options.path, opts),
        .file => _ = try datastore.addTask(gpa, options.path, opts),
        else => return error.NotFileOrDir,
    }
    const added = datastore.tasks.count() - old_task_count;
    if (added == 0) return;
    try fmtWrite(ctx.io, "Added {d} tasks", .{added});
}

pub const TaskSelect = submission.TaskSelect;

pub const TaskOptions = struct {
    task: TaskSelect,
};

pub const DeleteOptions = TaskOptions;

/// Delete a task with the given path or ID
pub fn deleteTask(ctx: RunCtx, options: DeleteOptions) !void {
    const gpa = ctx.gpa;
    var datastore = try data.DataStore.init(ctx.io, gpa, .{
        .data_dir = ctx.data_dir,
        .load = .{ .tasks = true },
    });
    defer datastore.deinit(gpa);
    const id = blk: switch (options.task) {
        .path => |path| {
            const cwd = std.Io.Dir.cwd();
            const real_path = try cwd.realPathFileAlloc(ctx.io, path, gpa);
            defer gpa.free(real_path);
            const meta = datastore.findTaskMetaPath(real_path) orelse
                return error.TaskNotFound;
            break :blk meta.id;
        },
        .id => |id| break :blk id,
    };
    try datastore.deleteTask(gpa, id);
}

/// Initialize a project-local data directory in the current working directory.
pub fn initProjectDataDir(ctx: RunCtx) !void {
    const io = ctx.io;
    const gpa = ctx.gpa;
    const cwd = std.Io.Dir.cwd();
    const marker_path = data.PROJECT_MARKER_DIR;

    const wd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(wd);

    const exists: bool = blk: {
        cwd.access(io, marker_path, .{}) catch |err| switch (err) {
            error.FileNotFound => break :blk false,
            else => return err,
        };
        break :blk true;
    };
    if (exists) {
        const project_dir = try std.fs.path.join(gpa, &.{ wd, marker_path });
        defer gpa.free(project_dir);
        try fmtWrite(io, "Project already exists in {s}\n", .{project_dir});
        return;
    }

    try cwd.createDirPath(io, marker_path);
    try fmtWrite(io, "Initialized {s} in {s}\n", .{ marker_path, wd });
}

pub const CreateOptions = struct {
    edit: bool = false,
    editor: ?[]const u8 = null,
    name: []const u8,
    id: ?[]const u8 = null,
    /// Optional diagnostics for errors.
    diagnostics: ?*GenericDiagnostics = null,
};

/// Create a new task
pub fn createNewTask(ctx: RunCtx, options: CreateOptions) !void {
    const gpa = ctx.gpa;
    const io = ctx.io;
    const env = ctx.env;
    var datastore = try data.DataStore.init(io, gpa, .{
        .data_dir = ctx.data_dir,
        .load = .{ .tasks = true },
    });
    defer datastore.deinit(gpa);
    const new = try datastore.newTask(gpa, .{
        .name = options.name,
        .id = options.id,
        .diagnostics = options.diagnostics,
    });

    try fmtWrite(io, "Task '{s}' created at: {s}\n", .{ new.name, new.file_path });

    // Edit the just created task file
    if (options.edit) {
        const old_id = try gpa.dupe(u8, new.id);
        defer gpa.free(old_id);
        const res = try editTaskFile(io, gpa, env, new.file_path, options.editor, false);
        try applyEditResult(gpa, &datastore, old_id, res);
    }
}

/// Show the currently used data directory path and other environment info.
pub fn showEnv(ctx: RunCtx) !void {
    const gpa = ctx.gpa;
    var env = try data.DataStore.getEnv(gpa, ctx.env, ctx.data_dir);
    defer env.deinit(gpa);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try std.json.Stringify.value(env, .{ .whitespace = .indent_4 }, &out.writer);
    const bytes = try out.toOwnedSlice();
    defer gpa.free(bytes);
    try fmtWrite(ctx.io, "{s}\n", .{bytes});
}

/// Move a task file to a new directory
pub fn moveTask(
    ctx: RunCtx,
    from: []const u8,
    to: []const u8,
    options: data.DataStore.MoveTaskOptions,
) !void {
    const gpa = ctx.gpa;
    var datastore = try data.DataStore.init(ctx.io, gpa, .{
        .data_dir = ctx.data_dir,
        .load = .{ .tasks = true },
    });
    defer datastore.deinit(gpa);
    try datastore.moveTask(gpa, from, to, .{
        .repair = options.repair,
    });
}

/// Scan all tasks currently in the datastore and report issues through `sink`.
///
/// The `sink` must contain the following functions:
/// `onMissing(@This(), *const data.TaskMetadata) !void`
/// `onMismatch(
///     self: @This(),
///     meta: *const data.TaskMetadata,
///     new_id: []const u8,
///     new_name: []const u8,
///     id_change: bool,
///     name_change: bool,
/// ) !void`
fn scanTasks(gpa: std.mem.Allocator, store: *data.DataStore, sink: anytype) !void {
    var it = store.tasks.iterator();
    while (it.next()) |e| {
        const meta = e.value_ptr;
        if (!data.fileExists(store.io, meta.file_path)) {
            try sink.onMissing(meta);
            continue;
        }

        const parsed = data.loadTaskFile(store.io, gpa, meta.file_path, null) catch |err| {
            try fmtWrite(
                store.io,
                "Failed to parse task file '{s}' ({s})\n",
                .{ meta.file_path, @errorName(err) },
            );
            continue;
        };
        defer parsed.deinit(gpa);

        const new_id = parsed.id.fmt();
        const new_name = parsed.name;
        const id_change = !std.mem.eql(u8, meta.id, new_id);
        const name_change = !std.mem.eql(u8, meta.name, new_name);
        if (!id_change and !name_change) continue;

        try sink.onMismatch(meta, new_id, new_name, id_change, name_change);
    }
}

/// Check if the two tasks point to the same task file.
/// If yes, merge the data between them.
fn tryMerge(
    gpa: std.mem.Allocator,
    store: *data.DataStore,
    old_id: []const u8,
    desired_id: []const u8,
    desired_name: []const u8,
) !bool {
    const old_meta = store.tasks.get(old_id) orelse return false;
    const desired_meta = store.tasks.get(desired_id) orelse return false;
    if (!std.mem.eql(u8, old_meta.file_path, desired_meta.file_path)) return false;

    // Two tasks with different IDs have the same task file.
    try store.mergeTaskRuns(gpa, old_id, desired_id);
    store.deleteTask(gpa, old_id) catch |err| switch (err) {
        error.TaskNotFound => {},
        else => return err,
    };

    // Try to delete the duplicate data dir.
    blk: {
        const dir = store.taskDataPath(gpa, old_id) catch break :blk;
        defer gpa.free(dir);
        std.Io.Dir.cwd().deleteTree(store.io, dir) catch {};
    }

    if (!std.mem.eql(u8, desired_meta.name, desired_name)) {
        _ = try store.applyEditedTaskMeta(gpa, desired_id, desired_id, desired_name);
    }
    return true;
}

const SyncSinkDry = struct {
    io: std.Io,

    pub fn onMissing(self: @This(), meta: *const data.TaskMetadata) !void {
        try fmtWrite(self.io, "Would delete {s}\n", .{meta.id});
    }

    pub fn onMismatch(
        self: @This(),
        meta: *const data.TaskMetadata,
        new_id: []const u8,
        new_name: []const u8,
        id_change: bool,
        name_change: bool,
    ) !void {
        if (id_change and name_change) {
            try fmtWrite(
                self.io,
                "Would update {s} -> {s} (name: '{s}' -> '{s}')\n",
                .{ meta.id, new_id, meta.name, new_name },
            );
        } else if (id_change) {
            try fmtWrite(self.io, "Would update ID: {s} -> {s}\n", .{ meta.id, new_id });
        } else {
            try fmtWrite(
                self.io,
                "Would update {s} name: '{s}' -> '{s}'\n",
                .{ meta.id, meta.name, new_name },
            );
        }
    }
};

const SyncSinkCollect = struct {
    gpa: std.mem.Allocator,
    to_delete: *std.ArrayList([]u8),
    actions: *std.ArrayList(SyncAction),

    pub fn onMissing(self: @This(), meta: *const data.TaskMetadata) !void {
        try self.to_delete.append(self.gpa, try self.gpa.dupe(u8, meta.id));
    }

    pub fn onMismatch(
        self: @This(),
        meta: *const data.TaskMetadata,
        new_id: []const u8,
        new_name: []const u8,
        _: bool,
        _: bool,
    ) !void {
        try self.actions.append(self.gpa, .{
            .old_id = try self.gpa.dupe(u8, meta.id),
            .new_id = try self.gpa.dupe(u8, new_id),
            .new_name = try self.gpa.dupe(u8, new_name),
        });
    }
};

const SyncAction = struct {
    old_id: []u8,
    new_id: []u8,
    new_name: []u8,
};

/// Sync all the tasks.
///
/// Delete missing tasks and handle task ID and name changes.
pub fn syncTasks(ctx: RunCtx, dry_run: bool) !void {
    const io = ctx.io;
    const gpa = ctx.gpa;
    var datastore = try data.DataStore.init(io, gpa, .{
        .data_dir = ctx.data_dir,
        .load = .{ .tasks = true },
    });
    defer datastore.deinit(gpa);

    if (dry_run) {
        try scanTasks(gpa, &datastore, SyncSinkDry{ .io = ctx.io });
        return;
    }

    var to_delete = try std.ArrayList([]u8).initCapacity(gpa, 16);
    defer {
        for (to_delete.items) |id| gpa.free(id);
        to_delete.deinit(gpa);
    }

    var actions = try std.ArrayList(SyncAction).initCapacity(gpa, 16);
    defer {
        for (actions.items) |a| {
            gpa.free(a.old_id);
            gpa.free(a.new_id);
            gpa.free(a.new_name);
        }
        actions.deinit(gpa);
    }

    // Collect all the sync actions
    try scanTasks(gpa, &datastore, SyncSinkCollect{
        .gpa = gpa,
        .to_delete = &to_delete,
        .actions = &actions,
    });

    // Delete missing tasks
    for (to_delete.items) |id| {
        try fmtWrite(ctx.io, "Deleted {s}\n", .{id});
        datastore.deleteTask(gpa, id) catch |err|
            try fmtWrite(ctx.io, "Failed deleting {s}: {s}\n", .{ id, @errorName(err) });
    }

    if (actions.items.len == 0) return;

    // Sync tasks with mismatched YAML id/name
    var old_id_index = std.StringHashMapUnmanaged(usize){};
    defer old_id_index.deinit(gpa);
    for (actions.items, 0..) |a, idx| try old_id_index.put(gpa, a.old_id, idx);

    var processed_actions = try gpa.alloc(bool, actions.items.len);
    defer gpa.free(processed_actions);
    @memset(processed_actions, false);

    var remaining_actions: usize = actions.items.len;
    var last_remaining_n: usize = 0;
    while (remaining_actions > 0 and last_remaining_n != remaining_actions) {
        last_remaining_n = remaining_actions;
        for (actions.items, 0..) |a, i| {
            if (processed_actions[i]) continue;

            // If the desired ID is going to change, try to handle that first
            // (A -> B) (B -> C)
            if (old_id_index.get(a.new_id)) |dep_idx| {
                if (dep_idx != i and !processed_actions[dep_idx]) continue;
            }

            const updated = datastore.applyEditedTaskMeta(
                gpa,
                a.old_id,
                a.new_id,
                a.new_name,
            ) catch |err| switch (err) {
                error.TaskExists => {
                    if (try tryMerge(gpa, &datastore, a.old_id, a.new_id, a.new_name)) {
                        try fmtWrite(
                            ctx.io,
                            "Resolved duplicate task by merging {s} -> {s}\n",
                            .{ a.old_id, a.new_id },
                        );
                        processed_actions[i] = true;
                        remaining_actions -= 1;
                    }
                    continue; // Maybe another action will free the ID
                },
                error.TaskNotFound => {
                    try fmtWrite(ctx.io, "Skipped syncing for {s}: Task not found\n", .{a.old_id});
                    processed_actions[i] = true;
                    remaining_actions -= 1;
                    continue;
                },
                else => {
                    try fmtWrite(
                        ctx.io,
                        "Failed to sync ID {s} -> {s}: {s}\n",
                        .{ a.old_id, a.new_id, @errorName(err) },
                    );
                    processed_actions[i] = true;
                    remaining_actions -= 1;
                    continue;
                },
            };

            if (std.mem.eql(u8, a.old_id, updated.id))
                try fmtWrite(ctx.io, "Updated name for {s}: '{s}'\n", .{ updated.id, a.new_name })
            else
                try fmtWrite(ctx.io, "Synced ID change {s} -> {s}\n", .{ a.old_id, updated.id });
            processed_actions[i] = true;
            remaining_actions -= 1;
        }
    }

    // Report the unresolved actions
    if (remaining_actions > 0) {
        for (actions.items, 0..) |a, i| {
            if (processed_actions[i]) continue;
            try fmtWrite(
                ctx.io,
                "Unresolved ID conflict: {s} -> {s}\n",
                .{ a.old_id, a.new_id },
            );
        }
        return error.UnresolvedConflict;
    }
}

pub const EditOptions = struct {
    task_options: TaskOptions,
    editor: ?[]const u8 = null,
    /// Reuse a saved edit buffer from a previous failed edit.
    continue_failed: bool = false,
};

/// Edit the YAML file of the task
pub fn editTask(ctx: RunCtx, options: EditOptions) !void {
    const gpa = ctx.gpa;
    var datastore = try data.DataStore.init(ctx.io, gpa, .{
        .data_dir = ctx.data_dir,
        .load = .{ .tasks = true },
    });
    defer datastore.deinit(gpa);
    const cwd = std.Io.Dir.cwd();

    const id = blk: switch (options.task_options.task) {
        .path => |path| {
            const real_path = try cwd.realPathFileAlloc(ctx.io, path, gpa);
            defer gpa.free(real_path);
            const meta = datastore.findTaskMetaPath(real_path) orelse
                return error.TaskNotFound;
            break :blk meta.id;
        },
        .id => |id| break :blk id,
    };

    const meta = datastore.tasks.get(id) orelse
        return error.TaskNotFound;

    const old_id = try gpa.dupe(u8, meta.id);
    defer gpa.free(old_id);

    const res = try editTaskFile(
        ctx.io,
        gpa,
        ctx.env,
        meta.file_path,
        options.editor,
        options.continue_failed,
    );
    try applyEditResult(gpa, &datastore, old_id, res);
}

fn applyEditResult(
    gpa: std.mem.Allocator,
    datastore: *data.DataStore,
    old_id: []const u8,
    res: EditResult,
) !void {
    switch (res) {
        .success => |s| {
            defer {
                gpa.free(s.id);
                gpa.free(s.name);
            }
            const updated = try datastore.applyEditedTaskMeta(gpa, old_id, s.id, s.name);
            try fmtWrite(
                datastore.io,
                "File saved: {s} (id: {s})\n",
                .{ updated.file_path, updated.id },
            );
        },
        .err => |err| {
            if (err.message) |msg| {
                defer gpa.free(msg);
                try fmtWrite(datastore.io, "{s}\n", .{msg});
                return;
            }
            try fmtWrite(
                datastore.io,
                "Invalid task file format: {s}\n",
                .{@errorName(err.err)},
            );
        },
    }
}

/// Write to stdout with format.
pub fn fmtWrite(io: std.Io, comptime fmt: []const u8, args: anytype) !void {
    return fmtWriteFile(io, std.Io.File.stdout(), fmt, args);
}

/// Write all the data to stdout.
pub fn write(io: std.Io, bytes: []const u8) !void {
    return fmtWrite(io, "{s}", .{bytes});
}

/// Write to stderr with format.
pub fn fmtWriteErr(io: std.Io, comptime fmt: []const u8, args: anytype) !void {
    return fmtWriteFile(io, std.Io.File.stderr(), fmt, args);
}

/// Write all the data to stderr.
pub fn writeErr(io: std.Io, bytes: []const u8) !void {
    return fmtWriteErr(io, "{s}", .{bytes});
}

pub fn fmtWriteFile(
    io: std.Io,
    file: std.Io.File,
    comptime fmt: []const u8,
    args: anytype,
) !void {
    if (builtin.is_test) return;
    var buffer: [1024]u8 = undefined;
    var writer = file.writer(io, &buffer);
    const out = &writer.interface;
    try out.print(fmt, args);
    try out.flush();
}

/// Check if the error is in the given error set.
pub fn inErrorSet(err: anyerror, comptime E: type) bool {
    if (@typeInfo(E).error_set.error_names) |err_set| for (err_set) |err_name| {
        if (std.mem.eql(u8, @errorName(err), err_name)) return true;
    };
    return false;
}

test {
    _ = Model;
    _ = LocalConsole;
    _ = human;
}

const TestEnv = core.testing.TestEnv;

const expect = std.testing.expect;
const expectError = std.testing.expectError;

fn overwriteTaskFile(io: std.Io, abs_path: []const u8, name: []const u8, id: ?[]const u8) !void {
    var file = try std.Io.Dir.createFileAbsolute(io, abs_path, .{ .truncate = true });
    defer file.close(io);
    var buf: [256]u8 = undefined;
    const content = if (id) |new_id|
        try std.fmt.bufPrint(&buf, "name: {s}\nid: \"{s}\"\n", .{ name, new_id })
    else
        try std.fmt.bufPrint(&buf, "name: {s}\n", .{name});
    var writer = file.writer(io, &.{});
    try writer.interface.writeAll(content);
    try writer.flush();
}

test "sync_tasks_id_change" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var env: TestEnv = try .init();
    defer env.deinit();

    var store = try data.DataStore.init(io, gpa, .{ .data_dir = env.data_dir });
    defer store.deinit(gpa);

    const a_meta = try store.newTask(gpa, .{ .name = "task-a", .id = "a" });
    const b_meta = try store.newTask(gpa, .{ .name = "task-b", .id = "b" });

    try overwriteTaskFile(io, a_meta.file_path, "task-a-new", "a-new");
    try overwriteTaskFile(io, b_meta.file_path, "task-b-new", null);

    try syncTasks(
        .{ .io = io, .gpa = gpa, .env = &env.env, .data_dir = env.data_dir },
        false,
    );

    var repaired = try data.DataStore.init(io, gpa, .{
        .data_dir = env.data_dir,
        .load = .{ .tasks = true },
    });
    defer repaired.deinit(gpa);

    const id_b = task_types.Id.fromPath(b_meta.file_path);

    try expect(
        repaired.tasks.get("a") == null and repaired.tasks.get("a-new") != null,
    );
    try expect(
        repaired.tasks.get("b") == null and repaired.tasks.get(id_b.fmt()) != null,
    );

    const meta_a_new = repaired.tasks.get("a-new") orelse unreachable;
    const meta_b_new = repaired.tasks.get(id_b.fmt()) orelse unreachable;
    try expect(std.mem.eql(u8, meta_a_new.name, "task-a-new"));
    try expect(std.mem.eql(u8, meta_b_new.name, "task-b-new"));

    // Check that the metafile paths have moved
    const old_meta_path_a = try repaired.taskMetaPath(gpa, "a");
    defer gpa.free(old_meta_path_a);
    const new_meta_path_a = try repaired.taskMetaPath(gpa, meta_a_new.id);
    defer gpa.free(new_meta_path_a);

    const old_meta_path_b = try repaired.taskMetaPath(gpa, "b");
    defer gpa.free(old_meta_path_b);
    const new_meta_path_b = try repaired.taskMetaPath(gpa, meta_b_new.id);
    defer gpa.free(new_meta_path_b);

    try expect(!(data.fileExists(io, old_meta_path_a)));
    try expect(data.fileExists(io, new_meta_path_a));
    try expect(!(data.fileExists(io, old_meta_path_b)));
    try expect(data.fileExists(io, new_meta_path_b));
}

test "sync_dedup_same_task_file_path" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var env: TestEnv = try .init();
    defer env.deinit();
    const cwd = env.dir;

    var store = try data.DataStore.init(io, gpa, .{
        .data_dir = env.data_dir,
        .load = .{ .tasks = true },
    });
    defer store.deinit(gpa);

    const tasks_dir = try store.tasksPath(gpa);
    defer gpa.free(tasks_dir);

    // Create task file and add the task
    const task_path = try std.fs.path.join(gpa, &.{ tasks_dir, "python.yml" });
    defer gpa.free(task_path);
    const task_id = "task-a-id";
    try env.writeFile(task_path, "name: taskA\nid: " ++ task_id ++ "\n");
    const real_task_path = try cwd.realPathFileAlloc(io, task_path, gpa);
    defer gpa.free(real_task_path);
    _ = try store.addTask(gpa, task_path, .{});
    try std.testing.expect(store.getTaskMetadata(task_id) != null);

    // Create a duplicate meta dir with a different id but the same file_path.
    const dup_id = "duplicate-task-id";
    const dup_task_dir = try store.taskDataPath(gpa, dup_id);
    defer gpa.free(dup_task_dir);
    try cwd.createDirPath(io, dup_task_dir);
    const dup_meta_path = try store.taskMetaPath(gpa, dup_id);
    defer gpa.free(dup_meta_path);
    try env.writeJson(dup_meta_path, data.TaskMetadata{
        .id = dup_id,
        .file_path = real_task_path,
        .name = "taskB",
    });

    // Add run 1 for the real task.
    const run1_dir = try std.fs.path.join(
        gpa,
        &.{ env.data_dir, "data", task_id, "runs", "1" },
    );
    defer gpa.free(run1_dir);
    try cwd.createDirPath(io, run1_dir);
    const run1_meta_path = try std.fs.path.join(gpa, &.{ run1_dir, "meta.json" });
    defer gpa.free(run1_meta_path);
    try env.writeJson(run1_meta_path, data.TaskRunMetadata{
        .task_id = task_id,
        .run_id = 1,
        .start_time = 0,
        .end_time = 1,
        .status = .success,
        .jobs_total = 0,
        .jobs_completed = 0,
    });

    // Add run 1 for duplicate id (will need to be moved to avoid collision).
    const dup_run1_dir = try std.fs.path.join(
        gpa,
        &.{ env.data_dir, "data", dup_id, "runs", "1" },
    );
    defer gpa.free(dup_run1_dir);
    try cwd.createDirPath(io, dup_run1_dir);
    const dup_run1_meta_path = try std.fs.path.join(gpa, &.{
        dup_run1_dir,
        "meta.json",
    });
    defer gpa.free(dup_run1_meta_path);
    try env.writeJson(dup_run1_meta_path, data.TaskRunMetadata{
        .task_id = dup_id,
        .run_id = 1,
        .start_time = 2,
        .end_time = 3,
        .status = .failed,
        .jobs_total = 0,
        .jobs_completed = 0,
    });

    // Set wrong run counter for the real task
    const counter_path = try std.fs.path.join(
        gpa,
        &.{ env.data_dir, "data", task_id, "run_counter" },
    );
    defer gpa.free(counter_path);
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, 1, .little);
    try env.writeFile(counter_path, buf[0..]);

    // Run sync
    try syncTasks(.{
        .io = io,
        .gpa = gpa,
        .env = &env.env,
        .data_dir = env.data_dir,
    }, false);
    var repaired = try data.DataStore.init(io, gpa, .{
        .data_dir = env.data_dir,
        .load = .{ .tasks = true, .runs = true },
    });
    defer repaired.deinit(gpa);

    // Duplicate was removed
    try std.testing.expect(repaired.getTaskMetadata(dup_id) == null);
    try std.testing.expect(repaired.getTaskMetadata(task_id) != null);

    const runs = try repaired.getTaskRuns(gpa, task_id);
    try std.testing.expect(runs.runs.count() == 2);
    try std.testing.expect(runs.runs.get(1) != null);
    try std.testing.expect(runs.runs.get(2) != null);

    const next = try repaired.nextRunId(gpa, task_id);
    try std.testing.expect(next >= 3);
}
/// Count the runs recorded on disk for the task.
fn taskRunCount(env: *const TestEnv, id: []const u8) !usize {
    var datastore = try env.initDataStore(.{});
    defer datastore.deinit(env.gpa);
    try datastore.loadTaskRuns(env.gpa, id, .{ .limit = 0 });
    return datastore.totalRuns(id);
}

test "run_multiple_tasks" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var env: TestEnv = try .init();
    defer env.deinit();

    const path1 = try env.createTaskFile("task1.yml",
        \\ name: task1
        \\ id: 101
    );
    defer gpa.free(path1);
    const path2 = try env.createTaskFile("task2.yml",
        \\ name: task2
        \\ id: 102
    );
    defer gpa.free(path2);
    const path3 = try env.createTaskFile("task3.yml",
        \\ name: task3
        \\ id: 103
    );
    defer gpa.free(path3);

    const run_ctx: RunCtx = .{
        .io = io,
        .gpa = gpa,
        .env = &env.env,
        .data_dir = env.data_dir,
    };

    // Single task
    try runTask(run_ctx, .{
        .tasks = &.{.{ .path = path3 }},
    });
    try expect(try taskRunCount(&env, "103") == 1);

    // Multiple tasks run and the same task selected twice runs only once
    try runTask(run_ctx, .{
        .tasks = &.{ .{ .path = path1 }, .{ .path = path1 }, .{ .path = path2 } },
    });

    try expect(try taskRunCount(&env, "101") == 1);
    try expect(try taskRunCount(&env, "102") == 1);
}

test "run_task_failures" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var env: TestEnv = try .init();
    defer env.deinit();

    const path1 = try env.createTaskFile("task1.yml",
        \\ name: task1
        \\ id: 101
    );
    defer gpa.free(path1);
    const missing_path = try std.fs.path.join(gpa, &.{ env.path, "missing.yml" });
    defer gpa.free(missing_path);

    const run_ctx: RunCtx = .{
        .io = io,
        .gpa = gpa,
        .env = &env.env,
        .data_dir = env.data_dir,
    };

    // The valid task is run even when another task fails to load
    try expectError(error.TaskStartFailed, runTask(run_ctx, .{
        .tasks = &.{ .{ .path = missing_path }, .{ .path = path1 } },
    }));
    try expect(try taskRunCount(&env, "101") == 1);

    // All tasks failing to load does not start the event loop
    try expectError(error.TaskStartFailed, runTask(run_ctx, .{
        .tasks = &.{ .{ .path = missing_path }, .{ .path = missing_path } },
    }));

    // A single missing task keeps the mapped error
    try expectError(error.TaskNotFoundPath, runTask(run_ctx, .{
        .tasks = &.{.{ .path = missing_path }},
    }));
}

test "run_waits_for_triggered_task" {
    if (builtin.os.tag != .linux) return;

    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var env: TestEnv = try .init();
    defer env.deinit();

    const path1 = try env.createTaskFile("task1.yml",
        \\ name: task1
        \\ id: 101
    );
    defer gpa.free(path1);
    const path2 = try env.createTaskFile("task2.yml",
        \\ name: task2
        \\ id: 102
        \\ on:
        \\   interval: "00:00:30"
        \\ jobs:
        \\   noop:
        \\     steps:
        \\       - command: "true"
    );
    defer gpa.free(path2);

    const run_ctx: RunCtx = .{
        .io = io,
        .gpa = gpa,
        .env = &env.env,
        .data_dir = env.data_dir,
    };

    const Runner = struct {
        err: ?anyerror = null,
        done: std.atomic.Value(bool) = .init(false),

        fn exec(self: *@This(), ctx: RunCtx, options: RunOptions) void {
            runTask(ctx, options) catch |err| {
                self.err = err;
            };
            self.done.store(true, .seq_cst);
        }
    };
    var runner: Runner = .{};
    const start = std.Io.Clock.Timestamp.now(io, .real);
    const run_opts: RunOptions = .{
        .tasks = &.{ .{ .path = path1 }, .{ .path = path2 } },
    };
    const thread = try std.Thread.spawn(.{}, Runner.exec, .{
        &runner, run_ctx, run_opts,
    });

    // Give the command time to run the tasks. It must still be waiting.
    std.Io.sleep(io, .fromNanoseconds(300 * std.time.ns_per_ms), .awake) catch {};
    try std.posix.raise(std.posix.SIG.INT);
    thread.join();

    // The command did not exit before the interrupt
    const elapsed_ms = start.durationTo(.now(io, .real)).raw.toMilliseconds();
    try expect(elapsed_ms >= 250);
    try expect(runner.err == null);
    try expect(try taskRunCount(&env, "101") == 1);
}

test "run_keepalive_failed_triggered_task" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var env: TestEnv = try .init();
    defer env.deinit();

    const path1 = try env.createTaskFile("task1.yml",
        \\ name: task1
        \\ id: 209
    );
    defer gpa.free(path1);
    const path2 = try env.createTaskFile("task2.yml",
        \\ name: task2
        \\ id: 210
        \\ on:
        \\   watch: "path/does/not/exist"
        \\ jobs:
        \\   noop:
        \\     steps: []
    );
    defer gpa.free(path2);

    const run_ctx: RunCtx = .{
        .io = io,
        .gpa = gpa,
        .env = &env.env,
        .data_dir = env.data_dir,
    };

    try expectError(error.TaskStartFailed, runTask(run_ctx, .{
        .tasks = &.{ .{ .path = path1 }, .{ .path = path2 } },
    }));
    // The valid task without a trigger ran to completion
    try expect(try taskRunCount(&env, "209") == 1);
}

/// Coalesce wakeups without waiting for input queue space.
fn InputWake(comptime Input: type) type {
    return struct {
        input: *Input,
        pending: std.atomic.Value(bool) = .init(false),

        fn post(self: *@This()) void {
            if (self.pending.swap(true, .acq_rel)) return;
            _ = self.input.tryPostEvent(.wake) catch {
                self.pending.store(false, .release);
            };
        }

        fn consume(self: *@This()) bool {
            return self.pending.swap(false, .acq_rel);
        }
    };
}

test "full input queue preserves a pending wake and rearms after input" {
    const Input = struct {
        attempts: usize = 0,

        fn tryPostEvent(self: *@This(), _: enum { wake }) !bool {
            self.attempts += 1;
            return self.attempts > 1;
        }
    };
    var input: Input = .{};
    var wake: InputWake(Input) = .{ .input = &input };
    wake.post();
    wake.post();
    try std.testing.expectEqual(1, input.attempts);
    try std.testing.expect(wake.consume());
    try std.testing.expect(!wake.consume());
    wake.post();
    try std.testing.expectEqual(2, input.attempts);
    try std.testing.expect(wake.consume());
}
