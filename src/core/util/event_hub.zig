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

        io: std.Io,
        gpa: std.mem.Allocator,
        /// Guards registration and callback state. Released while user
        /// callbacks run.
        mutex: std.Io.Mutex = .init,
        subscribers: std.ArrayList(*Subscriber) = .empty,
        stopped: bool = false,

        /// Subscribers awaiting callbacks, with one node per subscriber.
        ready: std.DoublyLinkedList = .{},
        /// Subscriber whose callback is in flight.
        current: ?*Subscriber = null,
        /// Thread draining the ready list.
        dispatcher: ?std.Thread.Id = null,
        /// Incremented after each callback returns.
        completed: u64 = 0,
        /// Wakes all threads waiting for a change in completed.
        callback_done: std.Io.Condition = .init,

        pub const OverflowPolicy = enum {
            /// Evict the oldest queued event to keep the incoming event.
            drop_oldest,
            /// Keep the backlog and discard the incoming event.
            drop_newest,
            /// Close the subscription and leave the backlog available to drain.
            disconnect,
        };

        pub const SubscribeOptions = struct {
            /// Maximum queued events. Nodes are allocated on demand and reused.
            capacity: usize = 1024,
            /// What happens when adding an event would
            /// overflow the capacity.
            overflow: OverflowPolicy = .drop_oldest,
        };

        /// The caller owns the handle. The hub borrows it until close.
        pub const Subscriber = struct {
            gpa: std.mem.Allocator,
            hub: std.atomic.Value(?*Hub),
            /// Internal storage for the events.
            queue: MutexQueue(T),
            overflow: OverflowPolicy,

            /// Callback and borrowed context for future notifications.
            notify: ?Notify = null,
            /// Callback invocations awaiting dispatch.
            pending: usize = 0,
            /// Linked into the hub's ready list exactly when pending is nonzero.
            link: std.DoublyLinkedList.Node = .{},
            /// Removed from the subscriber list.
            detached: bool = false,

            /// Idempotently detach and wake all readers. Already queued events
            /// remain available. Waits for an active callback unless called
            /// by that callback, which must keep its context alive until return.
            pub fn close(self: *Subscriber) void {
                if (self.hub.load(.acquire)) |hub| hub.unsubscribe(self);
            }

            pub fn isClosed(self: *Subscriber) bool {
                return self.queue.isClosed();
            }

            /// Release once readers have finished. Never destroy the handle
            /// from its own callback. Use close there and deinit afterward.
            pub fn deinit(self: *Subscriber) void {
                self.close();
                std.debug.assert(self.hub.load(.acquire) == null);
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

            /// Take ownership of the next event or return error.Timeout or
            /// error.Canceled. Only a closed, drained stream returns null.
            pub fn nextTimeout(
                self: *Subscriber,
                timeout: std.Io.Timeout,
            ) std.Io.Condition.WaitTimeoutError!?T {
                return self.queue.popTimeout(timeout);
            }

            pub fn len(self: *Subscriber) usize {
                return self.queue.len();
            }

            /// Replace the wake callback and cancel pending calls to the
            /// old context.
            pub fn setNotify(self: *Subscriber, notify: ?Notify) void {
                const hub = self.hub.load(.acquire) orelse return;
                hub.mutex.lockUncancelable(hub.io);
                defer hub.mutex.unlock(hub.io);
                if (!self.detached) {
                    self.cancelPending(hub);
                    self.notify = notify;
                }
                hub.waitForCallback(self);
            }

            fn cancelPending(self: *Subscriber, hub: *Hub) void {
                if (self.pending != 0) hub.ready.remove(&self.link);
                self.pending = 0;
            }

            fn detach(self: *Subscriber, hub: *Hub) void {
                self.cancelPending(hub);
                self.notify = null;
                self.detached = true;
                self.queue.close();
                if (hub.current != self) self.hub.store(null, .release);
            }

            fn enqueue(self: *Subscriber, event: T) MutexQueue(T).AppendError!void {
                switch (self.overflow) {
                    .drop_oldest => {
                        if (try self.queue.appendOrReplaceOldestNoNotify(self.gpa, event)) |old|
                            old.deinit(self.gpa);
                    },
                    .drop_newest, .disconnect => try self.queue.appendNoNotify(self.gpa, event),
                }
            }

            fn schedule(self: *Subscriber, hub: *Hub) void {
                if (self.notify == null) return;
                if (self.pending == 0) hub.ready.append(&self.link);
                self.pending += 1;
            }
        };

        pub fn init(io: std.Io, gpa: std.mem.Allocator) @This() {
            return .{ .io = io, .gpa = gpa };
        }

        /// Requires exclusive ownership after all publishers have returned.
        pub fn deinit(self: *@This()) void {
            self.close();
            std.debug.assert(self.current == null);
            self.subscribers.deinit(self.gpa);
        }

        /// Permanently stop delivery, wake readers and cancel pending callbacks.
        /// Waits for the running callback unless called by that callback.
        pub fn close(self: *@This()) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.stopped = true;
            while (self.subscribers.pop()) |subscriber| subscriber.detach(self);
            if (self.current) |subscriber| self.waitForCallback(subscriber);
        }

        /// Subscribe to future events. The caller must deinit the handle.
        pub fn subscribe(self: *@This()) !*Subscriber {
            return self.subscribeWithOptions(.{});
        }

        /// Capacity must be positive. Overflow affects only this subscription.
        pub fn subscribeWithOptions(self: *Hub, options: SubscribeOptions) !*Subscriber {
            if (options.capacity == 0) return error.InvalidCapacity;
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.stopped) return error.HubStopped;
            const subscriber = try self.gpa.create(Subscriber);
            errdefer self.gpa.destroy(subscriber);
            subscriber.* = .{
                .hub = .init(self),
                .gpa = self.gpa,
                .queue = .initBounded(self.io, options.capacity),
                .overflow = options.overflow,
            };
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
                    subscriber.detach(self);
                    break;
                }
            }
            self.waitForCallback(subscriber);
        }

        /// Publish an owned event. Concurrent and nested publishes may return
        /// before their callbacks run. One publisher runs callbacks serially.
        pub fn publish(self: *@This(), event: T) void {
            self.mutex.lockUncancelable(self.io);

            // Transfer the original to the final subscriber if it accepts it.
            var transferred = false;
            var i: usize = 0;
            while (i < self.subscribers.items.len) {
                const sub = self.subscribers.items[i];
                // Reject before cloning.
                if (sub.overflow != .drop_oldest and sub.queue.isFull()) {
                    if (sub.overflow == .disconnect) {
                        _ = self.subscribers.swapRemove(i);
                        sub.detach(self);
                        continue; // Process the subscriber moved into this slot.
                    }
                    i += 1;
                    continue;
                }

                i += 1;
                transferred = i == self.subscribers.items.len;
                const copy = if (transferred) event else event.clone(self.gpa) catch continue;
                sub.enqueue(copy) catch {
                    copy.deinit(self.gpa);
                    continue;
                };
                sub.schedule(self);
            }
            if (self.current == null and self.ready.first != null) self.dispatch();
            self.mutex.unlock(self.io);
            if (!transferred) event.deinit(self.gpa);
        }

        /// Called with the hub mutex held.
        fn waitForCallback(self: *Hub, subscriber: *Subscriber) void {
            if (self.current != subscriber or self.dispatcher == std.Thread.getCurrentId()) return;
            const before = self.completed;
            while (self.completed == before)
                self.callback_done.waitUncancelable(self.io, &self.mutex);
        }

        /// Notify the subscribers. Enter and leave with mutex held.
        fn dispatch(self: *Hub) void {
            self.dispatcher = std.Thread.getCurrentId();
            defer self.dispatcher = null;
            while (self.ready.popFirst()) |node| {
                const sub: *Subscriber = @fieldParentPtr("link", node);
                sub.pending -= 1;
                if (sub.pending != 0) self.ready.append(node);
                const notify = sub.notify.?;
                self.current = sub;
                self.mutex.unlock(self.io);
                notify.callback(notify.ptr);
                self.mutex.lockUncancelable(self.io);
                self.current = null;
                if (sub.detached) sub.hub.store(null, .release);
                self.completed +%= 1;
                self.callback_done.broadcast(self.io);
            }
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

test "all callbacks can close their own subscription beyond eight listeners" {
    const Hub = EventHub(TestEvent);
    const Listener = struct {
        sub: *Hub.Subscriber,
        calls: usize = 0,

        fn wake(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.calls += 1;
            self.sub.close();
        }
    };
    var hub = Hub.init(std.testing.io, std.testing.allocator);
    defer hub.deinit();
    var listeners: [32]Listener = undefined;
    var count: usize = 0;
    defer for (listeners[0..count]) |listener| listener.sub.deinit();
    for (&listeners) |*listener| {
        listener.* = .{ .sub = try hub.subscribe() };
        count += 1;
        listener.sub.setNotify(.{ .ptr = listener, .callback = Listener.wake });
    }

    hub.publish(.{ .data = &.{} });
    for (listeners) |listener| {
        try std.testing.expectEqual(1, listener.calls);
        try std.testing.expect(listener.sub.isClosed());
        try std.testing.expectEqual(1, listener.sub.len());
    }
}

test "nested publication queues callbacks and disabling a pending callback preserves events" {
    const Hub = EventHub(TestEvent);
    const Context = struct {
        hub: *Hub,
        other: *Hub.Subscriber,
        calls: usize = 0,
        other_calls: usize = 0,
        inside: bool = false,

        fn wake(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            std.debug.assert(!self.inside);
            self.inside = true;
            defer self.inside = false;
            self.calls += 1;
            if (self.calls == 1) {
                self.hub.publish(.{ .data = &.{} });
                self.hub.publish(.{ .data = &.{} });
                self.other.setNotify(null);
            }
        }

        fn otherWake(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.other_calls += 1;
        }
    };
    var hub = Hub.init(std.testing.io, std.testing.allocator);
    defer hub.deinit();
    const first = try hub.subscribe();
    defer first.deinit();
    const second = try hub.subscribe();
    defer second.deinit();
    var ctx: Context = .{ .hub = &hub, .other = second };
    first.setNotify(.{ .ptr = &ctx, .callback = Context.wake });
    second.setNotify(.{ .ptr = &ctx, .callback = Context.otherWake });
    hub.publish(.{ .data = &.{} });
    try std.testing.expectEqual(3, ctx.calls);
    try std.testing.expectEqual(0, ctx.other_calls);
    try std.testing.expectEqual(3, second.len());
}

test "callback removal, unsubscribe and shutdown wait for an active callback" {
    const Hub = EventHub(TestEvent);
    const Context = struct {
        hub: *Hub,
        sub: *Hub.Subscriber,
        entered: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        finished: std.Io.Event = .unset,
        action: enum { clear, unsubscribe, shutdown },

        fn wake(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.entered.set(self.hub.io);
            self.release.waitUncancelable(self.hub.io);
        }

        fn stop(self: *@This()) void {
            switch (self.action) {
                .clear => self.sub.setNotify(null),
                .unsubscribe => self.sub.close(),
                .shutdown => self.hub.close(),
            }
            self.finished.set(self.hub.io);
        }
    };
    const io = std.testing.io;
    for (std.enums.values(@FieldType(Context, "action"))) |action| {
        var hub = Hub.init(io, std.testing.allocator);
        defer hub.deinit();
        const sub = try hub.subscribe();
        defer sub.deinit();
        var ctx: Context = .{ .hub = &hub, .sub = sub, .action = action };
        sub.setNotify(.{ .ptr = &ctx, .callback = Context.wake });
        {
            const publisher = try std.Thread.spawn(.{}, Hub.publish, .{ &hub, TestEvent{ .data = &.{} } });
            defer publisher.join();
            errdefer ctx.release.set(io);
            try ctx.entered.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
            const stopper = try std.Thread.spawn(.{}, Context.stop, .{&ctx});
            defer stopper.join();
            defer ctx.release.set(io);
            for (0..1000) |_| {
                try std.testing.expect(!ctx.finished.isSet());
                if (hub.callback_done.state.load(.acquire).waiters != 0) break;
                try std.Io.sleep(io, .fromMilliseconds(1), .awake);
            } else return error.CallbackWaitDidNotStart;
        }
        try std.testing.expect(ctx.finished.isSet());
        try std.testing.expectEqual(action != .clear, sub.isClosed());
        hub.publish(.{ .data = &.{} });
        try std.testing.expectEqual(@as(usize, if (action == .clear) 2 else 1), sub.len());
    }
}

test "callback can replace itself and its replacement can shut down the hub" {
    const Hub = EventHub(TestEvent);
    const Context = struct {
        hub: *Hub,
        sub: *Hub.Subscriber,
        calls: usize = 0,

        fn replace(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.calls += 1;
            self.sub.setNotify(.{ .ptr = ptr, .callback = shutdown });
            self.hub.publish(.{ .data = &.{} });
        }

        fn shutdown(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.calls += 1;
            self.hub.publish(.{ .data = &.{} });
            self.hub.close();
        }
    };
    var hub = Hub.init(std.testing.io, std.testing.allocator);
    defer hub.deinit();
    const sub = try hub.subscribe();
    defer sub.deinit();
    var ctx: Context = .{ .hub = &hub, .sub = sub };
    sub.setNotify(.{ .ptr = &ctx, .callback = Context.replace });
    hub.publish(.{ .data = &.{} });
    try std.testing.expectEqual(2, ctx.calls);
    try std.testing.expectEqual(3, sub.len());
    try std.testing.expect(sub.isClosed());
    try std.testing.expectError(error.HubStopped, hub.subscribe());
}

test "concurrent publishers stay within the default queue bound" {
    const Hub = EventHub(TestEvent);
    const Publisher = struct {
        fn publish(hub: *Hub) void {
            for (0..768) |_| hub.publish(.{ .data = &.{} });
        }
    };
    var hub = Hub.init(std.testing.io, std.testing.allocator);
    defer hub.deinit();
    const sub = try hub.subscribe();
    defer sub.deinit();
    const thread = try std.Thread.spawn(.{}, Publisher.publish, .{&hub});
    Publisher.publish(&hub);
    thread.join();
    try std.testing.expectEqual(1024, sub.len());
    try std.testing.expect(!sub.isClosed());
}
