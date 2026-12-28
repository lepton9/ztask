const std = @import("std");
const Self = @This();

storage: []u8,
head: usize = 0,
len: usize = 0,

pub fn append(self: *Self, data: []const u8) error{Backpressure}!void {
    if (data.len > self.storage.len - self.len) return error.Backpressure;
    const tail = (self.head + self.len) % self.storage.len;
    const n = @min(data.len, self.storage.len - tail);
    @memcpy(self.storage[tail..][0..n], data[0..n]);
    @memcpy(self.storage[0 .. data.len - n], data[n..]);
    self.len += data.len;
}

/// Only the first contiguous span can be consumed before calling front again.
pub fn front(self: Self) []const u8 {
    return self.storage[self.head..][0..@min(self.len, self.storage.len - self.head)];
}

pub fn consume(self: *Self, n: usize) void {
    std.debug.assert(n <= self.front().len);
    self.head = (self.head + n) % self.storage.len;
    self.len -= n;
}

test "partial consumption wraps without overwriting unread bytes" {
    var bytes: [5]u8 = undefined;
    var q: Self = .{ .storage = &bytes };
    try q.append("abcd");
    q.consume(3);
    try q.append("efgh");
    try std.testing.expectError(error.Backpressure, q.append("i"));
    try std.testing.expectEqualStrings("de", q.front());
    q.consume(2);
    try std.testing.expectEqualStrings("fgh", q.front());
}
