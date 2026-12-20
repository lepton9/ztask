//! Linux controlling terminal and child process.

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const Size = @import("../types.zig").Size;
pub const Wake = @import("Wake.zig");
const Child = @This();

io: std.Io,
fd: i32,
pid: i32,
pidfd: i32 = -1,
exited: bool = false,
reaped: bool = false,

pub fn spawn(
    io: std.Io,
    gpa: std.mem.Allocator,
    args: []const []const u8,
    cwd: ?[]const u8,
    size: Size,
    env: ?*const std.process.Environ.Map,
    term: []const u8,
    event: Wake,
    running: *const std.atomic.Value(bool),
) !Child {
    // Prepare everything before fork.
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const argv = try a.allocSentinel(?[*:0]const u8, args.len, null);
    for (args, argv) |arg, *slot| {
        if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidArgument;
        slot.* = try a.dupeSentinel(u8, arg, 0);
    }
    if (std.mem.indexOfScalar(u8, cwd orelse "", 0) != null or std.mem.indexOfScalar(u8, term, 0) != null) return error.InvalidArgument;
    const dir = if (cwd) |path| try a.dupeSentinel(u8, path, 0) else null;
    var map = if (env) |e| try e.clone(a) else std.process.Environ.Map.init(a);
    // Programs must query the live PTY size instead of stale agent values.
    _ = map.orderedRemove("COLUMNS");
    _ = map.orderedRemove("LINES");
    try map.put("TERM", term);
    if (map.get("PATH")) |path| {
        if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidArgument;
    }
    const envp = try map.createPosixBlock(a, .{ .zig_progress_fd = -1 });
    var paths: std.ArrayList([:0]const u8) = .empty;
    if (std.mem.indexOfScalar(u8, args[0], '/') != null) {
        try paths.append(a, try a.dupeSentinel(u8, args[0], 0));
    } else {
        var it = std.mem.splitScalar(u8, map.get("PATH") orelse "/usr/local/bin:/usr/bin:/bin", ':');
        while (it.next()) |path| {
            try paths.append(a, try std.fs.path.joinZ(a, &.{ if (path.len == 0) "." else path, args[0] }));
        }
    }

    const fd = posix.openatZ(posix.AT.FDCWD, "/dev/ptmx", .{
        .ACCMODE = .RDWR,
        .NOCTTY = true,
        .CLOEXEC = true,
        .NONBLOCK = true,
    }, 0) catch return error.PtyOpenFailed;
    errdefer _ = linux.close(fd);
    const unlock: i32 = 0;
    if (linux.ioctl(fd, linux.T.IOCSPTLCK, @intFromPtr(&unlock)) != 0) return error.PtyUnlockFailed;
    const flags: linux.O = .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true };
    const peer = linux.ioctl(fd, linux.T.IOCGPTPEER, @as(u32, @bitCast(flags)));
    if (linux.errno(peer) != .SUCCESS) return error.PtySlaveOpenFailed;
    const slave = try aboveStdio(@intCast(peer));
    defer _ = linux.close(slave);
    try setSize(fd, size);

    // A successful exec closes the pipe. A startup failure must never
    // satisfy a step that happens to expect exit code 127.
    var pipe: [2]i32 = undefined;
    if (linux.pipe2(&pipe, .{ .CLOEXEC = true, .NONBLOCK = true }) != 0) return error.PtyPipeFailed;
    defer _ = linux.close(pipe[0]);
    const report = try aboveStdio(pipe[1]);
    const all = linux.sigfillset();
    var old: linux.sigset_t = undefined;
    if (!running.load(.acquire)) {
        _ = linux.close(report);
        return error.Interrupted;
    }
    if (linux.sigprocmask(linux.SIG.SETMASK, &all, &old) != 0) {
        _ = linux.close(report);
        return error.PtySignalMaskFailed;
    }
    const pid = linux.fork();
    if (pid == 0) {
        if (linux.errno(linux.setsid()) != .SUCCESS or linux.ioctl(slave, linux.T.IOCSCTTY, 0) != 0) fail(report);
        for (0..3) |i| {
            if (linux.errno(linux.dup2(slave, @intCast(i))) != .SUCCESS) fail(report);
        }
        // Fail closed if inherited descriptors cannot be isolated.
        if (linux.close_range(3, -1, .{ .CLOEXEC = true, .UNSHARE = false }) != 0) fail(report);
        if (dir) |d| if (linux.chdir(d.ptr) != 0) fail(report);
        const empty = posix.sigemptyset();
        const reset = linux.Sigaction{ .handler = .{ .handler = linux.SIG.DFL }, .mask = empty, .flags = 0 };
        for (1..linux.NSIG) |number| {
            const sig: linux.SIG = @fromBackingInt(@intCast(number));
            if (sig == .KILL or sig == .STOP) continue;
            if (linux.sigaction(sig, &reset, null) != 0) fail(report);
        }
        if (linux.sigprocmask(linux.SIG.SETMASK, &empty, null) != 0) fail(report);
        for (paths.items) |path| {
            switch (linux.errno(linux.execve(path.ptr, argv.ptr, envp.slice.ptr))) {
                .NOENT, .NOTDIR, .ACCES => continue,
                else => break,
            }
        }
        fail(report);
    }
    const restored = linux.sigprocmask(linux.SIG.SETMASK, &old, null);
    _ = linux.close(report);
    if (linux.errno(pid) != .SUCCESS) return error.PtyForkFailed;
    var child = Child{ .io = io, .fd = fd, .pid = @intCast(pid) };
    errdefer child.shutdown();
    if (restored != 0) return error.PtySignalMaskFailed;
    const handle = linux.pidfd_open(child.pid, 0);
    if (linux.errno(handle) != .SUCCESS) return error.PidFdFailed;
    child.pidfd = @intCast(handle);
    var byte: [1]u8 = undefined;
    while (running.load(.acquire)) {
        const n = posix.read(pipe[0], &byte) catch |err| switch (err) {
            error.WouldBlock => {
                try event.wait(Wake.interest(pipe[0], posix.POLL.IN), -1);
                continue;
            },
            else => return error.PtyExecFailed,
        };
        if (n == 0) return child;
        return error.PtyExecFailed;
    }
    return error.Interrupted;
}

// dup2 must never overwrite the error channel or leave CLOEXEC on stdio.
fn aboveStdio(fd: i32) !i32 {
    if (fd >= 3) return fd;
    defer _ = linux.close(fd);
    const copy = linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 3);
    if (linux.errno(copy) != .SUCCESS) return error.PtyDuplicateFailed;
    return @intCast(copy);
}

fn fail(fd: i32) noreturn {
    while (linux.errno(linux.write(fd, "!", 1)) == .INTR) {}
    linux.exit(127);
}

pub fn reap(self: *Child) !std.process.Child.Term {
    var raw: i32 = undefined;
    while (true) {
        switch (linux.errno(linux.waitpid(self.pid, &raw, 0))) {
            .INTR => continue,
            .SUCCESS => break,
            else => return error.PtyWaitFailed,
        }
    }
    self.reaped = true;
    const s: u32 = @bitCast(raw);
    return if (linux.W.IFEXITED(s))
        .{ .exited = linux.W.EXITSTATUS(s) }
    else
        .{ .signal = linux.W.TERMSIG(s) };
}

pub fn checkExited(self: *Child) !bool {
    if (!self.exited) {
        var fds = [_]posix.pollfd{Wake.interest(self.pidfd, posix.POLL.IN)};
        self.exited = (posix.poll(&fds, 0) catch return error.PtyPollFailed) != 0;
    }
    return self.exited;
}

fn signalGroups(self: Child, fg: i32, sig: linux.SIG) void {
    if (fg > 1 and fg != self.pid) _ = linux.kill(-fg, sig);
    if (linux.kill(-self.pid, sig) != 0) _ = linux.kill(self.pid, sig);
}

// A job-control shell can put each background job in a separate process
// group. Sweep surviving members while the leader still reserves its SID.
fn killSessionMembers(self: Child) void {
    const proc = std.Io.Dir.openDirAbsolute(self.io, "/proc", .{ .iterate = true }) catch return;
    defer proc.close(self.io);
    var it = proc.iterate();
    while (it.next(self.io) catch return) |entry| {
        const pid = std.fmt.parseInt(i32, entry.name, 10) catch continue;
        if (pid <= 1 or pid == self.pid or linux.getsid(pid) != self.pid) continue;
        const handle = linux.pidfd_open(pid, 0);
        if (linux.errno(handle) != .SUCCESS) continue;
        const fd: i32 = @intCast(handle);
        defer _ = linux.close(fd);
        // Recheck after opening to avoid signaling a recycled PID.
        if (linux.getsid(pid) == self.pid) _ = linux.pidfd_send_signal(fd, .KILL, null, 0);
    }
}

fn shutdown(self: *Child) void {
    defer if (self.pidfd >= 0) {
        _ = linux.close(self.pidfd);
    };
    if (self.reaped) return;
    const fg = posix.tcgetpgrp(self.fd) catch 0;
    self.signalGroups(fg, .TERM);
    self.signalGroups(fg, .CONT);
    if (self.pidfd >= 0) {
        var fds = [_]posix.pollfd{Wake.interest(self.pidfd, posix.POLL.IN)};
        _ = linux.poll(&fds, 1, 500);
    }
    // Keep the leader unreaped until after escalation so its PID stays reserved.
    // The terminal can lose its foreground group when the leader exits.
    // Only reuse a saved group ID if its leader still belongs to this session.
    const current = posix.tcgetpgrp(self.fd) catch 0;
    if (fg > 1 and fg != self.pid and fg != current and linux.getsid(fg) == self.pid)
        _ = linux.kill(-fg, .KILL);
    self.signalGroups(current, .KILL);
    self.killSessionMembers();
    _ = self.reap() catch {};
}

pub fn deinit(self: *Child) void {
    self.shutdown();
    _ = linux.close(self.fd);
}

pub fn wait(self: *Child, event: Wake, reading: bool, writing: bool) !void {
    var events: i16 = if (reading) posix.POLL.IN else 0;
    if (writing) events |= posix.POLL.OUT;
    var fds = [_]posix.pollfd{
        Wake.interest(event.fd, posix.POLL.IN),
        Wake.interest(if (self.exited) -1 else self.pidfd, posix.POLL.IN),
        Wake.interest(self.fd, events),
    };
    _ = posix.poll(&fds, -1) catch return error.PtyPollFailed;
    if (fds[0].revents != 0) event.drain();
    if (fds[1].revents != 0) self.exited = true;
}

pub fn resize(self: *Child, size: Size) !void {
    try setSize(self.fd, size);
}

pub fn write(self: *Child, bytes: []const u8) !usize {
    const n = linux.write(self.fd, bytes.ptr, bytes.len);
    return switch (linux.errno(n)) {
        .SUCCESS => n,
        .AGAIN, .INTR => 0,
        .IO => error.TerminalClosed,
        else => error.PtyWriteFailed,
    };
}

/// Null indicates EOF. Linux reports EIO once the last slave closes.
pub fn read(self: *Child, buffer: []u8) !?usize {
    const n = posix.read(self.fd, buffer) catch |err| switch (err) {
        error.WouldBlock => return 0,
        error.InputOutput => return null,
        else => return error.PtyReadFailed,
    };
    return if (n == 0) null else n;
}

fn setSize(fd: i32, size: Size) !void {
    const ws = posix.winsize{ .row = size.rows, .col = size.cols, .xpixel = 0, .ypixel = 0 };
    if (linux.ioctl(fd, linux.T.IOCSWINSZ, @intFromPtr(&ws)) != 0) return error.PtyResizeFailed;
}

test "pty cancellation kills a background job in its own process group" {
    const event = try Wake.init();
    defer event.deinit();
    const running = std.atomic.Value(bool).init(true);
    const script =
        \\set -m
        \\sh -c 'trap "" HUP TERM; echo $$; exec sleep 10' &
        \\wait
    ;
    var child = try spawn(std.testing.io, std.testing.allocator, &.{ "sh", "-c", script }, null, .{ .rows = 24, .cols = 80 }, null, "vt100", event, &running);
    var stopped = false;
    defer if (!stopped) child.deinit();

    var buf: [32]u8 = undefined;
    var len: usize = 0;
    while (std.mem.indexOfScalar(u8, buf[0..len], '\n') == null) {
        try event.wait(Wake.interest(child.fd, posix.POLL.IN), 2000);
        const n = try child.read(buf[len..]) orelse return error.UnexpectedEof;
        if (n == 0) return error.Timeout;
        len += n;
    }
    const pid = try std.fmt.parseInt(i32, std.mem.trim(u8, buf[0..len], "\r\n"), 10);
    try std.testing.expect(linux.getpgid(pid) == pid);
    try std.testing.expect(linux.getsid(pid) == child.pid);
    const handle = linux.pidfd_open(pid, 0);
    try std.testing.expect(linux.errno(handle) == .SUCCESS);
    const fd: i32 = @intCast(handle);
    defer _ = linux.close(fd);
    defer _ = linux.pidfd_send_signal(fd, .KILL, null, 0);
    child.deinit();
    stopped = true;
    var fds = [_]posix.pollfd{Wake.interest(fd, posix.POLL.IN)};
    try std.testing.expect(try posix.poll(&fds, 2000) == 1);
}
