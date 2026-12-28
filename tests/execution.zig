const std = @import("std");
const ztask = @import("ztask");
const testing = std.testing;

test "headless submission reports completion and persists the run" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cwd);
    const data_dir = try std.fs.path.join(gpa, &.{ cwd, "data" });
    defer gpa.free(data_dir);

    // A portable command with an observable effect in the caller's directory.
    try tmp.dir.writeFile(io, .{ .sub_path = "fixture.zig", .data = "const answer=42;" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "task.yml",
        .data =
        \\name: Format
        \\id: headless
        \\jobs:
        \\  format:
        \\    steps:
        \\      - command: "zig fmt fixture.zig"
        ,
    });

    {
        const manager = try ztask.TaskManager.initWithOptions(io, gpa, 1, .{ .data_dir = data_dir });
        defer manager.deinit();
        const resolution = try ztask.submission.resolve(manager, .{ .path = "task.yml" }, &.{}, .{
            .cwd = cwd,
            .no_remote = true,
        });
        try testing.expect(resolution == .selected);
        const task = resolution.selected;
        try testing.expectEqualStrings("headless", task.id.fmt());

        const events = try manager.subscribeEvents();
        defer events.deinit();
        try manager.startWithOptions(.{ .remote = false });
        var result = try ztask.submission.start(manager, &.{task}, .{});
        defer result.deinit(gpa);
        if (result.failed.items.len != 0) return result.failed.items[0].err;
        try testing.expectEqual(1, result.started.items.len);

        // A one-shot task publishes run_finished before it becomes idle.
        try manager.waitUntilIdle(.{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } });
        var finished: usize = 0;
        while (events.tryNext()) |event| {
            defer event.deinit(gpa);
            switch (event) {
                .run_finished => |run| {
                    try testing.expectEqual(task.id.value, run.task_id);
                    try testing.expectEqual(.success, run.status);
                    finished += 1;
                },
                .err => |failure| return failure.err,
                else => {},
            }
        }
        try testing.expectEqual(1, finished);
        try manager.stop();
    }

    const output = try tmp.dir.readFileAlloc(io, "fixture.zig", gpa, .limited(1024));
    defer gpa.free(output);
    try testing.expectEqualStrings("const answer = 42;\n", output);

    // Reopen the store through a fresh manager so the in-memory cache cannot satisfy the check.
    const reopened = try ztask.TaskManager.initWithOptions(io, gpa, 1, .{ .data_dir = data_dir });
    defer reopened.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const history = try reopened.buildTaskState(arena.allocator(), "headless", .{});
    try testing.expectEqual(1, history.total_runs);
    try testing.expectEqual(1, history.past_runs.len);
    const state = history.past_runs[0].state;
    try testing.expect(state == .completed);
    const run = state.completed;
    try testing.expectEqualStrings("headless", run.task_id);
    try testing.expectEqual(.success, run.status);
    try testing.expectEqual(1, run.jobs_total);
    try testing.expectEqual(1, run.jobs_completed);
}
