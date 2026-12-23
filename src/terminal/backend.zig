const backend = switch (@import("builtin").os.tag) {
    .linux => struct {
        pub const Console = @import("linux/Console.zig");
        pub const Pty = @import("linux/Pty.zig");
    },
    else => @import("unsupported.zig"),
};

pub const Console = backend.Console;
pub const Pty = backend.Pty;
