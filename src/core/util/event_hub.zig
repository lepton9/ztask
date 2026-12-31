const std = @import("std");
const queue = @import("queue.zig");
const Notify = queue.Notify;

pub fn CoalesceAction(comptime Key: type) type {
    return union(enum) {
        none,
        /// Supersedes the pending item for its key.
        replace: Key,
        /// Forgets pending item without removing it from the queue.
        invalidate: Key,
    };
}

/// `T` must provide functions:
/// - `clone(Allocator) Allocator.Error!T`
/// - `deinit(Allocator) void`
///
/// Optionally declare a self-contained `T.Filter` that has
/// a function `matches(*const Filter, *const T) bool`.
///
/// To support coalescing, declare a self-contained, auto-hashable CoalesceKey
/// and a pure `coalesceAction(*const T) CoalesceAction(CoalesceKey)`.
pub fn EventHub(comptime T: type) type {
    return struct {
        const Hub = @This();
        const supports_coalescing = @hasDecl(T, "CoalesceKey") and @hasDecl(T, "coalesceAction");
        const Key = if (supports_coalescing) T.CoalesceKey else void;
        const Action = CoalesceAction(Key);
        const Candidates = if (supports_coalescing)
            std.array_hash_map.Custom(Key, *Delivery, std.array_hash_map.AutoContext(Key), false)
        else
            void;
        const Filter = if (@hasDecl(T, "Filter")) T.Filter else struct {};

        io: std.Io,
        gpa: std.mem.Allocator,
        /// Guards registration and callback state. Released while user
        /// callbacks run.
        mutex: std.Io.Mutex = .init,
        subscribers: std.ArrayList(*Subscriber) = .empty,
        stopped: bool = false,
        totals: Stats = .{},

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

        /// Hub-local publication order. Filtering and coalescing can leave gaps.
        pub const Sequence = u64;
        pub const Delivery = struct {
            sequence: Sequence,
            event: T,
        };

        /// Last publication accepted while open, including those with no listeners.
        pub fn currentSequence(self: *Hub) Sequence {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return self.totals.published;
        }

        pub const Stats = struct {
            /// Publications while open, including those without subscribers.
            /// Also the publication sequence. Never reset during the hub lifetime.
            published: Sequence = 0,
            /// Successful enqueues across subscriptions, including replacements.
            delivered: u64 = 0,
            /// Subset of delivered that superseded a pending item without loss.
            coalesced: u64 = 0,
            /// Intentional skips, counted once per rejecting subscription.
            filtered: u64 = 0,
            dropped_oldest: u64 = 0,
            dropped_newest: u64 = 0,
            /// Events published with no active subscribers.
            no_listeners: u64 = 0,
            allocation_failures: u64 = 0,
            overflow_disconnects: u64 = 0,
            active_subscribers: usize = 0,
            peak_subscribers: usize = 0,
        };

        pub fn stats(self: *Hub) Stats {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            var snapshot = self.totals;
            snapshot.active_subscribers = self.subscribers.items.len;
            return snapshot;
        }

        pub const CloseReason = enum { unsubscribed, hub_closed, overflow };
        pub const ReceiveResult = union(enum) {
            delivery: Delivery,
            lost: u64,
            closed: CloseReason,
        };

        pub const SubscriberStats = struct {
            queue: queue.QueueStats,
            /// Included in queue.enqueued, excluded from loss_count.
            coalesced: u64 = 0,
            dropped: u64 = 0,
            allocation_failures: u64 = 0,
            /// Includes the event that caused an overflow disconnect.
            loss_count: u64 = 0,
            close_reason: ?CloseReason = null,
        };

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
            /// Copied at subscription time. Rejected events never enter the
            /// queue, notify readers or count as loss.
            filter: Filter = .{},
            /// Move a replacement to the tail with its new publication sequence.
            /// Other items, including boundaries, still follow the overflow policy.
            /// Ignored for event types without coalescing support.
            coalesce: bool = false,
        };

        /// The caller owns the handle. The hub borrows it until close.
        pub const Subscriber = struct {
            io: std.Io,
            gpa: std.mem.Allocator,
            hub: std.atomic.Value(?*Hub),
            /// Guards the backlog and delivery state.
            mutex: std.Io.Mutex = .init,
            cond: std.Io.Condition = .init,
            /// Immutable registration boundary. Only later publications are eligible.
            start_sequence: Sequence,
            backlog: queue.BoundedQueue(Delivery),
            delivery: DeliveryState = .{},
            overflow: OverflowPolicy,
            /// Immutable after registration.
            filter: Filter,
            coalesce: bool,
            /// Guarded by mutex. Values point into live, stable queue nodes.
            candidates: Candidates = if (supports_coalescing) .empty else {},
            coalesced: u64 = 0,

            /// Callback and borrowed context for future notifications.
            notify: ?Notify = null,
            /// Linked into the ready list.
            pending: bool = false,
            link: std.DoublyLinkedList.Node = .{},
            /// Removed from the subscriber list.
            detached: bool = false,

            const DeliveryState = struct {
                dropped: u64 = 0,
                allocation_failures: u64 = 0,
                observed_loss: u64 = 0,
                prefer_event: bool = false,
                close_reason: ?CloseReason = null,

                fn lossCount(self: *const DeliveryState) u64 {
                    return self.dropped + self.allocation_failures +
                        @as(u64, @intFromBool(self.close_reason == .overflow));
                }
            };

            /// Idempotently detach and wake all readers. Already queued events
            /// remain available. Waits for an active callback unless called
            /// by that callback, which must keep its context alive until return.
            pub fn close(self: *Subscriber) void {
                if (self.hub.load(.acquire)) |hub| hub.unsubscribe(self);
            }

            pub fn isClosed(self: *Subscriber) bool {
                return self.stats().close_reason != null;
            }

            /// Release once readers have finished. Never destroy the handle
            /// from its own callback. Use close there and deinit afterward.
            pub fn deinit(self: *Subscriber) void {
                self.close();
                std.debug.assert(self.hub.load(.acquire) == null);
                // A closed queue cannot wait or hit a cancellation point.
                if (supports_coalescing) self.candidates.deinit(self.gpa);
                while (self.backlog.pop()) |item| item.event.deinit(self.gpa);
                self.backlog.deinit(self.gpa);
                self.gpa.destroy(self);
            }

            /// Take ownership of the oldest queued event, if any.
            pub fn tryNext(self: *Subscriber) ?T {
                self.mutex.lock(self.io) catch return null;
                defer self.mutex.unlock(self.io);
                return (self.popDelivery() orelse return null).event;
            }

            fn popDelivery(self: *Subscriber) ?Delivery {
                if (supports_coalescing and self.coalesce) self.forgetFront();
                const item = self.backlog.pop() orelse return null;
                self.delivery.prefer_event = false;
                return item;
            }

            /// Take ownership of the next event. Returns null on cancellation
            /// or once the subscription is closed and drained. Blocking.
            pub fn next(self: *Subscriber) ?T {
                return self.nextTimeout(.none) catch null;
            }

            /// Take ownership of the next event or return error.Timeout or
            /// error.Canceled. Only a closed, drained stream returns null.
            pub fn nextTimeout(
                self: *Subscriber,
                timeout: std.Io.Timeout,
            ) std.Io.Condition.WaitTimeoutError!?T {
                return switch (try self.waitNext(timeout, false)) {
                    .delivery => |item| item.event,
                    .closed => null,
                    .lost => unreachable,
                };
            }

            pub fn len(self: *Subscriber) usize {
                return self.stats().queue.depth;
            }

            /// Available through detach until deinit. Reading stats never acknowledges loss.
            pub fn stats(self: *Subscriber) SubscriberStats {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                return .{
                    .queue = self.backlog.stats(),
                    .coalesced = self.coalesced,
                    .dropped = self.delivery.dropped,
                    .allocation_failures = self.delivery.allocation_failures,
                    .loss_count = self.delivery.lossCount(),
                    .close_reason = self.delivery.close_reason,
                };
            }

            pub fn lossCount(self: *Subscriber) u64 {
                return self.stats().loss_count;
            }

            /// Readers share one stream. Only receive methods acknowledge loss.
            /// Loss is reported before the backlog without locating the gap.
            /// The caller owns delivery.event.
            pub fn receive(self: *Subscriber) error{Canceled}!ReceiveResult {
                return self.receiveTimeout(.none) catch |err| switch (err) {
                    error.Timeout => unreachable,
                    error.Canceled => return error.Canceled,
                };
            }

            /// Null means the open stream has nothing ready.
            pub fn tryReceive(self: *Subscriber) ?ReceiveResult {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                return self.takeReady(true);
            }

            pub fn receiveTimeout(
                self: *Subscriber,
                timeout: std.Io.Timeout,
            ) std.Io.Condition.WaitTimeoutError!ReceiveResult {
                return self.waitNext(timeout, true);
            }

            fn waitNext(
                self: *Subscriber,
                timeout: std.Io.Timeout,
                comptime report_loss: bool,
            ) std.Io.Condition.WaitTimeoutError!ReceiveResult {
                const deadline = timeout.toDeadline(self.io);
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                while (true) {
                    if (self.takeReady(report_loss)) |result| return result;
                    try self.cond.waitTimeout(self.io, &self.mutex, deadline);
                }
            }

            fn takeReady(self: *Subscriber, comptime report_loss: bool) ?ReceiveResult {
                if (report_loss and !self.delivery.prefer_event) {
                    const total = self.delivery.lossCount();
                    const lost = total - self.delivery.observed_loss;
                    self.delivery.observed_loss = total;
                    if (lost != 0) {
                        self.delivery.prefer_event = !self.backlog.empty();
                        return .{ .lost = lost };
                    }
                }
                if (self.popDelivery()) |item| return .{ .delivery = item };
                if (self.delivery.close_reason) |reason| return .{ .closed = reason };
                return null;
            }

            /// Coalesced wake on delivery, loss or overflow disconnect.
            pub fn setNotify(self: *Subscriber, notify: ?Notify) void {
                const hub = self.hub.load(.acquire) orelse return;
                hub.mutex.lockUncancelable(hub.io);
                defer hub.mutex.unlock(hub.io);
                if (!self.detached) self.notify = notify;
                self.cancelPending(hub);
                hub.waitForCallback(self);
            }

            fn cancelPending(self: *Subscriber, hub: *Hub) void {
                if (self.pending) hub.ready.remove(&self.link);
                self.pending = false;
                self.releaseIfIdle(hub);
            }

            /// Under the hub mutex.
            fn releaseIfIdle(self: *Subscriber, hub: *Hub) void {
                if (!self.detached or self.pending or hub.current == self) return;
                self.notify = null;
                self.hub.store(null, .release);
            }

            fn detach(self: *Subscriber, hub: *Hub, reason: CloseReason) void {
                self.mutex.lockUncancelable(self.io);
                self.detached = true;
                self.delivery.close_reason = reason;
                self.cond.broadcast(self.io);
                self.mutex.unlock(self.io);
                if (reason == .overflow) {
                    self.schedule(hub);
                    self.releaseIfIdle(hub);
                } else self.cancelPending(hub);
            }

            fn allocationFailed(self: *Subscriber, hub: *Hub) void {
                hub.totals.allocation_failures += 1;
                self.delivery.allocation_failures += 1;
                self.cond.broadcast(self.io);
                self.schedule(hub);
            }

            fn forgetFront(self: *Subscriber) void {
                const front = self.backlog.front() orelse return;
                const action = front.event.coalesceAction();
                if (action != .replace) return;
                const index = self.candidates.getIndex(action.replace) orelse return;
                if (self.candidates.values()[index] == front) self.candidates.swapRemoveAt(index);
            }

            const Outcome = enum { retained, transferred, disconnect };

            /// Called under the hub mutex. Only the last subscriber may take
            /// the original event.
            fn deliver(self: *Subscriber, hub: *Hub, event: T, last: bool) Outcome {
                var discarded: ?Delivery = null;
                defer if (discarded) |old| old.event.deinit(self.gpa);
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);

                const action: Action = if (supports_coalescing and self.coalesce)
                    event.coalesceAction()
                else
                    .none;

                if (supports_coalescing and action == .invalidate)
                    _ = self.candidates.swapRemove(action.invalidate);
                const slot = if (supports_coalescing and action == .replace)
                    self.candidates.get(action.replace)
                else
                    null;

                if (slot == null and self.overflow != .drop_oldest and self.backlog.isFull()) {
                    if (self.overflow == .disconnect) return .disconnect;
                    hub.totals.dropped_newest += 1;
                    self.delivery.dropped += 1;
                    self.cond.broadcast(self.io);
                    self.schedule(hub);
                    return .retained;
                }

                // If every slot is indexed, evicting the oldest frees an entry.
                if (supports_coalescing and action == .replace and slot == null and
                    (self.candidates.count() < self.backlog.len() or !self.backlog.isFull()))
                {
                    self.candidates.ensureUnusedCapacity(self.gpa, 1) catch {
                        self.allocationFailed(hub);
                        return .retained;
                    };
                }

                const copy = if (last) event else event.clone(self.gpa) catch |err| switch (err) {
                    error.OutOfMemory => {
                        self.allocationFailed(hub);
                        return .retained;
                    },
                };
                const item: Delivery = .{ .sequence = hub.totals.published, .event = copy };
                if (slot) |existing| {
                    discarded = self.backlog.replaceAndMoveToBack(existing, item);
                    self.coalesced += 1;
                    hub.totals.coalesced += 1;
                } else {
                    // A full queue reuses the front node and cannot fail.
                    if (supports_coalescing and self.coalesce and self.backlog.isFull())
                        self.forgetFront();
                    discarded = self.backlog.append(self.gpa, item, .replace_oldest) catch |err| switch (err) {
                        error.Full => unreachable,
                        error.OutOfMemory => {
                            if (!last) discarded = item;
                            self.allocationFailed(hub);
                            return .retained;
                        },
                    };
                    if (supports_coalescing and action == .replace)
                        self.candidates.putAssumeCapacityNoClobber(action.replace, self.backlog.back().?);
                }
                hub.totals.delivered += 1;
                if (slot == null and discarded != null) {
                    hub.totals.dropped_oldest += 1;
                    self.delivery.dropped += 1;
                    self.cond.broadcast(self.io);
                } else self.cond.signal(self.io);
                self.schedule(hub);
                return if (last) .transferred else .retained;
            }

            fn schedule(self: *Subscriber, hub: *Hub) void {
                if (self.notify == null or self.pending) return;
                hub.ready.append(&self.link);
                self.pending = true;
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
            while (self.subscribers.pop()) |subscriber| subscriber.detach(self, .hub_closed);
            // Only detached overflow subscribers can still have pending wakes.
            while (self.ready.first) |node| {
                const sub: *Subscriber = @fieldParentPtr("link", node);
                sub.cancelPending(self);
            }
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
                .io = self.io,
                .gpa = self.gpa,
                .hub = .init(self),
                .start_sequence = self.totals.published,
                .backlog = .init(options.capacity),
                .overflow = options.overflow,
                .filter = options.filter,
                .coalesce = supports_coalescing and options.coalesce,
            };
            try self.subscribers.append(self.gpa, subscriber);
            self.totals.peak_subscribers = @max(self.totals.peak_subscribers, self.subscribers.items.len);
            return subscriber;
        }

        /// Equivalent to subscriber.close(). Ownership stays with the caller.
        pub fn unsubscribe(self: *@This(), subscriber: *Subscriber) void {
            const owner = subscriber.hub.load(.acquire) orelse return;
            std.debug.assert(owner == self);
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (subscriber.detached) {
                subscriber.cancelPending(self);
            } else for (self.subscribers.items, 0..) |item, i| {
                if (item == subscriber) {
                    _ = self.subscribers.swapRemove(i);
                    subscriber.detach(self, .unsubscribed);
                    break;
                }
            }
            self.waitForCallback(subscriber);
        }

        /// Publish an owned event. Concurrent and nested publishes may return
        /// before their callbacks run. One publisher runs callbacks serially.
        pub fn publish(self: *@This(), event: T) void {
            self.mutex.lockUncancelable(self.io);

            if (!self.stopped) {
                self.totals.published += 1;
                if (self.subscribers.items.len == 0) self.totals.no_listeners += 1;
            }
            var transferred = false;
            var i: usize = 0;
            while (i < self.subscribers.items.len) {
                const sub = self.subscribers.items[i];

                if (@hasDecl(T, "Filter") and !sub.filter.matches(&event)) {
                    // A filtered boundary still separates two lifecycles.
                    if (supports_coalescing and sub.coalesce) {
                        const action = event.coalesceAction();
                        if (action == .invalidate) {
                            sub.mutex.lockUncancelable(self.io);
                            _ = sub.candidates.swapRemove(action.invalidate);
                            sub.mutex.unlock(self.io);
                        }
                    }
                    self.totals.filtered += 1;
                    i += 1;
                    continue;
                }

                switch (sub.deliver(self, event, i + 1 == self.subscribers.items.len)) {
                    .retained => i += 1,
                    .transferred => {
                        transferred = true;
                        break;
                    },
                    .disconnect => {
                        self.totals.overflow_disconnects += 1;
                        _ = self.subscribers.swapRemove(i);
                        sub.detach(self, .overflow);
                    },
                }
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
                sub.pending = false;
                const notify = sub.notify.?;
                self.current = sub;
                self.mutex.unlock(self.io);
                notify.callback(notify.ptr);
                self.mutex.lockUncancelable(self.io);
                self.current = null;
                sub.releaseIfIdle(self);
                self.completed +%= 1;
                self.callback_done.broadcast(self.io);
            }
        }
    };
}

const TestEvent = struct {
    pub const Filter = struct {
        skip_empty: bool = false,
        pub fn matches(self: *const Filter, event: *const TestEvent) bool {
            return !self.skip_empty or event.data.len != 0;
        }
    };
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
    try std.testing.expectEqual(.hub_closed, (try sub.receive()).closed);
    try std.testing.expectEqual(1, sub.stats().queue.consumed);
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
        if (sub.cond.state.load(.acquire).waiters != 0) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    } else return error.ReaderDidNotBlock;
    sub.close();
}

test "closing a subscriber twice preserves the first close reason" {
    var hub = EventHub(TestEvent).init(std.testing.io, std.testing.allocator);
    defer hub.deinit();
    const sub = try hub.subscribe();
    sub.close();
    hub.close();
    try std.testing.expectEqual(.unsubscribed, sub.stats().close_reason.?);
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

test "nested publications coalesce wakes and disabling a pending callback preserves events" {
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
    try std.testing.expectEqual(2, ctx.calls);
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
    try std.testing.expectEqual(512, sub.tryReceive().?.lost);
    for (513..1537) |expected| {
        const item = sub.tryReceive().?.delivery;
        defer item.event.deinit(std.testing.allocator);
        try std.testing.expectEqual(expected, item.sequence);
    }
    try std.testing.expect(!sub.isClosed());
}

test "overflow schedules a wake even when no delivery wake is pending" {
    const Hub = EventHub(TestEvent);
    const Context = struct {
        sub: *Hub.Subscriber,
        calls: usize = 0,

        fn wake(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (self.sub.isClosed()) self.calls += 1;
        }
    };
    var hub = Hub.init(std.testing.io, std.testing.allocator);
    defer hub.deinit();
    const sub = try hub.subscribeWithOptions(.{ .capacity = 1, .overflow = .disconnect });
    defer sub.deinit();
    var ctx = Context{ .sub = sub };
    sub.setNotify(.{ .ptr = &ctx, .callback = Context.wake });
    hub.publish(.{ .data = &.{} });
    hub.publish(.{ .data = &.{} });
    try std.testing.expectEqual(1, ctx.calls);
    try std.testing.expect(sub.hub.load(.acquire) == null);
}

test "registration and filtering preserve global publication order without reporting loss" {
    const gpa = std.testing.allocator;
    var hub = EventHub(TestEvent).init(std.testing.io, gpa);
    defer hub.deinit();
    try std.testing.expectEqual(0, hub.currentSequence());
    hub.publish(.{ .data = &.{} });
    const all = try hub.subscribe();
    defer all.deinit();
    try std.testing.expectEqual(1, all.start_sequence);
    hub.publish(.{ .data = &.{} });
    const filtered = try hub.subscribeWithOptions(.{ .filter = .{ .skip_empty = true } });
    defer filtered.deinit();
    try std.testing.expectEqual(2, filtered.start_sequence);
    hub.publish(.{ .data = &.{} });
    hub.publish(.{ .data = try gpa.dupe(u8, "shared") });
    hub.close();
    hub.publish(.{ .data = &.{} });
    try std.testing.expectEqual(4, hub.currentSequence());
    for (2..5) |expected| {
        const item = (try all.receive()).delivery;
        defer item.event.deinit(gpa);
        try std.testing.expectEqual(expected, item.sequence);
    }
    const item = filtered.tryReceive().?.delivery;
    defer item.event.deinit(gpa);
    try std.testing.expectEqual(4, item.sequence);
    try std.testing.expectEqualStrings("shared", item.event.data);
    try std.testing.expectEqual(0, filtered.lossCount());
}

const ReplaceableEvent = struct {
    data: []u8,
    boundary: bool = false,

    pub const CoalesceKey = u8;
    pub const Filter = struct {
        skip_boundaries: bool = false,

        pub fn matches(self: *const Filter, event: *const ReplaceableEvent) bool {
            return !self.skip_boundaries or !event.boundary;
        }
    };

    pub fn coalesceAction(self: *const ReplaceableEvent) CoalesceAction(CoalesceKey) {
        return if (self.boundary) .{ .invalidate = 1 } else .{ .replace = 1 };
    }

    pub fn clone(self: ReplaceableEvent, gpa: std.mem.Allocator) !ReplaceableEvent {
        return .{ .data = try gpa.dupe(u8, self.data), .boundary = self.boundary };
    }

    pub fn deinit(self: ReplaceableEvent, gpa: std.mem.Allocator) void {
        gpa.free(self.data);
    }
};

test "filtered and rejected boundaries invalidate without deleting the pending event" {
    const gpa = std.testing.allocator;
    var hub = EventHub(ReplaceableEvent).init(std.testing.io, gpa);
    defer hub.deinit();
    const filtered = try hub.subscribeWithOptions(.{ .coalesce = true, .filter = .{ .skip_boundaries = true } });
    defer filtered.deinit();
    const full = try hub.subscribeWithOptions(.{ .capacity = 1, .coalesce = true, .overflow = .drop_newest });
    defer full.deinit();
    hub.publish(.{ .data = try gpa.dupe(u8, "before") });
    hub.publish(.{ .data = try gpa.dupe(u8, "boundary"), .boundary = true });
    hub.publish(.{ .data = try gpa.dupe(u8, "after") });
    hub.publish(.{ .data = try gpa.dupe(u8, "latest") });
    try std.testing.expectEqual(1, hub.stats().filtered);
    try std.testing.expectEqual(1, filtered.stats().coalesced);
    try std.testing.expectEqual(0, filtered.lossCount());
    for ([_][]const u8{ "before", "latest" }) |expected| {
        const ev = filtered.tryNext().?;
        defer ev.deinit(gpa);
        try std.testing.expectEqualStrings(expected, ev.data);
    }
    try std.testing.expectEqual(3, full.lossCount());
    try std.testing.expectEqual(0, full.stats().coalesced);
    const kept = full.tryNext().?;
    defer kept.deinit(gpa);
    try std.testing.expectEqualStrings("before", kept.data);
}
