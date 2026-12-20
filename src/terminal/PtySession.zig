//! One job's terminal. The runner owns each step's child and PTY master.
//! A viewer can supply input and resize at any time, including between steps.
//! The sink runs on the runner thread and must never block on a viewer.

const std = @import("std");
const builtin = @import("builtin");
const Ring = @import("Ring.zig");
const Child = switch (builtin.os.tag) {
    .linux => @import("linux/Pty.zig"),
    else => @import("unsupported.zig").Pty,
};
const Wake = Child.Wake;
const Self = @This();

pub const supported = Child != @import("unsupported.zig").Pty;
pub const Size = @import("types.zig").Size;
pub const input_capacity = 64 * 1024;
// Drain queued output after the step exits, even if a descendant keeps writing.
const final_drain_limit = 64 * 1024;

pub const Sink = struct {
    context: *anyopaque,
    /// Return Backpressure to retry the same bytes, or another error to abort.
    output: *const fn (*anyopaque, []const u8) anyerror!void,
    /// Report input bytes only once the PTY accepts them.
    consumed: ?*const fn (*anyopaque, usize) anyerror!void = null,
};

io: std.Io,
env: ?*const std.process.Environ.Map,
sink: Sink,
term: []const u8,
mutex: std.Io.Mutex = .init,
size: Size,
storage: [input_capacity]u8 = undefined,
input: Ring = undefined,
event: Wake = undefined,

pub fn init(self: *Self) !void {
    self.event = try Wake.init();
    self.input = .{ .storage = &self.storage };
}

pub fn deinit(self: *Self) void {
    self.event.deinit();
}

/// Notify after cancellation or when the sink regains capacity.
pub fn wake(self: *Self) void {
    self.event.signal();
}

pub fn write(self: *Self, bytes: []const u8) !void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    try self.input.append(bytes);
    self.wake();
}

pub fn resize(self: *Self, size: Size) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.size = size;
    self.wake();
}

fn currentSize(self: *Self) Size {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.size;
}

/// Write buffered input to the child PTY. Applies a resize before
/// writing if the size changed.
fn flushInput(self: *Self, child: *Child, size: *Size) !bool {
    const n = blk: {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!std.meta.eql(self.size, size.*)) {
            try child.resize(self.size);
            size.* = self.size;
        }
        if (self.input.len == 0) return false;
        const n = try child.write(self.input.front());
        if (n == 0) return true;
        self.input.consume(n);
        break :blk n;
    };
    if (self.sink.consumed) |notify| try notify(self.sink.context, n);
    return true;
}

/// Run a step to completion.
pub fn run(
    self: *Self,
    gpa: std.mem.Allocator,
    argv: []const []const u8,
    cwd: ?[]const u8,
    running: *const std.atomic.Value(bool),
) !std.process.Child.Term {
    if (!supported) return error.PtyUnsupported;
    if (argv.len == 0 or argv[0].len == 0) return error.InvalidArgument;
    if (!running.load(.acquire)) return error.Interrupted;
    var size = self.currentSize();
    var child = try Child.spawn(self.io, gpa, argv, cwd, size, self.env, self.term, self.event, running);
    defer child.deinit();
    var buf: [16384]u8 = undefined;
    var eof = false;
    var buffered: usize = 0;
    var remaining: usize = final_drain_limit;
    while (running.load(.acquire)) {
        const exited = try child.checkExited();
        const writing = !exited and !eof and try self.flushInput(&child, &size);
        if (!eof and buffered == 0) {
            if (remaining == 0) return child.reap();
            buffered = try child.read(buf[0..@min(buf.len, remaining)]) orelse blk: {
                eof = true;
                break :blk 0;
            };
            if (exited) remaining -= buffered;
        }
        if (buffered != 0) {
            self.sink.output(self.sink.context, buf[0..buffered]) catch |err| switch (err) {
                error.Backpressure => {
                    try child.wait(self.event, false, writing);
                    continue;
                },
                else => return err,
            };
            buffered = 0;
            continue;
        }
        if (exited) return child.reap();
        try child.wait(self.event, !eof, writing);
    }
    return error.Interrupted;
}

test "pty_session_retries_output_and_distinguishes_exec_failure_from_exit_127" {
    if (!supported or builtin.os.tag == .windows) return error.SkipZigTest;
    const Capture = struct {
        session: *Self = undefined,
        blocked: bool = true,
        bytes: std.ArrayList(u8) = .empty,

        fn output(ctx: *anyopaque, data: []const u8) !void {
            const capture: *@This() = @ptrCast(@alignCast(ctx));
            if (capture.blocked) {
                capture.blocked = false;
                capture.session.wake();
                return error.Backpressure;
            }
            try capture.bytes.appendSlice(std.testing.allocator, data);
        }
    };
    const gpa = std.testing.allocator;
    var capture: Capture = .{};
    defer capture.bytes.deinit(gpa);
    var session: Self = .{
        .io = std.testing.io,
        .env = null,
        .term = "vt100",
        .size = .{ .rows = 24, .cols = 80 },
        .sink = .{ .context = &capture, .output = Capture.output },
    };
    try session.init();
    defer session.deinit();
    capture.session = &session;
    const running = std.atomic.Value(bool).init(true);
    const term = try session.run(gpa, &.{ "sh", "-c", "printf 'one\\000two'; exit 127" }, null, &running);
    try std.testing.expectEqual(127, term.exited);
    try std.testing.expectEqualStrings("one\x00two", capture.bytes.items);
    try std.testing.expectError(error.PtyExecFailed, session.run(gpa, &.{"/no/such/ztask-command"}, null, &running));
}

test "pty resolves empty PATH components in child cwd and rejects invalid startup" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", "/missing:");
    const Discard = struct {
        fn output(_: *anyopaque, _: []const u8) !void {}
    };
    var running = std.atomic.Value(bool).init(false);
    var session: Self = .{
        .io = std.testing.io,
        .env = &env,
        .term = "vt100",
        .size = .{ .rows = 24, .cols = 80 },
        .sink = .{ .context = &running, .output = Discard.output },
    };
    try session.init();
    defer session.deinit();
    try std.testing.expectError(error.Interrupted, session.run(gpa, &.{"true"}, "/bin", &running));
    running.store(true, .release);
    try std.testing.expectError(error.InvalidArgument, session.run(gpa, &.{"true"}, "/bin\x00bad", &running));
    try std.testing.expectError(error.InvalidArgument, session.run(gpa, &.{"true\x00bad"}, "/bin", &running));
    const result = try session.run(gpa, &.{ "sh", "-c", "exec 0<&- 1>&- 2>&-; exit 23" }, "/bin", &running);
    try std.testing.expectEqual(23, result.exited);
}

test "pty cancellation wakes a blocked output sink and escalates ignored TERM" {
    if (!supported) return error.SkipZigTest;
    const Stop = struct {
        running: std.atomic.Value(bool) = .init(true),
        session: *Self = undefined,

        fn output(ctx: *anyopaque, _: []const u8) !void {
            const stop: *@This() = @ptrCast(@alignCast(ctx));
            stop.running.store(false, .release);
            stop.session.wake();
            return error.Backpressure;
        }
    };
    var stop: Stop = .{};
    var session: Self = .{
        .io = std.testing.io,
        .env = null,
        .term = "vt100",
        .size = .{ .rows = 24, .cols = 80 },
        .sink = .{ .context = &stop, .output = Stop.output },
    };
    try session.init();
    defer session.deinit();
    stop.session = &session;
    try std.testing.expectError(error.Interrupted, session.run(
        std.testing.allocator,
        &.{ "sh", "-c", "trap '' TERM; printf ready; read line" },
        null,
        &stop.running,
    ));
}

test "pty finishes the step even when a descendant keeps writing" {
    if (!supported) return error.SkipZigTest;
    const Capture = struct {
        total: usize = 0,
        session: *Self = undefined,

        fn output(ctx: *anyopaque, bytes: []const u8) !void {
            const capture: *@This() = @ptrCast(@alignCast(ctx));
            // Let the leader exit only once its background writer is active.
            if (capture.total == 0) try capture.session.write("\r");
            capture.total += bytes.len;
            // Keep the master readable between reads. Bound a regression so
            // that a missed exit fails the test instead of hanging the suite.
            if (capture.total > 4 * final_drain_limit) return error.ExcessiveOutput;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake);
        }
    };
    var capture: Capture = .{};
    var session: Self = .{
        .io = std.testing.io,
        .env = null,
        .term = "vt100",
        .size = .{ .rows = 24, .cols = 80 },
        .sink = .{ .context = &capture, .output = Capture.output },
    };
    try session.init();
    defer session.deinit();
    const running = std.atomic.Value(bool).init(true);
    capture.session = &session;
    const script = "trap '' HUP; (printf ready; exec yes 2>/dev/null) & read answer; exit 23";
    const result = try session.run(std.testing.allocator, &.{ "sh", "-c", script }, null, &running);
    try std.testing.expectEqual(23, result.exited);
    try std.testing.expect(capture.total >= "ready".len);
}
