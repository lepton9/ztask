//! Local console in raw mode.

const std = @import("std");
const Size = @import("terminal_backend").Size;
const Backend = @import("terminal_backend").Console;
const Self = @This();

const CANCEL_ATTACHEMENT_KEY = 0x1d; // Ctrl+]

backend: ?Backend = null,

/// Query the current size without entering raw mode.
pub fn dimensions() !Size {
    return Backend.dimensions();
}

pub fn takeResize(_: *Self) !?Size {
    return Backend.takeResize();
}

pub fn validate() !void {
    if (@hasDecl(Backend, "validate")) try Backend.validate();
    _ = try dimensions();
}

pub fn open(self: *Self) !Size {
    self.backend = try Backend.init();
    errdefer self.close();
    return dimensions();
}

/// Restore the original terminal settings and release console handles.
pub fn close(self: *Self) void {
    std.debug.assert(self.backend != null);
    self.backend.?.deinit();
    self.backend = null;
}

/// Return zero when no input is available without blocking.
pub fn read(self: *Self, buffer: []u8) !usize {
    const n = try self.backend.?.read(buffer);
    return checkInput(buffer[0..n]);
}

// Ctrl+] is the local cancel key. Ctrl+C and other control bytes go to the PTY.
fn checkInput(bytes: []const u8) !usize {
    if (std.mem.indexOfScalar(u8, bytes, CANCEL_ATTACHEMENT_KEY) != null)
        return error.AttachmentCancelled;
    return bytes.len;
}

/// Accept as many bytes as possible without blocking, possibly zero.
pub fn write(self: *Self, bytes: []const u8) !usize {
    return self.backend.?.write(bytes);
}

pub fn recover() void {
    Backend.recover();
}

pub fn wake(self: *Self) void {
    self.backend.?.wake();
}

pub fn wait(self: *Self, output: bool, timeout_ms: i32) !void {
    try self.backend.?.wait(output, timeout_ms);
}

test "console keeps Ctrl+] local and forwards Ctrl+C" {
    try std.testing.expectEqual(4, try checkInput("abc\x03"));
    try std.testing.expectError(error.AttachmentCancelled, checkInput("paste\x1dmore"));
}
