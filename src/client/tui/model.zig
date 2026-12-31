const std = @import("std");
const core = @import("ztask");
const data = core.data;
const date = core.date;
const task_types = core.task;
const human = @import("../human.zig");
const snap = core.snapshot;
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const Widget = vxfw.Widget;
const AllocError = std.mem.Allocator.Error;
const UiSnapshot = @import("snapshot.zig").UiSnapshot;
const GenericDiagnostics = core.diagnostics.GenericDiagnostics;

const log = std.log.scoped(.tui);

const UPDATE_TICK_MS = 300;
/// Time of how long the info text stays visible.
const INFO_TIME_S = 3;
/// Load more past runs when the cursor is this close to the end of the
/// loaded run window.
const RUNS_LOAD_MARGIN: usize = 20;

const COLOR_SELECTED: vaxis.Color = .{ .rgb = .{ 0, 255, 100 } };
const COLOR_GREEN: vaxis.Color = .{ .rgb = .{ 0, 255, 0 } };
const COLOR_RED: vaxis.Color = .{ .rgb = .{ 255, 0, 0 } };
const COLOR_YELLOW: vaxis.Color = .{ .rgb = .{ 255, 255, 0 } };
const COLOR_CYAN: vaxis.Color = .{ .rgb = .{ 0, 255, 255 } };

const StatusText = struct {
    text: []const u8 = "",
    color: vaxis.Color = .default,
};

/// Display state of one in-flight workspace transfer.
const SyncTransferState = struct {
    task_id: u64,
    direction: task_types.SyncDirection,
    files_done: usize,
    bytes_done: u64,
    files_total: ?usize,
    bytes_total: ?u64,
};

/// Main TUI state
pub const Model = struct {
    gpa: std.mem.Allocator,
    /// Arena for selected task
    arena_task: std.heap.ArenaAllocator,
    /// Spare arena the next selected task state is built in, so the
    /// currently displayed state stays valid until the build succeeds.
    arena_task_next: std.heap.ArenaAllocator,
    /// Arena for the task list.
    arena_list: std.heap.ArenaAllocator,
    /// Swapped with `arena_list`.
    arena_list_next: std.heap.ArenaAllocator,
    tasks_revision: u64,

    task_split: *TaskSplit,

    taskmanager: *core.TaskManager,
    events: *core.TaskManager.EventHub.Subscriber,
    /// Retry after a failed snapshot refresh, even if the revision is unchanged.
    recovery_pending: bool = false,
    stale_progress_through: core.TaskManager.EventHub.Sequence = 0,
    snapshot: UiSnapshot,

    /// Active TUI section
    active: ActiveArea = .status,

    /// What the selected task view was last built from. Used to skip
    /// needless rebuilds of the task view.
    built: struct {
        /// Owned ID of the built task.
        task_id: ?[]u8 = null,
        /// Selected run of the built task.
        selected_run_id: ?u64 = null,
        /// Active run shown when the view was last built.
        active_run_id: ?u64 = null,
        /// Version of the run history when the view was built.
        runs_version: u64 = 0,
    } = .{},

    /// Run ids of the last finished runs the user has seen, per task.
    /// A finished run whose id differs from the stored one is treated as
    /// unchecked.
    acked_runs: std.StringHashMapUnmanaged(u64) = .empty,
    /// In-flight workspace transfers, keyed by dispatch id.
    sync_progress: std.AutoHashMapUnmanaged(u64, SyncTransferState) = .empty,
    /// The run launched that the selected task view follows.
    follow_run: ?struct { task_id: []u8 } = null,

    info: struct {
        text: ?[]const u8 = null,
        timestamp: i64 = 0,
    } = .{},

    /// Confirmation state
    confirm: ?ConfirmState = null,

    /// Pending request to edit a task file with an external editor.
    edit_request: ?[]u8 = null,
    /// Info text set while the app was not running. Shown on startup.
    pending_info: ?[]u8 = null,

    const ActiveArea = enum { status, info, task_list, task_view };

    const ConfirmAction = union(enum) {
        quit_running_tasks: usize,
        delete_task: struct { id: []u8, name: []u8 },
    };

    const ConfirmState = struct {
        last_active: ActiveArea,
        action: ConfirmAction,
    };

    pub fn init(gpa: std.mem.Allocator, manager: *core.TaskManager) !*Model {
        const model = try gpa.create(Model);
        errdefer gpa.destroy(model);
        const split = try TaskSplit.init(gpa, model);
        errdefer gpa.destroy(split);
        var list_arena = std.heap.ArenaAllocator.init(gpa);
        errdefer list_arena.deinit();
        const initial = try manager.subscribeWithSnapshot(
            list_arena.allocator(),
            .{ .coalesce = true },
        );
        errdefer initial.deinit();
        try split.buildTaskList(list_arena.allocator(), initial.snapshot.tasks);
        model.* = .{
            .gpa = gpa,
            .arena_task = std.heap.ArenaAllocator.init(gpa),
            .arena_task_next = std.heap.ArenaAllocator.init(gpa),
            .arena_list = list_arena,
            .arena_list_next = std.heap.ArenaAllocator.init(gpa),
            .task_split = split,
            .taskmanager = manager,
            .events = initial.subscriber,
            .tasks_revision = initial.snapshot.revision,
            .snapshot = .{
                .tasks = initial.snapshot.tasks,
                .status = try manager.getStatus(),
                .updated = std.Io.Timestamp.now(manager.io, .real).toSeconds(),
            },
        };
        return model;
    }

    pub fn deinit(self: *Model) void {
        self.events.deinit();
        if (self.info.text) |t| self.gpa.free(t);
        if (self.edit_request) |id| self.gpa.free(id);
        if (self.pending_info) |t| self.gpa.free(t);
        self.deinitConfirm();
        self.clearBuiltTask();
        self.clearFollowRun();
        var it = self.acked_runs.iterator();
        while (it.next()) |e| self.gpa.free(e.key_ptr.*);
        self.acked_runs.deinit(self.gpa);
        self.sync_progress.deinit(self.gpa);
        self.arena_task.deinit();
        self.arena_task_next.deinit();
        self.arena_list.deinit();
        self.arena_list_next.deinit();
        self.gpa.destroy(self.task_split);
        self.gpa.destroy(self);
    }

    pub fn widget(self: *Model) Widget {
        return .{
            .userdata = self,
            .eventHandler = eventHandler,
            .drawFn = drawFn,
        };
    }

    fn drawStatusBar(
        self: *Model,
        ctx: vxfw.DrawContext,
        max_width: u16,
    ) AllocError!vxfw.Surface {
        const status = self.snapshot.status;
        const w: usize = @intCast(max_width);

        const dim: vaxis.Style = .{ .dim = true };
        const separator = " | ";

        var segs = try std.ArrayList(vxfw.RichText.TextSpan).initCapacity(ctx.arena, 16);

        const active_seg: vxfw.RichText.TextSpan = .{
            .text = try std.fmt.allocPrint(ctx.arena, "{d}", .{status.active_tasks}),
            .style = .{
                .fg = if (status.active_tasks == 0) COLOR_GREEN else COLOR_YELLOW,
            },
        };
        const local_seg: vxfw.RichText.TextSpan = .{
            .text = try std.fmt.allocPrint(ctx.arena, "{d}", .{status.free_local_runners}),
            .style = .{
                .fg = if (status.free_local_runners == 0) COLOR_RED else COLOR_GREEN,
            },
        };
        const remote_seg: vxfw.RichText.TextSpan = .{
            .text = try std.fmt.allocPrint(ctx.arena, "{d}", .{status.connected_remote_runners}),
            .style = .{
                .fg = if (status.connected_remote_runners == 0) .default else COLOR_GREEN,
            },
        };

        // Add status segments
        segs.appendAssumeCapacity(
            .{ .text = "ztask", .style = .{ .fg = COLOR_SELECTED } },
        );
        segs.appendAssumeCapacity(.{ .text = separator, .style = dim });
        segs.appendAssumeCapacity(.{ .text = "tasks ", .style = dim });
        segs.appendAssumeCapacity(active_seg);
        segs.appendAssumeCapacity(.{ .text = separator, .style = dim });
        segs.appendAssumeCapacity(.{ .text = "local ", .style = dim });
        segs.appendAssumeCapacity(local_seg);
        segs.appendAssumeCapacity(.{ .text = separator, .style = dim });
        segs.appendAssumeCapacity(.{ .text = "remote ", .style = dim });
        segs.appendAssumeCapacity(remote_seg);

        const left_len: usize = blk: {
            var len: usize = 0;
            for (segs.items) |seg| {
                len += seg.text.len;
            }
            break :blk len;
        };

        // Display help text
        const right_content: struct { []const u8, vaxis.Style } = blk: {
            if (self.confirm != null) break :blk .{
                self.info.text orelse "",
                .{ .fg = COLOR_YELLOW },
            };
            if (self.info.text) |t| break :blk .{ t, .{ .fg = .default } };
            break :blk .{ switch (self.active) {
                .task_view => " j/k move r run  s stop e edit tab switch  enter open  esc back  q quit",
                .task_list => " j/k move  r run  s stop  d delete  e edit  enter open  q quit",
                else => " q quit",
            }, dim };
        };

        const space_left: usize = w -| left_len;
        const right_txt = try truncateWithEllipsis(ctx.arena, right_content.@"0", space_left);
        const pad = try repeatSpaces(ctx.arena, w -| (left_len + right_txt.len));

        if (pad.len != 0) segs.appendAssumeCapacity(.{ .text = pad, .style = dim });
        if (right_txt.len != 0) {
            segs.appendAssumeCapacity(.{ .text = right_txt, .style = right_content.@"1" });
        }

        const status_bar = vxfw.RichText{ .text = try segs.toOwnedSlice(ctx.arena) };
        return status_bar.draw(ctx.withConstraints(
            .{ .width = 1, .height = 1 },
            .{ .width = max_width, .height = 1 },
        ));
    }

    /// Event handler callback
    fn eventHandler(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const self: *Model = @ptrCast(@alignCast(ptr));
        switch (event) {
            .init => {
                try ctx.tick(UPDATE_TICK_MS, self.widget());
                if (self.pending_info) |msg| {
                    self.pending_info = null;
                    self.setInfoOwned(msg);
                }
                try self.requestSnapshot();
                try ctx.requestFocus(self.task_split.widget());
            },
            .tick => {
                try ctx.tick(UPDATE_TICK_MS, self.widget());
                self.onTick(ctx) catch |err| {
                    log.err("Error on update tick {}", .{err});
                };
            },
            .mouse => {
                if (self.confirm != null) {
                    ctx.consumeEvent();
                    return;
                }
            },
            .key_press => |key| {
                // Handle confirmation prompt
                if (self.confirm != null) {
                    try self.handleConfirmKey(ctx, key);
                    return;
                }

                if (keyQuit(key)) {
                    const status = try self.taskmanager.getStatus();
                    // Ask for confirmation if there are tasks running
                    if (status.active_tasks > 0) {
                        try self.beginConfirm(
                            ctx,
                            .{ .quit_running_tasks = status.active_tasks },
                            "{d} task(s) running. Quit and stop them? (y/N)",
                            .{status.active_tasks},
                        );
                        return;
                    }
                    ctx.quit = true;
                    return;
                }
                if (key.matches(vaxis.Key.tab, .{})) {
                    // Next area
                } else if (key.matches(vaxis.Key.tab, .{ .shift = true })) {
                    // Prev area
                }
                ctx.consumeEvent();
            },
            .focus_in => {},
            else => {},
        }
    }

    /// Request focus for the active area
    fn restoreFocusActive(self: *Model, ctx: *vxfw.EventContext) !void {
        switch (self.active) {
            .task_view => try ctx.requestFocus(self.task_split.selected_task_view.widget()),
            .task_list => try ctx.requestFocus(self.task_split.widget()),
            .status, .info => try ctx.requestFocus(self.widget()),
        }
    }

    /// Stop all running tasks
    fn forceStopRunningTasks(self: *Model) void {
        self.taskmanager.stopAllTasks();
    }

    /// Draw function callback for the Model
    fn drawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) AllocError!vxfw.Surface {
        const self: *Model = @ptrCast(@alignCast(ptr));
        const max_size = ctx.max.size();
        const status_bar_surf: vxfw.SubSurface = .{
            .origin = .{ .row = 0, .col = 0 },
            .surface = try self.drawStatusBar(ctx, max_size.width),
        };

        const task_split_surf: vxfw.SubSurface = .{
            .origin = .{ .row = status_bar_surf.surface.size.height, .col = 0 },
            .surface = try self.task_split.draw(ctx.withConstraints(
                .{ .width = 2, .height = 2 },
                .{
                    .width = max_size.width,
                    .height = max_size.height - status_bar_surf.surface.size.height,
                },
            )),
        };

        const children = try ctx.arena.alloc(vxfw.SubSurface, 2);
        children[0] = status_bar_surf;
        children[1] = task_split_surf;

        return .{
            .size = max_size,
            .widget = self.widget(),
            .buffer = &.{},
            .children = children,
        };
    }

    /// Handle tick event
    fn onTick(self: *Model, ctx: *vxfw.EventContext) anyerror!void {
        self.checkInfo();
        try self.refresh();
        try ctx.queueRefresh();
    }

    fn refresh(self: *Model) !void {
        try self.handleSubscriberEvents();
        try self.requestSnapshot();
        self.recovery_pending = false;
    }

    fn handleSubscriberEvents(self: *Model) !void {
        var missed: u64 = 0;
        defer if (missed != 0) log.debug("Missed {d} TUI events, refreshing task state", .{missed});
        // Budget one loss report per queued event and one for an empty queue.
        const budget = self.events.len() *| 2 +| 1;
        for (0..budget) |_| {
            const result = self.events.tryReceive() orelse break;
            switch (result) {
                .lost => |count| {
                    missed +|= count;
                    self.recovery_pending = true;
                    self.sync_progress.clearRetainingCapacity();
                    self.stale_progress_through = self.taskmanager.eventStats().published;
                },
                .closed => break,
                .delivery => |item| {
                    defer item.event.deinit(self.taskmanager.gpa);
                    if (item.event == .sync_progress and
                        item.sequence <= self.stale_progress_through) continue;
                    try self.handleEvent(item.event);
                },
            }
        }
    }

    fn handleEvent(self: *Model, ev: core.TaskManager.Event) !void {
        switch (ev) {
            .run_finished => |r| try self.setInfo(
                "Finished task {x} ({s})",
                .{ r.task_id, @tagName(r.status) },
            ),
            .info => |e| {
                try self.setInfo("Info: task {x} {s}", .{ e.task_id, e.msg.get() });
            },
            .err => |e| {
                try self.setInfo("Error {s}: '{s}'", .{
                    @tagName(e.scope),
                    if (e.msg) |msg| msg.get() else @errorName(e.err),
                });
            },
            // TODO: display for the task
            .sync_progress => |e| switch (e.phase) {
                .finished => {
                    _ = self.sync_progress.remove(e.dispatch_id);
                    var byte_buf: [32]u8 = undefined;
                    var dur_buf: [16]u8 = undefined;
                    try self.setInfo(
                        "Sync finished: task {x}: {d} files, {s} ({s})",
                        .{
                            e.task_id,
                            e.files_done,
                            human.bytes(&byte_buf, e.bytes_done),
                            human.duration(&dur_buf, e.duration_ms),
                        },
                    );
                },
                .failed => {
                    _ = self.sync_progress.remove(e.dispatch_id);
                    var dur_buf: [16]u8 = undefined;
                    try self.setInfo(
                        "Sync failed: task {x} ({s})",
                        .{ e.task_id, human.duration(&dur_buf, e.duration_ms) },
                    );
                },
                .started, .progress => {
                    self.sync_progress.put(self.gpa, e.dispatch_id, .{
                        .task_id = e.task_id,
                        .direction = e.direction,
                        .files_done = e.files_done,
                        .bytes_done = e.bytes_done,
                        .files_total = e.files_total,
                        .bytes_total = e.bytes_total,
                    }) catch {};
                    if (e.phase == .started) try self.setInfo(
                        "Sync started: task {x} ({s})",
                        .{ e.task_id, @tagName(e.direction) },
                    );
                },
            },
            .wake => {},
        }
    }

    /// Request a snapshot of the UI from TaskManager.
    fn requestSnapshot(self: *Model) !void {
        // Update status
        self.snapshot.status = try self.taskmanager.getStatus();

        // Update task list
        var list_rebuilt = false;
        if (self.recovery_pending or self.tasks_revision != self.taskmanager.tasksRevision()) {
            // Keep the displayed list valid if either allocation fails.
            _ = self.arena_list_next.reset(.retain_capacity);
            const arena = self.arena_list_next.allocator();
            const list = try self.taskmanager.buildTaskList(arena);
            try self.task_split.buildTaskList(arena, list.tasks);
            std.mem.swap(std.heap.ArenaAllocator, &self.arena_list, &self.arena_list_next);
            self.snapshot.tasks = list.tasks;
            self.tasks_revision = list.revision;
            list_rebuilt = true;
        }

        // Update selected task only if its data may have changed
        if (self.task_split.selectedTask()) |t| {
            if (list_rebuilt or try self.selectedTaskStale(t)) {
                try self.rebuildSelectedTask();
            }
        } else if (self.snapshot.selected_task != null) {
            self.clearSelectedTask();
        }
        self.snapshot.updated = std.Io.Timestamp.now(self.taskmanager.io, .real).toSeconds();
    }

    /// Initialize a confirmation state and change active area
    fn beginConfirm(
        self: *Model,
        ctx: *vxfw.EventContext,
        action: ConfirmAction,
        comptime fmt: []const u8,
        args: anytype,
    ) !void {
        self.deinitConfirm();
        try self.setInfo(fmt, args);
        self.confirm = .{ .last_active = self.active, .action = action };
        self.active = .info;
        try ctx.requestFocus(self.widget());
        ctx.consumeAndRedraw();
    }

    /// Request editing the task file of the task with the given ID.
    ///
    /// The app is quit for the edit so the external editor can use
    /// the terminal directly.
    fn requestEditTask(
        self: *Model,
        ctx: *vxfw.EventContext,
        task_id: []const u8,
    ) !void {
        // Check the task file exists
        if (try self.taskmanager.getTaskFilePath(task_id)) |file_path| {
            defer self.gpa.free(file_path);
            if (!data.fileExists(self.taskmanager.io, file_path)) {
                try self.setInfo("Task file not found: {s}", .{file_path});
                ctx.consumeAndRedraw();
                return;
            }
        } else {
            try self.setInfo("Task {s} not found", .{task_id});
            ctx.consumeAndRedraw();
            return;
        }

        const id = try self.gpa.dupe(u8, task_id);
        // The task ID can change during the edit, so forget the state
        self.clearBuiltTask();
        self.clearFollowRun();
        self.edit_request = id;
        ctx.quit = true;
    }

    /// Take the pending edit request, if any.
    pub fn takeEditRequest(self: *Model) ?[]u8 {
        const req = self.edit_request orelse return null;
        self.edit_request = null;
        return req;
    }

    /// Set the info text to display when the app starts again.
    pub fn setPendingInfo(self: *Model, comptime fmt: []const u8, args: anytype) !void {
        if (self.pending_info) |t| self.gpa.free(t);
        self.pending_info = try std.fmt.allocPrint(self.gpa, fmt, args);
    }

    /// Make a task delete confirmation request
    fn requestDeleteTask(
        self: *Model,
        ctx: *vxfw.EventContext,
        task_id: []const u8,
        task_name: []const u8,
    ) !void {
        const id = try self.gpa.dupe(u8, task_id);
        errdefer self.gpa.free(id);
        const name = try self.gpa.dupe(u8, task_name);
        errdefer self.gpa.free(name);

        try self.beginConfirm(
            ctx,
            .{ .delete_task = .{ .id = id, .name = name } },
            "Delete task \"{s}\"? (y/N)",
            .{task_name},
        );
    }

    /// Handle the confirm key
    fn handleConfirmKey(self: *Model, ctx: *vxfw.EventContext, key: vaxis.Key) !void {
        if (key.matches('y', .{}) or key.matches('Y', .{})) {
            try self.acceptConfirm(ctx);
            return;
        }
        if (key.matches('n', .{}) or key.matches('N', .{}) or
            key.matches(vaxis.Key.escape, .{}) or
            key.matches(vaxis.Key.enter, .{}))
        {
            try self.cancelConfirm(ctx);
            return;
        }
        ctx.consumeEvent();
    }

    /// Accept the current confirm state
    fn acceptConfirm(self: *Model, ctx: *vxfw.EventContext) !void {
        const c = self.confirm orelse return;

        switch (c.action) {
            .quit_running_tasks => {
                self.deinitConfirm();
                self.forceStopRunningTasks();
                ctx.quit = true;
                return;
            },
            .delete_task => |p| {
                self.active = c.last_active;
                const id = p.id;
                const name = p.name;
                defer self.deinitConfirm();

                outer: {
                    self.taskmanager.deleteTask(id) catch |err| {
                        try self.setInfo("Failed to delete task \"{s}\": {}", .{ name, err });
                        break :outer;
                    };
                    try self.setInfo("Deleted task \"{s}\"", .{name});
                }

                try self.requestSnapshot();
                try self.restoreFocusActive(ctx);
                ctx.consumeAndRedraw();
                return;
            },
        }
    }

    /// Cancel and free the confirmation state.
    /// Restore last focused area as active.
    fn cancelConfirm(self: *Model, ctx: *vxfw.EventContext) !void {
        const c = self.confirm orelse return;
        const last_active = c.last_active;
        self.deinitConfirm();
        self.active = last_active;
        if (self.info.text) |t| self.gpa.free(t);
        self.info.text = null;
        try self.restoreFocusActive(ctx);
        ctx.consumeAndRedraw();
    }

    /// Free the confirmation state
    fn deinitConfirm(self: *Model) void {
        const c = self.confirm orelse return;
        switch (c.action) {
            .quit_running_tasks => {},
            .delete_task => |p| {
                self.gpa.free(p.id);
                self.gpa.free(p.name);
            },
        }
        self.confirm = null;
    }

    /// Check if the data the selected task view was built from has changed.
    fn selectedTaskStale(self: *Model, task: *const snap.TaskSnapshot) !bool {
        const built_id = self.built.task_id orelse return true;
        if (!std.mem.eql(u8, built_id, task.meta.id)) return true;
        if (self.built.selected_run_id !=
            self.task_split.getState().selected_run_id) return true;
        return try self.taskmanager.taskHasChanged(
            task.meta.id,
            self.built.runs_version,
        );
    }

    /// Rebuild the data for the selected task from the task manager and
    /// update the selected task view.
    fn rebuildSelectedTask(self: *Model) !void {
        return self.rebuildSelectedTaskInner(false);
    }

    /// Rebuild the data for the selected task. `settled` is true after a
    /// selection transition so stale task-list state cannot immediately
    /// undo the new selection on the follow-up build.
    fn rebuildSelectedTaskInner(self: *Model, settled: bool) !void {
        const t = self.task_split.selectedTask() orelse {
            self.clearSelectedTask();
            return;
        };

        const task_changed = self.built.task_id == null or
            !std.mem.eql(u8, self.built.task_id.?, t.meta.id);
        if (task_changed) {
            self.task_split.selected_task_view.resetView();
            // Auto-display the last finished run of the selected task that
            // the user has not seen yet.
            if (!t.status.isActiveRun()) if (self.unseenRun(t)) |last| {
                self.task_split.selected_task_view.selected_run_id =
                    last.run_id;
                self.task_split.selected_task_view.auto_pinned = true;
            };
        }

        const view = &self.task_split.selected_task_view;
        // Auto-display a finished run the user has not seen yet.
        if (view.selected_run_id == null and !t.status.isActiveRun()) {
            if (self.unseenRun(t)) |last| {
                view.selected_run_id = last.run_id;
                view.auto_pinned = true;
            }
        }

        var options = self.task_split.getState();
        _ = self.arena_task_next.reset(.retain_capacity);
        // Retry on the next update if building the state fails
        errdefer self.clearBuiltTask();
        const detail = try self.taskmanager.buildTaskState(
            self.arena_task_next.allocator(),
            t.meta.id,
            options,
        );

        // Resolve automatic pins from the current detail snapshot
        if (!settled and view.auto_pinned) if (options.selected_run_id) |pinned_id| {
            const selected_is_last = blk: {
                const selected = detail.selected_run orelse break :blk false;
                const last = t.last_run orelse break :blk false;
                break :blk selected.state == .completed and
                    selected.state.completed.run_id == last.run_id;
            };
            if (selected_is_last and self.followsTask(t.meta.id)) {
                self.clearFollowRun();
            } else if (detail.active_run != null or
                newestRunId(&detail) != pinned_id)
            {
                view.detachRun();
                return self.rebuildSelectedTaskInner(true);
            }
        };

        self.ackDisplayedRun(t, &detail);

        // Pin the followed run once it moved into history
        const pin_run_id: ?u64 = blk: {
            if (options.selected_run_id != null) break :blk null;
            if (detail.active_run != null) break :blk null;
            if (self.built.active_run_id) |run_id| {
                const built_id = self.built.task_id orelse break :blk null;
                if (std.mem.eql(u8, built_id, t.meta.id)) break :blk run_id;
                break :blk null;
            }
            // A launched run that was never observed running
            if (self.followsTask(t.meta.id)) {
                if (detail.past_runs.len > 0) {
                    const newest = &detail.past_runs[0];
                    if (newest.state == .completed) {
                        break :blk newest.state.completed.run_id;
                    }
                }
            }
            break :blk null;
        };
        if (pin_run_id) |run_id| {
            self.clearFollowRun();
            self.task_split.selected_task_view.selected_run_id = run_id;
            self.task_split.selected_task_view.auto_pinned = true;
            return self.rebuildSelectedTaskInner(true);
        }

        // A pin can refer to either cached history or the active run.
        if (options.selected_run_id) |pinned_id| {
            if (!TaskView.pinnedRunDisplayed(&detail, pinned_id)) {
                self.task_split.selected_task_view.detachRun();
                options.selected_run_id = null;
            }
        }

        // Swap to the built task state
        std.mem.swap(
            std.heap.ArenaAllocator,
            &self.arena_task,
            &self.arena_task_next,
        );
        self.snapshot.selected_task = detail;
        self.task_split.setSelectedState(&self.snapshot.selected_task.?);
        self.trackBuiltTask(
            t.meta.id,
            options.selected_run_id,
            activeRunId(&detail),
        );
    }

    /// Reset the data of the selected task.
    fn clearSelectedTask(self: *Model) void {
        self.snapshot.selected_task = null;
        self.task_split.setSelectedState(null);
        self.clearBuiltTask();
    }

    /// Store what the selected task view was last built from.
    fn trackBuiltTask(
        self: *Model,
        task_id: []const u8,
        selected_run_id: ?u64,
        active_run_id: ?u64,
    ) void {
        if (self.built.task_id) |id| {
            if (std.mem.eql(u8, id, task_id)) {
                self.built.selected_run_id = selected_run_id;
                self.built.active_run_id = active_run_id;
                if (self.snapshot.selected_task) |detail| {
                    self.built.runs_version = detail.runs_version;
                }
                return;
            }
            self.gpa.free(id);
        }
        self.built.task_id = self.gpa.dupe(u8, task_id) catch null;
        self.built.selected_run_id = selected_run_id;
        self.built.active_run_id = active_run_id;
        self.built.runs_version = if (self.snapshot.selected_task) |detail|
            detail.runs_version
        else
            0;
    }

    /// Forget what the selected task view was built from.
    fn clearBuiltTask(self: *Model) void {
        if (self.built.task_id) |id| self.gpa.free(id);
        self.built.task_id = null;
        self.built.selected_run_id = null;
        self.built.active_run_id = null;
        self.built.runs_version = 0;
    }

    /// Return the current snapshot of the UI state.
    fn getSnapshot(self: *const Model) UiSnapshot {
        return self.snapshot;
    }

    /// Begin task run.
    fn dispatchTask(self: *Model, task_id: []const u8) !bool {
        var diag: GenericDiagnostics = .{};
        defer diag.deinit(self.gpa);

        self.taskmanager.beginTask(task_id, .{
            .diagnostics = &diag,
        }) catch |err| {
            if (err == error.TaskRunning) return false;
            if (diag.message) |err_msg| {
                try self.setInfo("{s}: {s}", .{ task_id, err_msg });
            } else {
                try self.setInfo("Failed to start task {s}: {}", .{ task_id, err });
            }
            return false;
        };
        try self.setInfo("Started task {s}", .{task_id});
        // Follow the new run
        self.setFollowRun(task_id);
        return true;
    }

    /// Return the active run id from a detail snapshot.
    fn activeRunId(detail: *const snap.TaskDetail) ?u64 {
        const active = detail.active_run orelse return null;
        return switch (active.state) {
            .run => |run| run.run_id,
            .wait, .completed => null,
        };
    }

    /// Return the newest loaded historical run id, if any.
    fn newestRunId(detail: *const snap.TaskDetail) ?u64 {
        if (detail.past_runs.len == 0) return null;
        return detail.past_runs[0].state.completed.run_id;
    }

    /// Check if the last finished run of a task has not been displayed.
    fn runIsUnseen(acked: ?u64, last_run: ?snap.LastRun) bool {
        const last = last_run orelse return false;
        const seen = acked orelse return true;
        return seen != last.run_id;
    }

    /// Return the last finished run of the task the user has not seen.
    fn unseenRun(self: *const Model, task: *const snap.TaskSnapshot) ?snap.LastRun {
        if (runIsUnseen(self.acked_runs.get(task.meta.id), task.last_run))
            return task.last_run;
        return null;
    }

    /// Mark the last finished run of a task as seen.
    fn ackLastRun(self: *Model, task_id: []const u8, run_id: u64) void {
        const gop = self.acked_runs.getOrPut(self.gpa, task_id) catch return;
        gop.value_ptr.* = run_id;
        if (!gop.found_existing) {
            const key = self.gpa.dupe(u8, task_id) catch {
                _ = self.acked_runs.remove(task_id);
                return;
            };
            gop.key_ptr.* = key;
        }
    }

    /// Mark the last finished run of a task as seen when it is the
    /// displayed run.
    fn ackDisplayedRun(
        self: *Model,
        task: *const snap.TaskSnapshot,
        detail: *const snap.TaskDetail,
    ) void {
        const selected = detail.selected_run orelse return;
        if (selected.state != .completed) return;
        const last = task.last_run orelse return;
        if (selected.state.completed.run_id != last.run_id) return;
        self.ackLastRun(task.meta.id, last.run_id);
    }

    /// Follow the run launched for the task.
    fn setFollowRun(self: *Model, task_id: []const u8) void {
        self.clearFollowRun();
        const id = self.gpa.dupe(u8, task_id) catch return;
        self.follow_run = .{ .task_id = id };
    }

    /// Check if the followed launched run belongs to the task.
    fn followsTask(self: *const Model, task_id: []const u8) bool {
        const f = self.follow_run orelse return false;
        return std.mem.eql(u8, f.task_id, task_id);
    }

    /// Stop following the launched run.
    fn clearFollowRun(self: *Model) void {
        const f = self.follow_run orelse return;
        self.gpa.free(f.task_id);
        self.follow_run = null;
    }

    /// Stop task from running
    fn stopTask(self: *Model, task_id: []const u8) void {
        self.taskmanager.stopTask(task_id) catch {};
    }

    /// Set info text and restart the info display time
    fn setInfo(self: *Model, comptime fmt: []const u8, args: anytype) !void {
        if (self.confirm != null) return;
        self.setInfoOwned(try std.fmt.allocPrint(self.gpa, fmt, args));
    }

    /// Set info text from owned data, taking over the ownership.
    fn setInfoOwned(self: *Model, msg: []u8) void {
        if (self.confirm != null) {
            self.gpa.free(msg);
            return;
        }
        if (self.info.text) |t| self.gpa.free(t);
        self.info.text = msg;
        self.info.timestamp = std.Io.Timestamp.now(self.taskmanager.io, .real).toSeconds();
    }

    /// Reset info text if it has been displayed longer than the threshold time
    fn checkInfo(self: *Model) void {
        if (self.confirm != null) return;
        if (std.Io.Timestamp.now(self.taskmanager.io, .real).toSeconds() - self.info.timestamp < INFO_TIME_S) return;
        if (self.info.text) |t| self.gpa.free(t);
        self.info.text = null;
    }
};

/// Set a ListView's item count and clamp its cursor and scroll state to the
/// new count.
fn setListCount(list: *vxfw.ListView, count: usize) void {
    list.item_count = @intCast(count);
    list.cursor = @min(list.cursor, list.item_count.? -| 1);
    if (count == 0) {
        list.scroll = .{};
    } else {
        list.ensureScroll();
    }
}

const TaskSplit = struct {
    model: *Model,
    tasks_models: []TaskListItem,
    task_list_view: vxfw.ListView,
    selected_task_view: TaskView,

    fn init(gpa: std.mem.Allocator, model: *Model) !*@This() {
        const task_split = try gpa.create(TaskSplit);

        task_split.* = .{
            .model = model,
            .task_list_view = .{ .children = .{
                .builder = .{ .userdata = task_split, .buildFn = taskWidget },
            } },
            .tasks_models = &.{},
            .selected_task_view = .{
                .parent = task_split,
                .task_runs_list_view = .{ .children = .{ .builder = .{
                    .userdata = &task_split.selected_task_view,
                    .buildFn = TaskView.runListItemWidget,
                } } },
                .job_list = .{ .children = .{ .builder = .{
                    .userdata = &task_split.selected_task_view,
                    .buildFn = TaskView.jobListItemWidget,
                } } },
            },
        };
        setListCount(&task_split.selected_task_view.task_runs_list_view, 0);
        setListCount(&task_split.task_list_view, 0);
        return task_split;
    }

    fn widget(self: *@This()) vxfw.Widget {
        return .{
            .userdata = self,
            .eventHandler = eventHandlerTypeErased,
            .drawFn = drawTypeErased,
        };
    }

    fn eventHandlerTypeErased(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        return self.eventHandler(ctx, event);
    }

    fn drawTypeErased(ptr: *anyopaque, ctx: vxfw.DrawContext) AllocError!vxfw.Surface {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    fn eventHandler(self: *@This(), ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        switch (event) {
            .init => {},
            .key_press => |key| {
                if (keyDown(key)) { // List down
                    self.task_list_view.nextItem(ctx);
                    try self.updateSelected();
                    try ctx.queueRefresh();
                } else if (keyUp(key)) { // List up
                    self.task_list_view.prevItem(ctx);
                    try self.updateSelected();
                    try ctx.queueRefresh();
                }
                // Run selected task
                else if (key.matches('r', .{})) {
                    _ = try self.dispatchSelectedTask();
                    ctx.consumeAndRedraw();
                }
                // Stop selected task if running
                else if (key.matches('s', .{})) {
                    const selected = self.selectedTask() orelse return;
                    if (selected.status == .inactive) return;
                    self.model.stopTask(selected.meta.id);
                    ctx.consumeAndRedraw();
                }
                // Delete selected task (with confirmation)
                else if (key.matches('d', .{})) {
                    const selected = self.selectedTask() orelse return;
                    if (selected.status != .inactive) {
                        try self.model.setInfo(
                            "Task must be inactive to delete (press 's' to stop)",
                            .{},
                        );
                        ctx.consumeAndRedraw();
                        return;
                    }
                    try self.model.requestDeleteTask(ctx, selected.meta.id, selected.meta.name);
                    return;
                }
                // Edit the selected task file with an external editor
                else if (key.matches('e', .{})) {
                    const selected = self.selectedTask() orelse return;
                    if (selected.status != .inactive) {
                        try self.model.setInfo(
                            "Task must be inactive to edit (press 's' to stop)",
                            .{},
                        );
                        ctx.consumeAndRedraw();
                        return;
                    }
                    try self.model.requestEditTask(ctx, selected.meta.id);
                    ctx.consumeEvent();
                    return;
                } else if (key.matches(vaxis.Key.enter, .{})) {
                    if (self.tasks_models.len > 0) {
                        try ctx.requestFocus(self.selected_task_view.widget());
                    }
                    ctx.consumeAndRedraw();
                } else if (key.matches(vaxis.Key.escape, .{})) {
                    try ctx.requestFocus(self.widget());
                }
            },
            .focus_in => {
                self.model.active = .task_list;
                try self.updateSelected();
            },
            .focus_out => {},
            else => {},
        }
    }

    fn draw(self: *@This(), ctx: vxfw.DrawContext) AllocError!vxfw.Surface {
        const max_size = ctx.max.size();

        var flex_row_children =
            try std.ArrayList(vxfw.FlexItem).initCapacity(ctx.arena, 2);

        const tasks_list_bordered: vxfw.Border = .{
            .child = self.task_list_view.widget(),
            .labels = &[_]vxfw.Border.BorderLabel{.{
                .text = "Tasks",
                .alignment = .top_left,
            }},
            .style = .{ .fg = switch (self.model.active) {
                .task_list => COLOR_SELECTED,
                else => .default,
            } },
        };

        flex_row_children.appendAssumeCapacity(.init(tasks_list_bordered.widget(), 1));
        flex_row_children.appendAssumeCapacity(
            .init(self.selected_task_view.widget(), 3),
        );
        const flex: vxfw.FlexRow = .{
            .children = try flex_row_children.toOwnedSlice(ctx.arena),
        };

        const children = try ctx.arena.alloc(vxfw.SubSurface, 1);
        children[0] = .{
            .origin = .{ .row = 0, .col = 0 },
            .surface = try flex.draw(ctx),
        };

        return .{
            .size = max_size,
            .widget = self.widget(),
            .buffer = &.{},
            .children = children,
        };
    }

    /// Update the task list
    fn buildTaskList(self: *@This(), arena: std.mem.Allocator, tasks: []const snap.TaskSnapshot) !void {
        const items = try arena.alloc(TaskListItem, tasks.len);
        for (items, tasks) |*item, *task| item.* = .{ .task = task, .model = self.model };
        self.tasks_models = items;
        setListCount(&self.task_list_view, items.len);
    }

    /// Update selected task.
    fn updateSelected(self: *@This()) !void {
        const selected = self.selectedTask() orelse {
            if (self.model.snapshot.selected_task != null)
                self.model.clearSelectedTask();
            return;
        };
        // Skip the rebuild when the selection and its data are unchanged
        if (try self.model.selectedTaskStale(selected)) {
            try self.model.rebuildSelectedTask();
        }
    }

    /// Start the selected task and follow its new run.
    fn dispatchSelectedTask(self: *@This()) !bool {
        const selected = self.selectedTask() orelse return false;
        if (selected.status != .inactive) return false;
        if (!try self.model.dispatchTask(selected.meta.id)) return false;
        // Detach the previous run selection before the first snapshot so
        // a run that already finished is not selected and detached again.
        self.selected_task_view.detachRun();
        try self.model.requestSnapshot();
        return true;
    }

    /// Set selected task data state
    fn setSelectedState(self: *@This(), state: ?*const snap.TaskDetail) void {
        return self.selected_task_view.setData(self.selectedTask(), state);
    }

    /// Get current UI state
    fn getState(self: *@This()) snap.TaskStateOptions {
        return .{ .selected_run_id = self.selected_task_view.selected_run_id };
    }

    /// Build the widget for a task at the index
    fn taskWidget(ptr: *const anyopaque, idx: usize, _: usize) ?vxfw.Widget {
        const self: *const @This() = @ptrCast(@alignCast(ptr));
        const tasks = self.tasks_models;
        if (idx >= tasks.len) return null;
        const item = &tasks[idx];
        return item.widget();
    }

    /// Get the selected task metadata
    fn selectedTask(self: *@This()) ?*const snap.TaskSnapshot {
        if (self.task_list_view.cursor >= self.task_list_view.item_count orelse 0)
            return null;
        return self.tasks_models[self.task_list_view.cursor].task;
    }
};

const TaskView = struct {
    parent: *TaskSplit,

    task: ?struct {
        data: *const snap.TaskSnapshot,
        details: *const snap.TaskDetail,
    } = null,

    tab: enum { task_run, run_list } = .task_run,
    display_job_log: bool = false,

    /// Selected run from the past runs list
    selected_run_id: ?u64 = null,
    /// True while `selected_run_id` was set by the model,
    /// false for user-made pins.
    auto_pinned: bool = false,
    selected_job: ?[]const u8 = null,

    log_view_state: struct {
        /// Follow if logs are appended
        follow: bool = true,
        /// Offset from the end in lines
        skip_lines_from_end: usize = 0,
        /// File size in bytes, up to the end of the viewed log
        anchor_file_end_offset: ?u64 = null,
        /// Pending request to advance the anchor by N lines
        anchor_advance_lines: usize = 0,
        /// Last known log file size
        file_size: u64 = 0,
        /// Last known area width
        last_view_width: u16 = 0,
        /// Last known area height
        last_view_height: u16 = 0,
        /// Maximum allowed skip for the window
        max_skip_lines: usize = 0,
    } = .{},

    job_list: vxfw.ListView,
    task_runs_list_view: vxfw.ListView,

    fn widget(self: *@This()) Widget {
        return .{
            .userdata = self,
            .drawFn = drawTypeErased,
            .eventHandler = eventHandlerTypeErased,
        };
    }

    fn eventHandlerTypeErased(
        ptr: *anyopaque,
        ctx: *vxfw.EventContext,
        event: vxfw.Event,
    ) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        return self.eventHandler(ctx, event);
    }

    fn drawTypeErased(ptr: *anyopaque, ctx: vxfw.DrawContext) AllocError!vxfw.Surface {
        var self: *@This() = @ptrCast(@alignCast(ptr));
        const max = ctx.max.size();
        return self.draw(ctx.withConstraints(
            .{ .width = 20, .height = 2 },
            .{ .width = max.width, .height = max.height },
        ));
    }

    fn eventHandler(
        self: *@This(),
        ctx: *vxfw.EventContext,
        event: vxfw.Event,
    ) anyerror!void {
        switch (event) {
            .init => {},
            .mouse => |mouse| {
                if (!self.display_job_log) return;
                // Scroll job logs
                if (mouse.button == .wheel_up) {
                    self.scrollLogByLines(ctx, -3);
                } else if (mouse.button == .wheel_down) {
                    self.scrollLogByLines(ctx, 3);
                }
            },
            .key_press => |key| {
                if (self.display_job_log) {
                    self.handleJobLogKey(ctx, key);
                    return;
                }
                if (key.matches('r', .{})) {
                    _ = try self.parent.dispatchSelectedTask();
                    ctx.consumeAndRedraw();
                    return;
                }
                // Edit the task file with an external editor
                if (key.matches('e', .{})) {
                    const task = self.task orelse return;
                    if (task.data.status != .inactive) {
                        try self.parent.model.setInfo(
                            "Task must be inactive to edit (press 's' to stop)",
                            .{},
                        );
                        ctx.consumeAndRedraw();
                        return;
                    }
                    try self.parent.model.requestEditTask(ctx, task.data.meta.id);
                    ctx.consumeEvent();
                    return;
                }
                if (keyDown(key)) {
                    self.handleDown(ctx);
                    try self.loadOlderRunsIfNeeded();
                } else if (keyUp(key)) {
                    self.handleUp(ctx);
                    try self.loadOlderRunsIfNeeded();
                } else if (key.matches(vaxis.Key.enter, .{})) {
                    switch (self.tab) {
                        .run_list => {
                            try self.selectRunFromList();
                            self.tab = .task_run;
                        },
                        .task_run => {
                            self.selectCurrentJob();
                        },
                    }
                    ctx.consumeAndRedraw();
                } else if (key.matches(vaxis.Key.tab, .{})) {
                    self.tab = switch (self.tab) {
                        .task_run => .run_list,
                        .run_list => .task_run,
                    };
                    ctx.consumeAndRedraw();
                } else if (key.matches(vaxis.Key.escape, .{})) {
                    self.job_list.cursor = 0;
                    if (self.tab == .task_run and self.selected_run_id == null) return;
                    if (self.tab == .task_run) self.resetSelectedRun();
                    self.tab = .task_run;
                    ctx.consumeAndRedraw();
                }
            },
            .focus_in => {
                self.parent.model.active = .task_view;
                self.display_job_log = false;
            },
            else => {},
        }
    }

    /// Handle up key press
    inline fn handleUp(self: *@This(), ctx: *vxfw.EventContext) void {
        switch (self.tab) {
            .task_run => self.job_list.prevItem(ctx),
            .run_list => self.task_runs_list_view.prevItem(ctx),
        }
    }

    /// Handle down key press
    inline fn handleDown(self: *@This(), ctx: *vxfw.EventContext) void {
        switch (self.tab) {
            .task_run => self.job_list.nextItem(ctx),
            .run_list => self.task_runs_list_view.nextItem(ctx),
        }
    }

    /// Load the next batch of past runs when the cursor approaches the end
    /// of the loaded run window.
    fn loadOlderRunsIfNeeded(self: *TaskView) !void {
        if (self.tab != .run_list) return;
        const task = self.task orelse return;
        const loaded = task.details.past_runs.len;
        if (loaded >= task.details.total_runs) return;
        const cursor: usize = @intCast(self.task_runs_list_view.cursor);
        if (cursor + RUNS_LOAD_MARGIN < loaded) return;

        _ = self.parent.model.taskmanager.loadOlderTaskRuns(
            task.data.meta.id,
            data.DataStore.RUNS_LOAD_BATCH,
        ) catch |err| {
            log.err("Failed to load older runs: {}", .{err});
            self.parent.model.setInfo("Failed to load runs: {s}", .{
                @errorName(err),
            }) catch {};
            return;
        };
        try self.parent.updateSelected();
    }

    /// Handle key presses in the job log view
    inline fn handleJobLogKey(self: *@This(), ctx: *vxfw.EventContext, key: vaxis.Key) void {
        if (keyDown(key)) {
            self.scrollLogByLines(ctx, 1);
        } else if (keyUp(key)) {
            self.scrollLogByLines(ctx, -1);
        } else if ((key.matches(vaxis.Key.page_up, .{}) or
            key.matches(vaxis.Key.kp_page_up, .{})))
        {
            const page: i32 = @intCast(@max(self.log_view_state.last_view_height, 1));
            self.scrollLogByLines(ctx, -page);
        } else if ((key.matches(vaxis.Key.page_down, .{}) or
            key.matches(vaxis.Key.kp_page_down, .{})))
        {
            const page: i32 = @intCast(@max(self.log_view_state.last_view_height, 1));
            self.scrollLogByLines(ctx, page);
        } else if (key.matches('u', .{ .ctrl = true })) {
            const half: i32 = @intCast(
                @max(@divFloor(self.log_view_state.last_view_height, 2), 1),
            );
            self.scrollLogByLines(ctx, -half);
        } else if (key.matches('d', .{ .ctrl = true })) {
            const half: i32 = @intCast(
                @max(@divFloor(self.log_view_state.last_view_height, 2), 1),
            );
            self.scrollLogByLines(ctx, half);
        } else if (key.matches('c', .{})) {
            // Reset log view state and set back to follow mode
            self.log_view_state = .{};
            ctx.consumeAndRedraw();
        } else if (key.matches(vaxis.Key.escape, .{})) {
            self.display_job_log = false;
            self.tab = .task_run;
            self.log_view_state = .{};
            ctx.consumeAndRedraw();
        }
    }

    /// Scroll the job log text by lines.
    /// Prevent scrolling if already at the edge of the log.
    fn scrollLogByLines(self: *TaskView, ctx: *vxfw.EventContext, lines: i32) void {
        if (!self.display_job_log) return;
        if (lines == 0) return;

        var vstate = &self.log_view_state;
        if (vstate.file_size == 0) {
            vstate.* = .{};
            ctx.consumeEvent();
            return;
        }
        const prev_follow = vstate.follow;
        const prev_skip = vstate.skip_lines_from_end;
        const prev_pending = vstate.anchor_advance_lines;

        // Scroll up
        if (lines < 0) {
            const up: usize = @intCast(-lines);
            if (vstate.follow) {
                vstate.follow = false;
                vstate.skip_lines_from_end = 0;
                vstate.anchor_advance_lines = 0;
                if (vstate.anchor_file_end_offset == null and vstate.file_size != 0)
                    vstate.anchor_file_end_offset = vstate.file_size;
            }

            if (vstate.skip_lines_from_end >= vstate.max_skip_lines) {
                ctx.consumeEvent();
                return;
            }

            vstate.skip_lines_from_end = @min(
                vstate.skip_lines_from_end + up,
                vstate.max_skip_lines,
            );
        } else { // Scroll down
            const down: usize = @intCast(lines);
            if (!vstate.follow) {
                if (vstate.skip_lines_from_end == 0) {
                    // Request to advance the anchor when reading the next log
                    vstate.anchor_advance_lines += down;
                } else {
                    vstate.skip_lines_from_end -|= down;
                }
            }
        }

        // Nothing changed
        if (vstate.follow == prev_follow and
            vstate.skip_lines_from_end == prev_skip and
            vstate.anchor_advance_lines == prev_pending)
        {
            ctx.consumeEvent();
            return;
        }

        if (vstate.follow) {
            vstate.anchor_file_end_offset = null;
        } else if (vstate.anchor_file_end_offset == null and
            vstate.file_size != 0)
        {
            // Set anchor so appending the log file won't move the log view
            vstate.anchor_file_end_offset = vstate.file_size;
        }
        ctx.consumeAndRedraw();
    }

    fn draw(self: *@This(), ctx: vxfw.DrawContext) AllocError!vxfw.Surface {
        const max = ctx.max.size();
        const task = self.task orelse return .empty(self.widget());
        var buf: [640]u8 = undefined;
        var task_buf = try std.ArrayList(u8).initCapacity(ctx.arena, 128);

        const runs_label = if (task.details.past_runs.len < task.details.total_runs)
            try std.fmt.allocPrint(
                ctx.arena,
                "Total runs: {d} (loaded {d})",
                .{ task.details.total_runs, task.details.past_runs.len },
            )
        else
            try std.fmt.allocPrint(
                ctx.arena,
                "Total runs: {d}",
                .{task.details.total_runs},
            );

        try task_buf.appendSlice(ctx.arena, std.fmt.bufPrint(&buf,
            \\Task: {s}
            \\ID: {s}
            \\File: {s}
            \\Status: {s}
            \\{s}
            \\
            \\
        , .{
            task.data.meta.name,
            task.data.meta.id,
            task.data.meta.file_path,
            @tagName(task.data.status),
            runs_label,
        }) catch "");

        const text_segments = try ctx.arena.alloc(vxfw.RichText.TextSpan, 5);
        text_segments[0] = .{ .text = try task_buf.toOwnedSlice(ctx.arena) };
        text_segments[1] = .{
            .text = "Task",
            .style = .{ .fg = if (self.tab == .task_run) COLOR_SELECTED else .default },
        };
        text_segments[2] = .{ .text = " | " };
        text_segments[3] = .{
            .text = "Runs",
            .style = .{ .fg = if (self.tab == .run_list) COLOR_SELECTED else .default },
        };
        text_segments[4] = .{ .text = "\n" };

        const selected_job = self.selectedJobFromList();

        // Calculate the bordered area sizes and selection
        const Area = struct { height: u16, selected: bool = false };
        const Areas = struct { task: Area, job_log: Area = .{ .height = 0 } };
        const areas: Areas = switch (self.parent.model.active) {
            .task_view => blk: {
                const task_h: u16 = @divFloor(max.height, 4);
                if (self.display_job_log and selected_job != null) break :blk .{
                    .task = .{ .height = task_h },
                    .job_log = .{ .height = max.height -| task_h, .selected = true },
                };
                break :blk .{ .task = .{ .height = max.height, .selected = true } };
            },
            else => .{ .task = .{ .height = max.height } },
        };

        var task_text: vxfw.RichText = .{ .text = text_segments };
        const task_text_sized: vxfw.SizedBox = .{
            .child = task_text.widget(),
            .size = .{ .width = max.width, .height = @min(8, areas.task.height -| 2) },
        };

        const list_area_start: u16 = task_text_sized.size.height + 2;

        const list_area: vxfw.SizedBox = .{
            .child = switch (self.tab) {
                .task_run => .{
                    .userdata = self,
                    .drawFn = &TaskView.drawRunSurfaceTypeErased,
                },
                .run_list => self.task_runs_list_view.widget(),
            },
            .size = .{
                .width = max.width,
                .height = areas.task.height -| list_area_start,
            },
        };

        const children_flex = try ctx.arena.alloc(vxfw.FlexItem, 2);
        var task_flex: vxfw.FlexColumn = .{ .children = children_flex };
        children_flex[0] = .init(task_text_sized.widget(), 0);
        children_flex[1] = .init(list_area.widget(), 0);

        const task_bordered: vxfw.Border = .{
            .child = task_flex.widget(),
            .labels = &[_]vxfw.Border.BorderLabel{.{
                .text = "Selected",
                .alignment = .top_left,
            }},
            .style = .{ .fg = if (areas.task.selected) COLOR_SELECTED else .default },
        };

        var children = try std.ArrayList(vxfw.SubSurface).initCapacity(
            ctx.arena,
            2,
        );
        children.appendAssumeCapacity(.{
            .origin = .{ .row = 0, .col = 0 },
            .surface = try task_bordered.draw(ctx.withConstraints(
                .{ .width = max.width, .height = areas.task.height },
                .{ .width = max.width, .height = areas.task.height },
            )),
        });

        // Display job log
        if (areas.job_log.selected) {
            const job = selected_job orelse unreachable;
            // The border takes 2 columns and 2 rows from the area
            const inner_w: u16 = max.width -| 2;
            const inner_h: u16 = areas.job_log.height -| 2;

            // Fetch logs
            const log_text = self.getJobLog(ctx.arena, job, .{
                .height = inner_h,
                .width = inner_w,
            });

            const text: vxfw.Text = .{
                .text = log_text,
                .softwrap = false,
                .overflow = .clip,
                .width_basis = .parent,
            };

            const log_label: vxfw.Border.BorderLabel = .{
                .text = "Log",
                .alignment = .top_left,
            };

            const run_completed = blk: {
                const run = self.displayedRun() orelse break :blk false;
                break :blk run.state == .completed;
            };
            const status_label: ?[]const u8 = if (!self.log_view_state.follow)
                "Detached (press 'c' to follow)"
            else if (run_completed)
                "Run completed (press Esc to close)"
            else
                null;

            const labels: []const vxfw.Border.BorderLabel = blk: {
                const status = status_label orelse
                    break :blk &[_]vxfw.Border.BorderLabel{log_label};
                const labels = try ctx.arena.alloc(vxfw.Border.BorderLabel, 2);
                labels[0] = log_label;
                labels[1] = .{
                    .text = status,
                    .alignment = .bottom_left,
                };
                break :blk labels;
            };

            const job_log_bordered: vxfw.Border = .{
                .child = text.widget(),
                .labels = labels,
                .style = .{
                    .fg = if (areas.job_log.selected) COLOR_SELECTED else .default,
                },
            };

            const prev_child = children.items[0];
            children.appendAssumeCapacity(.{
                .origin = .{
                    .row = prev_child.origin.row + prev_child.surface.size.height,
                    .col = 0,
                },
                .surface = try job_log_bordered.draw(ctx.withConstraints(
                    .{ .width = max.width, .height = areas.job_log.height },
                    .{ .width = max.width, .height = areas.job_log.height },
                )),
            });
        }

        return .{
            .size = max,
            .widget = self.widget(),
            .buffer = &.{},
            .children = try children.toOwnedSlice(ctx.arena),
        };
    }

    fn drawRunSurfaceTypeErased(
        ptr: *anyopaque,
        ctx: vxfw.DrawContext,
    ) AllocError!vxfw.Surface {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        return self.drawRunSurface(ctx);
    }

    /// Draw the surface for showing the currently selected or active run
    fn drawRunSurface(
        self: *TaskView,
        ctx: vxfw.DrawContext,
    ) AllocError!vxfw.Surface {
        const run_snap = self.displayedRun() orelse return .{
            .size = ctx.max.size(),
            .widget = self.widget(),
            .buffer = &.{},
            .children = &.{},
        };

        var scratch: [512]u8 = undefined;
        var start_buf: [64]u8 = undefined;
        var end_buf: [64]u8 = undefined;
        var buffer = try std.ArrayList(u8).initCapacity(ctx.arena, 128);

        var text_height: u16 = 0;

        switch (run_snap.state) {
            .wait => {
                try buffer.appendSlice(
                    ctx.arena,
                    std.fmt.bufPrint(&scratch, "Waiting for trigger...\n", .{}) catch "",
                );
                text_height = 1;
            },
            .run => |*run| {
                const start_d = date.timestampToDateTime(@intCast(run.start_time));
                try buffer.appendSlice(ctx.arena, std.fmt.bufPrint(&scratch,
                    \\Run {d}: {s}
                    \\Started: {s}
                , .{
                    run.run_id,
                    @tagName(run.status),
                    start_d.fmt(&start_buf) catch "",
                }) catch "");
                text_height = 2;
            },
            .completed => |meta| {
                const start_d = date.timestampToDateTime(@intCast(meta.start_time));
                const end_d = if (meta.end_time) |e|
                    date.timestampToDateTime(@intCast(e))
                else
                    null;
                try buffer.appendSlice(ctx.arena, std.fmt.bufPrint(&scratch,
                    \\Run {d}: {s}
                    \\Time: {s} - {s}
                    \\Completed jobs: {d}/{d}
                , .{
                    meta.run_id orelse 0,
                    @tagName(meta.status),
                    start_d.fmt(&start_buf) catch "",
                    if (end_d) |e| e.fmt(&end_buf) catch "" else "",
                    meta.jobs_completed,
                    meta.jobs_total,
                }) catch "");
                text_height = 3;
            },
        }
        const run_text: vxfw.Text = .{ .text = try buffer.toOwnedSlice(ctx.arena) };

        var children = try ctx.arena.alloc(vxfw.SubSurface, 2);
        children[0] = .{
            .origin = .{ .row = 0, .col = 0 },
            .surface = try run_text.draw(ctx),
        };

        const job_area_origin: vxfw.RelativePoint = .{
            .row = text_height + 1,
            .col = 0,
        };

        const max = ctx.max.size();
        const list_height = max.height -| @as(u16, @intCast(job_area_origin.row));
        children[1] = .{
            .origin = job_area_origin,
            .surface = try self.job_list.draw(ctx.withConstraints(
                .{ .width = 1, .height = 1 },
                .{ .width = max.width, .height = list_height },
            )),
        };

        return .{
            .size = ctx.max.size(),
            .widget = self.widget(),
            .buffer = &.{},
            .children = children,
        };
    }

    /// Build the widget for run list item at the index
    fn runListItemWidget(ptr: *const anyopaque, idx: usize, _: usize) ?vxfw.Widget {
        const self: *const @This() = @ptrCast(@alignCast(ptr));
        const task = self.task orelse return null;
        if (idx >= task.details.past_runs.len) return null;
        const item = &task.details.past_runs[idx];
        const meta = &item.state.completed;

        const DrawFnType = *const fn (*anyopaque, vxfw.DrawContext) AllocError!vxfw.Surface;
        const drawFn: DrawFnType = blk: {
            // Selected run
            if (self.selected_run_id) |id| if (id == meta.run_id.?) break :blk struct {
                fn draw(opq: *anyopaque, ctx: vxfw.DrawContext) AllocError!vxfw.Surface {
                    const run_meta: *const data.TaskRunMetadata = @ptrCast(@alignCast(opq));
                    var segments = try ctx.arena.alloc(vxfw.RichText.TextSpan, 2);
                    var text: vxfw.RichText = .{ .text = segments };

                    const tag: StatusText = switch (run_meta.status) {
                        .success => |s| .{ .text = @tagName(s), .color = COLOR_GREEN },
                        .failed, .interrupted => |s| .{
                            .text = @tagName(s),
                            .color = COLOR_RED,
                        },
                        else => |s| .{ .text = @tagName(s) },
                    };

                    segments[0] = .{
                        .text = try std.fmt.allocPrint(ctx.arena, "{d} ", .{
                            run_meta.run_id orelse 0,
                        }),
                        .style = .{ .fg = COLOR_SELECTED },
                    };
                    segments[1] = .{
                        .text = try std.fmt.allocPrint(ctx.arena, "{s}", .{tag.text}),
                        .style = .{ .fg = tag.color },
                    };

                    return text.draw(ctx);
                }
            }.draw;
            // Not selected
            break :blk struct {
                fn draw(opq: *anyopaque, ctx: vxfw.DrawContext) AllocError!vxfw.Surface {
                    const run_meta: *const data.TaskRunMetadata = @ptrCast(@alignCast(opq));
                    var segments = try ctx.arena.alloc(vxfw.RichText.TextSpan, 2);
                    var text: vxfw.RichText = .{ .text = segments };

                    const tag: StatusText = switch (run_meta.status) {
                        .success => |s| .{ .text = @tagName(s), .color = COLOR_GREEN },
                        .failed, .interrupted => |s| .{
                            .text = @tagName(s),
                            .color = COLOR_RED,
                        },
                        else => |s| .{ .text = @tagName(s) },
                    };

                    segments[0] = .{
                        .text = try std.fmt.allocPrint(ctx.arena, "{d} ", .{
                            run_meta.run_id orelse 0,
                        }),
                    };
                    segments[1] = .{
                        .text = try std.fmt.allocPrint(ctx.arena, "{s}", .{tag.text}),
                        .style = .{ .fg = tag.color },
                    };

                    return text.draw(ctx);
                }
            }.draw;
        };
        return .{ .userdata = meta, .drawFn = drawFn };
    }

    /// Build the widget for job list item at the index
    fn jobListItemWidget(ptr: *const anyopaque, idx: usize, _: usize) ?vxfw.Widget {
        const self: *const @This() = @ptrCast(@alignCast(ptr));
        const run = self.displayedRun() orelse return null;
        if (idx >= run.jobs.len) return null;
        const job_item = &run.jobs[idx];

        const drawFn = struct {
            fn draw(opq: *anyopaque, ctx: vxfw.DrawContext) AllocError!vxfw.Surface {
                const job: *const snap.JobSnapshot = @ptrCast(@alignCast(opq));
                var segments = try ctx.arena.alloc(vxfw.RichText.TextSpan, 3);
                var text: vxfw.RichText = .{ .text = segments };

                const tag: StatusText = switch (job.status) {
                    .success => |s| .{ .text = @tagName(s), .color = COLOR_GREEN },
                    .failed, .interrupted => |s| .{
                        .text = @tagName(s),
                        .color = COLOR_RED,
                    },
                    .pending => |s| .{ .text = @tagName(s), .color = COLOR_YELLOW },
                    .running => |s| .{ .text = @tagName(s), .color = COLOR_CYAN },
                    .syncing => .{ .text = "Syncing workspace", .color = COLOR_CYAN },
                    .finalizing => .{
                        .text = if (job.post_job_activity) |activity|
                            activity.label()
                        else
                            "Finalizing",
                        .color = COLOR_CYAN,
                    },
                };

                segments[0] = .{
                    .text = try std.fmt.allocPrint(ctx.arena, "{s:<10}", .{
                        job.job_name,
                    }),
                };
                segments[1] = .{
                    .text = try std.fmt.allocPrint(ctx.arena, "{s}", .{tag.text}),
                    .style = .{ .fg = tag.color },
                };
                // Time taken
                segments[2] = if (job.start_time_ms != null and job.end_time_ms != null)
                    .{
                        .text = try std.fmt.allocPrint(ctx.arena, " {d}s", .{
                            @divFloor(
                                @max(0, job.end_time_ms.? - job.start_time_ms.?),
                                std.time.ms_per_s,
                            ),
                        }),
                        .style = .{ .dim = true },
                    }
                else
                    .{ .text = "" };

                return text.draw(ctx);
            }
        }.draw;

        return .{ .userdata = job_item, .drawFn = drawFn };
    }

    /// Get a log chunk for the job
    fn getJobLog(
        self: *@This(),
        arena: std.mem.Allocator,
        job: *const snap.JobSnapshot,
        area: struct { height: u16, width: u16 },
    ) []const u8 {
        var vstate = &self.log_view_state;
        vstate.last_view_width = area.width;
        vstate.last_view_height = area.height;

        const prev_file_size = vstate.file_size;
        vstate.file_size = 0;

        const run_id: u64 = blk: {
            if (self.selected_run_id) |id| break :blk id;
            const run = self.displayedRun() orelse return &.{};
            break :blk switch (run.state) {
                .run => |r| r.run_id,
                .completed => |meta| meta.run_id orelse return &.{},
                .wait => return &.{},
            };
        };

        const max_bytes: usize = @max(
            16 * 1024,
            @as(usize, area.width) * @as(usize, area.height) * 32,
        );
        const max_lines: usize = @intCast(@max(area.height, 1));

        // Set anchor if not set and not following
        if (!vstate.follow and
            vstate.anchor_file_end_offset == null and prev_file_size != 0)
        {
            vstate.anchor_file_end_offset = prev_file_size;
        }

        const read_options: data.DataStore.LogReadOptions = blk: {
            if (vstate.follow) break :blk .{
                .skip_lines_from_end = 0,
                .end_offset = null,
                .advance_end_by_lines = 0,
                .max_lines = max_lines,
                .max_bytes = max_bytes,
            };
            break :blk .{
                .skip_lines_from_end = vstate.skip_lines_from_end,
                .end_offset = vstate.anchor_file_end_offset,
                .advance_end_by_lines = vstate.anchor_advance_lines,
                .max_lines = max_lines,
                .max_bytes = max_bytes,
            };
        };

        const datastore = self.parent.model.taskmanager.datastore;

        // Read logs
        const res = datastore.readJobLogWindow(
            arena,
            self.task.?.data.meta.id,
            run_id,
            job.job_name,
            read_options,
        ) catch .{ &.{}, 0, 0, 0 };

        const log_text = res.@"0";
        const file_size = res.@"1";
        const max_skip = res.@"2";
        const file_end_pos = res.@"3";

        vstate.max_skip_lines = max_skip;
        vstate.file_size = file_size;

        if (vstate.follow) {
            vstate.skip_lines_from_end = 0;
            vstate.anchor_file_end_offset = null;
            vstate.anchor_advance_lines = 0;
        } else {
            if (vstate.anchor_file_end_offset == null and file_size != 0)
                vstate.anchor_file_end_offset = file_size;

            // Update anchor
            if (vstate.anchor_file_end_offset) |*a| {
                a.* = @min(file_end_pos, file_size);
            }
            vstate.anchor_advance_lines = 0;

            vstate.skip_lines_from_end = @min(
                vstate.skip_lines_from_end,
                vstate.max_skip_lines,
            );

            // Continue following if at the end of the currenly read log file
            if (vstate.skip_lines_from_end == 0 and
                vstate.anchor_file_end_offset != null and
                vstate.anchor_file_end_offset.? == file_size)
            {
                vstate.follow = true;
                vstate.anchor_file_end_offset = null;
            }
        }

        return log_text;
    }

    /// Reset the selected run and the list cursors.
    fn resetView(self: *@This()) void {
        self.display_job_log = false;
        self.log_view_state = .{};
        self.selected_run_id = null;
        self.auto_pinned = false;
        self.task_runs_list_view.cursor = 0;
        self.task_runs_list_view.scroll = .{};
        self.job_list.cursor = 0;
        self.job_list.scroll = .{};
    }

    /// Set the data for the selected task
    fn setData(
        self: *@This(),
        selected: ?*const snap.TaskSnapshot,
        task_details: ?*const snap.TaskDetail,
    ) void {
        self.task = if (selected != null and task_details != null) .{
            .data = selected.?,
            .details = task_details.?,
        } else null;

        var runs_n: usize = 0;
        var jobs_n: usize = 0;

        if (self.task) |task| {
            // Drop the selected run when it is no longer displayed
            if (self.selected_run_id) |pinned| {
                if (!pinnedRunDisplayed(task.details, pinned)) {
                    self.selected_run_id = null;
                    self.display_job_log = false;
                    self.log_view_state = .{};
                }
            }
            runs_n = task.details.past_runs.len;
            if (task.details.selected_run) |selected_run| {
                jobs_n = selected_run.jobs.len;
            } else if (task.details.active_run) |active| {
                jobs_n = active.jobs.len;
            }
        }

        // Set list counts and clamp the cursors in bounds
        setListCount(&self.task_runs_list_view, runs_n);
        setListCount(&self.job_list, jobs_n);
    }

    /// Set selected run to null and reset job list
    fn resetSelectedRun(self: *@This()) void {
        if (self.selected_run_id == null) return;
        self.selected_run_id = null;
        self.auto_pinned = false;
        var jobs_n: usize = 0;
        if (self.task) |task| {
            if (task.details.active_run) |a| jobs_n = a.jobs.len;
        }
        self.job_list.cursor = 0;
        setListCount(&self.job_list, jobs_n);
    }

    /// Stop showing the selected run run.
    fn detachRun(self: *@This()) void {
        self.selected_run_id = null;
        self.auto_pinned = false;
        self.display_job_log = false;
        self.log_view_state = .{};
        self.job_list.cursor = 0;
        self.job_list.ensureScroll();
    }

    /// Set the selected run from the runs list
    fn selectRunFromList(self: *@This()) !void {
        const selected = self.selectedRunFromList() orelse {
            self.selected_run_id = null;
            self.auto_pinned = false;
            return;
        };
        self.selected_run_id = selected.state.completed.run_id;
        self.auto_pinned = false;
        try self.parent.updateSelected();
        self.job_list.cursor = 0;
    }

    /// Get the displayed task run
    fn displayedRun(self: *const TaskView) ?*const snap.RunSnapshot {
        const task = self.task orelse return null;
        if (task.details.selected_run) |selected| return selected;
        if (task.details.active_run) |*a| return a;
        return null;
    }

    /// Check if the run with `pinned` id is the currently displayed run.
    fn pinnedRunDisplayed(
        details: *const snap.TaskDetail,
        pinned: u64,
    ) bool {
        if (details.selected_run) |selected| {
            if (selected.state == .completed and
                selected.state.completed.run_id == pinned) return true;
        }
        if (details.active_run) |*active| {
            if (active.state == .run and
                active.state.run.run_id == pinned) return true;
        }
        return false;
    }

    /// Select the job under the cursor from the job list
    fn selectCurrentJob(self: *@This()) void {
        self.display_job_log = false;
        _ = self.selectedJobFromList() orelse return;
        // Pin the displayed run
        if (self.selected_run_id == null) {
            if (self.displayedRun()) |run| switch (run.state) {
                .run => |r| {
                    self.selected_run_id = r.run_id;
                    self.auto_pinned = false;
                },
                .completed => |meta| {
                    self.selected_run_id = meta.run_id;
                    self.auto_pinned = false;
                },
                .wait => {},
            };
        }
        self.display_job_log = true;
        self.log_view_state = .{};
    }

    /// Get the currently selected run from the list
    fn selectedRunFromList(self: *@This()) ?*snap.RunSnapshot {
        const task = self.task orelse return null;
        const list_view = self.task_runs_list_view;
        if (list_view.cursor >= task.details.past_runs.len) return null;
        return &task.details.past_runs[list_view.cursor];
    }

    /// Get the currently selected job from the list
    fn selectedJobFromList(self: *@This()) ?*snap.JobSnapshot {
        const run = self.displayedRun() orelse {
            self.display_job_log = false;
            return null;
        };
        if (self.job_list.cursor >= run.jobs.len) return null;
        return &run.jobs[self.job_list.cursor];
    }
};

const TaskListItem = struct {
    task: *const snap.TaskSnapshot,
    model: *Model,

    fn widget(self: *@This()) Widget {
        return .{ .userdata = self, .drawFn = drawTypeErased };
    }

    fn drawTypeErased(
        ptr: *anyopaque,
        ctx: vxfw.DrawContext,
    ) AllocError!vxfw.Surface {
        var self: *@This() = @ptrCast(@alignCast(ptr));

        const width_opt = ctx.max.width;
        const width: u16 = if ((width_opt orelse 0) >= 1) width_opt.? else 20;
        return self.draw(ctx.withConstraints(
            .{ .width = 1, .height = 1 },
            .{ .width = width, .height = 1 },
        ));
    }

    fn draw(self: *@This(), ctx: vxfw.DrawContext) AllocError!vxfw.Surface {
        const w: usize = @intCast(@max(ctx.max.width orelse 0, 1));

        var segments = try ctx.arena.alloc(vxfw.RichText.TextSpan, 3);
        var text: vxfw.RichText = .{ .text = segments };

        const tag: StatusText = blk: {
            // Unseen finished results are highlighted until the task is
            // checked by selecting it.
            if (!self.task.status.isActiveRun()) {
                if (self.model.unseenRun(self.task)) |last| {
                    break :blk .{
                        .text = @tagName(last.status),
                        .color = switch (last.status) {
                            .success => COLOR_GREEN,
                            .failed => COLOR_RED,
                            else => COLOR_YELLOW,
                        },
                    };
                }
            }
            break :blk switch (self.task.status) {
                .inactive => .{},
                .waiting => |s| .{ .text = @tagName(s), .color = COLOR_YELLOW },
                .running, .finalizing => |s| .{ .text = @tagName(s), .color = COLOR_CYAN },
                else => |s| .{ .text = @tagName(s) },
            };
        };

        // Truncate name if there isn't enough space for the status
        const has_tag = tag.text.len != 0;
        const sep: []const u8 = if (has_tag) " " else "";

        const status_w: usize, const sep_w: usize = if (has_tag)
            .{ ctx.stringWidth(tag.text), 1 }
        else
            .{ 0, 0 };

        var name_txt: []const u8 = "";
        var status_txt: []const u8 = "";

        if (!has_tag) {
            name_txt = try truncateWithEllipsis(ctx.arena, self.task.meta.name, w);
        } else if (status_w >= w) {
            // No room for the name at all
            status_txt = try truncateWithEllipsis(ctx.arena, tag.text, w);
        } else {
            const name_w = w - status_w - sep_w;
            name_txt = try truncateWithEllipsis(ctx.arena, self.task.meta.name, name_w);
            status_txt = tag.text;
        }

        segments[0] = .{ .text = name_txt };
        segments[1] = .{ .text = sep };
        segments[2] = .{ .text = status_txt, .style = .{ .fg = tag.color } };

        return text.draw(ctx);
    }
};

/// Check if pressed key is exit key
fn keyQuit(key: vaxis.Key) bool {
    return key.matches('c', .{ .ctrl = true }) or key.matches('q', .{});
}

/// Check if pressed key is up
fn keyUp(key: vaxis.Key) bool {
    return key.matches('k', .{ .ctrl = false }) or key.matches(vaxis.Key.up, .{});
}

/// Check if pressed key is down
fn keyDown(key: vaxis.Key) bool {
    return key.matches('j', .{ .ctrl = false }) or key.matches(vaxis.Key.down, .{});
}

/// Allocate a string containing `n` spaces.
fn repeatSpaces(arena: std.mem.Allocator, n: usize) ![]const u8 {
    if (n == 0) return "";
    const buf = try arena.alloc(u8, n);
    @memset(buf, ' ');
    return buf;
}

/// Truncate the string to fit into the max_len.
/// Ends in an ellipsis '...' if the content is too long.
fn truncateWithEllipsis(
    arena: std.mem.Allocator,
    s: []const u8,
    max_len: usize,
) ![]const u8 {
    if (max_len == 0) return "";
    if (s.len <= max_len) return s;
    if (max_len <= 3) return try arena.dupe(u8, s[0..max_len]);
    return try std.fmt.allocPrint(arena, "{s}...", .{s[0 .. max_len - 3]});
}

test "event loss refreshes unchanged task state and clears stale transfer progress" {
    var env = try core.testing.TestEnv.init();
    defer env.deinit();
    const tm = try core.TaskManager.initWithOptions(env.io, env.gpa, 1, .{ .data_dir = env.data_dir });
    defer tm.deinit();
    const path = try env.createTaskFile("loss.yml",
        \\name: recovery
        \\id: 501
        \\jobs:
        \\  noop:
        \\    steps: []
    );
    defer env.gpa.free(path);
    _ = try tm.loadOrCreateWithPath(path, .{});
    var failing = std.testing.FailingAllocator.init(env.gpa, .{});
    const model = try Model.init(failing.allocator(), tm);
    defer model.deinit();
    const small = try tm.subscribeEventsWithOptions(.{ .capacity = 1, .overflow = .drop_newest });
    model.events.deinit();
    model.events = small;
    try model.refresh();
    const old_list = model.snapshot.tasks.ptr;
    const old_detail = model.snapshot.selected_task.?.task_id.ptr;
    const revision = model.tasks_revision;
    const progress: core.TaskManager.Event = .{ .sync_progress = .{
        .task_id = 501,
        .dispatch_id = 1,
        .mode = .ephemeral,
        .direction = .push,
        .leg = .workspace,
        .phase = .progress,
        .files_done = 1,
        .bytes_done = 3,
        .duration_ms = 1,
    } };
    tm.event_hub.publish(progress);
    try model.refresh();
    try std.testing.expect(model.sync_progress.contains(1));
    try std.testing.expectEqual(old_list, model.snapshot.tasks.ptr);

    // Keep progress queued while its final notification is dropped.
    tm.event_hub.publish(progress);
    var finished = progress;
    finished.sync_progress.phase = .finished;
    tm.event_hub.publish(finished);
    tm.event_hub.publish(.wake);
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, model.refresh());
    try std.testing.expect(model.recovery_pending);
    try std.testing.expectEqual(2, small.lossCount());
    try std.testing.expectEqual(old_list, model.snapshot.tasks.ptr);
    try std.testing.expectEqual(0, model.sync_progress.count());

    failing.fail_index = std.math.maxInt(usize);
    tm.event_hub.publish(progress);
    try model.refresh();
    try std.testing.expect(model.sync_progress.contains(1));
    try std.testing.expect(!model.recovery_pending);
    try std.testing.expectEqual(revision, model.tasks_revision);
    try std.testing.expect(old_list != model.snapshot.tasks.ptr);
    try std.testing.expect(old_detail != model.snapshot.selected_task.?.task_id.ptr);
    try std.testing.expect(model.info.text == null);
    const recovered = model.snapshot.tasks.ptr;
    try model.refresh();
    try std.testing.expectEqual(recovered, model.snapshot.tasks.ptr);
}

test "TUI receives loss even when no events could be queued" {
    var env = try core.testing.TestEnv.init();
    defer env.deinit();
    var failing = std.testing.FailingAllocator.init(env.gpa, .{});
    const tm = try core.TaskManager.initWithOptions(env.io, failing.allocator(), 1, .{ .data_dir = env.data_dir });
    defer tm.deinit();
    const model = try Model.init(env.gpa, tm);
    defer model.deinit();
    failing.fail_index = failing.alloc_index;
    tm.event_hub.publish(.wake);
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expectEqual(0, model.events.len());
    try model.refresh();
    try std.testing.expect(model.info.text == null);
    try std.testing.expect(model.events.tryReceive() == null);
    tm.event_hub.publish(.{ .info = .{ .task_id = 1, .msg = try core.SharedBytes.init(tm.gpa, "resumed") } });
    try model.refresh();
    try std.testing.expectEqualStrings("Info: task 1 resumed", model.info.text.?);
}
