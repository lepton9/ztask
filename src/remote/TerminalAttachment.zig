//! Manager end of a remote attachment. Only the manager loop accesses this state.
const std = @import("std");
const protocol = @import("protocol.zig");
const Writer = @import("Connection.zig").Writer;
const Terminal = @import("../terminal/Terminal.zig");
const Self = @This();
const Ring = @import("../terminal/Ring.zig");

/// The ID of the job that this terminal belongs to.
job_id: u64,
terminal: Terminal,
size: protocol.TerminalSize,
/// Input bytes sent to the agent but not yet acknowledged by the PTY writer.
outstanding: usize = 0,
/// Remote output waiting for the terminal to accept it.
buffer: Ring,
input: Ring,
/// Defer completion until all output preceding job_finish reaches the terminal.
finish: ?protocol.JobEndMsg = null,

pub fn init(gpa: std.mem.Allocator, job_id: u64, writer: *Writer, terminal: Terminal) !Self {
    const buffer = try gpa.alloc(u8, protocol.TERMINAL_WINDOW);
    errdefer gpa.free(buffer);
    const input = try gpa.alloc(u8, 1024 * 1024);
    errdefer gpa.free(input);
    const size = try terminal.open();
    errdefer terminal.close();
    try send(writer, .{ .terminal_ready = .{ .job_id = job_id, .size = size } });
    return .{
        .terminal = terminal,
        .input = .{ .storage = input },
        .buffer = .{ .storage = buffer },
        .job_id = job_id,
        .size = size,
    };
}

pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
    self.terminal.close();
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
    try self.terminal.wait(self.buffer.len != 0, timeout_ms);
}

pub fn pump(self: *Self, writer: *Writer) !void {
    try self.flush(writer);
    if (self.finish != null) {
        if (self.buffer.len == 0) return;
    } else if (try self.terminal.takeResize()) |size| {
        if (!std.meta.eql(size, self.size)) {
            try send(writer, .{ .terminal_resize = .{ .job_id = self.job_id, .size = size } });
            self.size = size;
        }
    }
    var buf: [4096]u8 = undefined;
    const n = try self.terminal.read(&buf);
    try self.pumpInput(writer, buf[0..n]);
}

// Keep reading even without input credit so the endpoint can still cancel.
// Bound local buffering and fail explicitly instead of dropping keystrokes.
fn pumpInput(self: *Self, writer: *Writer, bytes: []const u8) !void {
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
    const n = try self.terminal.write(self.buffer.front());
    if (n == 0) return;
    self.buffer.consume(n);
    try send(writer, .{ .terminal_ack = .{ .job_id = self.job_id, .bytes = @intCast(n) } });
}

const FakeTerminal = struct {
    active: bool = false,
    input_bytes: []const u8 = "",
    resize: ?protocol.TerminalSize = null,
    cancel: bool = false,
    capacity: usize = 0,
    output: [16]u8 = undefined,
    written: usize = 0,
    want_output: bool = false,
    woken: bool = false,

    pub fn open(self: *FakeTerminal) !protocol.TerminalSize {
        try std.testing.expect(!self.active);
        self.active = true;
        return .{ .rows = 24, .cols = 80 };
    }

    pub fn close(self: *FakeTerminal) void {
        std.debug.assert(self.active);
        self.active = false;
    }

    pub fn read(self: *FakeTerminal, buf: []u8) !usize {
        if (self.cancel) return error.AttachmentCancelled;
        const n = @min(buf.len, self.input_bytes.len);
        @memcpy(buf[0..n], self.input_bytes[0..n]);
        self.input_bytes = self.input_bytes[n..];
        return n;
    }

    pub fn write(self: *FakeTerminal, bytes: []const u8) !usize {
        const n = @min(bytes.len, self.capacity);
        @memcpy(self.output[self.written..][0..n], bytes[0..n]);
        self.capacity -= n;
        self.written += n;
        return n;
    }

    pub fn takeResize(self: *FakeTerminal) !?protocol.TerminalSize {
        defer self.resize = null;
        return self.resize;
    }

    pub fn wait(self: *FakeTerminal, output: bool, _: i32) !void {
        self.want_output = output;
    }

    pub fn wake(self: *FakeTerminal) void {
        self.woken = true;
    }
};

fn nextMessage(writer: *Writer) !protocol.OwnedMsg {
    const frame = writer.send_queue.tryPop() orelse return error.MissingFrame;
    return protocol.parseOwned(writer.gpa, frame);
}

test "attachment announces size and forwards resize and input within credit" {
    const gpa = std.testing.allocator;
    var writer = Writer.init(std.testing.io, gpa, undefined);
    defer writer.deinit();
    var fake: FakeTerminal = .{};
    var t = try init(gpa, 7, &writer, Terminal.init(&fake, "vt100"));
    defer t.deinit(gpa);
    const ready = try nextMessage(&writer);
    defer ready.deinit();
    try std.testing.expectEqual(7, ready.msg.terminal_ready.job_id);
    try std.testing.expectEqual(80, ready.msg.terminal_ready.size.cols);
    fake.resize = .{ .rows = 30, .cols = 120 };
    fake.input_bytes = "paste\x03";
    t.outstanding = protocol.TERMINAL_WINDOW - 2;
    try t.pump(&writer);
    const resize = try nextMessage(&writer);
    defer resize.deinit();
    try std.testing.expectEqual(120, resize.msg.terminal_resize.size.cols);
    const input = try nextMessage(&writer);
    defer input.deinit();
    try std.testing.expectEqualStrings("pa", input.msg.terminal_input.data);
    try std.testing.expectEqualStrings("ste\x03", t.input.front());
    try std.testing.expectEqual(protocol.TERMINAL_WINDOW, t.outstanding);
    fake.cancel = true;
    try std.testing.expectError(error.AttachmentCancelled, t.pump(&writer));
    t.input.len = t.input.storage.len;
    try std.testing.expectError(error.TerminalInputOverflow, t.pumpInput(&writer, "x"));
}

test "only displayed output earns credit and a blocked final drain remains cancellable" {
    const gpa = std.testing.allocator;
    var writer = Writer.init(std.testing.io, gpa, undefined);
    defer writer.deinit();
    var fake: FakeTerminal = .{ .capacity = 2 };
    var t = try init(gpa, 1, &writer, Terminal.init(&fake, "vt100"));
    defer t.deinit(gpa);
    (try nextMessage(&writer)).deinit();
    try t.display(&writer, "done");
    const ack = try nextMessage(&writer);
    defer ack.deinit();
    try std.testing.expectEqual(2, ack.msg.terminal_ack.bytes);
    t.finish = .{ .job_id = 1, .timestamp = 0, .success = true };
    fake.input_bytes = "abc";
    try t.wait(10);
    t.terminal.wake();
    try std.testing.expect(fake.want_output and fake.woken);
    try t.pump(&writer);
    try std.testing.expectEqual(0, t.outstanding);
    try std.testing.expectEqual(0, t.input.len);
    try std.testing.expectEqual(2, t.buffer.len);
    try std.testing.expect(writer.send_queue.tryPop() == null);
    fake.cancel = true;
    try std.testing.expectError(error.AttachmentCancelled, t.pump(&writer));
    fake.cancel = false;
    fake.capacity = 2;
    try t.pump(&writer);
    const final = try nextMessage(&writer);
    defer final.deinit();
    try std.testing.expectEqual(2, final.msg.terminal_ack.bytes);
    try std.testing.expectEqualStrings("done", fake.output[0..fake.written]);
    try std.testing.expectEqual(0, t.buffer.len);
}

test "failure to send terminal_ready closes the endpoint" {
    const gpa = std.testing.allocator;
    var writer = Writer.init(std.testing.io, gpa, undefined);
    defer writer.deinit();
    writer.send_queue.close(gpa);
    var fake: FakeTerminal = .{};
    try std.testing.expectError(error.Closed, init(gpa, 1, &writer, Terminal.init(&fake, "vt100")));
    try std.testing.expect(!fake.active);
}
