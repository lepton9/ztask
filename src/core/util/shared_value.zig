//! Strong references with explicit ownership.

const std = @import("std");
const Allocator = std.mem.Allocator;

const RefCount = struct {
    count: std.atomic.Value(usize) = .init(1),

    fn retain(self: *RefCount) void {
        if (self.count.fetchAdd(1, .monotonic) >= std.math.maxInt(usize) / 2)
            @panic("shared reference count overflow");
    }

    fn release(self: *RefCount) bool {
        return self.count.fetchSub(1, .acq_rel) == 1;
    }
};

/// Owns one T and calls destroyValue exactly once.
pub fn SharedValue(comptime T: type, comptime destroyValue: fn (Allocator, T) void) type {
    return opaque {
        const Self = @This();
        const Storage = struct {
            refs: RefCount = .{},
            allocator: Allocator,
            value: T,
        };

        fn storage(self: *Self) *Storage {
            return @ptrCast(@alignCast(self));
        }

        /// Takes ownership of value only on success.
        pub fn init(gpa: Allocator, value: T) !*Self {
            const s = try gpa.create(Storage);
            s.* = .{ .allocator = gpa, .value = value };
            return @ptrCast(s);
        }

        /// Borrow until the caller releases its reference.
        pub fn get(self: *Self) *const T {
            return &self.storage().value;
        }

        pub fn retain(self: *Self) *Self {
            self.storage().refs.retain();
            return self;
        }

        pub fn release(self: *Self) void {
            const s = self.storage();
            if (!s.refs.release()) return;
            const gpa = s.allocator;
            destroyValue(gpa, s.value);
            gpa.destroy(s);
        }
    };
}

/// Immutable bytes stored immediately after their header in one allocation.
pub const SharedBytes = opaque {
    const Header = struct {
        refs: RefCount = .{},
        allocator: Allocator,
        len: usize,

        fn allocate(gpa: Allocator, len: usize) !*Header {
            const size = std.math.add(usize, @sizeOf(Header), len) catch
                return error.OutOfMemory;
            const mem = try gpa.alignedAlloc(u8, .of(Header), size);
            const h: *Header = @ptrCast(mem.ptr);
            h.* = .{ .allocator = gpa, .len = len };
            return h;
        }

        fn allocation(h: *Header) []align(@alignOf(Header)) u8 {
            const ptr: [*]align(@alignOf(Header)) u8 = @ptrCast(h);
            return ptr[0 .. @sizeOf(Header) + h.len];
        }

        fn bytes(h: *Header) []u8 {
            return h.allocation()[@sizeOf(Header)..];
        }
    };

    fn header(self: *SharedBytes) *Header {
        return @ptrCast(@alignCast(self));
    }

    /// Copy the input. The caller retains ownership of the source slice.
    pub fn init(gpa: Allocator, src: []const u8) !*SharedBytes {
        const h = try Header.allocate(gpa, src.len);
        @memcpy(h.bytes(), src);
        return @ptrCast(h);
    }

    /// Format directly into the allocation.
    pub fn print(gpa: Allocator, comptime fmt: []const u8, args: anytype) !*SharedBytes {
        const h = try Header.allocate(gpa, std.fmt.count(fmt, args));
        errdefer gpa.free(h.allocation());
        const written = std.mem.print(h.bytes(), fmt, args) catch
            return error.InconsistentFormat;
        if (written.len != h.len) return error.InconsistentFormat;
        return @ptrCast(h);
    }

    /// Borrow until the caller releases its reference.
    pub fn get(self: *SharedBytes) []const u8 {
        return self.header().bytes();
    }

    pub fn retain(self: *SharedBytes) *SharedBytes {
        self.header().refs.retain();
        return self;
    }

    pub fn release(self: *SharedBytes) void {
        const h = self.header();
        if (h.refs.release()) h.allocator.free(h.allocation());
    }
};

test "concurrent owners destroy the shared value exactly once" {
    const Payload = struct {
        destroyed: *std.atomic.Value(usize),
        data: []u8,

        fn destroy(gpa: Allocator, value: @This()) void {
            _ = value.destroyed.fetchAdd(1, .monotonic);
            gpa.free(value.data);
        }

        fn work(value: *SharedValue(@This(), destroy), start: *std.Io.Event) void {
            defer value.release();
            start.waitUncancelable(std.testing.io);
            for (0..1000) |_| value.retain().release();
        }
    };
    const Value = SharedValue(Payload, Payload.destroy);
    const gpa = std.testing.allocator;
    var destroyed: std.atomic.Value(usize) = .init(0);
    const data = try gpa.dupe(u8, "payload");
    const value = Value.init(gpa, .{ .destroyed = &destroyed, .data = data }) catch |err| {
        gpa.free(data);
        return err;
    };
    var start: std.Io.Event = .unset;
    var threads: [4]std.Thread = undefined;
    var started: usize = 0;
    {
        defer {
            value.release();
            start.set(std.testing.io);
            for (threads[0..started]) |t| t.join();
        }
        try std.testing.expectEqualStrings("payload", value.get().data);
        for (&threads) |*thread| {
            thread.* = std.Thread.spawn(.{}, Payload.work, .{ value.retain(), &start }) catch |err| {
                value.release();
                return err;
            };
            started += 1;
        }
    }
    try std.testing.expectEqual(1, destroyed.load(.monotonic));
}

test "failed construction leaves the original owner responsible" {
    const Destroy = struct {
        fn free(gpa: Allocator, bytes: []u8) void {
            gpa.free(bytes);
        }
    };
    const bytes = try std.testing.allocator.dupe(u8, "owned");
    defer std.testing.allocator.free(bytes);
    const Value = SharedValue([]u8, Destroy.free);
    try std.testing.expectError(error.OutOfMemory, Value.init(std.testing.failing_allocator, bytes));
    try std.testing.expectError(error.OutOfMemory, SharedBytes.init(std.testing.failing_allocator, bytes));
    try std.testing.expectError(error.OutOfMemory, SharedBytes.print(std.testing.failing_allocator, "{s}", .{bytes}));
}

test "shared bytes copy their source and support empty and formatted messages" {
    var src = [_]u8{ 0, 1, 2 };
    const bytes = try SharedBytes.init(std.testing.allocator, &src);
    defer bytes.release();
    src[1] = 4;
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2 }, bytes.get());
    const empty = try SharedBytes.init(std.testing.allocator, "");
    defer empty.release();
    try std.testing.expectEqual(0, empty.get().len);

    var limited = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    const msg = try SharedBytes.print(limited.allocator(), "task {d}: {s}", .{ 12, "finished" });
    const retained = msg.retain();
    msg.release();
    defer retained.release();
    try std.testing.expectEqualStrings("task 12: finished", retained.get());
    try std.testing.expectEqual(1, limited.allocations);
}

test "format length changes release the unfinished allocation" {
    const Formatter = struct {
        first: bool = true,
        grow: bool,

        pub fn format(self: *@This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
            defer self.first = false;
            try writer.writeAll(if (self.first == self.grow) "a" else "ab");
        }
    };
    for ([_]bool{ true, false }) |grow| {
        var formatter: Formatter = .{ .grow = grow };
        try std.testing.expectError(error.InconsistentFormat, SharedBytes.print(std.testing.allocator, "{f}", .{&formatter}));
    }
}
