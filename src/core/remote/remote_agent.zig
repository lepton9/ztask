const std = @import("std");
const task = @import("../task/task.zig");
const runnerpool = @import("../runner/runnerpool.zig");
const localrunner = @import("../runner/localrunner.zig");
const protocol = @import("protocol.zig");
const Connection = @import("Connection.zig");
const workspace = @import("workspace.zig");
const sync = @import("sync.zig");
const LogEncoder = @import("compression.zig").Encoder(protocol.MAX_JOB_LOG_DATA_SIZE);

const Queue = @import("../util/queue.zig").Queue;
const MutexQueue = @import("../util/queue.zig").MutexQueue;
const PtySession = @import("../terminal/PtySession.zig");
const LocalRunner = localrunner.LocalRunner;
const JobNode = localrunner.JobNode;
const Result = localrunner.Result;
const ExecResult = localrunner.ExecResult;
const LogQueue = localrunner.LogQueue;

const log = std.log.scoped(.agent);

const HEARTBEAT_FREQ_S = 10;
const MIN_COMPRESSED_LOG_SIZE = 256;
const REGISTRATION_TIMEOUT_MS = 10_000;

/// Settings accepted by the manager for the current connection.
const RegisteredConnection = struct {
    compression: protocol.SyncCompression,
};

const Registration = union(enum) {
    disconnected,
    /// Registration start time on the awake clock.
    pending: std.Io.Timestamp,
    registered: RegisteredConnection,
};

/// A dispatched job owned by the agent.
const JobEntry = struct {
    job: task.Job,
    node: JobNode,
    /// Owned copy of the dispatch's task id.
    task_id: []u8,
    /// Workspace the job runs in.
    workspace: sync.fs.Workspace,
    /// Set while the job waits for its workspace transfer to finish.
    awaiting_sync: bool = false,
    /// Set once the job was appended to the run queue.
    queued: bool = false,
    /// Set once the job's result was processed.
    finished: bool = false,
    /// Whether the finished job's workspace is retained until the job
    /// is released, e.g. for post-job pulls.
    retain: bool = false,
    /// The PTY terminal used for running the job, or null if none.
    terminal: ?*Terminal = null,
};

/// Bridge the runner's byte stream to the connection. Only the runner writes
/// frames here. The agent thread returns credit as the viewer consumes output.
const Terminal = struct {
    session: PtySession,
    ready: bool = false,
    job_id: u64,
    gpa: std.mem.Allocator,
    writer: *Connection.Writer,
    waiter: @import("OutboundFrameQueue.zig").CapacityWaiter,
    outstanding: std.atomic.Value(usize) = .init(0),

    comptime {
        if (protocol.TERMINAL_WINDOW > PtySession.input_capacity)
            @compileError("The terminal input window exceeds the PTY buffer");
    }

    fn writable(ctx: *anyopaque) void {
        const self: *Terminal = @ptrCast(@alignCast(ctx));
        self.session.wake();
    }

    fn send(self: *Terminal, msg: protocol.Msg) !void {
        const payload = try protocol.serialize(self.gpa, msg);
        errdefer self.gpa.free(payload);
        if (payload.len > protocol.MAX_FRAME_SIZE) return error.FrameTooLarge;
        try self.writer.send_queue.tryEnqueueOrArm(self.gpa, payload, &self.waiter);
    }

    fn output(ctx: *anyopaque, bytes: []const u8) !void {
        const self: *Terminal = @ptrCast(@alignCast(ctx));
        if (self.outstanding.load(.acquire) + bytes.len > protocol.TERMINAL_WINDOW)
            return error.Backpressure;
        // Reserve credit before enqueueing because an ack can race with send returning.
        _ = self.outstanding.fetchAdd(bytes.len, .acq_rel);
        errdefer _ = self.outstanding.fetchSub(bytes.len, .acq_rel);
        try self.send(.{ .terminal_output = .{ .job_id = self.job_id, .data = bytes } });
    }

    fn consumed(ctx: *anyopaque, n: usize) !void {
        const self: *Terminal = @ptrCast(@alignCast(ctx));
        const frame = try protocol.serialize(self.gpa, .{
            .terminal_ack = .{ .job_id = self.job_id, .bytes = @intCast(n) },
        });
        errdefer self.gpa.free(frame);
        try self.writer.enqueueOwned(frame);
    }

    fn destroy(self: *Terminal) void {
        self.writer.send_queue.disarm(&self.waiter);
        self.session.deinit();
        self.gpa.free(self.session.term);
        self.gpa.destroy(self);
    }
};

pub const RemoteAgent = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    env: ?*const std.process.Environ.Map = null,
    /// Writer for printing status messages.
    output: *std.Io.Writer,
    running: std.atomic.Value(bool) = .init(false),
    hostname: []const u8,
    /// Connection default to request. Set before connecting.
    requested_compression: protocol.SyncCompression = .none,
    /// The registration state.
    registration: Registration = .disconnected,
    /// Encoder for job logs.
    log_encoder: ?*LogEncoder = null,

    pool: runnerpool.RunnerPool,
    result_queue: std.Io.Queue(Result),
    result_buffer: []Result,
    log_queue: LogQueue,

    /// All currently loaded jobs.
    jobs: std.AutoHashMapUnmanaged(u64, *JobEntry),
    /// Queue of jobs to run.
    queue: Queue(*JobNode),
    /// Jobs currently running.
    active_runners: std.AutoHashMapUnmanaged(*JobNode, *LocalRunner),
    /// Tracked workspace transfers, keyed by job dispatch id.
    syncs: std.AutoHashMapUnmanaged(u64, *sync.Transfer),

    connection: Connection,
    /// Incoming parsed messages from the server.
    incoming_frames: MutexQueue(protocol.OwnedMsg),
    /// Worker threads pumping the connection.
    workers: ?*Connection.Workers = null,

    /// Future for an in-progress connect attempt, if any.
    connect_future: ?std.Io.Future(void) = null,
    /// Set when the in-flight connect attempt ends or the agent is stopped.
    connect_event: std.Io.Event = .unset,
    /// Guards `connect_future` and orders `connect_event` resets.
    connect_mutex: std.Io.Mutex = .init,

    /// Serializes teardown.
    stop_mutex: std.Io.Mutex = .init,
    /// Filesystem layout for sync workspaces.
    workspaces: workspace.Store,

    /// Error for exiting.
    exit_error: ?ExitError = null,

    const ExitError = error{ NameTaken, VersionMismatch };

    pub fn init(
        io: std.Io,
        gpa: std.mem.Allocator,
        name: []const u8,
        runners_n: u16,
        output: *std.Io.Writer,
        agent_data_dir: []const u8,
    ) !*RemoteAgent {
        const result_buffer = try gpa.alloc(Result, runners_n);
        errdefer gpa.free(result_buffer);

        const hostname = try gpa.dupe(u8, name);
        errdefer gpa.free(hostname);

        var pool = try runnerpool.RunnerPool.init(io, gpa, runners_n);
        errdefer pool.deinit();

        var connection = try Connection.init(io);
        errdefer connection.deinit();

        var workspaces = try workspace.Store.init(io, gpa, agent_data_dir);
        errdefer workspaces.deinit(gpa);
        // Delete stale staging directories
        workspaces.gc(io, gpa);

        const agent = try gpa.create(RemoteAgent);
        errdefer gpa.destroy(agent);
        agent.* = .{
            .io = io,
            .gpa = gpa,
            .output = output,
            .hostname = hostname,
            .pool = pool,
            .result_queue = .init(result_buffer),
            .result_buffer = result_buffer,
            .log_queue = .init(io),
            .jobs = .{},
            .queue = .{},
            .active_runners = .{},
            .syncs = .{},
            .connection = connection,
            .incoming_frames = .init(io),
            .workspaces = workspaces,
        };
        try agent.active_runners.ensureTotalCapacity(gpa, runners_n);
        return agent;
    }

    fn writeStatus(self: *RemoteAgent, comptime format: []const u8, args: anytype) void {
        self.output.print(format, args) catch |err| {
            log.warn("Failed to write runner status: {s}", .{@errorName(err)});
            return;
        };
        self.output.flush() catch |err|
            log.warn("Failed to flush runner status: {s}", .{@errorName(err)});
    }

    pub fn deinit(self: *RemoteAgent) void {
        self.running.store(false, .seq_cst);
        self.stopWorkers();
        self.jobs.deinit(self.gpa);
        // Empty: stopWorkers freed every transfer and its producer
        self.syncs.deinit(self.gpa);
        self.result_queue.close(self.io);
        self.gpa.free(self.result_buffer);
        self.log_queue.deinit(self.gpa);
        self.active_runners.deinit(self.gpa);
        self.queue.deinit(self.gpa);
        self.pool.deinit();
        self.workspaces.deinit(self.gpa);
        self.connection.deinit();
        while (self.incoming_frames.pop()) |msg| msg.deinit();
        self.incoming_frames.deinit(self.gpa);
        self.gpa.free(self.hostname);
        if (self.log_encoder) |encoder| self.gpa.destroy(encoder);
        self.gpa.destroy(self);
    }

    /// The main run loop
    pub fn run(self: *RemoteAgent) void {
        self.running.store(true, .seq_cst);
        while (self.running.load(.seq_cst)) {
            self.reapDeadWorkers();
            if (self.connection.isClosed()) {
                self.tryReconnect();
            }
            self.heartbeat() catch |err|
                log.warn("Failed to send heartbeat: {s}", .{@errorName(err)});
            self.listen() catch |err|
                log.err("Failed to handle remote message: {s}", .{@errorName(err)});
            self.expireRegistration();
            if (self.registration != .registered) continue;
            self.tryRunNext();
            self.handleLogs() catch |err|
                log.err("Failed to handle job log event: {s}", .{@errorName(err)});
            self.handleResults();
        }

        self.handleLogs() catch |err|
            log.err("Failed to handle remaining job log event: {s}", .{@errorName(err)});
        self.handleResults();
        self.stopWorkers();
    }

    /// Check if the agent has no work.
    pub fn isIdle(self: *RemoteAgent) bool {
        return self.active_runners.count() == 0 and
            self.queue.empty() and
            self.log_queue.empty() and
            self.jobs.count() == 0 and
            self.syncs.count() == 0;
    }

    /// Establish a connection to the server at the given address.
    /// Sets up workers and sends the registration message.
    pub fn connect(self: *RemoteAgent, addr: std.Io.net.IpAddress) !void {
        self.stopWorkers();
        try self.connection.connect(addr);
        errdefer self.connection.close();
        self.workers = try Connection.Workers.start(
            self.io,
            self.gpa,
            &self.connection,
            .{ .ptr = self, .push = pushFrame, .malformed = noteMalformed },
            .{ .ptr = self, .callback = workerExited },
            .{ .ptr = self, .callback = frameSent },
        );
        errdefer self.stopWorkers();
        self.registration = .{ .pending = .now(self.io, .awake) };
        try self.register();
    }

    /// Try connecting to the address, retrying until success or stopped.
    pub fn connectUntil(self: *RemoteAgent, addr: std.Io.net.IpAddress) void {
        var addr_buf: [128]u8 = undefined;
        var w: std.Io.Writer = .fixed(&addr_buf);
        addr.format(&w) catch log.warn("Failed to format IP address", .{});

        while (true) {
            if (!self.running.load(.seq_cst)) return;
            self.writeStatus("Connecting to {s}\n", .{w.buffered()});

            self.connect_mutex.lockUncancelable(self.io);
            self.connect_event.reset();

            const future = self.io.async(
                struct {
                    fn f(ra: *RemoteAgent, a: std.Io.net.IpAddress) void {
                        defer ra.connect_event.set(ra.io);
                        ra.connect(a) catch |err| {
                            if (err == error.Canceled) return;
                            log.warn("Failed to connect to remote server: {s}", .{@errorName(err)});
                        };
                    }
                }.f,
                .{ self, addr },
            );
            self.connect_future = future;
            self.connect_mutex.unlock(self.io);

            // Wait for the attempt to end or the agent to be stopped
            self.connect_event.waitUncancelable(self.io);

            self.connect_mutex.lockUncancelable(self.io);
            var claimed = self.connect_future;
            self.connect_future = null;
            const running = self.running.load(.seq_cst);
            self.connect_mutex.unlock(self.io);

            if (claimed) |*f| if (running) {
                // Event was set by the attempt
                _ = f.await(self.io);
            } else {
                // The agent was stopped
                _ = f.cancel(self.io);
                return;
            };

            if (!self.connection.isClosed()) break;

            // Connect attempt failed
            self.connect_event.reset();
            if (!self.running.load(.seq_cst)) return;
            self.connect_event.waitTimeout(self.io, .{ .duration = .{
                .raw = .fromSeconds(1),
                .clock = .awake,
            } }) catch |err| switch (err) {
                error.Canceled => return,
                error.Timeout => {},
            };
        }
    }

    /// Try connecting to the address the connection was previously established to.
    fn tryReconnect(self: *RemoteAgent) void {
        self.connect_mutex.lockUncancelable(self.io);
        const in_progress = self.connect_future != null;
        self.connect_mutex.unlock(self.io);
        if (in_progress) return;

        self.connectUntil(self.connection.conn.address);
    }

    /// Stop the agent.
    pub fn stop(self: *RemoteAgent) void {
        self.running.store(false, .seq_cst);

        // Cancel an in-flight connect attempt.
        outer: {
            self.connect_mutex.lockUncancelable(self.io);
            var future = self.connect_future orelse {
                self.connect_mutex.unlock(self.io);
                break :outer;
            };
            self.connect_future = null;
            self.connect_mutex.unlock(self.io);
            _ = future.cancel(self.io);
        }

        // Wake `connectUntil` if it's waiting on the attempt.
        self.connect_event.set(self.io);

        self.connection.shutdown();
    }

    /// Listen for incoming messages
    fn listen(self: *RemoteAgent) !void {
        while (self.incoming_frames.pop()) |msg| {
            defer msg.deinit();
            try self.handleMessage(msg.msg);
        }
    }

    /// Stop and free the connection workers, if any.
    fn stopWorkers(self: *RemoteAgent) void {
        self.stop_mutex.lockUncancelable(self.io);
        defer self.stop_mutex.unlock(self.io);
        self.stopSyncTransfers();
        if (self.workers) |workers| {
            workers.stop(&self.connection);
            self.resetJobState();
            workers.deinit(self.gpa);
            self.workers = null;
        }
        self.registration = .disconnected;
    }

    /// Stop and close the connection once a connection worker exited.
    fn reapDeadWorkers(self: *RemoteAgent) void {
        const workers = self.workers orelse return;
        if (!workers.isDead()) return;
        // Defer the teardown until the inbox is fully dispatched.
        if (!self.incoming_frames.empty()) return;
        self.stopWorkers();
        self.connection.close();
    }

    fn expireRegistration(self: *RemoteAgent) void {
        const pending = switch (self.registration) {
            .pending => |p| p,
            else => return,
        };
        const elapsed_ms = pending.untilNow(self.io, .awake).toMilliseconds();
        if (elapsed_ms < REGISTRATION_TIMEOUT_MS) return;
        log.warn("Timed out waiting for the manager to acknowledge registration", .{});
        self.abortRegistration();
    }

    fn abortRegistration(self: *RemoteAgent) void {
        self.stopWorkers();
        self.connection.close();
    }

    /// Handle the parsed message.
    fn handleMessage(self: *RemoteAgent, msg: protocol.Msg) !void {
        if (self.registration != .registered and msg != .register_ack and msg != .error_msg) {
            self.abortRegistration();
            return error.RegistrationRequired;
        }
        switch (msg) {
            .register_ack => |m| {
                if (self.registration != .pending or
                    (m.compression != .none and m.compression != self.requested_compression))
                {
                    self.abortRegistration();
                    return error.InvalidRegistrationAck;
                }
                if (m.compression == .zlib and self.log_encoder == null) {
                    self.log_encoder = self.gpa.create(LogEncoder) catch null;
                }
                self.registration = .{ .registered = .{ .compression = m.compression } };
                self.writeStatus("Connected as {s}\n", .{self.hostname});
            },
            .run_job => |m| self.queueJob(m) catch |err| switch (err) {
                error.JobRunning => log.warn(
                    "Ignoring duplicate dispatch for job {x}",
                    .{m.job_id},
                ),
                else => {
                    log.warn("Rejected remote job {x}: {s}", .{
                        m.job_id,
                        @errorName(err),
                    });
                    self.shutdownSync(m.job_id);
                    self.failDispatch(m.job_id, @errorName(err));
                },
            },
            .terminal_ready => |m| {
                const entry = self.jobs.get(m.job_id) orelse return;
                const t = entry.terminal orelse return;
                const runner = self.active_runners.get(&entry.node) orelse return;
                if (t.ready) return;
                if (m.size.rows == 0 or m.size.cols == 0) {
                    self.releaseJob(.{ .job_id = m.job_id });
                    return self.failDispatch(m.job_id, "Invalid terminal dimensions");
                }
                t.session.size = m.size;
                t.ready = true;
                self.startRunner(entry, runner);
            },
            .terminal_input => |m| {
                const t = self.activeTerminal(m.job_id) orelse return;
                t.session.write(m.data) catch {
                    self.releaseJob(.{ .job_id = m.job_id });
                    self.failDispatch(m.job_id, "Terminal input window exceeded");
                };
            },
            .terminal_resize => |m| {
                const t = self.activeTerminal(m.job_id) orelse return;
                if (m.size.rows != 0 and m.size.cols != 0) t.session.resize(m.size);
            },
            .terminal_ack => |m| {
                const t = self.activeTerminal(m.job_id) orelse return;
                if (m.bytes > 0 and m.bytes <= t.outstanding.load(.acquire)) {
                    _ = t.outstanding.fetchSub(m.bytes, .acq_rel);
                    t.session.wake();
                }
            },
            .release_job => |m| self.releaseJob(m),
            .error_msg => |m| {
                self.writeStatus(
                    "Remote server error ({s}/{d}): {s}\n",
                    .{ @tagName(m.code), @backingInt(m.code), m.message },
                );
                log.err(
                    "Remote server error ({s}/{d}): {s}",
                    .{ @tagName(m.code), @backingInt(m.code), m.message },
                );
                switch (m.code) {
                    .NameTaken => self.exit_error = ExitError.NameTaken,
                    .VersionMismatch => self.exit_error = ExitError.VersionMismatch,
                }
                if (self.exit_error != null) {
                    self.stop();
                    self.stopWorkers();
                    self.connection.close();
                }
            },
            .sync_begin => |m| self.beginSync(m),
            .manifest => |m| self.handleManifest(m),
            .file_chunk => |m| self.handleSyncChunk(m),
            .file_done => |m| self.handleSyncFileDone(m),
            .sync_end => |m| self.handleSyncEnd(m),
            .file_req => |m| self.handleFileReq(m),
            .sync_ack => {},
            else => {}, // Not relevant for agent
        }
    }

    /// Start a workspace transfer.
    fn beginSync(self: *RemoteAgent, msg: protocol.SyncBeginMsg) void {
        if (self.syncs.get(msg.job_id)) |old| {
            // Drop a stale push transfer
            const stale = old.settled and old.receiver() != null and old.sender() == null;
            if (!stale) return log.warn("Ignoring duplicate sync_begin for job {x}", .{msg.job_id});
            self.shutdownSync(msg.job_id);
        }
        const st = self.startTransfer(msg) catch |err| {
            log.warn("Rejected workspace sync for job {x}: {s}", .{
                msg.job_id,
                @errorName(err),
            });
            self.sendSyncAck(msg.job_id, false, @errorName(err));
            return;
        };
        // A dispatch that arrived first already owns this workspace tree
        if (self.jobs.contains(msg.job_id)) {
            if (st.receiver()) |r| r.workspace.disown();
        }

        self.syncs.put(self.gpa, msg.job_id, st) catch |err| {
            log.err("Failed to track workspace sync for job {x}: {s}", .{
                msg.job_id,
                @errorName(err),
            });
            self.sendSyncAck(msg.job_id, false, "out of memory");
            st.deinit(self.gpa);
            return;
        };

        // The sending role of a pull transfer runs as its own producer
        if (st.sender() != null) {
            st.spawnProducer() catch |err| {
                log.err("Failed to start the transfer worker of job {x}: {s}", .{
                    msg.job_id,
                    @errorName(err),
                });
                self.sendSyncAck(msg.job_id, false, "failed to start the transfer worker");
                self.shutdownSync(msg.job_id);
                return;
            };
        }
    }

    /// Create the transfer requested by `msg`.
    fn startTransfer(self: *RemoteAgent, msg: protocol.SyncBeginMsg) !*sync.Transfer {
        try sync.validate(msg);
        const workers = self.workers orelse return error.Closed;
        const wire_link = try sync.WireLink.init(
            self.gpa,
            &workers.outbox,
            msg.job_id,
            if (msg.direction == .pull) msg.compression else .none,
        );
        errdefer wire_link.deinit();

        const roles: sync.Transfer.Roles = switch (msg.direction) {
            .push => blk: {
                var ws = try sync.createWorkspace(
                    self.io,
                    self.gpa,
                    &self.workspaces,
                    msg.mode,
                    msg.task_id,
                    msg.job_name,
                    msg.job_id,
                );
                errdefer ws.deinit();
                break :blk .{
                    .receiver = try .init(self.io, self.gpa, ws, .{
                        .task_id = msg.task_id,
                        .job_name = msg.job_name,
                        .exclude = msg.exclude,
                    }),
                };
            },
            .pull => blk: {
                // A pull collects the outputs of the retained job.
                const entry = self.jobs.getPtr(msg.job_id) orelse {
                    log.warn("Rejected pull for job {x} without a retained job", .{msg.job_id});
                    return error.JobNotRetained;
                };
                if (!entry.*.finished or entry.*.awaiting_sync)
                    return error.JobRunning;
                if (!std.mem.eql(u8, entry.*.task_id, msg.task_id) or
                    !std.mem.eql(u8, entry.*.job.name, msg.job_name))
                {
                    log.warn("Rejected pull for job {x} with a mismatching identity", .{msg.job_id});
                    return error.WorkspaceMismatch;
                }

                if (!entry.*.retain or entry.*.workspace.lifetime !=
                    workspace.Lifetime.fromWorkspaceMode(msg.mode)) return error.WorkspaceMismatch;

                const exclude = try sync.fs.dupeListViewStr(self.gpa, msg.exclude);
                defer sync.fs.freeListViewStr(self.gpa, exclude);
                var sender = try sync.Sender.init(self.io, self.gpa, entry.*.workspace.root(), exclude);
                errdefer sender.deinit();
                if (msg.include) |include| try sender.setInclude(include);
                break :blk .{ .sender = sender };
            },
            .both => return error.UnsupportedDirection,
        };

        errdefer {
            if (roles.receiver) |receiver| {
                var owned = receiver;
                owned.deinit();
            }
            if (roles.sender) |sender| {
                var owned = sender;
                owned.deinit();
            }
        }
        return try sync.Transfer.init(self.io, self.gpa, roles, .{
            .id = msg.job_id,
            .link = wire_link.link(),
            .serve = if (msg.direction == .pull) .requests else .stream,
            .hooks = .{
                .ptr = self,
                .settle = syncSettleHook,
                .producer_done = syncProducerDoneHook,
            },
        });
    }

    /// Accept one page of the workspace manifest, then pump the transfer.
    fn handleManifest(self: *RemoteAgent, msg: protocol.ManifestMsg) void {
        const st = self.syncs.get(msg.job_id) orelse {
            log.debug("Ignoring manifest for unknown sync {x}", .{msg.job_id});
            return;
        };
        st.receive(.{ .page = .{
            .total_entries = msg.total_entries,
            .entries = msg.entries,
        } });
    }

    /// The receiving role of a tracked transfer, if it has one.
    fn transferReceiver(self: *RemoteAgent, job_id: u64) ?*sync.Receiver {
        const st = self.syncs.get(job_id) orelse return null;
        return st.receiver();
    }

    /// Write one file chunk of an in-flight transfer.
    fn handleSyncChunk(self: *RemoteAgent, msg: protocol.FileChunkMsg) void {
        const st = self.syncs.get(msg.job_id) orelse {
            log.debug("Ignoring file chunk for unknown sync {x}", .{msg.job_id});
            return;
        };
        st.receiveWireChunk(msg);
    }

    /// Complete one file of an in-flight transfer, then pump the transfer.
    fn handleSyncFileDone(self: *RemoteAgent, msg: protocol.FileDoneMsg) void {
        const st = self.syncs.get(msg.job_id) orelse {
            log.debug("Ignoring file_done for unknown sync {x}", .{msg.job_id});
            return;
        };
        st.receive(.{ .done = .{
            .path = msg.path,
            .permissions = msg.permissions,
            .hash = msg.hash,
        } });
    }

    /// Queue a manager file request for a pull transfer's producer.
    fn handleFileReq(self: *RemoteAgent, msg: protocol.FileReqMsg) void {
        const st = self.syncs.get(msg.job_id) orelse {
            log.debug("Ignoring file request for unknown sync {x}", .{msg.job_id});
            return;
        };
        st.pushRequest(msg.path) catch |err| switch (err) {
            error.Closed => {},
            error.TooManyRequests => {
                log.warn("Sync {x} exceeded the file request limit", .{msg.job_id});
                self.sendSyncAck(msg.job_id, false, "too many file requests");
                self.shutdownSync(msg.job_id);
            },
            error.OutOfMemory => {
                log.warn("Failed to queue a file request for sync {x}: {s}", .{
                    msg.job_id, @errorName(err),
                });
                self.sendSyncAck(msg.job_id, false, "out of memory");
                self.shutdownSync(msg.job_id);
            },
        };
    }

    /// Validate and commit a finished transfer, then run any job waiting on it.
    fn handleSyncEnd(self: *RemoteAgent, msg: protocol.SyncEndMsg) void {
        const st = self.syncs.get(msg.job_id) orelse {
            self.sendSyncAckClose(msg.job_id);
            return;
        };
        if (st.receiver() != null) return st.receive(.end);
        self.closeSyncLeg(msg.job_id);
    }

    /// Close the current pull leg of a retained job.
    fn closeSyncLeg(self: *RemoteAgent, job_id: u64) void {
        const kv = self.syncs.fetchRemove(job_id) orelse {
            self.sendSyncAckClose(job_id);
            return;
        };
        kv.value.shutdown(self.gpa);
        self.sendSyncAckClose(job_id);
    }

    /// Queue the positive close acknowledgment of a pull leg.
    fn sendSyncAckClose(self: *RemoteAgent, job_id: u64) void {
        self.sendSyncAck(job_id, true, null);
    }

    /// Settle a tracked transfer. Commit the receiver, release a
    /// waiting job on success and ack the manager with the outcome.
    fn settleSync(self: *RemoteAgent, job_id: u64, st: *sync.Transfer) void {
        const recv = st.receiver() orelse return;

        if (!recv.failed and recv.commit()) {
            // A job that arrived before the transfer finished is released
            if (self.jobs.get(job_id)) |entry| {
                if (entry.awaiting_sync) {
                    entry.awaiting_sync = false;
                    self.enqueueJob(entry);
                }
                self.shutdownSync(job_id);
            }
            self.sendSyncAck(job_id, true, null);
            return;
        }

        const message = recv.failureMessage();
        self.sendSyncAck(job_id, false, message);
        self.abortPendingJob(job_id);
        self.shutdownSync(job_id);
    }

    /// Report a dispatch that could not be queued to the manager.
    fn failDispatch(self: *RemoteAgent, job_id: u64, message: []const u8) void {
        const msg: protocol.JobEndMsg = .{
            .job_id = job_id,
            .timestamp = std.Io.Clock.real.now(self.io).toMilliseconds(),
            .success = false,
            .message = message,
        };
        const payload = protocol.serialize(self.gpa, .{ .job_finish = msg }) catch |err| {
            log.err("Failed to serialize dispatch failure for job {x}: {s}", .{
                job_id, @errorName(err),
            });
            return;
        };
        self.sendMessageOwned(payload);
    }

    /// Queue a sync acknowledgment for delivery.
    fn sendSyncAck(self: *RemoteAgent, job_id: u64, ok: bool, message: ?[]const u8) void {
        const msg: protocol.SyncAckMsg = .{ .job_id = job_id, .ok = ok, .message = message };
        const payload = protocol.serialize(self.gpa, .{ .sync_ack = msg }) catch |err| {
            log.err("Failed to serialize sync ack for job {x}: {s}", .{
                job_id,
                @errorName(err),
            });
            return;
        };
        self.sendMessageOwned(payload);
    }

    /// Queue a sync ack from a producer thread.
    fn ackFromProducer(self: *RemoteAgent, job_id: u64, ok: bool, message: ?[]const u8) void {
        const workers = self.workers orelse return;
        const msg: protocol.SyncAckMsg = .{
            .job_id = job_id,
            .ok = ok,
            .message = message,
        };
        const payload = protocol.serialize(self.gpa, .{ .sync_ack = msg }) catch return;
        workers.outbox.enqueueOwned(payload) catch |err| {
            self.gpa.free(payload);
            log.warn("Failed to queue sync ack for job {x}: {s}", .{
                job_id, @errorName(err),
            });
        };
    }

    /// Return the active terminal for the job with the given dispatch ID
    /// if it has one.
    fn activeTerminal(self: *RemoteAgent, id: u64) ?*Terminal {
        const entry = self.jobs.get(id) orelse return null;
        if (!self.active_runners.contains(&entry.node)) return null;
        const t = entry.terminal orelse return null;
        return if (t.ready) t else null;
    }

    /// Create a new PTY terminal for the job using the given config.
    fn createTerminal(self: *RemoteAgent, id: u64, config: protocol.TerminalConfig) !*Terminal {
        if (!PtySession.supported) return error.PtyUnsupported;
        if (config.term.len == 0 or
            config.term.len > 128 or std.mem.indexOfScalar(u8, config.term, 0) != null)
            return error.InvalidTerminal;
        const t = try self.gpa.create(Terminal);
        errdefer self.gpa.destroy(t);
        t.* = .{
            .job_id = id,
            .gpa = self.gpa,
            .writer = &self.workers.?.outbox,
            .waiter = .{ .notify = .{ .ptr = t, .callback = Terminal.writable } },
            .session = .{
                .io = self.io,
                .env = self.env,
                .term = try self.gpa.dupe(u8, config.term),
                .size = .{ .rows = 0, .cols = 0 }, // Set by terminal_ready before spawning.
                .sink = .{ .context = t, .output = Terminal.output, .consumed = Terminal.consumed },
            },
        };
        errdefer self.gpa.free(t.session.term);
        try t.session.init();
        return t;
    }

    /// Load the job and queue it once its workspace is ready.
    fn queueJob(self: *RemoteAgent, msg: protocol.RunJobMsg) !void {
        if (self.jobs.contains(msg.job_id)) return error.JobRunning;

        const recv = self.transferReceiver(msg.job_id);
        if (recv) |r| {
            // An in-flight transfer must match the dispatch plan
            if (msg.workspace == .none) return error.WorkspaceMismatch;
            const planned: workspace.Lifetime = .fromWorkspaceMode(msg.workspace);
            if (r.workspace.lifetime != planned) return error.WorkspaceMismatch;
        }

        var ws = try self.openWorkspace(msg, recv);
        errdefer ws.deinit();

        const entry = try self.gpa.create(JobEntry);
        errdefer self.gpa.destroy(entry);
        const task_id = try self.gpa.dupe(u8, msg.task_id);
        errdefer self.gpa.free(task_id);
        const job_name = try self.gpa.dupe(u8, msg.job_name);
        errdefer self.gpa.free(job_name);
        const steps = try msg.copySteps(self.gpa);
        errdefer {
            for (steps) |step| step.deinit(self.gpa);
            self.gpa.free(steps);
        }

        const terminal = if (msg.terminal) |c| try self.createTerminal(msg.job_id, c) else null;
        errdefer if (terminal) |t| t.destroy();

        entry.* = .{
            .job = .{ .name = job_name, .steps = steps },
            .node = .{ .ptr = undefined, .id = msg.job_id },
            .task_id = task_id,
            .workspace = ws,
            .retain = msg.retain,
            .terminal = terminal,
        };
        entry.node.ptr = &entry.job;
        try self.jobs.put(self.gpa, msg.job_id, entry);

        if (recv) |r| {
            if (r.failed) {
                self.removeJob(msg.job_id);
                return;
            }
            if (r.committed) {
                self.enqueueJob(entry);
                self.shutdownSync(msg.job_id);
            } else {
                entry.awaiting_sync = true;
            }
            return;
        }
        if (msg.sync) |plan| switch (plan) {
            .pull => {}, // Pull runs the job right away and collects afterwards
            .push, .both => if (msg.workspace != .none) {
                // Transfer promised but not started: wait for its receiver
                entry.awaiting_sync = true;
                return;
            },
        };
        self.enqueueJob(entry);
    }

    /// Open the job's workspace. Adopt the receiver's destination when its
    /// transfer already started, otherwise create the planned root.
    fn openWorkspace(
        self: *RemoteAgent,
        msg: protocol.RunJobMsg,
        recv: ?*sync.Receiver,
    ) !sync.fs.Workspace {
        if (recv) |r| return sync.fs.Workspace.adopt(self.io, self.gpa, &r.workspace);
        return sync.createWorkspace(
            self.io,
            self.gpa,
            &self.workspaces,
            msg.workspace,
            msg.task_id,
            msg.job_name,
            msg.job_id,
        );
    }

    /// Append a job to the run queue once.
    fn enqueueJob(self: *RemoteAgent, entry: *JobEntry) void {
        if (entry.queued) return;
        self.queue.append(self.gpa, &entry.node) catch |err| {
            log.err("Failed to queue remote job {x}: {s}", .{
                entry.node.id,
                @errorName(err),
            });
            return;
        };
        entry.queued = true;
    }

    /// Free a dispatched job and its owned fields, including its workspace.
    fn destroyJobEntry(self: *RemoteAgent, entry: *JobEntry) void {
        if (entry.terminal) |t| t.destroy();
        entry.node.deinit(self.gpa);
        entry.job.deinit(self.gpa);
        self.gpa.free(entry.task_id);
        entry.workspace.deinit();
        self.gpa.destroy(entry);
    }

    /// Remove and free a dispatched job if it exists.
    fn removeJob(self: *RemoteAgent, job_id: u64) void {
        const kv = self.jobs.fetchRemove(job_id) orelse return;
        self.destroyJobEntry(kv.value);
    }

    /// Remove a job that only existed to wait on a failed transfer.
    fn abortPendingJob(self: *RemoteAgent, job_id: u64) void {
        const entry = self.jobs.get(job_id) orelse return;
        if (!entry.awaiting_sync) return;
        self.removeJob(job_id);
    }

    /// Stop and free a tracked transfer.
    fn shutdownSync(self: *RemoteAgent, job_id: u64) void {
        const kv = self.syncs.fetchRemove(job_id) orelse return;
        kv.value.shutdown(self.gpa);
    }

    /// Stop, join and free every tracked transfer, leaving `syncs` empty.
    fn stopSyncTransfers(self: *RemoteAgent) void {
        var it = self.syncs.iterator();
        while (it.next()) |entry| entry.value_ptr.*.requestStop();
        it = self.syncs.iterator();
        while (it.next()) |entry| entry.value_ptr.*.join();
        it = self.syncs.iterator();
        while (it.next()) |entry| {
            log.info("Aborted workspace transfer {x}", .{entry.key_ptr.*});
            entry.value_ptr.*.deinit(self.gpa);
        }
        self.syncs.clearAndFree(self.gpa);
    }

    /// Drop every job tracked for the previous connection. The
    /// connection's transfers were already torn down by `stopWorkers`.
    fn resetJobState(self: *RemoteAgent) void {
        self.pool.cancelWaiter(self);
        self.queue.clear();

        // Force stop any currently running jobs
        var active_it = self.active_runners.iterator();
        while (active_it.next()) |kv| {
            log.info(
                "Cancelling job {x} of the dropped connection",
                .{kv.key_ptr.*.id},
            );
            kv.value_ptr.*.forceStop();
            self.pool.release(kv.value_ptr.*);
        }
        self.active_runners.clearRetainingCapacity();

        var jobs_it = self.jobs.iterator();
        while (jobs_it.next()) |e| self.destroyJobEntry(e.value_ptr.*);
        self.jobs.clearAndFree(self.gpa);

        // Drop queued events, results and frames
        while (self.log_queue.pop()) |event| event.deinit(self.gpa);
        while (true) {
            var pending: [4]Result = undefined;
            const n = self.result_queue.get(self.io, &pending, 0) catch break;
            if (n == 0) break;
            for (pending[0..n]) |*res| res.result.deinit(self.gpa);
        }
        while (self.incoming_frames.pop()) |msg| msg.deinit();
    }

    /// Queue a message for delivery by the writer thread.
    fn sendMessage(self: *RemoteAgent, message: []const u8) void {
        const frame = self.gpa.dupe(u8, message) catch |err| {
            log.err("Failed to allocate remote message frame: {s}", .{@errorName(err)});
            return;
        };
        self.sendMessageOwned(frame);
    }

    /// Queue an owned message for delivery by the writer thread.
    ///
    /// Takes ownership of `message`.
    fn sendMessageOwned(self: *RemoteAgent, message: []u8) void {
        const workers = self.workers orelse {
            self.gpa.free(message);
            log.warn("Failed to queue remote message: connection closed", .{});
            return;
        };
        workers.outbox.enqueueOwned(message) catch |err| {
            self.gpa.free(message);
            log.warn("Failed to queue remote message: {s}", .{@errorName(err)});
        };
    }

    /// Release a job.
    ///
    /// Stops a running job, otherwise removes it from the queue or its
    /// pending transfer.
    fn releaseJob(self: *RemoteAgent, msg: protocol.ReleaseJobMsg) void {
        self.shutdownSync(msg.job_id);
        if (self.jobs.get(msg.job_id)) |entry| {
            if (self.active_runners.fetchRemove(&entry.node)) |kv| {
                entry.retain = false; // Never collect cancelled run
                kv.value.forceStop();
                self.pool.release(kv.value);
                log.info("Cancelled remote job {x} while running", .{msg.job_id});
                self.handleResults();
            } else {
                var it = self.queue.iterator();
                while (it.next()) |node| {
                    if (@intFromPtr(node.value) != @intFromPtr(&entry.node)) continue;
                    self.queue.remove(node);
                    break;
                }
            }
            self.removeJob(msg.job_id);
        }
    }

    /// Send a register packet
    fn register(self: *RemoteAgent) !void {
        const reg = protocol.RegisterMsg{
            .version = protocol.VERSION,
            .hostname = self.hostname,
            .compression = self.requested_compression,
        };
        const payload = try protocol.serialize(self.gpa, .{ .register = reg });
        errdefer self.gpa.free(payload);
        try self.workers.?.outbox.enqueueOwned(payload);
    }

    /// Send a heartbeat packet
    fn heartbeat(self: *RemoteAgent) !void {
        if (self.registration != .registered or !self.shouldSendHeartbeat()) return;
        self.connection.setLastAccessed();
        var buf: [1]u8 = .{@backingInt(protocol.Msg.heartbeat)};
        self.sendMessage(&buf);
    }

    /// Return true if last message was long ago
    fn shouldSendHeartbeat(self: *RemoteAgent) bool {
        const now = std.Io.Timestamp.now(self.io, .real).toSeconds();
        return (now - self.connection.last_msg.load(.monotonic) > HEARTBEAT_FREQ_S);
    }

    /// Send a job_start message for a job handed to a runner.
    fn reportJobStart(self: *RemoteAgent, job_id: u64, name: []const u8) !void {
        const msg: protocol.JobStartMsg = .{
            .job_id = job_id,
            .timestamp = std.Io.Clock.real.now(self.io).toMilliseconds(),
        };
        const payload = try protocol.serialize(self.gpa, .{ .job_start = msg });
        errdefer self.gpa.free(payload);
        try self.workers.?.outbox.enqueueOwned(payload);
        self.writeStatus("{s:<12} job='{s}'\n", .{ "job_started", name });
    }

    /// Send a job_finish message for a completed job.
    fn reportJobEnd(self: *RemoteAgent, job_id: u64, result: ExecResult) void {
        const msg: protocol.JobEndMsg = .{
            .job_id = job_id,
            .timestamp = result.timestamp_ms,
            .success = result.success,
            .message = result.msg,
        };
        const payload = protocol.serialize(self.gpa, .{ .job_finish = msg }) catch |err| {
            log.err("Failed to serialize job end for job {x}: {s}", .{
                job_id, @errorName(err),
            });
            return;
        };
        self.sendMessageOwned(payload);
        if (self.jobs.get(job_id)) |entry|
            self.writeStatus(
                "{s:<12} job='{s}' success={} message={?s}\n",
                .{ "job_finished", entry.job.name, result.success, result.msg },
            )
        else
            self.writeStatus(
                "{s:<12} job='{x}' success={} message={?s}\n",
                .{ "job_finished", job_id, result.success, result.msg },
            );
    }

    /// Handle the completed job results
    fn handleResults(self: *RemoteAgent) void {
        var results: [4]Result = undefined;
        while (true) {
            const n = self.result_queue.get(self.io, &results, 0) catch return;
            if (n == 0) return;

            for (results[0..n]) |*res| {
                defer res.result.deinit(self.gpa);
                const job_id = res.node.id;
                // Release runner
                if (self.active_runners.fetchRemove(res.node)) |kv| {
                    const runner = kv.value;
                    runner.finishJob();
                    self.pool.release(runner);
                }

                // Notify the manager that the job is done
                self.reportJobEnd(job_id, res.result);

                // Free the job, keeping the workspace of a finished run
                // the manager retains.
                if (self.jobs.getPtr(job_id)) |e| blk: {
                    const entry = e.*;
                    entry.finished = true;
                    entry.queued = false;
                    if (entry.retain) break :blk;
                    // Remove if not retained
                    _ = self.jobs.remove(job_id);
                    self.destroyJobEntry(entry);
                    self.shutdownSync(job_id);
                }
            }
        }
    }

    /// Handle the job log events in the queue
    fn handleLogs(self: *RemoteAgent) !void {
        while (self.registration == .registered) {
            const event = self.log_queue.pop() orelse return;
            defer event.deinit(self.gpa);
            switch (event) {
                .job_output => |e| {
                    var remaining: []const u8 = e.data;
                    while (remaining.len != 0 and self.registration == .registered) {
                        const len = @min(remaining.len, protocol.MAX_JOB_LOG_DATA_SIZE);
                        const encoder = if (self.registration.registered.compression == .zlib and len >= MIN_COMPRESSED_LOG_SIZE)
                            self.log_encoder
                        else
                            null;
                        const log_data = LogEncoder.encode(encoder, remaining[0..len]);
                        const msg: protocol.JobLogMsg = .{
                            .job_id = e.job_id,
                            .step = e.step,
                            .data = log_data.data,
                            .uncompressed_size = log_data.uncompressed_size,
                        };
                        const payload = try protocol.serialize(self.gpa, .{ .job_log = msg });
                        self.sendMessageOwned(payload);
                        remaining = remaining[len..];
                    }
                },
                // Lifecycle events are sent elsewhere so here we ignore
                .job_started, .job_finished => {},
            }
        }
    }

    /// Try to run the next job from the queue if there is one
    fn tryRunNext(self: *RemoteAgent) void {
        if (self.queue.empty()) return;
        self.requestRunner();
    }

    /// Run the next job from queue with the provided local runner
    fn runNextJob(self: *RemoteAgent, runner: *LocalRunner) void {
        const node = self.queue.pop() orelse {
            self.pool.release(runner);
            return;
        };
        const entry = self.jobs.get(node.id) orelse {
            log.err("Dropping queued remote job {x} without a job entry", .{node.id});
            self.pool.release(runner);
            return;
        };
        self.reportJobStart(node.id, entry.job.name) catch |err| {
            self.pool.release(runner);
            self.failDispatch(node.id, @errorName(err));
            self.removeJob(node.id);
            return;
        };
        self.active_runners.putAssumeCapacity(node, runner);
        if (entry.terminal == null) self.startRunner(entry, runner);
    }

    fn startRunner(self: *RemoteAgent, entry: *JobEntry, runner: *LocalRunner) void {
        runner.runJobWithMode(
            self.gpa,
            &entry.node,
            &self.result_queue,
            &self.log_queue,
            if (entry.terminal) |t| .{ .pty = &t.session } else .piped,
            entry.workspace.root(),
            null,
        );
    }

    /// Request a runner from the pool
    fn requestRunner(self: *RemoteAgent) void {
        if (self.pool.tryAcquire()) |runner| {
            self.runNextJob(runner);
            return;
        }
        self.pool.waitForRunner(
            .{ .ptr = self, .callback = &RemoteAgent.onRunnerAvailable },
        );
    }

    /// Callback to receive a runner
    fn onRunnerAvailable(opq: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(opq));
        if (self.running.load(.seq_cst) and !self.queue.empty()) self.requestRunner();
    }
};

/// Store one parsed server message for the main loop.
fn pushFrame(
    opq: *anyopaque,
    fd: std.Io.net.Socket.Handle,
    frame: protocol.OwnedMsg,
) error{OutOfMemory}!void {
    _ = fd;
    const self: *RemoteAgent = @ptrCast(@alignCast(opq));
    self.incoming_frames.append(self.gpa, frame) catch |err| switch (err) {
        error.Full => unreachable, // This queue is unbounded.
        error.OutOfMemory => return error.OutOfMemory,
        error.Closed => return, // the queue is never closed; workers stop first
    };
}

/// Log one frame that failed to parse.
fn noteMalformed(
    opq: *anyopaque,
    fd: std.Io.net.Socket.Handle,
    err: anyerror,
) error{OutOfMemory}!void {
    _ = opq;
    _ = fd;
    log.warn("Discarding malformed remote message: {s}", .{@errorName(err)});
}

/// React to a connection worker exit by interrupting the surviving worker.
fn workerExited(opq: *anyopaque, kind: Connection.WorkerKind) void {
    _ = kind;
    const self: *RemoteAgent = @ptrCast(@alignCast(opq));
    self.connection.shutdown();
}

/// Record activity after each sent frame.
fn frameSent(opq: *anyopaque) void {
    const self: *RemoteAgent = @ptrCast(@alignCast(opq));
    self.connection.setLastAccessed();
}

fn syncSettleHook(ptr: *anyopaque, t: *sync.Transfer) void {
    const self: *RemoteAgent = @ptrCast(@alignCast(ptr));
    self.settleSync(t.id, t);
}

fn syncProducerDoneHook(ptr: *anyopaque, t: *sync.Transfer) void {
    const self: *RemoteAgent = @ptrCast(@alignCast(ptr));
    if (t.producer.reportedFailure()) |f|
        self.ackFromProducer(t.id, false, f.message);
}
