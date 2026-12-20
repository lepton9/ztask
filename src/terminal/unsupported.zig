//! Platforms without a native console or controlling PTY implementation.
const Size = @import("types.zig").Size;

pub const Console = struct {
    pub fn takeResize() error{ConsoleUnsupported}!?Size {
        return error.ConsoleUnsupported;
    }
    pub fn dimensions() error{ConsoleUnsupported}!Size {
        return error.ConsoleUnsupported;
    }
    pub fn init() error{ConsoleUnsupported}!Console {
        return error.ConsoleUnsupported;
    }
    pub fn deinit(_: *Console) void {}
    pub fn recover() void {}
    pub fn wake(_: *Console) void {}
    pub fn wait(_: *Console, _: bool, _: i32) error{ConsoleUnsupported}!void {
        return error.ConsoleUnsupported;
    }
    pub fn read(_: *Console, _: []u8) error{ConsoleUnsupported}!usize {
        return error.ConsoleUnsupported;
    }
    pub fn write(_: *Console, _: []const u8) error{ConsoleUnsupported}!usize {
        return error.ConsoleUnsupported;
    }
};

pub const Pty = struct {
    pub const Wake = struct {
        pub fn init() error{PtyUnsupported}!Wake {
            return error.PtyUnsupported;
        }
        pub fn deinit(_: Wake) void {}
        pub fn signal(_: Wake) void {}
    };
};
