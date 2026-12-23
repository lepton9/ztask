const std = @import("std");
const parse = @import("parse.zig");
const task_types = @import("types/task.zig");
const Task = task_types.Task;
const Trigger = task_types.Trigger;

/// A temporary trigger for one submission. String values are borrowed.
pub const TempTrigger = union(enum) {
    /// Run the task when the file or directory changes.
    watch: []const u8,
    /// Run when the file/directory or any subdirectory changes.
    watch_recursive: []const u8,
    /// Run daily at the given time (UTC).
    time: []const u8,
    /// Run at fixed intervals.
    interval: []const u8,
};

pub const Diagnostic = union(enum) {
    none,
    duplicate,
    invalid_time: struct {
        kind: std.meta.Tag(TempTrigger),
        value: []const u8,
    },
};

pub const Options = struct {
    /// Absolute caller directory. Defaults to the process working directory.
    cwd: ?[]const u8 = null,
    /// Optional error context. Values borrow from the inputs.
    diagnostic: ?*Diagnostic = null,
};

/// Apply a batch to a submission's in-memory task using its allocator.
/// Existing watches use the task cwd. Temporary watches use the caller cwd.
pub fn apply(
    io: std.Io,
    gpa: std.mem.Allocator,
    task: *Task,
    inputs: []const TempTrigger,
    options: Options,
) !void {
    if (options.diagnostic) |d| d.* = .none;
    if (inputs.len == 0) return;

    var staged = try std.ArrayList(Trigger).initCapacity(
        gpa,
        task.triggers.items.len + inputs.len,
    );
    errdefer {
        for (staged.items) |t| t.deinit(gpa);
        staged.deinit(gpa);
    }

    // Keep symlinks intact until the watch path (including any "..") is joined.
    const joined_cwd = if (task.cwd) |cwd| blk: {
        if (std.fs.path.isAbsolute(cwd)) break :blk null;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const caller = options.cwd orelse
            buf[0 .. std.Io.Dir.cwd().realPathFile(io, ".", &buf) catch
                return error.CwdUnavailable];
        break :blk try std.fs.path.join(gpa, &.{ caller, cwd });
    } else null;
    defer if (joined_cwd) |path| gpa.free(path);
    const base = joined_cwd orelse task.cwd orelse options.cwd;
    for (task.triggers.items) |existing| {
        staged.appendAssumeCapacity(switch (existing) {
            .watch => |watch| .{ .watch = try watch.resolve(io, gpa, base) },
            .interval, .time => existing,
        });
    }

    for (inputs) |input| {
        const trigger: Trigger = switch (input) {
            .watch, .watch_recursive => |path| .{
                .watch = .{
                    .path = try task_types.normalizePath(io, gpa, path, .{
                        .base = options.cwd,
                    }),
                    .recursive = input == .watch_recursive,
                },
            },
            .time, .interval => |str| blk: {
                const value = parse.parseTime(str) catch |err| {
                    if (options.diagnostic) |d| d.* = .{ .invalid_time = .{
                        .kind = std.meta.activeTag(input),
                        .value = str,
                    } };
                    return err;
                };
                break :blk if (input == .time) .{ .time = value } else .{ .interval = value };
            },
        };
        for (staged.items) |existing| {
            if (existing.eql(trigger)) {
                trigger.deinit(gpa);
                if (options.diagnostic) |d| d.* = .duplicate;
                return error.DuplicateTrigger;
            }
        }
        staged.appendAssumeCapacity(trigger);
    }

    for (task.triggers.items) |t| t.deinit(gpa);
    task.triggers.deinit(gpa);
    task.triggers = staged;
}

test "temporary watches use caller cwd and preserve task watches and scope" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const task = try Task.init(gpa, "test");
    defer task.deinit(gpa);
    task.cwd = try gpa.dupe(u8, "project");
    try task.addTrigger(gpa, .{ .watch = .{ .path = try gpa.dupe(u8, "src") } });

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const caller = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(caller);
    try apply(io, gpa, task, &.{
        .{ .watch = "src" },
        .{ .watch_recursive = "src" },
        .{ .time = "12:30" },
        .{ .interval = "00:05" },
    }, .{ .cwd = caller });
    const triggers = task.triggers.items;
    try std.testing.expectEqual(5, triggers.len);
    const original = try std.fs.path.join(gpa, &.{ caller, "project", "src" });
    defer gpa.free(original);
    const temporary = try std.fs.path.join(gpa, &.{ caller, "src" });
    defer gpa.free(temporary);
    try std.testing.expectEqualStrings(original, triggers[0].watch.path);
    try std.testing.expectEqualStrings(temporary, triggers[1].watch.path);
    try std.testing.expectEqualStrings(temporary, triggers[2].watch.path);
    try std.testing.expect(!triggers[1].watch.recursive and triggers[2].watch.recursive);
    try std.testing.expectEqual(12, triggers[3].time.h);
    try std.testing.expectEqual(5, triggers[4].interval.min);
}

test "temporary trigger failures leave the original task unchanged" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const task = try Task.init(gpa, "test");
    defer task.deinit(gpa);
    try task.addTrigger(gpa, .{ .watch = .{ .path = try gpa.dupe(u8, "src") } });
    var diag: Diagnostic = .none;
    const opts: Options = .{ .diagnostic = &diag };
    try std.testing.expectError(error.DuplicateTrigger, apply(io, gpa, task, &.{
        .{ .time = "12:30" }, .{ .watch = "./src" },
    }, opts));
    try std.testing.expect(diag == .duplicate);
    try std.testing.expectError(error.DuplicateTrigger, apply(io, gpa, task, &.{
        .{ .watch = "other" }, .{ .watch = "./other" },
    }, .{}));
    try std.testing.expectError(error.InvalidTriggerHour, apply(io, gpa, task, &.{
        .{ .watch = "other" }, .{ .interval = "25:00" },
    }, opts));
    try std.testing.expectEqual(.interval, diag.invalid_time.kind);
    try std.testing.expectEqualStrings("25:00", diag.invalid_time.value);
    try std.testing.expectEqual(1, task.triggers.items.len);
    try std.testing.expectEqualStrings("src", task.triggers.items[0].watch.path);
}

test "temporary triggers resolve parent components before following task cwd symlinks" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "nested/project");
    try tmp.dir.symLink(io, "nested/project", "link", .{ .is_directory = true });
    const caller = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(caller);
    const task = try Task.init(gpa, "test");
    defer task.deinit(gpa);
    task.cwd = try gpa.dupe(u8, "link");
    try task.addTrigger(gpa, .{ .watch = .{ .path = try gpa.dupe(u8, "../src") } });

    try std.testing.expectError(error.DuplicateTrigger, apply(io, gpa, task, &.{
        .{ .watch = "src" },
    }, .{ .cwd = caller }));
}
