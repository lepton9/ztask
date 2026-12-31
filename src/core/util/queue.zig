const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Notify = struct {
    ptr: *anyopaque,
    callback: *const fn (ptr: *anyopaque) void,
};

pub fn Queue(comptime T: type) type {
    const QueueNode = struct {
        value: T = undefined,
        link: std.DoublyLinkedList.Node = .{},
    };

    return struct {
        /// List holding the nodes that are currently in the queue.
        list: std.DoublyLinkedList = .{},
        /// List holding the allocated nodes that are not currently used.
        free: std.DoublyLinkedList = .{},
        count: usize = 0,

        /// Initialize with capacity to hold `n` elements.
        pub fn initCapacity(gpa: Allocator, n: usize) Allocator.Error!@This() {
            var queue: @This() = .{};
            for (0..n) |_| {
                const node = try gpa.create(QueueNode);
                node.* = .{};
                queue.free.append(&node.link);
            }
            return queue;
        }

        /// Clear all allocated memory for the nodes.
        pub fn deinit(self: *@This(), gpa: Allocator) void {
            while (self.list.pop()) |item| gpa.destroy(getNode(item));
            while (self.free.pop()) |item| gpa.destroy(getNode(item));
        }

        /// Append an item to the back of the queue.
        pub fn append(self: *@This(), gpa: Allocator, item: T) Allocator.Error!void {
            const node: *QueueNode = if (self.free.pop()) |n|
                getNode(n)
            else
                try gpa.create(QueueNode);
            node.* = .{ .value = item };
            self.list.append(&node.link);
            self.count += 1;
        }

        /// Append an item to the back of the queue.
        /// Assumes that there is capacity for the item.
        pub fn appendAssumeCapacity(self: *@This(), item: T) void {
            const node: *QueueNode = getNode(self.free.pop() orelse unreachable);
            node.* = .{ .value = item };
            self.list.append(&node.link);
            self.count += 1;
        }

        /// Pop the first item from the queue if there is one.
        pub fn pop(self: *@This()) ?T {
            const link = self.list.popFirst() orelse return null;
            const node: *QueueNode = getNode(link);
            const value = node.value;
            node.value = undefined;
            self.free.append(&node.link);
            self.count -= 1;
            return value;
        }

        /// Peek at the first item of the queue.
        pub fn peek(self: *@This()) ?T {
            const link = self.list.first orelse return null;
            const node: *QueueNode = getNode(link);
            return node.value;
        }

        /// Check if the queue is empty.
        pub fn empty(self: *const @This()) bool {
            return self.count == 0;
        }

        /// Return the parent queue node of the link node.
        fn getNode(link: *std.DoublyLinkedList.Node) *QueueNode {
            return @alignCast(@fieldParentPtr("link", link));
        }

        inline fn nodeFromValue(value: *T) *QueueNode {
            return @alignCast(@fieldParentPtr("value", value));
        }

        /// Remove an element from the queue.
        pub fn remove(self: *@This(), node: *QueueNode) void {
            self.list.remove(&node.link);
            self.free.append(&node.link);
            self.count -= 1;
        }

        /// Remove an element from the queue by the value ptr.
        pub fn removeValue(self: *@This(), value: *T) void {
            const node = nodeFromValue(value);
            self.list.remove(&node.link);
            self.free.append(&node.link);
            self.count -= 1;
        }

        /// Clear all the remaining items from the queue.
        pub fn clear(self: *@This()) void {
            while (self.pop()) |_| {}
        }

        /// Return the amount of elements in the queue.
        pub fn len(self: *const @This()) usize {
            return self.count;
        }

        /// Get an iterator for the queue.
        /// Starts iterating from the first node.
        pub fn iterator(self: *const @This()) Iterator {
            return .{ .current = self.list.first };
        }

        pub const Iterator = struct {
            current: ?*std.DoublyLinkedList.Node,

            pub fn next(self: *Iterator) ?*QueueNode {
                const link = self.current orelse return null;
                const node = getNode(link);
                self.current = node.link.next;
                return node;
            }
        };
    };
}

test "queue_simple" {
    const gpa = std.testing.allocator;
    var q = Queue(u64){};
    defer q.deinit(gpa);
    try std.testing.expect(q.empty());
    try std.testing.expect(q.pop() == null);
    try q.append(gpa, 1);
    try q.append(gpa, 2);
    try std.testing.expect(!q.empty());
    try std.testing.expect(q.len() == 2);
    try std.testing.expect(q.pop().? == 1);
    try std.testing.expect(q.pop().? == 2);
}

test "assume_capacity" {
    const gpa = std.testing.allocator;
    const N = 5;
    var q = try Queue(i64).initCapacity(gpa, N);
    defer q.deinit(gpa);
    const arr: [N]i64 = .{ -1, 123, 999, 21, 0 };
    for (arr) |i| q.appendAssumeCapacity(i);
    try std.testing.expect(q.len() == N);
    for (arr) |i| try std.testing.expect(q.pop().? == i);
}

test "allocated_items" {
    const gpa = std.testing.allocator;
    var q = try Queue([]const u8).initCapacity(gpa, 5);
    defer q.deinit(gpa);

    const str1 = try gpa.dupe(u8, "test");
    defer gpa.free(str1);
    const str2 = try gpa.dupe(u8, "");
    defer gpa.free(str2);
    const str3 = try gpa.dupe(u8, "Some text");
    defer gpa.free(str3);
    const str4 = try gpa.dupe(u8, "queue");
    defer gpa.free(str4);

    try q.append(gpa, str1);
    q.appendAssumeCapacity(str2);
    q.appendAssumeCapacity(str3);
    try q.append(gpa, str4);

    try std.testing.expect(std.mem.eql(u8, q.pop().?, "test"));
    try std.testing.expect(std.mem.eql(u8, q.pop().?, ""));
    try std.testing.expect(std.mem.eql(u8, q.pop().?, "Some text"));
    try std.testing.expect(std.mem.eql(u8, q.pop().?, "queue"));
}

test "peek" {
    const gpa = std.testing.allocator;
    var q = Queue(*usize){};
    defer q.deinit(gpa);
    var n1: usize = 111;
    var n2: usize = 222;
    try q.append(gpa, &n1);
    try q.append(gpa, &n2);
    try std.testing.expect(q.peek().?.* == 111);
    try std.testing.expect(@intFromPtr(q.peek().?) == @intFromPtr(q.pop().?));
    try std.testing.expect(@intFromPtr(q.peek().?) == @intFromPtr(q.pop().?));
}

test "remove" {
    const gpa = std.testing.allocator;
    const N = 5;
    var q = try Queue(i64).initCapacity(gpa, N);
    defer q.deinit(gpa);
    const arr: [N]i64 = .{ 1, 2, 3, 4, 5 };
    for (arr) |i| q.appendAssumeCapacity(i);
    var it = q.iterator();
    while (it.next()) |node| {
        q.remove(node);
    }
    try std.testing.expect(q.empty());
}

test "remove_by_value" {
    const gpa = std.testing.allocator;
    const N = 5;
    var q = try Queue(i64).initCapacity(gpa, N);
    defer q.deinit(gpa);
    const arr: [N]i64 = .{ 1, 2, 3, 4, 5 };
    for (arr) |i| q.appendAssumeCapacity(i);
    var it = q.iterator();
    while (it.next()) |node| {
        q.removeValue(&node.value);
    }
    try std.testing.expect(q.empty());
}

test "iterator" {
    const gpa = std.testing.allocator;
    const N = 5;
    var q = try Queue(i64).initCapacity(gpa, N);
    defer q.deinit(gpa);
    const arr: [N]i64 = .{ 1, 2, 3, 4, 5 };
    for (arr) |i| q.appendAssumeCapacity(i);
    var it = q.iterator();
    var count: usize = 0;
    while (it.next()) |node| {
        defer count += 1;
        try std.testing.expect(node.value == arr[count]);
    }
    try std.testing.expect(count == N);
}

test "clear" {
    const gpa = std.testing.allocator;
    const N = 5;
    var q = try Queue(i64).initCapacity(gpa, N);
    defer q.deinit(gpa);
    q.clear();
    try std.testing.expect(q.empty());
    const arr: [N]i64 = .{ 1, 2, 3, 4, 5 };
    for (arr) |i| q.appendAssumeCapacity(i);
    try std.testing.expect(q.len() == N);
    q.clear();
    try std.testing.expect(q.empty());
}

pub const QueueStats = struct {
    depth: usize,
    peak_depth: usize,
    enqueued: u64,
    /// Successful consumer pops, excluding evictions and clear.
    consumed: u64,
};

const OnFull = enum { reject, replace_oldest };

/// Unsynchronized FIFO with an optional item limit independent of node allocation.
pub fn BoundedQueue(comptime T: type) type {
    return struct {
        items: Queue(T) = .{},
        limit: std.Io.Limit = .unlimited,
        peak_depth: usize = 0,
        enqueued: u64 = 0,
        consumed: u64 = 0,

        pub fn init(limit: usize) @This() {
            return .{ .limit = .limited(limit) };
        }

        pub fn deinit(self: *@This(), gpa: Allocator) void {
            self.items.deinit(gpa);
        }

        pub fn stats(self: *const @This()) QueueStats {
            return .{
                .depth = self.len(),
                .peak_depth = self.peak_depth,
                .enqueued = self.enqueued,
                .consumed = self.consumed,
            };
        }

        pub fn len(self: *const @This()) usize {
            return self.items.len();
        }

        pub fn empty(self: *const @This()) bool {
            return self.items.empty();
        }

        pub fn isFull(self: *const @This()) bool {
            return self.len() >= (self.limit.toInt() orelse return false);
        }

        fn recordAppend(self: *@This()) void {
            self.enqueued += 1;
            self.peak_depth = @max(self.peak_depth, self.len());
        }

        pub fn front(self: *@This()) ?*T {
            return &Queue(T).getNode(self.items.list.first orelse return null).value;
        }

        pub fn back(self: *@This()) ?*T {
            return &Queue(T).getNode(self.items.list.last orelse return null).value;
        }

        /// Replace a live item of this queue, preserving its address and depth.
        /// The caller owns the displaced item.
        pub fn replaceAndMoveToBack(self: *@This(), slot: *T, item: T) T {
            const old = slot.*;
            const node = Queue(T).nodeFromValue(slot);
            if (self.items.list.last != &node.link) {
                self.items.list.remove(&node.link);
                self.items.list.append(&node.link);
            }
            slot.* = item;
            self.recordAppend();
            return old;
        }

        /// The caller owns any displaced item. Replacement reuses its node.
        pub fn append(self: *@This(), gpa: Allocator, item: T, comptime on_full: OnFull) error{ Full, OutOfMemory }!?T {
            if (self.isFull()) {
                if (on_full == .reject) return error.Full;
                const oldest = self.items.pop() orelse return error.Full;
                self.items.appendAssumeCapacity(item);
                self.recordAppend();
                return oldest;
            }
            try self.items.append(gpa, item);
            self.recordAppend();
            return null;
        }

        pub fn appendAssumeCapacity(self: *@This(), item: T) error{Full}!void {
            if (self.isFull()) return error.Full;
            self.items.appendAssumeCapacity(item);
            self.recordAppend();
        }

        pub fn pop(self: *@This()) ?T {
            const item = self.items.pop() orelse return null;
            self.consumed += 1;
            return item;
        }

        pub fn clear(self: *@This()) void {
            self.items.clear();
        }
    };
}

/// Thread safe queue.
pub fn MutexQueue(comptime T: type) type {
    return struct {
        io: std.Io,
        mutex: std.Io.Mutex = .init,
        cond: std.Io.Condition = .init,
        queue: BoundedQueue(T) = .{},
        /// Set by `close`. No further items are accepted.
        closed: bool = false,
        /// Optional callback to invoke when an item gets pushed
        /// to the queue.
        notify: ?Notify = null,

        pub const AppendError = error{ Closed, Full, OutOfMemory };

        pub fn init(io: std.Io) @This() {
            return .{ .io = io };
        }

        /// Allocate nodes on demand up to the item limit. A zero limit
        /// rejects every append.
        pub fn initBounded(io: std.Io, limit: usize) @This() {
            return .{ .io = io, .queue = .init(limit) };
        }

        pub fn setNotify(self: *@This(), notify: ?Notify) void {
            self.notify = notify;
        }

        /// Preallocate n nodes without limiting subsequent growth.
        pub fn initCapacity(io: std.Io, gpa: Allocator, n: usize) Allocator.Error!@This() {
            return .{ .io = io, .queue = .{ .items = try .initCapacity(gpa, n) } };
        }

        /// Clear all allocated memory for the nodes. Does not free the
        /// queued items.
        pub fn deinit(self: *@This(), gpa: Allocator) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.queue.deinit(gpa);
        }

        /// Snapshot of the item limit.
        pub fn isFull(self: *@This()) bool {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return self.queue.isFull();
        }

        pub fn stats(self: *@This()) QueueStats {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return self.queue.stats();
        }

        /// On error the caller retains ownership of the item.
        pub fn append(self: *@This(), gpa: Allocator, item: T) AppendError!void {
            _ = try self.appendInner(gpa, item, .reject);
            self.signal();
        }

        /// Wake a reader without invoking the notify callback.
        pub fn appendNoNotify(self: *@This(), gpa: Allocator, item: T) AppendError!void {
            _ = try self.appendInner(gpa, item, .reject);
            self.cond.signal(self.io);
        }

        /// Atomically replace the oldest item when full. The caller owns
        /// any displaced item.
        pub fn appendOrReplaceOldestNoNotify(self: *@This(), gpa: Allocator, item: T) AppendError!?T {
            const displaced = try self.appendInner(gpa, item, .replace_oldest);
            self.cond.signal(self.io);
            return displaced;
        }

        fn appendInner(
            self: *@This(),
            gpa: Allocator,
            item: T,
            comptime on_full: OnFull,
        ) AppendError!?T {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.closed) return error.Closed;
            return self.queue.append(gpa, item, on_full);
        }

        /// Requires a spare node if the queue is open and below its limit.
        pub fn appendAssumeCapacity(self: *@This(), item: T) error{ Closed, Full }!void {
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                if (self.closed) return error.Closed;
                try self.queue.appendAssumeCapacity(item);
            }
            self.signal();
        }

        /// Pop the first item from the queue if there is one.
        pub fn pop(self: *@This()) ?T {
            self.mutex.lock(self.io) catch return null;
            defer self.mutex.unlock(self.io);
            return self.queue.pop();
        }

        /// Pop the first item from the queue. Block the caller thread
        /// until an item gets pushed or the queue closes.
        pub fn popBlocking(self: *@This()) ?T {
            return self.popTimeout(.none) catch return null;
        }

        /// Wait for an item until the deadline. Returns null only when closed
        /// and drained.
        pub fn popTimeout(self: *@This(), timeout: std.Io.Timeout) std.Io.Condition.WaitTimeoutError!?T {
            const deadline = timeout.toDeadline(self.io);
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            while (self.queue.empty() and !self.closed) {
                try self.cond.waitTimeout(self.io, &self.mutex, deadline);
            }
            return self.queue.pop();
        }

        /// Stop accepting new items and wake blocked consumers.
        pub fn close(self: *@This()) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.closed = true;
            self.cond.broadcast(self.io);
        }

        /// Returns if the queue is closed and does not accept
        /// new items. A closed queue can still contain items to drain.
        pub fn isClosed(self: *@This()) bool {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return self.closed;
        }

        /// Check if the queue is empty.
        pub fn empty(self: *@This()) bool {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return self.queue.empty();
        }

        /// Clear all the remaining items from the queue.
        pub fn clear(self: *@This()) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.queue.clear();
        }

        /// Return the amount of elements in the queue.
        pub fn len(self: *@This()) usize {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return self.queue.len();
        }

        fn signal(self: *@This()) void {
            self.cond.signal(self.io);
            if (self.notify) |notify| notify.callback(notify.ptr);
        }
    };
}

test "mutex_queue" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var q = try MutexQueue(usize).initCapacity(io, gpa, 5);
    defer q.deinit(gpa);
    try std.testing.expect(q.pop() == null);
    try q.appendAssumeCapacity(1);
    try q.appendAssumeCapacity(2);
    try q.appendAssumeCapacity(3);
    try std.testing.expect(q.pop() == 1);
    try std.testing.expect(q.pop() == 2);
    try std.testing.expect(q.pop() == 3);

    const push_items = struct {
        fn f(qu: *MutexQueue(usize), a: Allocator) !void {
            try qu.append(a, 9);
            try qu.append(a, 8);
            try qu.append(a, 7);
            try qu.append(a, 6);
        }
    }.f;

    const thread = try std.Thread.spawn(.{}, push_items, .{ &q, gpa });
    try std.testing.expect(q.popBlocking() == 9);
    try std.testing.expect(q.popBlocking() == 8);
    try std.testing.expect(q.popBlocking() == 7);
    try std.testing.expect(q.popBlocking() == 6);
    thread.join();
}

test "append_no_notify skips the callback but wakes waiters" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var q = MutexQueue(usize).init(io);
    defer q.deinit(gpa);

    var calls: usize = 0;
    const Counter = struct {
        fn onNotify(ptr: *anyopaque) void {
            const count: *usize = @ptrCast(@alignCast(ptr));
            count.* += 1;
        }
    };
    q.setNotify(.{ .ptr = &calls, .callback = Counter.onNotify });

    // No callback for the silent append.
    try q.appendNoNotify(gpa, 1);
    try std.testing.expectEqual(@as(usize, 0), calls);
    try std.testing.expectEqual(@as(usize, 1), q.len());

    // The regular append still calls the callback.
    try q.append(gpa, 2);
    try std.testing.expectEqual(@as(usize, 1), calls);

    // Drain the queue so the blocked pop below has to wait.
    try std.testing.expectEqual(@as(usize, 1), q.pop().?);
    try std.testing.expectEqual(@as(usize, 2), q.pop().?);

    // Consumers blocked on the queue are woken by the silent append.
    const Popper = struct {
        waiting: std.atomic.Value(bool) = .init(false),
        popped: ?usize = null,

        fn f(self: *@This(), qu: *MutexQueue(usize)) void {
            self.waiting.store(true, .seq_cst);
            self.popped = qu.popBlocking();
        }
    };
    var popper = Popper{};
    const handle = try std.Thread.spawn(.{}, Popper.f, .{ &popper, &q });
    while (!popper.waiting.load(.seq_cst)) std.Thread.yield() catch {};
    try q.appendNoNotify(gpa, 3);
    handle.join();
    try std.testing.expectEqual(@as(usize, 3), popper.popped.?);
}

test "mutex_queue_close_wakes_blocked_popper" {
    const io = std.testing.io;
    var q = MutexQueue(usize).init(io);
    defer q.deinit(std.testing.allocator);

    const Popper = struct {
        waiting: std.atomic.Value(bool) = .init(false),
        popped: ?usize = null,

        fn f(self: *@This(), qu: *MutexQueue(usize)) void {
            self.waiting.store(true, .seq_cst);
            self.popped = qu.popBlocking();
        }
    };
    var popper = Popper{};
    const handle = try std.Thread.spawn(.{}, Popper.f, .{ &popper, &q });
    while (!popper.waiting.load(.seq_cst)) std.Thread.yield() catch {};

    // The close wakes the blocked consumer without an item.
    q.close();
    handle.join();
    try std.testing.expect(popper.popped == null);
}

test "mutex_queue_drains_after_close" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var q = MutexQueue(usize).init(io);
    defer q.deinit(gpa);

    try q.append(gpa, 1);
    q.close();

    // Items queued before the close are still returned.
    try std.testing.expect(q.popBlocking() == 1);
    try std.testing.expect(q.popBlocking() == null);

    // Closed queues reject new items.
    try std.testing.expectError(error.Closed, q.append(gpa, 2));
    try std.testing.expectError(error.Closed, q.appendNoNotify(gpa, 3));
    try std.testing.expect(q.len() == 0);
}

test "all append paths enforce the limit and replacement reuses the oldest node" {
    const gpa = std.testing.allocator;
    var q = MutexQueue(u8).initBounded(std.testing.io, 1);
    defer q.deinit(gpa);
    try q.append(gpa, 1);
    try std.testing.expect(q.isFull());
    try std.testing.expectError(error.Full, q.append(gpa, 2));
    try std.testing.expectError(error.Full, q.appendNoNotify(gpa, 2));
    try std.testing.expectError(error.Full, q.appendAssumeCapacity(2));
    const old = try q.appendOrReplaceOldestNoNotify(std.testing.failing_allocator, 3);
    try std.testing.expectEqual(1, old.?);
    try std.testing.expectEqual(3, q.pop().?);
    try std.testing.expect(!q.isFull());
    try q.appendAssumeCapacity(4);
    try std.testing.expectEqual(QueueStats{ .depth = 1, .peak_depth = 1, .enqueued = 3, .consumed = 1 }, q.stats());
    q.clear();
    try std.testing.expectEqual(QueueStats{ .depth = 0, .peak_depth = 1, .enqueued = 3, .consumed = 1 }, q.stats());
    q.close();
    try std.testing.expectError(error.Closed, q.appendAssumeCapacity(5));
    try std.testing.expectError(error.Closed, q.appendOrReplaceOldestNoNotify(gpa, 5));
}

test "zero limit rejects replacement and preallocation does not cap growth" {
    const gpa = std.testing.allocator;
    var zero = MutexQueue(u8).initBounded(std.testing.io, 0);
    defer zero.deinit(gpa);
    try std.testing.expectError(error.Full, zero.appendOrReplaceOldestNoNotify(gpa, 1));
    var q = try MutexQueue(u8).initCapacity(std.testing.io, gpa, 1);
    defer q.deinit(gpa);
    try q.appendAssumeCapacity(1);
    try q.append(gpa, 2);
    try std.testing.expectEqual(2, q.len());
    try std.testing.expect(!q.isFull());
}

test "replace and move a queued item without changing its address or depth" {
    const gpa = std.testing.allocator;
    var q = BoundedQueue(u32).init(3);
    defer q.deinit(gpa);
    for (1..4) |n| _ = try q.append(gpa, @intCast(n), .reject);
    const first = q.front().?;
    try std.testing.expectEqual(1, q.replaceAndMoveToBack(first, 4));
    try std.testing.expect(q.back() == first);
    try std.testing.expectEqual(4, q.replaceAndMoveToBack(first, 5));
    try std.testing.expectEqual(QueueStats{ .depth = 3, .peak_depth = 3, .enqueued = 5, .consumed = 0 }, q.stats());
    for ([_]u32{ 2, 3, 5 }) |n| try std.testing.expectEqual(n, q.pop().?);
    try std.testing.expect(q.front() == null and q.back() == null);
}
