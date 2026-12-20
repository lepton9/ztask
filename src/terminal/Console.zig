//! Local console in raw mode.

const Size = @import("types.zig").Size;
const Backend = switch (@import("builtin").os.tag) {
    .linux => @import("linux/Console.zig"),
    else => @import("unsupported.zig").Console,
};
const Self = @This();

backend: Backend,

/// Query the current size without entering raw mode.
pub fn dimensions() !Size {
    return Backend.dimensions();
}

pub fn takeResize() !?Size {
    return Backend.takeResize();
}

pub fn validate() !void {
    if (@hasDecl(Backend, "validate")) try Backend.validate();
    _ = try dimensions();
}

pub fn init() !Self {
    return .{ .backend = try Backend.init() };
}

/// Restore the original terminal settings and release console handles.
pub fn deinit(self: *Self) void {
    self.backend.deinit();
}

/// Return zero when no input is available without blocking.
pub fn read(self: *Self, buffer: []u8) !usize {
    return self.backend.read(buffer);
}

/// Accept as many bytes as possible without blocking, possibly zero.
pub fn write(self: *Self, bytes: []const u8) !usize {
    return self.backend.write(bytes);
}

pub fn recover() void {
    Backend.recover();
}

pub fn wake(self: *Self) void {
    self.backend.wake();
}

pub fn wait(self: *Self, output: bool, timeout_ms: i32) !void {
    try self.backend.wait(output, timeout_ms);
}
