//! Coalescing wakeups. Publish state before signaling, drain before inspecting it.

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const Self = @This();

fd: i32,

pub fn init() !Self {
    const fd = linux.eventfd(0, linux.EFD.NONBLOCK | linux.EFD.CLOEXEC);
    if (linux.errno(fd) != .SUCCESS) return error.EventFdFailed;
    return .{ .fd = @intCast(fd) };
}

pub fn deinit(self: Self) void {
    _ = linux.close(self.fd);
}

pub fn signal(self: Self) void {
    const one: u64 = 1;
    while (linux.errno(linux.write(self.fd, std.mem.asBytes(&one), 8)) == .INTR) {}
}

pub fn drain(self: Self) void {
    var count: u64 = undefined;
    _ = posix.read(self.fd, std.mem.asBytes(&count)) catch return;
}

pub fn interest(fd: i32, events: i16) posix.pollfd {
    return .{ .fd = if (events == 0) -1 else fd, .events = events, .revents = 0 };
}

pub fn wait(self: Self, target: posix.pollfd, timeout: i32) !void {
    var fds = [_]posix.pollfd{ interest(self.fd, posix.POLL.IN), target };
    // Let the caller recompute its deadline after a signal.
    const ts: ?posix.timespec = if (timeout < 0) null else .{
        .sec = @divTrunc(timeout, std.time.ms_per_s),
        .nsec = @rem(timeout, std.time.ms_per_s) * std.time.ns_per_ms,
    };
    _ = posix.ppoll(&fds, if (ts) |*t| t else null, null) catch |err| switch (err) {
        error.SignalInterrupt => return,
        else => return error.TerminalPollFailed,
    };
    if (fds[0].revents != 0) self.drain();
}
