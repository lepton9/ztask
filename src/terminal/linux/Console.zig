//! Linux console for an attached CLI job. Owns the terminal settings
//! and file descriptors for the duration of the attachment.

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const Size = @import("../types.zig").Size;
const Self = @This();

const Wake = @import("Wake.zig");

fd: i32,
event: Wake,
previous: posix.Sigaction,

// Signal handlers may run on any thread. Unpublish and drain readers
// before closing descriptors or reusing the recovery state.
var claimed = std.atomic.Value(bool).init(false);
var active = std.atomic.Value(bool).init(false);
var readers = std.atomic.Value(usize).init(0);
var saved: posix.termios = undefined;
var resized = std.atomic.Value(bool).init(false);
var resize_event: Wake = undefined;

fn onResize(_: posix.SIG) callconv(.c) void {
    _ = readers.fetchAdd(1, .seq_cst);
    defer _ = readers.fetchSub(1, .seq_cst);
    if (active.load(.seq_cst)) {
        resized.store(true, .release);
        resize_event.signal();
    }
}

pub fn recover() void {
    _ = readers.fetchAdd(1, .seq_cst);
    defer _ = readers.fetchSub(1, .seq_cst);
    if (active.load(.seq_cst)) {
        while (linux.errno(linux.tcsetattr(0, .NOW, &saved)) == .INTR) {}
    }
}

fn unpublish() void {
    active.store(false, .seq_cst);
    while (readers.load(.seq_cst) != 0) std.atomic.spinLoopHint();
}

fn device(fd: i32) !u32 {
    var dev: u32 = undefined;
    if (linux.ioctl(fd, linux.T.IOCGDEV, @intFromPtr(&dev)) != 0)
        return error.ConsoleRequiresTerminal;
    return dev;
}

pub fn takeResize() !?Size {
    if (!resized.swap(false, .acq_rel)) return null;
    return try dimensions();
}

pub fn dimensions() !Size {
    var ws: posix.winsize = undefined;
    if (linux.ioctl(0, linux.T.IOCGWINSZ, @intFromPtr(&ws)) != 0 or
        linux.ioctl(1, linux.T.IOCGWINSZ, @intFromPtr(&ws)) != 0)
        return error.ConsoleRequiresTerminal;
    return .{
        .rows = if (ws.row != 0) ws.row else 24,
        .cols = if (ws.col != 0) ws.col else 80,
    };
}

fn openTerminal() !i32 {
    // A separate open description keeps NONBLOCK off the caller's stdio.
    const fd = posix.openatZ(posix.AT.FDCWD, "/dev/tty", .{
        .ACCMODE = .RDWR,
        .NONBLOCK = true,
        .CLOEXEC = true,
        .NOCTTY = true,
    }, 0) catch return error.ConsoleRequiresTerminal;
    errdefer _ = linux.close(fd);
    if (try device(fd) != try device(0) or try device(fd) != try device(1))
        return error.ConsoleRequiresTerminal;
    return fd;
}

pub fn validate() !void {
    _ = linux.close(try openTerminal());
}

pub fn init() !Self {
    if (claimed.swap(true, .acq_rel)) return error.TerminalBusy;
    errdefer claimed.store(false, .release);
    const fd = try openTerminal();
    errdefer _ = linux.close(fd);
    const event = try Wake.init();
    errdefer event.deinit();
    var previous: posix.Sigaction = undefined;
    const action = posix.Sigaction{
        .handler = .{ .handler = onResize },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.RESTART,
    };
    if (linux.sigaction(.WINCH, &action, &previous) != 0)
        return error.ResizeHandlerFailed;
    errdefer _ = linux.sigaction(.WINCH, &previous, null);
    saved = try posix.tcgetattr(fd);
    resize_event = event;
    resized.store(true, .release);
    active.store(true, .seq_cst);
    errdefer unpublish();
    var raw = saved;
    raw.iflag.IGNBRK = false;
    raw.iflag.BRKINT = false;
    raw.iflag.PARMRK = false;
    raw.iflag.ISTRIP = false;
    raw.iflag.INLCR = false;
    raw.iflag.IGNCR = false;
    raw.iflag.ICRNL = false;
    raw.iflag.IXON = false;
    raw.oflag.OPOST = false;
    raw.lflag.ECHO = false;
    raw.lflag.ECHONL = false;
    raw.lflag.ICANON = false;
    raw.lflag.ISIG = false;
    raw.lflag.IEXTEN = false;
    raw.cflag.CSIZE = .CS8;
    raw.cflag.PARENB = false;
    raw.cc[@backingInt(posix.V.MIN)] = 1;
    raw.cc[@backingInt(posix.V.TIME)] = 0;
    try posix.tcsetattr(fd, .NOW, raw);
    return .{ .fd = fd, .event = event, .previous = previous };
}

pub fn deinit(self: *Self) void {
    recover();
    unpublish();
    _ = linux.sigaction(.WINCH, &self.previous, null);
    self.event.deinit();
    _ = linux.close(self.fd);
    claimed.store(false, .release);
}

pub fn wake(self: *Self) void {
    self.event.signal();
}

pub fn wait(self: *Self, output: bool, timeout_ms: i32) !void {
    var events: i16 = posix.POLL.IN;
    if (output) events |= posix.POLL.OUT;
    try self.event.wait(Wake.interest(self.fd, events), timeout_ms);
}

pub fn read(self: *Self, buffer: []u8) !usize {
    const n = posix.read(self.fd, buffer) catch |err| switch (err) {
        error.WouldBlock => return 0,
        else => return error.TerminalReadFailed,
    };
    return if (n == 0) error.TerminalClosed else n;
}

pub fn write(self: *Self, bytes: []const u8) !usize {
    const n = linux.write(self.fd, bytes.ptr, bytes.len);
    return switch (linux.errno(n)) {
        .SUCCESS => if (n == 0) error.TerminalClosed else n,
        .INTR, .AGAIN => 0,
        else => error.TerminalWriteFailed,
    };
}
