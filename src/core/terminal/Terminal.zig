//! Borrowed endpoint for one foreground attachment at a time.

const Size = @import("terminal_backend").Size;
const Self = @This();

/// Borrowed TERM value sent with attached dispatches.
term: []const u8,
ptr: *anyopaque,
vtable: *const VTable,

const VTable = struct {
    open: *const fn (*anyopaque) anyerror!Size,
    close: *const fn (*anyopaque) void,
    read: *const fn (*anyopaque, []u8) anyerror!usize,
    write: *const fn (*anyopaque, []const u8) anyerror!usize,
    takeResize: *const fn (*anyopaque) anyerror!?Size,
    wait: *const fn (*anyopaque, bool, i32) anyerror!void,
    wake: *const fn (*anyopaque) void,
};

pub fn init(impl: anytype, term: []const u8) Self {
    const Adapter = struct {
        fn cast(ptr: *anyopaque) @TypeOf(impl) {
            return @ptrCast(@alignCast(ptr));
        }
        fn openImpl(ptr: *anyopaque) anyerror!Size {
            return cast(ptr).open();
        }
        fn closeImpl(ptr: *anyopaque) void {
            cast(ptr).close();
        }
        fn readImpl(ptr: *anyopaque, buf: []u8) anyerror!usize {
            return cast(ptr).read(buf);
        }
        fn writeImpl(ptr: *anyopaque, bytes: []const u8) anyerror!usize {
            return cast(ptr).write(bytes);
        }
        fn resizeImpl(ptr: *anyopaque) anyerror!?Size {
            return cast(ptr).takeResize();
        }
        fn waitImpl(ptr: *anyopaque, output: bool, timeout_ms: i32) anyerror!void {
            return cast(ptr).wait(output, timeout_ms);
        }
        fn wakeImpl(ptr: *anyopaque) void {
            cast(ptr).wake();
        }
    };
    return .{ .ptr = impl, .term = term, .vtable = &.{
        .open = Adapter.openImpl,
        .close = Adapter.closeImpl,
        .read = Adapter.readImpl,
        .write = Adapter.writeImpl,
        .takeResize = Adapter.resizeImpl,
        .wait = Adapter.waitImpl,
        .wake = Adapter.wakeImpl,
    } };
}

/// Arm resize observation before taking the initial size.
pub fn open(self: Self) !Size {
    return self.vtable.open(self.ptr);
}

pub fn close(self: Self) void {
    self.vtable.close(self.ptr);
}

/// Nonblocking. Return zero when idle, or AttachmentCancelled to cancel.
pub fn read(self: Self, buf: []u8) !usize {
    return self.vtable.read(self.ptr, buf);
}

/// Nonblocking. Only accepted bytes grant credit to the remote PTY.
pub fn write(self: Self, bytes: []const u8) !usize {
    return self.vtable.write(self.ptr, bytes);
}

pub fn takeResize(self: Self) !?Size {
    return self.vtable.takeResize(self.ptr);
}

/// Wait for input, resize, wake, or writable output when requested.
pub fn wait(self: Self, output: bool, timeout_ms: i32) !void {
    try self.vtable.wait(self.ptr, output, timeout_ms);
}

pub fn wake(self: Self) void {
    self.vtable.wake(self.ptr);
}
