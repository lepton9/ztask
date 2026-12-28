const std = @import("std");
const queue = @import("queue.zig");
const Notify = queue.Notify;
const MutexQueue = queue.MutexQueue;

/// `T` must provide functions:
/// - `clone(Allocator) !T`
/// - `deinit(Allocator) void`
pub fn EventHub(comptime T: type) type {
    return struct {
        const Hub = @This();

        /// Max notify callbacks deferred past the publish lock.
        const max_deferred_notifies = 8;

        io: std.Io,
        gpa: std.mem.Allocator,
        mutex: std.Io.Mutex = .init,
        subscribers: std.ArrayList(*Subscriber) = .empty,
        stopped: bool = false,

        /// The caller owns the handle. The hub borrows it until close.
        pub const Subscriber = struct {
            gpa: std.mem.Allocator,
            hub: std.atomic.Value(?*Hub),
            /// Internal storage for the events.
            queue: MutexQueue(T),

            /// Idempotently detach and wake all readers. Already queued events
            /// remain available.
            pub fn close(self: *Subscriber) void {
                if (self.hub.load(.acquire)) |hub| hub.unsubscribe(self);
            }

            pub fn isClosed(self: *Subscriber) bool {
                return self.queue.isClosed();
            }

            pub fn deinit(self: *Subscriber) void {
                self.close();
                // A closed queue cannot wait or hit a cancellation point.
                while (self.queue.popBlocking()) |event| event.deinit(self.gpa);
                self.queue.deinit(self.gpa);
                self.gpa.destroy(self);
            }

            /// Take ownership of the oldest queued event, if any.
            pub fn tryNext(self: *Subscriber) ?T {
                return self.queue.pop();
            }

            /// Take ownership of the next event. Returns null on cancellation
            /// or once the subscription is closed and drained. Blocking.
            pub fn next(self: *Subscriber) ?T {
                return self.queue.popBlocking();
            }

            pub fn len(self: *Subscriber) usize {
                return self.queue.len();
            }

            /// Set a callback that is invoked on new events. Ignored after close.
            pub fn setNotify(self: *Subscriber, notify: ?Notify) void {
                const hub = self.hub.load(.acquire) orelse return;
                hub.mutex.lockUncancelable(hub.io);
                defer hub.mutex.unlock(hub.io);
                if (self.hub.load(.monotonic) != null) self.queue.setNotify(notify);
            }

            fn detach(self: *Subscriber) void {
                self.queue.close();
                self.hub.store(null, .release);
            }
        };

        pub fn init(io: std.Io, gpa: std.mem.Allocator) @This() {
            return .{ .io = io, .gpa = gpa };
        }

        pub fn deinit(self: *@This()) void {
            self.close();
            self.subscribers.deinit(self.gpa);
        }

        /// Permanently stop delivery and wake readers.
        pub fn close(self: *@This()) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.stopped = true;
            while (self.subscribers.pop()) |subscriber| subscriber.detach();
        }

        /// Subscribe to future events. The caller must deinit the handle.
        pub fn subscribe(self: *@This()) !*Subscriber {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.stopped) return error.HubStopped;
            const subscriber = try self.gpa.create(Subscriber);
            errdefer self.gpa.destroy(subscriber);
            subscriber.* = .{ .hub = .init(self), .gpa = self.gpa, .queue = .init(self.io) };
            try self.subscribers.append(self.gpa, subscriber);
            return subscriber;
        }

        /// Equivalent to subscriber.close(). Ownership stays with the caller.
        pub fn unsubscribe(self: *@This(), subscriber: *Subscriber) void {
            const owner = subscriber.hub.load(.acquire) orelse return;
            std.debug.assert(owner == self);
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            for (self.subscribers.items, 0..) |item, i| {
                if (item == subscriber) {
                    _ = self.subscribers.swapRemove(i);
                    subscriber.detach();
                    return;
                }
            }
        }

        /// Publish an event to all subscribers.
        pub fn publish(self: *@This(), event: T) void {
            var deferred: [max_deferred_notifies]Notify = undefined;
            var deferred_len: usize = 0;

            self.mutex.lockUncancelable(self.io);

            if (self.subscribers.items.len == 0) {
                self.mutex.unlock(self.io);
                event.deinit(self.gpa);
                return;
            }

            if (self.subscribers.items.len == 1) {
                // The only subscriber takes the ownership of the event.
                const subscriber = self.subscribers.items[0];
                subscriber.queue.appendNoNotify(self.gpa, event) catch {
                    self.mutex.unlock(self.io);
                    event.deinit(self.gpa);
                    return;
                };
                recordNotify(subscriber, &deferred, &deferred_len);
            } else {
                for (self.subscribers.items) |subscriber| {
                    const copy = event.clone(self.gpa) catch continue;
                    subscriber.queue.appendNoNotify(self.gpa, copy) catch {
                        copy.deinit(self.gpa);
                        continue;
                    };
                    recordNotify(subscriber, &deferred, &deferred_len);
                }
                event.deinit(self.gpa);
            }
            self.mutex.unlock(self.io);

            for (deferred[0..deferred_len]) |notify| notify.callback(notify.ptr);
        }

        /// Record the notify callback of a subscriber.
        fn recordNotify(
            subscriber: *Subscriber,
            deferred: []Notify,
            deferred_len: *usize,
        ) void {
            const notify = subscriber.queue.notify orelse return;
            if (deferred_len.* < deferred.len) {
                deferred[deferred_len.*] = notify;
                deferred_len.* += 1;
                return;
            }
            notify.callback(notify.ptr);
        }
    };
}

const TestEvent = struct {
    data: []u8,

    pub fn clone(self: @This(), gpa: std.mem.Allocator) !@This() {
        return .{ .data = try gpa.dupe(u8, self.data) };
    }

    pub fn deinit(self: @This(), gpa: std.mem.Allocator) void {
        gpa.free(self.data);
    }
};

test "support multiple subscribers and zero subscribers" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var hub = EventHub(TestEvent).init(io, gpa);
    defer hub.deinit();

    hub.publish(.{ .data = try gpa.dupe(u8, "dropped") });
    const first = try hub.subscribe();
    const second = try hub.subscribe();
    hub.publish(.{ .data = try gpa.dupe(u8, "kept") });
    const a = first.tryNext().?;
    defer a.deinit(gpa);
    const b = second.tryNext().?;
    defer b.deinit(gpa);
    try std.testing.expectEqualStrings("kept", a.data);
    try std.testing.expectEqualStrings("kept", b.data);
    first.deinit();
    second.deinit();
}

test "multiple subscribers each get their own notify" {
    const Counter = struct {
        fn onNotify(ptr: *anyopaque) void {
            const count: *usize = @ptrCast(@alignCast(ptr));
            count.* += 1;
        }
    };

    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var hub = EventHub(TestEvent).init(io, gpa);
    defer hub.deinit();
    var first_calls: usize = 0;
    var second_calls: usize = 0;
    const first = try hub.subscribe();
    const second = try hub.subscribe();
    first.setNotify(.{ .ptr = &first_calls, .callback = Counter.onNotify });
    second.setNotify(.{ .ptr = &second_calls, .callback = Counter.onNotify });

    hub.publish(.{ .data = try gpa.dupe(u8, "x") });
    try std.testing.expectEqual(@as(usize, 1), first_calls);
    try std.testing.expectEqual(@as(usize, 1), second_calls);

    while (first.tryNext()) |ev| ev.deinit(gpa);
    while (second.tryNext()) |ev| ev.deinit(gpa);
    first.deinit();
    second.deinit();
}

test "close preserves backlog and isolates subsequent publications" {
    const gpa = std.testing.allocator;
    var hub = EventHub(TestEvent).init(std.testing.io, gpa);
    defer hub.deinit();
    const first = try hub.subscribe();
    defer first.deinit();
    const second = try hub.subscribe();
    defer second.deinit();

    hub.publish(.{ .data = try gpa.dupe(u8, "before") });
    first.close();
    first.close();
    hub.publish(.{ .data = try gpa.dupe(u8, "after") });

    try std.testing.expect(first.isClosed());
    try std.testing.expectEqual(1, first.len());
    const event = first.next().?;
    defer event.deinit(gpa);
    try std.testing.expectEqualStrings("before", event.data);
    try std.testing.expect(first.next() == null);
    try std.testing.expect(!second.isClosed());
    try std.testing.expectEqual(2, second.len());
    // The owner releases unread payloads at deinit.
}

test "hub teardown leaves caller-owned subscriptions drainable" {
    const gpa = std.testing.allocator;
    var hub = EventHub(TestEvent).init(std.testing.io, gpa);
    const sub = try hub.subscribe();
    defer sub.deinit();
    hub.publish(.{ .data = try gpa.dupe(u8, "queued") });
    hub.deinit();

    try std.testing.expect(sub.isClosed());
    const event = sub.tryNext().?;
    defer event.deinit(gpa);
    try std.testing.expectEqualStrings("queued", event.data);
    try std.testing.expect(sub.next() == null);
}

test "close wakes a blocked reader before the owner destroys the handle" {
    const io = std.testing.io;
    var hub = EventHub(TestEvent).init(io, std.testing.allocator);
    defer hub.deinit();
    const sub = try hub.subscribe();
    defer sub.deinit();

    const Reader = struct {
        fn run(events: *EventHub(TestEvent).Subscriber) void {
            std.debug.assert(events.next() == null);
        }
    };
    const reader = try std.Thread.spawn(.{}, Reader.run, .{sub});
    defer reader.join();
    defer sub.close();

    // Wait for the reader to register instead of relying on scheduling delays.
    for (0..1000) |_| {
        if (sub.queue.cond.state.load(.acquire).waiters != 0) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    } else return error.ReaderDidNotBlock;
    sub.close();
}

test "closing queue storage does not bypass unregistering the subscriber" {
    var hub = EventHub(TestEvent).init(std.testing.io, std.testing.allocator);
    defer hub.deinit();
    const sub = try hub.subscribe();
    sub.queue.close();
    sub.deinit();
    try std.testing.expectEqual(0, hub.subscribers.items.len);
}

test "hub close rejects new subscriptions and closes existing handles" {
    var hub = EventHub(TestEvent).init(std.testing.io, std.testing.allocator);
    defer hub.deinit();
    const sub = try hub.subscribe();
    defer sub.deinit();
    hub.close();
    hub.close();
    try std.testing.expect(sub.isClosed());
    try std.testing.expectError(error.HubStopped, hub.subscribe());
}

test "subscriber churn during publication leaves a steady reader intact" {
    const Hub = EventHub(TestEvent);
    const Publisher = struct {
        fn run(hub: *Hub, start: *std.Io.Event) void {
            start.waitUncancelable(hub.io);
            for (0..256) |_| hub.publish(.{ .data = &.{} });
        }
    };
    var hub = Hub.init(std.testing.io, std.testing.allocator);
    defer hub.deinit();
    const steady = try hub.subscribe();
    defer steady.deinit();
    var start: std.Io.Event = .unset;
    {
        const publisher = try std.Thread.spawn(.{}, Publisher.run, .{ &hub, &start });
        defer publisher.join();
        start.set(hub.io);
        for (0..128) |_| {
            const transient = try hub.subscribe();
            defer transient.deinit();
            transient.close();
            const count = transient.len();
            transient.close();
            try std.testing.expectEqual(count, transient.len());
        }
    }
    try std.testing.expectEqual(256, steady.len());
}
