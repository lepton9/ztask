//! CLI end of a remote attachment. Only the manager loop accesses this state.
const std = @import("std");
const protocol = @import("protocol.zig");
const Writer = @import("Connection.zig").Writer;
const Console = @import("../terminal/Console.zig");
const Self = @This();
const Ring = @import("../terminal/Ring.zig");

/// The ID of the job that this terminal belongs to.
job_id: u64,
console: Console,
size: protocol.TerminalSize,
/// Input bytes sent to the agent but not yet acknowledged by the PTY writer.
outstanding: usize = 0,
/// Remote output waiting for the local console to accept it.
buffer: Ring,
input: Ring,
/// Defer completion until all output preceding job_finish reaches the terminal.
finish: ?protocol.JobEndMsg = null,

pub fn init(gpa: std.mem.Allocator, job_id: u64, writer: *Writer) !Self {
    const buffer = try gpa.alloc(u8, protocol.TERMINAL_WINDOW);
    errdefer gpa.free(buffer);
    const input = try gpa.alloc(u8, 1024 * 1024);
    errdefer gpa.free(input);
    var console = try Console.init();
    errdefer console.deinit();
    // Resize observation is already armed, so a change after this snapshot
    // will be picked up by pump.
    const size = try Console.dimensions();
    try send(writer, .{ .terminal_ready = .{ .job_id = job_id, .size = size } });
    return .{
        .console = console,
        .input = .{ .storage = input },
        .buffer = .{ .storage = buffer },
        .job_id = job_id,
        .size = size,
    };
}

pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
    self.console.deinit();
    gpa.free(self.buffer.storage);
    gpa.free(self.input.storage);
    if (self.finish) |msg| if (msg.message) |m| gpa.free(m);
}

fn send(writer: *Writer, msg: protocol.Msg) !void {
    const payload = try protocol.serialize(writer.gpa, msg);
    errdefer writer.gpa.free(payload);
    try writer.enqueueOwned(payload);
}

pub fn wait(self: *Self, timeout_ms: i32) !void {
    try self.console.wait(self.buffer.len != 0, timeout_ms);
}

pub fn pump(self: *Self, writer: *Writer) !void {
    try self.flush(writer);
    if (self.finish != null) {
        if (self.buffer.len == 0) return;
    } else if (try Console.takeResize()) |size| {
        if (!std.meta.eql(size, self.size)) {
            try send(writer, .{ .terminal_resize = .{ .job_id = self.job_id, .size = size } });
            self.size = size;
        }
    }
    var buf: [4096]u8 = undefined;
    const n = try self.console.read(&buf);
    try self.pumpInput(writer, buf[0..n]);
}

// Always drain the console so Ctrl+] can cancel even behind a paste.
// Bound local buffering and fail explicitly instead of dropping keystrokes.
fn pumpInput(self: *Self, writer: *Writer, bytes: []const u8) !void {
    if (std.mem.indexOfScalar(u8, bytes, 0x1d) != null) return error.AttachmentCancelled;
    // The job has finished, but a blocked final write can still be cancelled.
    if (self.finish != null) return;
    self.input.append(bytes) catch return error.TerminalInputOverflow;
    while (self.input.len != 0 and self.outstanding < protocol.TERMINAL_WINDOW) {
        const front = self.input.front();
        const n = @min(front.len, 4096, protocol.TERMINAL_WINDOW - self.outstanding);
        try send(writer, .{ .terminal_input = .{ .job_id = self.job_id, .data = front[0..n] } });
        self.input.consume(n);
        self.outstanding += n;
    }
}

/// Buffer no more than the negotiated window. Never block other jobs behind
/// a slow terminal. Return credit only for bytes actually written.
pub fn display(self: *Self, writer: *Writer, data: []const u8) !void {
    self.buffer.append(data) catch return error.TerminalWindowExceeded;
    try self.flush(writer);
}

fn flush(self: *Self, writer: *Writer) !void {
    if (self.buffer.len == 0) return;
    const n = try self.console.write(self.buffer.front());
    if (n == 0) return;
    self.buffer.consume(n);
    try send(writer, .{ .terminal_ack = .{ .job_id = self.job_id, .bytes = @intCast(n) } });
}

test "local escape cancels with no remote input credit" {
    var writer = Writer.init(std.testing.io, std.testing.allocator, undefined);
    defer writer.deinit();
    var storage: [8]u8 = undefined;
    var t: Self = .{
        .job_id = 1,
        .console = undefined,
        .size = .{ .rows = 24, .cols = 80 },
        .buffer = undefined,
        .input = .{ .storage = &storage },
        .outstanding = protocol.TERMINAL_WINDOW,
    };
    try t.pumpInput(&writer, "paste\x03");
    try std.testing.expectEqualStrings("paste\x03", t.input.front());
    try std.testing.expectError(error.AttachmentCancelled, t.pumpInput(&writer, "abc\x1d"));
    try std.testing.expectError(error.TerminalInputOverflow, t.pumpInput(&writer, "abc"));
    t.outstanding -= 2;
    try t.pumpInput(&writer, "");
    try std.testing.expectEqualStrings("ste\x03", t.input.front());
    try std.testing.expectEqual(protocol.TERMINAL_WINDOW, t.outstanding);
}

test "local escape cancels a blocked final drain without forwarding input" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    // Simulate a console that accepts input but cannot display more output.
    var pair: [2]i32 = undefined;
    try std.testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK, 0, &pair));
    defer for (pair) |fd| {
        _ = linux.close(fd);
    };
    const fill: [4096]u8 = @splat(0);
    while (true) {
        const rc = linux.write(pair[0], &fill, fill.len);
        if (linux.errno(rc) == .AGAIN) break;
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    }

    var writer = Writer.init(std.testing.io, std.testing.allocator, undefined);
    defer writer.deinit();
    var pending = [_]u8{'!'};
    var storage: [8]u8 = undefined;
    var t: Self = .{
        .job_id = 1,
        .console = .{ .backend = .{ .fd = pair[0], .event = undefined, .previous = undefined } },
        .size = .{ .rows = 24, .cols = 80 },
        .buffer = .{ .storage = &pending, .len = 1 },
        .input = .{ .storage = &storage },
        .finish = .{ .job_id = 1, .timestamp = 0, .success = true },
    };
    try std.testing.expectEqual(3, linux.write(pair[1], "abc", 3));
    try t.pump(&writer);
    try std.testing.expectEqual(0, t.outstanding);
    try std.testing.expectEqual(0, t.input.len);
    try std.testing.expectEqual(1, t.buffer.len);
    try std.testing.expectEqual(1, linux.write(pair[1], "\x1d", 1));
    try std.testing.expectError(error.AttachmentCancelled, t.pump(&writer));
}
