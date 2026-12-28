const std = @import("std");
const builtin = @import("builtin");
const vaxis = @import("vaxis");

/// Restore normal output behavior.
fn setupInputTty(tty: *vaxis.Tty) !void {
    if (builtin.os.tag == .windows) {
        var mode = try vaxis.tty.WindowsTty.getConsoleMode(
            vaxis.tty.WindowsTty.CONSOLE_MODE_OUTPUT,
            tty.stdout,
        );
        mode.DISABLE_NEWLINE_AUTO_RETURN = 0;
        try vaxis.tty.WindowsTty.setConsoleMode(tty.stdout, mode);
        return;
    }

    const fd: std.posix.fd_t = tty.fd.handle;
    var tio = try std.posix.tcgetattr(fd);
    tio.oflag.OPOST = true;
    try std.posix.tcsetattr(fd, .FLUSH, tio);
}

/// Input handling using the `vaxis` library.
pub fn InputLoop(T: type) type {
    return struct {
        tty: vaxis.Tty,
        vx: vaxis.Vaxis,
        loop: vaxis.Loop(T),

        pub fn init(
            io: std.Io,
            gpa: std.mem.Allocator,
            env: *std.process.Environ.Map,
        ) !*@This() {
            var self: *@This() = try gpa.create(@This());
            errdefer gpa.destroy(self);

            self.tty = try vaxis.Tty.init(io, &.{});
            errdefer self.tty.deinit();
            try setupInputTty(&self.tty);

            self.vx = try vaxis.init(io, gpa, env, .{});
            errdefer self.vx.deinit(gpa, self.tty.writer());

            self.loop = vaxis.Loop(T).init(io, &self.tty, &self.vx);
            try self.loop.installResizeHandler();
            try self.loop.start();
            return self;
        }

        pub fn deinit(self: *@This(), gpa: std.mem.Allocator) void {
            self.loop.stop();
            self.vx.deinit(gpa, self.tty.writer());
            self.tty.deinit();
            gpa.destroy(self);
        }

        pub fn tryEvent(self: *@This()) !?T {
            return self.loop.tryEvent();
        }

        pub fn nextEvent(self: *@This()) !T {
            return self.loop.nextEvent();
        }

        /// Wait for input until the deadline.
        pub fn nextEventTimeout(self: *@This(), timeout: std.Io.Timeout) !T {
            // TODO: Vaxis has no timed pop
            const q = &self.loop.queue;
            const deadline = timeout.toDeadline(q.io);
            try q.lock();
            defer q.unlock();
            while (true) {
                if (q.drain()) |event| return event;
                if (q.closed) |err| return err;
                try q.not_empty.waitTimeout(q.io, &q.mutex, deadline);
            }
        }

        pub fn tryPostEvent(self: *@This(), event: T) !bool {
            return self.loop.tryPostEvent(event);
        }

        pub fn postEvent(self: *@This(), event: T) !void {
            return self.loop.postEvent(event);
        }
    };
}

/// Process-wide interrupt handlers scoped to one CLI run.
pub const Sig = struct {
    const Action = if (builtin.os.tag == .windows or builtin.os.tag == .wasi) void else std.posix.Sigaction;
    previous_int: Action = undefined,
    previous_term: Action = undefined,

    var installed: std.atomic.Value(bool) = .init(false);
    var seen: std.atomic.Value(bool) = .init(false);

    pub fn interrupted() bool {
        return seen.load(.acquire);
    }

    fn handler(_: std.posix.SIG) callconv(.c) void {
        seen.store(true, .release);
    }

    fn consoleHandler(_: std.os.windows.DWORD) callconv(.winapi) std.os.windows.BOOL {
        seen.store(true, .release);
        return .TRUE;
    }

    const Windows = struct {
        extern "kernel32" fn SetConsoleCtrlHandler(
            handler_fn: *const fn (std.os.windows.DWORD) callconv(.winapi) std.os.windows.BOOL,
            add: std.os.windows.BOOL,
        ) callconv(.winapi) std.os.windows.BOOL;
    };

    pub fn init() !Sig {
        if (installed.swap(true, .acq_rel)) return error.SignalHandlerInUse;
        errdefer installed.store(false, .release);
        seen.store(false, .release);
        if (builtin.os.tag == .wasi) return .{};
        if (builtin.os.tag == .windows) {
            if (Windows.SetConsoleCtrlHandler(consoleHandler, .TRUE) == .FALSE)
                return error.SignalHandlerInstallFailed;
            return .{};
        }
        var sig: Sig = .{};
        const action = std.posix.Sigaction{
            .handler = .{ .handler = handler },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(.INT, &action, &sig.previous_int);
        std.posix.sigaction(.TERM, &action, &sig.previous_term);
        return sig;
    }

    pub fn deinit(self: *const Sig) void {
        defer installed.store(false, .release);
        if (builtin.os.tag == .wasi) return;
        if (builtin.os.tag == .windows) {
            _ = Windows.SetConsoleCtrlHandler(consoleHandler, .FALSE);
            return;
        }
        std.posix.sigaction(.TERM, &self.previous_term, null);
        std.posix.sigaction(.INT, &self.previous_int, null);
    }
};
