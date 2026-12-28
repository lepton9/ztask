const std = @import("std");
const localrunner = @import("../runner/localrunner.zig");
const TerminalAttachment = @import("TerminalAttachment.zig");
const Terminal = @import("../terminal/Terminal.zig");
const protocol = @import("protocol.zig");
const compression = @import("compression.zig");
const sync = @import("sync.zig");
pub const ArtifactWorkspace = sync.fs.Workspace;
const data = @import("../storage/data.zig");
const artifacts = @import("../artifacts.zig");
const paths = @import("../util/paths.zig");

const task = @import("../task/task.zig");
const RemoteRunSpec = task.RemoteRunSpec;
const SyncSpec = task.SyncSpec;
const SyncMode = task.SyncMode;
const SyncDirection = task.SyncDirection;
const Connection = @import("Connection.zig");
const Queue = @import("../util/queue.zig").Queue;
const MutexQueue = @import("../util/queue.zig").MutexQueue;
const Notify = @import("../util/queue.zig").Notify;
const ResultError = localrunner.ResultError;
const ExecResult = localrunner.ExecResult;
const Allocator = std.mem.Allocator;

const log = std.log.scoped(.remote_manager);

pub const DEFAULT_ADDR = "127.0.0.1";
pub const DEFAULT_PORT = 5555;

const InboundFrame = union(enum) {
    accepted: Connection.ConnInfo,
    /// A parsed message from an agent socket.
    frame: struct {
        socket_handle: std.Io.net.Socket.Handle,
        /// Owns the backing frame of the message.
        parsed: protocol.OwnedMsg,
    },
    /// A frame failed to parse.
    malformed: struct {
        socket_handle: std.Io.net.Socket.Handle,
        err: anyerror,
    },
};

/// Incoming-frame sink of the agent workers: stamp frames with the
/// agent socket and queue them for the manager loop.
fn pushIncoming(
    opq: *anyopaque,
    fd: std.Io.net.Socket.Handle,
    parsed: protocol.OwnedMsg,
) error{OutOfMemory}!void {
    const self: *RemoteManager = @ptrCast(@alignCast(opq));
    self.incoming_frames.append(self.gpa, .{ .frame = .{
        .socket_handle = fd,
        .parsed = parsed,
    } }) catch |err| {
        parsed.deinit();
        if (err == error.Closed) return;
        return error.OutOfMemory;
    };
}

/// Queue a malformed-frame notice for the manager loop.
fn noteMalformedIncoming(
    opq: *anyopaque,
    fd: std.Io.net.Socket.Handle,
    err: anyerror,
) error{OutOfMemory}!void {
    const self: *RemoteManager = @ptrCast(@alignCast(opq));
    self.incoming_frames.append(self.gpa, .{ .malformed = .{
        .socket_handle = fd,
        .err = err,
    } }) catch |append_err| {
        if (append_err == error.Closed) return;
        return error.OutOfMemory;
    };
}

/// Wake the manager loop when a connection worker exited.
fn workerExited(opq: *anyopaque, kind: Connection.WorkerKind) void {
    _ = kind;
    RemoteManager.notify(opq);
}

pub const ArtifactPull = struct {
    specs: []const task.ArtifactSpec,
    store: []const u8,

    fn dupe(self: ArtifactPull, gpa: Allocator) error{OutOfMemory}!ArtifactPull {
        const store = try gpa.dupe(u8, self.store);
        errdefer gpa.free(store);
        const specs = try gpa.alloc(task.ArtifactSpec, self.specs.len);
        var filled: usize = 0;
        errdefer {
            for (specs[0..filled]) |spec| spec.deinit(gpa);
            gpa.free(specs);
        }
        for (self.specs, specs) |spec, *copy| {
            copy.* = try spec.dupe(gpa);
            filled += 1;
        }
        return .{ .specs = specs, .store = store };
    }

    fn deinit(self: ArtifactPull, gpa: Allocator) void {
        task.freeArtifactSpecs(gpa, self.specs);
        gpa.free(self.store);
    }
};

/// A queued remote job dispatch.
pub const DispatchRequest = struct {
    /// Globally unique dispatch id, used as the protocol job id.
    dispatch_id: u64,
    /// Owned copy of the task id.
    task_id: []u8,
    /// Owned copy of the job name.
    job_name: []u8,
    /// Owned copy of the agent matching spec.
    agent: RemoteRunSpec,
    /// Run the job in foreground.
    attached: bool = false,
    /// Serialized `run_job` message.
    run_job_payload: ?[]u8 = null,
    /// Socket handle of the connected remote agent the job was
    /// dispatched over. Set once the entry enters `dispatched_jobs`.
    agent_fd: ?std.Io.net.Socket.Handle = null,
    /// Absolute time after which a dispatch with no matching runner fails.
    deadline_ms: ?i64 = null,
    /// Owned copy of the sync inputs.
    sync: ?SyncSpec = null,
    /// Owned collection inputs and, after commit, the downloaded tree.
    artifact_pull: ?ArtifactPull = null,
    /// Workspace of the downloaded artifact.
    artifact_workspace: ?sync.fs.Workspace = null,
    /// The terminal outcome of the remote job run.
    job_success: bool = false,
    /// Queued post-job phases in execution order.
    post_job: [2]PostJobPhase = .{ .none, .none },
    /// Number of queued post-job phases.
    post_job_len: u2 = 0,
    /// Index of the currently executing phase.
    post_job_next: u2 = 0,
    /// Whether the close acknowledgment of a settled leg is pending.
    awaiting_close: bool = false,
    /// Awake-clock time the close wait started at.
    close_started_ms: i64 = 0,
    /// Whether the job result event was already emitted.
    result_emitted: bool = false,

    const PostJobPhase = enum { none, workspace_pull, artifacts };

    /// Queue `phase` to be executed after the queued phases.
    fn pushPhase(self: *DispatchRequest, phase: PostJobPhase) void {
        std.debug.assert(self.post_job_len < self.post_job.len);
        self.post_job[self.post_job_len] = phase;
        self.post_job_len += 1;
    }

    /// The phase currently executing, or `.none`.
    fn currentPhase(self: *const DispatchRequest) PostJobPhase {
        if (self.post_job_next == 0 or self.post_job_next > self.post_job_len) return .none;
        return self.post_job[self.post_job_next - 1];
    }

    /// Start the next queued phase, consuming it. `.none` once every
    /// phase finished.
    fn nextPhase(self: *DispatchRequest) PostJobPhase {
        if (self.post_job_next >= self.post_job_len) return .none;
        defer self.post_job_next += 1;
        return self.post_job[self.post_job_next];
    }

    const RETRY_TIMEOUT_MS = 5 * std.time.ms_per_s;

    pub fn deinit(self: DispatchRequest, gpa: std.mem.Allocator) void {
        gpa.free(self.task_id);
        gpa.free(self.job_name);
        gpa.free(self.agent.name);
        if (self.agent.addr) |addr| gpa.free(addr);
        if (self.run_job_payload) |payload| gpa.free(payload);
        if (self.sync) |s| s.deinit(gpa);
        if (self.artifact_pull) |pull| pull.deinit(gpa);
        if (self.artifact_workspace) |workspace| {
            var owned = workspace;
            owned.deinit();
        }
    }

    /// Whether the job was dispatched over the agent socket `fd`.
    fn sentOver(self: *const DispatchRequest, fd: std.Io.net.Socket.Handle) bool {
        const agent_fd = self.agent_fd orelse return false;
        return agent_fd == fd;
    }
};

/// Fail a workspace transfer once no frame was queued for this long.
const SYNC_STALL_TIMEOUT_MS: i64 = 60 * std.time.ms_per_s;
/// Resolve a post-job leg whose close acknowledgment is pending this long.
const CLOSE_ACK_TIMEOUT_MS: i64 = 15 * std.time.ms_per_s;
/// Min interval between throttled sync progress.
const SYNC_PROGRESS_INTERVAL_MS: i64 = 500;

fn syncSettleHook(ptr: *anyopaque, t: *sync.Transfer) void {
    const self: *RemoteManager = @ptrCast(@alignCast(ptr));
    self.settlePull(t.id, t);
}

/// Wake the manager loop when a producer thread finished.
fn syncProducerDoneHook(ptr: *anyopaque, t: *sync.Transfer) void {
    _ = t;
    const self: *RemoteManager = @ptrCast(@alignCast(ptr));
    self.wake();
}

/// Kind of a tracked transfer leg.
pub const LegKind = enum { workspace, artifacts };

/// Metadata of a tracked transfer.
const SyncLabel = struct {
    gpa: std.mem.Allocator,
    manager: *RemoteManager,
    /// The agent connection the transfer's link borrows.
    agent_fd: std.Io.net.Socket.Handle,
    task_id: []u8,
    mode: SyncMode,
    direction: SyncDirection,
    compression: protocol.SyncCompression,
    /// Kind of the leg the label belongs to.
    leg: LegKind,

    fn free(ptr: *anyopaque) void {
        const self: *SyncLabel = @ptrCast(@alignCast(ptr));
        self.gpa.free(self.task_id);
        self.gpa.destroy(self);
    }
};

/// The sync label of a tracked transfer.
inline fn syncLabel(st: *const sync.Transfer) *SyncLabel {
    return @ptrCast(@alignCast(st.state.?));
}

/// Emit the throttled progress of a transfer.
fn syncProgressHook(ptr: *anyopaque, t: *sync.Transfer, p: sync.Transfer.Progress) void {
    const label: *SyncLabel = @ptrCast(@alignCast(ptr));
    label.manager.emitSyncEvent(
        label.task_id,
        t.id,
        label.mode,
        label.direction,
        label.leg,
        .progress,
        p.files,
        p.bytes,
        p.files_total,
        p.bytes_total,
        p.elapsed_ms,
    );
}

pub const RemoteCommand = union(enum) {
    dispatch: DispatchRequest,
    cancel: struct { job_id: u64 },
};

pub const EventSink = struct {
    ptr: *anyopaque,
    emit: *const fn (ptr: *anyopaque, event: RemoteEvent) void,
};

/// Lifecycle phase of a workspace transfer.
pub const SyncPhase = enum { started, progress, finished, failed };

pub const RemoteEvent = union(enum) {
    agent_changed,
    job_started: struct {
        /// Owned copy of the task id the job belongs to.
        task_id: []u8,
        dispatch_id: u64,
        timestamp_ms: i64,
    },
    job_output: struct {
        /// Owned copy of the task id the job belongs to.
        task_id: []u8,
        dispatch_id: u64,
        step: u32,
        /// Owned log data.
        data: []u8,
    },
    job_finished: struct {
        /// Owned copy of the task id the job belongs to.
        task_id: []u8,
        dispatch_id: u64,
        /// Whether all steps matched their expected exit codes.
        success: bool,
        timestamp_ms: i64,
        /// Owned result.
        result: ExecResult,
    },
    post_job_finished: struct {
        /// Owned copy of the task id the job belongs to.
        task_id: []u8,
        dispatch_id: u64,
        /// Command result used to select artifact policies.
        success: bool,
        workspace: ?ArtifactWorkspace,
    },
    sync_progress: struct {
        /// Owned copy of the task id the job belongs to.
        task_id: []u8,
        dispatch_id: u64,
        /// Workspace mode of the transfer.
        mode: SyncMode,
        /// Direction of the transfer.
        direction: SyncDirection,
        leg: LegKind,
        /// Lifecycle stage of the transfer.
        phase: SyncPhase,
        /// Files transferred so far.
        files_done: usize,
        /// File payload bytes transferred so far.
        bytes_done: u64,
        /// Totals of the planned transfer if known.
        files_total: ?usize = null,
        bytes_total: ?u64 = null,
        /// Elapsed time since the transfer started.
        duration_ms: i64,
    },

    pub fn deinit(event: RemoteEvent, gpa: std.mem.Allocator) void {
        switch (event) {
            .agent_changed => {},
            .job_started => |e| gpa.free(e.task_id),
            .job_output => |e| {
                gpa.free(e.task_id);
                gpa.free(e.data);
            },
            .job_finished => |e| {
                gpa.free(e.task_id);
                var result = e.result;
                result.deinit(gpa);
            },
            .post_job_finished => |e| {
                gpa.free(e.task_id);
                if (e.workspace) |workspace| {
                    var owned = workspace;
                    owned.deinit();
                }
            },
            .sync_progress => |e| gpa.free(e.task_id),
        }
    }
};

pub const AgentHandle = struct {
    name: ?[]const u8 = null,
    compression: protocol.SyncCompression = .none,
    connection: Connection,
    /// The reader and writer workers of the connection.
    workers: *Connection.Workers,
    last_heartbeat: i64,

    /// The socket handle of the agent connection.
    fn fd(self: *const AgentHandle) std.Io.net.Socket.Handle {
        return self.connection.conn.stream.socket.handle;
    }

    /// Free the agent connection.
    ///
    /// Every transfer borrowing this connection must already be detached.
    fn deinit(self: *AgentHandle, gpa: std.mem.Allocator) void {
        self.workers.stop(&self.connection);
        self.workers.deinit(gpa);
        self.connection.close();
        if (self.name) |name| gpa.free(name);
        self.connection.deinit();
    }
};

pub const RemoteManager = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    server: ?std.Io.net.Server = null,

    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    work_pending: std.atomic.Value(bool) = .init(false),
    running: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    /// Cancelable worker thread accepting incoming agent connections.
    accept_future: ?std.Io.Future(void) = null,

    /// Connected remote agents.
    agents: std.AutoHashMapUnmanaged(std.Io.net.Socket.Handle, AgentHandle),
    incoming_frames: MutexQueue(InboundFrame),
    commands: MutexQueue(RemoteCommand),
    event_sink: ?EventSink = null,
    agent_count: std.atomic.Value(usize) = .init(0),

    endpoint: ?Terminal = null,
    terminal: ?TerminalAttachment = null,
    /// Published under mutex only while blocked in terminal.wait.
    waiting_terminal: ?Terminal = null,
    /// Is a terminal for running a job active and in the foreground.
    terminal_active: std.atomic.Value(bool) = .init(false),

    /// Source of globally unique dispatch ids.
    next_dispatch_id: std.atomic.Value(u64) = .init(1),

    /// Queue of requests ready to be dispatched.
    dispatch_queue: Queue(DispatchRequest) = .{},
    /// Currently dispatched job requests waiting to be finished.
    /// Keyed by job dispatch id.
    dispatched_jobs: std.AutoHashMapUnmanaged(u64, DispatchRequest) = .empty,
    /// In-flight workspace transfers, keyed by job dispatch id.
    syncs: std.AutoHashMapUnmanaged(u64, *sync.Transfer) = .empty,

    pub fn init(io: std.Io, gpa: std.mem.Allocator) !*RemoteManager {
        const manager = try gpa.create(RemoteManager);
        manager.* = .{
            .io = io,
            .gpa = gpa,
            .agents = .{},
            .incoming_frames = .init(io),
            .commands = .init(io),
        };
        manager.incoming_frames.setNotify(.{ .ptr = manager, .callback = notify });
        manager.commands.setNotify(.{ .ptr = manager, .callback = notify });
        return manager;
    }

    pub fn deinit(self: *RemoteManager) void {
        self.stop();
        while (self.dispatch_queue.pop()) |req| req.deinit(self.gpa);
        self.dispatch_queue.deinit(self.gpa);
        var dispatched_it = self.dispatched_jobs.valueIterator();
        while (dispatched_it.next()) |req| req.deinit(self.gpa);
        self.dispatched_jobs.deinit(self.gpa);

        // Stop the producers before releasing their sessions
        var stop_it = self.syncs.iterator();
        while (stop_it.next()) |entry| entry.value_ptr.*.requestStop();
        var sync_it = self.syncs.iterator();
        while (sync_it.next()) |entry| {
            const st = entry.value_ptr.*;
            st.join();
            st.deinit(self.gpa);
        }
        self.syncs.deinit(self.gpa);

        var it = self.agents.valueIterator();
        while (it.next()) |a| a.deinit(self.gpa);
        self.agents.deinit(self.gpa);
        while (self.incoming_frames.pop()) |item| switch (item) {
            .accepted => |conn| conn.stream.close(self.io),
            .frame => |frame| frame.parsed.deinit(),
            .malformed => {},
        };
        self.incoming_frames.deinit(self.gpa);
        while (self.commands.pop()) |command| switch (command) {
            .dispatch => |req| req.deinit(self.gpa),
            .cancel => {},
        };
        self.commands.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    /// Start server and receive connections from remote agents
    pub fn start(self: *RemoteManager, addr: std.Io.net.IpAddress) !void {
        if (self.thread != null) return;
        if (self.event_sink == null) return error.EventSinkNotSet;
        errdefer self.stop();
        self.server = try addr.listen(self.io, .{ .reuse_address = true });
        self.running.store(true, .seq_cst);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        self.accept_future = try self.io.concurrent(acceptLoop, .{self});
    }

    /// Stop the server
    pub fn stop(self: *RemoteManager) void {
        self.running.store(false, .seq_cst);
        if (self.thread) |thread| {
            self.wake();
            thread.join();
            self.thread = null;
        }
        self.teardown();
    }

    /// Release the accept worker, listener and agent connections.
    fn teardown(self: *RemoteManager) void {
        if (self.accept_future) |*future| {
            future.cancel(self.io);
            self.accept_future = null;
        }
        if (self.server) |*server| {
            server.deinit(self.io);
            self.server = null;
        }
        var it = self.agents.valueIterator();
        while (it.next()) |agent| agent.connection.shutdown();
    }

    pub fn setEventSink(self: *RemoteManager, sink: ?EventSink) void {
        self.event_sink = sink;
    }

    fn emitEvent(self: *RemoteManager, event: RemoteEvent) !void {
        const sink = self.event_sink orelse {
            event.deinit(self.gpa);
            return error.EventSinkNotSet;
        };
        sink.emit(sink.ptr, event);
    }

    fn notify(opq: *anyopaque) void {
        const self: *RemoteManager = @ptrCast(@alignCast(opq));
        self.mutex.lockUncancelable(self.io);
        self.work_pending.store(true, .seq_cst);
        if (self.waiting_terminal) |endpoint| endpoint.wake() else self.cond.signal(self.io);
        self.mutex.unlock(self.io);
    }

    /// Wake the manager loop to process commands, frames and dispatches.
    pub fn wake(self: *RemoteManager) void {
        notify(self);
    }

    fn run(self: *RemoteManager) void {
        defer if (self.terminal) |t| self.closeTerminal(t.job_id);
        while (self.running.load(.seq_cst)) {
            self.drainCommands() catch |err|
                log.err("Failed to process remote commands: {s}", .{@errorName(err)});
            self.drainAgentInbox() catch |err|
                log.err("Failed to process remote agent messages: {s}", .{@errorName(err)});
            self.reapDeadAgents() catch |err|
                log.err("Failed to remove dead remote agents: {s}", .{@errorName(err)});
            self.reapStalledSyncs();
            self.reapClosingJobs();
            self.dispatchJobs() catch |err|
                log.err("Failed to dispatch remote jobs: {s}", .{@errorName(err)});
            self.sweepSyncs();
            self.pumpTerminal();

            self.waitForWork() catch |err| {
                const t = if (self.terminal) |*t| t else continue;
                const req = self.dispatched_jobs.get(t.job_id) orelse continue;
                const agent = self.agents.getPtr(req.agent_fd.?) orelse continue;
                self.failTerminal(agent, t.job_id, err);
            };
        }

        // One final pass so commands queued are still processed and delivered
        self.drainCommands() catch |err|
            log.err("Failed to process remote commands: {s}", .{@errorName(err)});
        self.drainAgentInbox() catch |err|
            log.err("Failed to process remote agent messages: {s}", .{@errorName(err)});
    }

    /// Main loop for the accept worker.
    fn acceptLoop(self: *RemoteManager) void {
        var server = self.server orelse return;
        while (self.running.load(.seq_cst)) {
            const stream = server.accept(self.io) catch |err| switch (err) {
                error.Canceled => break,
                else => {
                    log.warn(
                        "Remote manager failed to accept connection: {s}",
                        .{@errorName(err)},
                    );
                    break;
                },
            };
            self.incoming_frames.append(self.gpa, .{ .accepted = .{
                .stream = stream,
                .address = stream.socket.address,
            } }) catch |err| {
                log.err(
                    "Failed to queue accepted remote connection: {s}",
                    .{@errorName(err)},
                );
                stream.close(self.io);
                break;
            };
        }
    }

    /// Get the address the manager server is running on
    pub fn getAddress(self: *RemoteManager) ?std.Io.net.IpAddress {
        if (self.server) |server| {
            return server.socket.address;
        }
        return null;
    }

    /// Queue a remote job dispatch.
    ///
    /// Returns the unique dispatch id to route agent replies
    /// back to the scheduler.
    ///
    /// `error.Closed` means the manager is stopping; the dispatch was
    /// dropped and the id will never produce job events.
    pub fn pushDispatch(
        self: *RemoteManager,
        task_id: []const u8,
        job_name: []const u8,
        agent: RemoteRunSpec,
        steps: []const task.Step,
        sync_spec: ?SyncSpec,
        artifact_pull: ?ArtifactPull,
    ) !u64 {
        return self.pushDispatchWithMode(task_id, job_name, agent, steps, sync_spec, artifact_pull, false);
    }

    pub fn pushDispatchWithMode(
        self: *RemoteManager,
        task_id: []const u8,
        job_name: []const u8,
        agent: RemoteRunSpec,
        steps: []const task.Step,
        sync_spec: ?SyncSpec,
        artifact_pull: ?ArtifactPull,
        attached: bool,
    ) !u64 {
        if (attached and self.endpoint == null) return error.TerminalUnavailable;
        const dispatch_id = self.next_dispatch_id.fetchAdd(1, .monotonic);

        const sync_s: ?SyncSpec = if (sync_spec) |s| blk: {
            if (s.mode == .none) break :blk null;
            break :blk try s.dupe(self.gpa);
        } else null;
        errdefer if (sync_s) |*s| s.deinit(self.gpa);

        const pull = if (artifact_pull) |inputs| try inputs.dupe(self.gpa) else null;
        errdefer if (pull) |inputs| inputs.deinit(self.gpa);

        const retain = pull != null or (sync_s != null and sync_s.?.pullsWorkspace());

        const run_job_payload = try protocol.serialize(self.gpa, .{ .run_job = .{
            .job_id = dispatch_id,
            .task_id = task_id,
            .job_name = job_name,
            .workspace = if (sync_s) |s| s.mode else .none,
            .sync = if (sync_s) |s| s.direction else null,
            .retain = retain,
            .terminal = if (attached) .{ .term = self.endpoint.?.term } else null,
            .steps = .fromSlice(steps),
        } });
        errdefer self.gpa.free(run_job_payload);
        if (run_job_payload.len > protocol.MAX_FRAME_SIZE) return error.FrameTooLarge;

        const task_id_copy = try self.gpa.dupe(u8, task_id);
        errdefer self.gpa.free(task_id_copy);
        const job_name_copy = try self.gpa.dupe(u8, job_name);
        errdefer self.gpa.free(job_name_copy);
        const agent_name = try self.gpa.dupe(u8, agent.name);
        errdefer self.gpa.free(agent_name);
        const agent_addr: ?[]u8 = if (agent.addr) |addr|
            try self.gpa.dupe(u8, addr)
        else
            null;
        errdefer if (agent_addr) |addr| self.gpa.free(addr);

        // `error.Closed` means the manager is stopping; the scheduler's
        // dispatch handler fails the job on any error, so it propagates.
        try self.commands.append(self.gpa, .{ .dispatch = .{
            .dispatch_id = dispatch_id,
            .task_id = task_id_copy,
            .job_name = job_name_copy,
            .agent = .{ .name = agent_name, .addr = agent_addr },
            .run_job_payload = run_job_payload,
            .attached = attached,
            .sync = sync_s,
            .artifact_pull = pull,
        } });
        return dispatch_id;
    }

    fn drainCommands(self: *RemoteManager) !void {
        while (self.commands.pop()) |command| switch (command) {
            .dispatch => |request| self.dispatch_queue.append(self.gpa, request) catch |err| {
                request.deinit(self.gpa);
                return err;
            },
            .cancel => |request| try self.cancelJobNow(request.job_id),
        };
    }

    /// Remove agents whose reader or writer worker exited.
    fn reapDeadAgents(self: *RemoteManager) !void {
        while (true) {
            var dead_fd: ?std.Io.net.Socket.Handle = null;
            var it = self.agents.iterator();
            dead_fd = blk: while (it.next()) |entry| {
                if (entry.value_ptr.workers.isDead())
                    break :blk entry.key_ptr.*;
            } else null;
            const fd = dead_fd orelse return;
            self.removeAgentByFd(fd);
        }
    }

    /// Process messages parsed by the blocking per-agent reader workers.
    fn drainAgentInbox(self: *RemoteManager) !void {
        var batch: usize = 0;
        while (self.incoming_frames.pop()) |item| switch (item) {
            .accepted => |conn| try self.newAgent(conn),
            .frame => |frame| {
                defer frame.parsed.deinit();
                const agent = self.agents.getPtr(frame.socket_handle) orelse {
                    continue;
                };
                try self.handleMessage(agent, frame.parsed.msg);

                // Keep keyboard input responsive under continuous output.
                batch += 1;
                if (self.terminal != null and batch >= 32) {
                    batch = 0;
                    self.pumpTerminal();
                    try self.drainCommands();
                }
            },
            .malformed => |frame| {
                if (!self.agents.contains(frame.socket_handle)) continue;
                log.warn(
                    "Discarding remote agent with malformed message: {s}",
                    .{@errorName(frame.err)},
                );
                self.removeAgentByFd(frame.socket_handle);
            },
        };
    }

    /// Send an error message to an agent and disconnect it.
    fn rejectAgent(
        self: *RemoteManager,
        agent: *AgentHandle,
        code: protocol.ErrorCode,
        message: []const u8,
    ) void {
        const err_msg: protocol.ErrorMsg = .{ .code = code, .message = message };
        const payload = protocol.serialize(self.gpa, .{ .error_msg = err_msg }) catch |err| {
            log.debug(
                "Failed to serialize agent rejection message: {s}",
                .{@errorName(err)},
            );
            self.removeAgentByFd(agent.fd());
            return;
        };
        agent.workers.outbox.enqueueOwned(payload) catch |err| {
            self.gpa.free(payload);
            log.debug(
                "Failed to queue agent rejection message: {s}",
                .{@errorName(err)},
            );
            self.removeAgentByFd(agent.fd());
            return;
        };
        agent.workers.outbox.finish();
    }

    /// Allocate a `job_finished` remote event.
    fn makeJobFinishedEvent(
        self: *RemoteManager,
        task_id: []const u8,
        dispatch_id: u64,
        success: bool,
        err: ?ResultError,
        message: ?[]const u8,
        timestamp_ms: i64,
    ) !RemoteEvent {
        const owned_task_id = try self.gpa.dupe(u8, task_id);
        errdefer self.gpa.free(owned_task_id);
        var msg: ?[]u8 = null;
        if (message) |msg_src| msg = try self.gpa.dupe(u8, msg_src);
        errdefer if (msg) |m| self.gpa.free(m);
        return .{ .job_finished = .{
            .task_id = owned_task_id,
            .dispatch_id = dispatch_id,
            .success = success,
            .timestamp_ms = timestamp_ms,
            .result = .{
                .success = success,
                .err = err,
                .runner = .remote,
                .msg = msg,
            },
        } };
    }

    fn closeTerminal(self: *RemoteManager, id: u64) void {
        const t = if (self.terminal) |*t| t else return;
        if (t.job_id != id) return;
        t.deinit(self.gpa);
        self.terminal = null;
        self.terminal_active.store(false, .release);
    }

    /// Fail the job and close its terminal.
    fn failTerminal(self: *RemoteManager, agent: *AgentHandle, id: u64, err: anyerror) void {
        self.closeTerminal(id);
        const kv = self.dispatched_jobs.fetchRemove(id) orelse return;
        const req = kv.value;
        defer req.deinit(self.gpa);
        self.sendReleaseJob(agent, id);
        const event = self.makeJobFinishedEvent(
            req.task_id,
            id,
            false,
            error.TerminalFailed,
            @errorName(err),
            std.Io.Timestamp.now(self.io, .real).toMilliseconds(),
        ) catch return;
        self.emitEvent(event) catch {};
    }

    fn pumpTerminal(self: *RemoteManager) void {
        const t = if (self.terminal) |*t| t else return;
        const req = self.dispatched_jobs.getPtr(t.job_id) orelse
            return self.closeTerminal(t.job_id);
        const agent = self.agents.getPtr(req.agent_fd.?) orelse
            return self.closeTerminal(t.job_id);
        t.pump(&agent.workers.outbox) catch |err|
            return self.failTerminal(agent, t.job_id, err);

        // Close the terminal only after the last output has drained.
        if (t.buffer.len == 0) {
            const msg = t.finish orelse return;
            t.finish = null;
            defer if (msg.message) |m| self.gpa.free(m);
            self.handleJobFinish(agent, msg) catch |err|
                log.err("Failed to finish attached job: {s}", .{@errorName(err)});
        }
    }

    /// Return the terminal for the job if it has one.
    fn terminalFor(self: *RemoteManager, agent: *AgentHandle, id: u64) ?*TerminalAttachment {
        const t = if (self.terminal) |*t| t else return null;
        if (t.job_id != id) return null;
        const req = self.dispatched_jobs.getPtr(id) orelse return null;
        return if (req.sentOver(agent.fd())) t else null;
    }

    /// Handle a parsed message sent to the manager.
    fn handleMessage(
        self: *RemoteManager,
        agent: *AgentHandle,
        msg: protocol.Msg,
    ) !void {
        switch (msg) {
            .register => |m| try self.handleAgentRegister(agent, m),
            .heartbeat => agent.last_heartbeat = std.Io.Timestamp.now(self.io, .real).toSeconds(),
            .job_start => |m| {
                const req = self.dispatched_jobs.getPtr(m.job_id) orelse return;
                if (!req.sentOver(agent.fd()) or
                    req.run_job_payload != null or req.result_emitted) return;

                if (req.attached) {
                    if (self.terminal) |t| {
                        if (t.job_id == m.job_id) return;
                        return self.failTerminal(agent, m.job_id, error.TerminalBusy);
                    }
                    self.terminal = TerminalAttachment.init(
                        self.gpa,
                        m.job_id,
                        &agent.workers.outbox,
                        self.endpoint orelse return self.failTerminal(
                            agent,
                            m.job_id,
                            error.TerminalUnavailable,
                        ),
                    ) catch |err| return self.failTerminal(agent, m.job_id, err);
                    self.terminal_active.store(true, .release);
                }

                const task_id = try self.gpa.dupe(u8, req.task_id);
                try self.emitEvent(.{ .job_started = .{
                    .task_id = task_id,
                    .dispatch_id = m.job_id,
                    .timestamp_ms = m.timestamp,
                } });
            },
            .terminal_output => |m| {
                const t = self.terminalFor(agent, m.job_id) orelse return;
                t.display(&agent.workers.outbox, m.data) catch |err|
                    self.failTerminal(agent, m.job_id, err);
            },
            .terminal_ack => |m| {
                const t = self.terminalFor(agent, m.job_id) orelse return;
                if (m.bytes <= t.outstanding) t.outstanding -= m.bytes;
            },
            .job_log => |m| try self.handleJobLog(agent, m),
            .job_finish => |m| try self.handleJobFinish(agent, m),
            .sync_ack => |m| self.handleSyncAck(agent, m),
            .file_req => |m| self.handleFileReq(agent, m),
            .manifest => |m| self.handleSyncManifest(agent, m),
            .file_chunk => |m| self.handleSyncChunk(agent, m),
            .file_done => |m| self.handleSyncFileDone(agent, m),
            .sync_begin, .sync_end => {
                log.debug("Ignoring sync message '{s}'", .{
                    @tagName(std.meta.activeTag(msg)),
                });
            },
            else => {},
        }
    }

    fn handleAgentRegister(self: *RemoteManager, agent: *AgentHandle, msg: protocol.RegisterMsg) !void {
        if (agent.name != null) return;
        if (msg.version != protocol.VERSION) {
            self.rejectAgent(agent, .VersionMismatch, "Protocol version mismatch");
            return;
        }
        if (self.isNameTaken(agent, msg.hostname)) {
            self.rejectAgent(agent, .NameTaken, "Agent name already taken");
            return;
        }
        {
            const name = try self.gpa.dupe(u8, msg.hostname);
            errdefer self.gpa.free(name);
            const ack = try protocol.serialize(self.gpa, .{
                .register_ack = .{ .compression = msg.compression },
            });
            errdefer self.gpa.free(ack);
            try self.sendMessageOwned(agent, ack);
            agent.compression = msg.compression;
            agent.name = name;
        }
        try self.emitEvent(.agent_changed);
    }

    fn handleJobLog(self: *RemoteManager, agent: *AgentHandle, msg: protocol.JobLogMsg) !void {
        const req = self.dispatched_jobs.getPtr(msg.job_id) orelse return;
        if (!req.sentOver(agent.fd()) or req.attached) return;

        const event: RemoteEvent = blk: {
            const log_data = self.decodeJobLog(
                agent.compression,
                msg,
            ) catch |err| switch (err) {
                error.InvalidCompressedPayload => {
                    log.warn(
                        "Discarding remote agent with invalid compressed log for job {x}",
                        .{msg.job_id},
                    );
                    self.removeAgentByFd(agent.fd());
                    return;
                },
                error.OutOfMemory => return err,
            };
            errdefer self.gpa.free(log_data);
            break :blk .{ .job_output = .{
                .task_id = try self.gpa.dupe(u8, req.task_id),
                .dispatch_id = msg.job_id,
                .step = msg.step,
                .data = log_data,
            } };
        };
        try self.emitEvent(event);
    }

    fn decodeJobLog(
        self: *RemoteManager,
        codec: protocol.SyncCompression,
        msg: protocol.JobLogMsg,
    ) error{ InvalidCompressedPayload, OutOfMemory }![]u8 {
        const size = msg.uncompressed_size;
        if (size == 0) return self.gpa.dupe(u8, msg.data); // Uncompressed

        if (codec != .zlib or size > protocol.MAX_JOB_LOG_DATA_SIZE or
            msg.data.len >= size) return error.InvalidCompressedPayload;

        const buffer = try self.gpa.alloc(u8, size);
        errdefer self.gpa.free(buffer);
        _ = try compression.decode(msg.data, buffer, size);
        return buffer;
    }

    fn handleJobFinish(
        self: *RemoteManager,
        agent: *AgentHandle,
        msg: protocol.JobEndMsg,
    ) !void {
        const req = self.dispatched_jobs.getPtr(msg.job_id) orelse return;
        if (!req.sentOver(agent.fd())) {
            log.warn("Ignoring job_finish for job {x} from a different agent", .{msg.job_id});
            return;
        }

        if (req.run_job_payload != null) {
            log.warn(
                "Ignoring job_finish for job {x} before the run was dispatched",
                .{msg.job_id},
            );
            return self.failSyncedDispatchErr(
                msg.job_id,
                "job finished before the run was dispatched",
                null,
            );
        }

        // Ignore duplicate job finish results
        if (req.result_emitted) {
            log.debug("Ignoring duplicate job_finish for job {x}", .{msg.job_id});
            return;
        }
        if (self.terminalFor(agent, msg.job_id)) |t| {
            if (t.finish != null) return;
            if (t.buffer.len != 0) {
                var saved = msg;
                if (msg.message) |m| saved.message = self.gpa.dupe(u8, m) catch |err|
                    return self.failTerminal(agent, msg.job_id, err);
                t.finish = saved;
                return;
            }
        }
        self.closeTerminal(msg.job_id);
        req.result_emitted = true;
        req.job_success = msg.success;

        errdefer if (self.dispatched_jobs.fetchRemove(msg.job_id)) |kv| {
            var dropped = kv.value;
            self.dropDispatchEntry(&dropped);
        };
        const spec = req.sync;

        const event = try self.makeJobFinishedEvent(
            req.task_id,
            req.dispatch_id,
            msg.success,
            null,
            msg.message,
            msg.timestamp,
        );
        try self.emitEvent(event);

        // The workspace pull runs for successful jobs whose sync
        // collects the workspace back. A failed run is never pulled.
        const sync_pull: bool =
            msg.success and spec != null and spec.?.pullsWorkspace();

        if (sync_pull) req.pushPhase(.workspace_pull);

        if (req.artifact_pull) |pull| for (pull.specs) |artifact| {
            if (!artifacts.isActive(artifact, msg.success)) continue;
            req.pushPhase(.artifacts);
            break;
        };
        self.advancePostJob(agent, msg.job_id);
    }

    fn advancePostJob(self: *RemoteManager, agent: *AgentHandle, job_id: u64) void {
        const req = self.dispatched_jobs.getPtr(job_id) orelse return;
        switch (req.nextPhase()) {
            .workspace_pull => self.startSyncPull(agent, job_id),
            .artifacts => self.startArtifactPull(agent, job_id),
            .none => self.finishPostJob(agent, job_id),
        }
    }

    /// Complete a push workspace transfer. Send `run_job` after an
    /// affirmative ack or fail the dispatch.
    fn handleSyncAck(
        self: *RemoteManager,
        agent: *AgentHandle,
        msg: protocol.SyncAckMsg,
    ) void {
        const entry = self.dispatched_jobs.getPtr(msg.job_id) orelse return;
        if (!entry.sentOver(agent.fd())) {
            log.warn("Ignoring sync ack for job {x} from a different agent", .{msg.job_id});
            return;
        }
        if (entry.awaiting_close) {
            // Only the positive close acknowledgment advances the phases
            if (!msg.ok) return;
            entry.awaiting_close = false;
            return self.advancePostJob(agent, msg.job_id);
        }
        if (!self.syncs.contains(msg.job_id)) return;
        if (!msg.ok) return self.failSyncedDispatch(
            msg.job_id,
            msg.message orelse "workspace transfer rejected",
        );
        const taken = self.takeSync(msg.job_id) orelse return;
        defer taken.deinit(self.gpa);
        self.emitSyncTerminal(taken, .finished);
        self.sendRunJob(agent, msg.job_id);
    }

    /// Queue an agent file request for its transfer's producer.
    fn handleFileReq(
        self: *RemoteManager,
        agent: *AgentHandle,
        msg: protocol.FileReqMsg,
    ) void {
        const st = self.syncs.get(msg.job_id) orelse return;
        const entry = self.dispatched_jobs.getPtr(msg.job_id) orelse return;
        if (!entry.sentOver(agent.fd())) return;
        st.pushRequest(msg.path) catch |err| switch (err) {
            error.Closed => {}, // the transfer is being torn down
            error.TooManyRequests => self.failSyncedDispatchErr(
                msg.job_id,
                "peer exceeded the file request limit",
                error.TooManyRequests,
            ),
            error.OutOfMemory => self.failSyncedDispatchErr(
                msg.job_id,
                "failed to queue the file request",
                error.OutOfMemory,
            ),
        };
    }

    /// Accept one page of a pull transfer's manifest, then pump it.
    fn handleSyncManifest(
        self: *RemoteManager,
        agent: *AgentHandle,
        msg: protocol.ManifestMsg,
    ) void {
        const st = self.syncs.get(msg.job_id) orelse {
            log.debug("Ignoring manifest for unknown sync {x}", .{msg.job_id});
            return;
        };
        if (st.receiver() == null) {
            log.debug("Ignoring manifest for transfer {x} without a receiver", .{msg.job_id});
            return;
        }
        const entry = self.dispatched_jobs.getPtr(msg.job_id) orelse return;
        if (!entry.sentOver(agent.fd())) return;
        st.receive(.{ .page = .{
            .total_entries = msg.total_entries,
            .entries = msg.entries,
        } });
    }

    /// Write one file chunk of a pull transfer into its destination.
    fn handleSyncChunk(
        self: *RemoteManager,
        agent: *AgentHandle,
        msg: protocol.FileChunkMsg,
    ) void {
        const st = self.syncs.get(msg.job_id) orelse {
            log.debug("Ignoring file chunk for unknown sync {x}", .{msg.job_id});
            return;
        };
        if (st.receiver() == null) {
            log.debug("Ignoring file chunk for transfer {x} without a receiver", .{msg.job_id});
            return;
        }
        const entry = self.dispatched_jobs.getPtr(msg.job_id) orelse return;
        if (!entry.sentOver(agent.fd())) return;
        st.receiveWireChunk(msg);
    }

    /// Complete one file of a pull transfer, then pump it.
    fn handleSyncFileDone(
        self: *RemoteManager,
        agent: *AgentHandle,
        msg: protocol.FileDoneMsg,
    ) void {
        const st = self.syncs.get(msg.job_id) orelse {
            log.debug("Ignoring file_done for unknown sync {x}", .{msg.job_id});
            return;
        };
        if (st.receiver() == null) {
            log.debug("Ignoring file_done for transfer {x} without a receiver", .{msg.job_id});
            return;
        }
        const entry = self.dispatched_jobs.getPtr(msg.job_id) orelse return;
        if (!entry.sentOver(agent.fd())) return;
        st.receive(.{ .done = .{
            .path = msg.path,
            .permissions = msg.permissions,
            .hash = msg.hash,
        } });
    }

    /// Settle a post-job pull leg. Commit the receiver, report the
    /// outcome, then close the leg.
    fn settlePull(self: *RemoteManager, job_id: u64, st: *sync.Transfer) void {
        const kv = self.syncs.fetchRemove(job_id) orelse return;
        std.debug.assert(kv.value == st);

        defer st.deinit(self.gpa);
        const recv = st.receiver() orelse return;
        const ok = recv.commit();

        const entry = self.dispatched_jobs.getPtr(job_id) orelse {
            self.emitSyncTerminal(st, if (ok) .finished else .failed);
            return;
        };
        const downloaded = st.state != null and syncLabel(st).leg == .artifacts;
        const kept = if (ok and downloaded and recv.files != 0)
            self.keepArtifactDownload(entry, recv)
        else
            true;

        self.emitSyncTerminal(st, if (ok and kept) .finished else .failed);
        self.closePull(entry);
    }

    fn keepArtifactDownload(self: *RemoteManager, entry: *DispatchRequest, recv: *sync.Receiver) bool {
        entry.artifact_workspace = sync.fs.Workspace.adopt(
            self.io,
            self.gpa,
            &recv.workspace,
        ) catch |err| {
            log.warn("Failed to hand off artifact download for job '{s}': {s}", .{
                entry.job_name,
                @errorName(err),
            });
            return false;
        };
        return true;
    }

    fn closePull(self: *RemoteManager, entry: *DispatchRequest) void {
        const fd = entry.agent_fd orelse return;
        const agent = self.agents.getPtr(fd) orelse return;
        entry.awaiting_close = true;
        entry.close_started_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        self.sendSyncEnd(agent, entry.dispatch_id);
    }

    /// Tell the agent a pull transfer is done and its sender can stop.
    fn sendSyncEnd(self: *RemoteManager, agent: *AgentHandle, job_id: u64) void {
        const payload = protocol.serialize(self.gpa, .{
            .sync_end = .{ .job_id = job_id },
        }) catch return;
        self.sendMessageOwned(agent, payload) catch self.gpa.free(payload);
    }

    /// Tell the agent to release a job, unloading it from memory. If the
    /// job is running or has an active sync, it is cancelled.
    fn sendReleaseJob(self: *RemoteManager, agent: *AgentHandle, job_id: u64) void {
        const payload = protocol.serialize(self.gpa, .{
            .release_job = .{ .job_id = job_id },
        }) catch return;
        self.sendMessageOwned(agent, payload) catch self.gpa.free(payload);
    }

    /// Find if a connected and registered agent exists with the name
    fn isNameTaken(
        self: *RemoteManager,
        agent: *AgentHandle,
        name: []const u8,
    ) bool {
        var it = self.agents.valueIterator();
        while (it.next()) |a| {
            if (@intFromPtr(a) == @intFromPtr(agent)) continue;
            if (a.connection.isClosed()) continue;
            if (std.mem.eql(u8, a.name orelse continue, name))
                return true;
        }
        return false;
    }

    /// Process the dispatch requests currently in the queue.
    fn dispatchJobs(self: *RemoteManager) !void {
        const now_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();

        const queued_count = self.dispatch_queue.len();
        for (0..queued_count) |_| {
            var req = self.dispatch_queue.pop() orelse unreachable;
            const agent = self.findAgent(req.agent);

            if (agent) |a| {
                // Check if there are in-flight workspace transfers for the agent
                if ((req.sync != null and self.agentBusySync(a)) or
                    self.hasArtifactWorkspaceConflict(a, &req))
                {
                    // Wait for the transfer to be completed before dispatching
                    req.deadline_ms = null;
                    self.dispatch_queue.append(self.gpa, req) catch |err| {
                        req.deinit(self.gpa);
                        return err;
                    };
                } else try self.dispatchJob(a, req);
                continue;
            }

            const deadline_ms = req.deadline_ms orelse blk: {
                const deadline = now_ms + DispatchRequest.RETRY_TIMEOUT_MS;
                req.deadline_ms = deadline;
                break :blk deadline;
            };
            if (now_ms < deadline_ms) {
                self.dispatch_queue.append(self.gpa, req) catch |err| {
                    req.deinit(self.gpa);
                    return err;
                };
                continue;
            }

            // Failed to dispatch in time
            defer req.deinit(self.gpa);
            log.warn("No remote runner for job '{s}' within timeout", .{req.job_name});
            const event = try self.makeJobFinishedEvent(
                req.task_id,
                req.dispatch_id,
                false,
                error.NoRunnerFound,
                "No matching remote runner found",
                std.Io.Timestamp.now(self.io, .real).toMilliseconds(),
            );
            try self.emitEvent(event);
        }
    }

    fn waitForWork(self: *RemoteManager) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.running.load(.seq_cst) and !self.work_pending.swap(false, .seq_cst)) {
            const wait_ms = self.waitTimeoutMs();

            // Publish the terminal before unlocking so wake() can interrupt the poll.
            if (self.terminal) |*t| {
                const poll_ms: i32 = if (wait_ms) |ms|
                    @intCast(@min(ms, std.math.maxInt(i32)))
                else
                    -1;
                self.waiting_terminal = t.terminal;
                self.mutex.unlock(self.io);
                defer {
                    self.mutex.lockUncancelable(self.io);
                    self.waiting_terminal = null;
                }
                return t.wait(poll_ms);
            }

            const timeout: std.Io.Timeout = if (wait_ms) |ms| .{ .duration = .{
                .raw = .fromMilliseconds(ms),
                .clock = .awake,
            } } else .none;
            self.cond.waitTimeout(self.io, &self.mutex, timeout) catch return;
        }
    }

    /// Milliseconds until the next deadline, or null to wait indefinitely.
    fn waitTimeoutMs(self: *RemoteManager) ?i64 {
        const deadline_ms = self.nextDeadlineMs() orelse return null;
        const now_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        return @max(0, deadline_ms - now_ms);
    }

    /// Find the earliest pending deadline, or null when nothing
    /// expires.
    fn nextDeadlineMs(self: *RemoteManager) ?i64 {
        var min = struct {
            time: ?i64 = null,
            fn set(s: *@This(), t: i64) void {
                s.time = if (s.time) |v| @min(v, t) else t;
            }
        }{};
        // Check dispatch requests
        var it = self.dispatch_queue.iterator();
        while (it.next()) |node| {
            const deadline = node.value.deadline_ms orelse continue;
            min.set(deadline);
        }
        // Check in-flight transfers
        var sync_it = self.syncs.iterator();
        while (sync_it.next()) |entry| {
            const st = entry.value_ptr.*;
            const stall_at = st.lastActivityMs() + SYNC_STALL_TIMEOUT_MS;
            min.set(stall_at);
        }
        // Check pending leg-close acknowledgments
        var job_it = self.dispatched_jobs.iterator();
        while (job_it.next()) |entry| {
            if (!entry.value_ptr.awaiting_close) continue;
            min.set(entry.value_ptr.close_started_ms + CLOSE_ACK_TIMEOUT_MS);
        }
        return min.time;
    }

    /// Process a single dispatch request. Takes ownership of `req`.
    fn dispatchJob(
        self: *RemoteManager,
        agent: *AgentHandle,
        req: DispatchRequest,
    ) !void {
        var dispatched = req;
        dispatched.agent_fd = agent.fd();
        self.dispatched_jobs.put(self.gpa, dispatched.dispatch_id, dispatched) catch |err| {
            dispatched.deinit(self.gpa);
            return err;
        };
        // Sync the workspace before dispatching. A pull-only spec runs
        // the job right away.
        if (dispatched.sync) |s| if (s.direction == .push or s.direction == .both) {
            return self.startSyncPush(agent, dispatched.dispatch_id);
        };
        self.sendRunJob(agent, dispatched.dispatch_id);
    }

    /// Send the queued `run_job` payload of a dispatched job.
    fn sendRunJob(self: *RemoteManager, agent: *AgentHandle, job_id: u64) void {
        const entry = self.dispatched_jobs.getPtr(job_id) orelse return;
        // Take ownership of the payload
        const payload = entry.run_job_payload orelse return;
        entry.run_job_payload = null;
        self.sendMessageOwned(agent, payload) catch |err| {
            self.gpa.free(payload);
            self.failRunJobSend(job_id, err);
        };
    }

    /// Fail a dispatched job whose `run_job` message could not be sent.
    fn failRunJobSend(self: *RemoteManager, job_id: u64, err: anyerror) void {
        const kv = self.dispatched_jobs.fetchRemove(job_id) orelse return;
        var failed = kv.value;
        defer failed.deinit(self.gpa);
        const frame_too_large = err == error.FrameTooLarge;
        const event = self.makeJobFinishedEvent(
            failed.task_id,
            failed.dispatch_id,
            false,
            if (frame_too_large) error.MessageTooLarge else error.RunnerNotConnected,
            if (frame_too_large)
                "Remote job message exceeds the frame limit"
            else
                "Failed to send job to remote runner",
            std.Io.Timestamp.now(self.io, .real).toMilliseconds(),
        ) catch return;
        self.emitEvent(event) catch {};
    }

    /// Create and track the workspace transfer of a dispatched job.
    fn trackSyncTransfer(
        self: *RemoteManager,
        agent: *AgentHandle,
        entry: *const DispatchRequest,
        direction: SyncDirection,
    ) !*sync.Transfer {
        // `.both` should run as a separate `.push` and `.pull` syncs
        std.debug.assert(direction != .both);

        const spec = entry.sync orelse return error.NoSyncSpec;
        const roles = try self.workspaceRoles(entry, direction);
        const serve: sync.Transfer.Serve = if (spec.mode == .persistent) .requests else .stream;
        return self.trackTransfer(agent, entry, .workspace, direction, spec.mode, roles, serve, spec.compression orelse agent.compression);
    }

    /// Create and track a transfer leg of a dispatch.
    fn trackTransfer(
        self: *RemoteManager,
        agent: *AgentHandle,
        entry: *const DispatchRequest,
        leg: LegKind,
        direction: SyncDirection,
        mode: SyncMode,
        roles_in: sync.Transfer.Roles,
        serve: sync.Transfer.Serve,
        codec: protocol.SyncCompression,
    ) !*sync.Transfer {
        std.debug.assert(direction != .both);
        const job_id = entry.dispatch_id;
        var roles = roles_in;
        var consumed = false;
        errdefer {
            if (!consumed) {
                if (roles.receiver) |*r| r.deinit();
                if (roles.sender) |*s| s.deinit();
            }
        }

        if (self.syncs.contains(job_id)) return error.SyncAlreadyActive;

        const st = blk: {
            const wire_link = try sync.WireLink.init(
                self.gpa,
                &agent.workers.outbox,
                job_id,
                if (roles.sender != null) codec else .none,
            );
            errdefer wire_link.deinit();

            const label = try self.gpa.create(SyncLabel);
            errdefer self.gpa.destroy(label);
            label.* = .{
                .gpa = self.gpa,
                .manager = self,
                .task_id = try self.gpa.dupe(u8, entry.task_id),
                .mode = mode,
                .direction = direction,
                .compression = codec,
                .leg = leg,
                .agent_fd = agent.fd(),
            };
            errdefer self.gpa.free(label.task_id);

            const st = try sync.Transfer.init(
                self.io,
                self.gpa,
                roles,
                .{
                    .id = job_id,
                    .link = wire_link.link(),
                    .serve = serve,
                    .progress_interval_ms = SYNC_PROGRESS_INTERVAL_MS,
                    .state = label,
                    .state_deinit = SyncLabel.free,
                    .hooks = .{
                        .ptr = self,
                        .progress_ptr = label,
                        .settle = syncSettleHook,
                        .producer_done = syncProducerDoneHook,
                        .progress = syncProgressHook,
                    },
                },
            );
            consumed = true;
            break :blk st;
        };
        errdefer st.deinit(self.gpa);
        try self.syncs.put(self.gpa, job_id, st);
        return st;
    }

    /// Build the roles of one workspace transfer from the dispatch's
    /// sync spec.
    fn workspaceRoles(
        self: *RemoteManager,
        entry: *const DispatchRequest,
        direction: SyncDirection,
    ) !sync.Transfer.Roles {
        const spec = entry.sync orelse return error.NoSyncSpec;
        switch (direction) {
            .push => return .{
                .sender = try .init(self.io, self.gpa, spec.root, spec.exclude),
            },
            .pull => {
                var ws = try sync.openDestination(self.io, self.gpa, spec.root);
                errdefer ws.deinit();
                return .{ .receiver = try .init(self.io, self.gpa, ws, .{
                    .task_id = entry.task_id,
                    .job_name = entry.job_name,
                    .exclude = .fromSlice(spec.exclude),
                    .deletes = false,
                }) };
            },
            // The wire should never carry `.both`. Should be divided
            // to `.push` and `.pull`.
            .both => return error.UnsupportedDirection,
        }
    }

    /// Announce the tracked transfer of a dispatched job. Emit the
    /// `started` event and send `sync_begin`.
    fn announceSyncTransfer(
        self: *RemoteManager,
        agent: *AgentHandle,
        entry: *const DispatchRequest,
        direction: SyncDirection,
    ) !void {
        const spec = entry.sync orelse return error.NoSyncSpec;
        return self.announceTransfer(
            agent,
            entry,
            direction,
            spec.mode,
            spec.exclude,
            null,
        );
    }

    /// Announce a tracked transfer leg.
    fn announceTransfer(
        self: *RemoteManager,
        agent: *AgentHandle,
        entry: *const DispatchRequest,
        direction: SyncDirection,
        mode: SyncMode,
        exclude: []const []const u8,
        include: ?[]const []const u8,
    ) !void {
        const job_id = entry.dispatch_id;
        const label = syncLabel(self.syncs.get(job_id).?);

        self.emitSyncEvent(
            entry.task_id,
            job_id,
            mode,
            direction,
            label.leg,
            .started,
            0,
            0,
            null,
            null,
            0,
        );

        log.debug(
            "Workspace sync {x} begin: task='{s}' job='{s}' mode={s} direction={s}",
            .{ job_id, entry.task_id, entry.job_name, @tagName(mode), @tagName(direction) },
        );

        const begin = try protocol.serialize(self.gpa, .{ .sync_begin = .{
            .job_id = job_id,
            .task_id = entry.task_id,
            .job_name = entry.job_name,
            .mode = mode,
            .direction = direction,
            .compression = label.compression,
            .exclude = .fromSlice(exclude),
            .include = if (include) |patterns| .fromSlice(patterns) else null,
        } });
        errdefer self.gpa.free(begin);
        try self.sendMessageOwned(agent, begin);
    }

    /// Start the pre-job workspace transfer of a dispatched job.
    fn startSyncPush(self: *RemoteManager, agent: *AgentHandle, job_id: u64) void {
        const entry = self.dispatched_jobs.getPtr(job_id) orelse return;
        if (entry.sync == null) return;

        const st = self.trackSyncTransfer(agent, entry, .push) catch |err|
            return self.failSyncedDispatchErr(job_id, "failed to start the workspace transfer", err);
        self.announceSyncTransfer(agent, entry, .push) catch |err|
            return self.failSyncedDispatchErr(job_id, "failed to start the workspace transfer", err);

        if (st.sender() != null) {
            st.spawnProducer() catch |err| return self.failSyncedDispatchErr(
                job_id,
                "failed to start the workspace transfer worker",
                err,
            );
        }
    }

    /// Start the post-job workspace pull of a finished job.
    fn startSyncPull(self: *RemoteManager, agent: *AgentHandle, job_id: u64) void {
        const entry = self.dispatched_jobs.getPtr(job_id) orelse return;
        std.debug.assert(entry.currentPhase() == .workspace_pull);
        const spec = entry.sync orelse return;

        _ = self.trackSyncTransfer(agent, entry, .pull) catch |err| {
            log.warn(
                "Workspace pull for job '{s}' ({x}) failed to start: {s}",
                .{ entry.job_name, job_id, @errorName(err) },
            );
            self.emitSyncEvent(
                entry.task_id,
                job_id,
                spec.mode,
                .pull,
                .workspace,
                .failed,
                0,
                0,
                null,
                null,
                0,
            );
            self.advancePostJob(agent, job_id);
            return;
        };
        self.announceSyncTransfer(agent, entry, .pull) catch |err|
            return self.failSyncedDispatchErr(job_id, "failed to start the workspace transfer", err);
    }

    /// Start the artifact pull for the given job.
    fn startArtifactPull(self: *RemoteManager, agent: *AgentHandle, job_id: u64) void {
        self.beginArtifactPull(agent, job_id) catch |err| {
            const entry = self.dispatched_jobs.getPtr(job_id) orelse return;
            log.warn("Failed to start artifact pull for job '{s}': {s}", .{
                entry.job_name,
                @errorName(err),
            });
            if (self.syncs.contains(job_id)) return self.failSyncedDispatchErr(
                job_id,
                "failed to start the artifact pull",
                err,
            );

            self.advancePostJob(agent, job_id);
        };
    }

    fn beginArtifactPull(self: *RemoteManager, agent: *AgentHandle, job_id: u64) !void {
        const entry = self.dispatched_jobs.getPtr(job_id) orelse return;
        const pull = entry.artifact_pull orelse unreachable;
        var include: std.ArrayList([]const u8) = .empty;
        defer include.deinit(self.gpa);
        for (pull.specs) |spec| {
            if (!artifacts.isActive(spec, entry.job_success)) continue;
            try include.append(self.gpa, spec.path);
        }

        const mode: SyncMode = if (entry.sync) |spec| spec.mode else .none;
        const roles = try self.artifactRoles(entry, pull.store);
        _ = try self.trackTransfer(agent, entry, .artifacts, .pull, mode, roles, .requests, agent.compression);
        try self.announceTransfer(agent, entry, .pull, mode, &.{}, include.items);
    }

    /// Returns the transfer roles for receiving artifacts for a job.
    fn artifactRoles(
        self: *RemoteManager,
        entry: *const DispatchRequest,
        store: []const u8,
    ) !sync.Transfer.Roles {
        const scratch = try std.fmt.allocPrint(
            self.gpa,
            "{s}.pull-{x}",
            .{ store, entry.dispatch_id },
        );
        defer self.gpa.free(scratch);
        const cwd = std.Io.Dir.cwd();
        if (std.fs.path.dirname(scratch)) |parent| try cwd.createDirPath(self.io, parent);
        try cwd.createDir(self.io, scratch, .default_dir);
        var ws = sync.fs.Workspace.init(self.io, self.gpa, scratch, .ephemeral) catch |err| {
            cwd.deleteTree(self.io, scratch) catch {};
            return err;
        };
        errdefer ws.deinit();
        return .{ .receiver = try .init(self.io, self.gpa, ws, .{
            .task_id = entry.task_id,
            .job_name = entry.job_name,
            .request_all_manifest_files = true,
            .deletes = false,
        }) };
    }

    /// Release a finished job whose post-job phases all completed.
    fn finishPostJob(self: *RemoteManager, agent: ?*AgentHandle, job_id: u64) void {
        const kv = self.dispatched_jobs.fetchRemove(job_id) orelse return;
        var req = kv.value;
        const target = agent orelse blk: {
            const fd = req.agent_fd orelse {
                self.dropDispatchEntry(&req);
                return;
            };
            break :blk self.agents.getPtr(fd);
        };
        if (target) |a| self.sendReleaseJob(a, job_id);
        self.dropDispatchEntry(&req);
    }

    /// Emit one sync progress event.
    fn emitSyncEvent(
        self: *RemoteManager,
        task_id: []const u8,
        dispatch_id: u64,
        mode: SyncMode,
        direction: SyncDirection,
        leg: LegKind,
        phase: SyncPhase,
        files_done: usize,
        bytes_done: u64,
        files_total: ?usize,
        bytes_total: ?u64,
        duration_ms: i64,
    ) void {
        const event = RemoteEvent{ .sync_progress = .{
            .task_id = self.gpa.dupe(u8, task_id) catch return,
            .dispatch_id = dispatch_id,
            .mode = mode,
            .direction = direction,
            .leg = leg,
            .phase = phase,
            .files_done = files_done,
            .bytes_done = bytes_done,
            .files_total = files_total,
            .bytes_total = bytes_total,
            .duration_ms = duration_ms,
        } };
        self.emitEvent(event) catch {};
    }

    /// Emit the terminal sync progress event of an in-flight transfer.
    fn emitSyncTerminal(
        self: *RemoteManager,
        st: *const sync.Transfer,
        phase: SyncPhase,
    ) void {
        if (st.state) |state| {
            const label: *SyncLabel = @ptrCast(@alignCast(state));
            const p = st.progress();
            self.emitSyncEvent(
                label.task_id,
                st.id,
                label.mode,
                label.direction,
                label.leg,
                phase,
                p.files,
                p.bytes,
                p.files_total,
                p.bytes_total,
                p.elapsed_ms,
            );
            return;
        }
        // Transfers created outside the tracking path carry no label.
        const entry = self.dispatched_jobs.getPtr(st.id) orelse return;
        const spec = entry.sync orelse return;
        const p = st.progress();
        self.emitSyncEvent(
            entry.task_id,
            st.id,
            spec.mode,
            .pull,
            .workspace,
            phase,
            p.files,
            p.bytes,
            p.files_total,
            p.bytes_total,
            p.elapsed_ms,
        );
    }

    /// Fail transfers whose producer thread reported a failure.
    fn sweepSyncs(self: *RemoteManager) void {
        while (true) {
            const Target: type = struct { job_id: u64, st: *sync.Transfer };
            var it = self.syncs.iterator();
            const next: ?Target = blk: while (it.next()) |entry| {
                const st = entry.value_ptr.*;
                if (st.producer.status.load(.acquire) == .failed) {
                    break :blk .{ .job_id = entry.key_ptr.*, .st = st };
                }
            } else null;
            const target = next orelse return;
            const failure = target.st.producer.reportedFailure() orelse continue;
            self.failSyncedDispatchErr(
                target.job_id,
                failure.message,
                failure.err,
            );
        }
    }

    /// Return whether the queued job would share a persistent workspace with
    /// an in-flight dispatch on the same agent when either has artifact
    /// collection configured.
    fn hasArtifactWorkspaceConflict(
        self: *RemoteManager,
        agent: *const AgentHandle,
        request: *const DispatchRequest,
    ) bool {
        const spec = request.sync orelse return false;
        if (spec.mode != .persistent) return false;
        var it = self.dispatched_jobs.valueIterator();
        while (it.next()) |active| {
            if (!active.sentOver(agent.fd())) continue;
            if (active.artifact_pull == null and request.artifact_pull == null) continue;
            const active_sync = active.sync orelse continue;
            if (active_sync.mode != .persistent) continue;
            if (std.mem.eql(u8, active.task_id, request.task_id) and
                std.mem.eql(u8, active.job_name, request.job_name)) return true;
        }
        return false;
    }

    /// Whether the agent has an in-flight workspace transfer.
    fn agentBusySync(self: *RemoteManager, agent: *const AgentHandle) bool {
        var it = self.syncs.iterator();
        while (it.next()) |entry| {
            if (self.syncSentOver(entry.value_ptr.*, agent.fd())) return true;
        }
        return false;
    }

    /// Whether a transfer borrows the connection of the agent with the
    /// given file descriptor.
    fn syncSentOver(
        self: *RemoteManager,
        st: *const sync.Transfer,
        fd: std.Io.net.Socket.Handle,
    ) bool {
        if (st.state) |state| {
            const label: *const SyncLabel = @ptrCast(@alignCast(state));
            return label.agent_fd == fd;
        }
        const owner = self.dispatched_jobs.getPtr(st.id) orelse return false;
        return owner.sentOver(fd);
    }

    /// Remove the transfer of a job and stop its producer thread.
    ///
    /// Returns the stopped transfer for the caller to emit and free.
    fn takeSync(self: *RemoteManager, job_id: u64) ?*sync.Transfer {
        const kv = self.syncs.fetchRemove(job_id) orelse return null;
        const st = kv.value;
        st.requestStop();
        st.join();
        return st;
    }

    /// Fail transfers that stopped making queue progress.
    fn reapStalledSyncs(self: *RemoteManager) void {
        const now_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        while (true) {
            const Stalled: type = struct { job_id: u64, agent_fd: std.Io.net.Socket.Handle };
            var it = self.syncs.iterator();
            const stalled: ?Stalled = blk: while (it.next()) |entry| {
                const st = entry.value_ptr.*;
                if (now_ms >= st.lastActivityMs() + SYNC_STALL_TIMEOUT_MS) {
                    const owner = self.dispatched_jobs.getPtr(entry.key_ptr.*) orelse continue;
                    break :blk .{ .job_id = entry.key_ptr.*, .agent_fd = owner.agent_fd orelse continue };
                }
            } else null;
            const target = stalled orelse return;
            self.failSyncedDispatch(target.job_id, "workspace transfer stalled");
            self.removeAgentByFd(target.agent_fd);
        }
    }

    /// Resolve post-job legs whose close acknowledgment timed out.
    fn reapClosingJobs(self: *RemoteManager) void {
        const now_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        while (true) {
            var it = self.dispatched_jobs.iterator();
            const job_id = blk: while (it.next()) |entry| {
                if (!entry.value_ptr.awaiting_close) continue;
                if (now_ms < entry.value_ptr.close_started_ms + CLOSE_ACK_TIMEOUT_MS) continue;
                break :blk entry.key_ptr.*;
            } else return;
            log.warn("Timed out waiting for the close acknowledgment of job {x}", .{job_id});
            self.failSyncedDispatchErr(job_id, "timed out waiting for the leg close acknowledgment", null);
        }
    }

    /// Fail a dispatch whose workspace transfer did not complete.
    fn failSyncedDispatch(self: *RemoteManager, job_id: u64, message: []const u8) void {
        self.failSyncedDispatchErr(job_id, message, null);
    }

    /// Fail a dispatch whose workspace transfer did not complete,
    /// logging the error behind the failure alongside `message`.
    fn failSyncedDispatchErr(
        self: *RemoteManager,
        job_id: u64,
        message: []const u8,
        err: ?anyerror,
    ) void {
        if (self.takeSync(job_id)) |st| {
            defer st.deinit(self.gpa);
            self.emitSyncTerminal(st, .failed);
        }
        if (self.dispatched_jobs.getPtr(job_id)) |entry| {
            if (entry.currentPhase() != .none and !entry.awaiting_close) {
                log.warn("Post-job pull for '{s}' failed: {s} ({?s})", .{
                    entry.job_name, message, if (err) |e| @errorName(e) else null,
                });
                self.closePull(entry);
                return;
            }
        }
        const kv = self.dispatched_jobs.fetchRemove(job_id) orelse return;
        var req = kv.value;
        if (err) |e| {
            log.warn("Workspace sync failed for job '{s}' ({x}): {s} ({s})", .{
                req.job_name,
                job_id,
                message,
                @errorName(e),
            });
        } else {
            log.warn("Workspace sync failed for job '{s}' ({x}): {s}", .{
                req.job_name,
                job_id,
                message,
            });
        }
        // Tell the agent to tear the job as well
        if (req.agent_fd) |fd| if (self.agents.getPtr(fd)) |agent| self.sendReleaseJob(agent, job_id);

        if (req.currentPhase() != .none or req.awaiting_close) {
            return self.dropDispatchEntry(&req);
        }
        defer req.deinit(self.gpa);

        const event = self.makeJobFinishedEvent(
            req.task_id,
            req.dispatch_id,
            false,
            error.SyncFailed,
            message,
            std.Io.Timestamp.now(self.io, .real).toMilliseconds(),
        ) catch {
            log.warn("Failed to report remote job {x} as failed", .{job_id});
            return;
        };
        self.emitEvent(event) catch {};
    }

    /// Push a command to cancel a job from running.
    pub fn cancelJob(self: *RemoteManager, job_id: u64) !void {
        self.commands.append(self.gpa, .{
            .cancel = .{ .job_id = job_id },
        }) catch |err| switch (err) {
            error.OutOfMemory, error.Full => return err,
            error.Closed => {},
        };
    }

    /// Cancel a job from running. Send a cancel request to the
    /// remote agent if currently running.
    fn cancelJobNow(self: *RemoteManager, job_id: u64) !void {
        self.closeTerminal(job_id);
        if (self.takeSync(job_id)) |st| {
            defer st.deinit(self.gpa);
            self.emitSyncTerminal(st, .failed);
        }
        if (self.dispatched_jobs.fetchRemove(job_id)) |kv| {
            var req = kv.value;
            const agent = if (req.agent_fd) |fd| self.agents.getPtr(fd) else null;
            self.dropDispatchEntry(&req);
            if (agent) |a| self.sendReleaseJob(a, job_id);
        }
        // Cancel queued requests that were not dispatched yet
        var it = self.dispatch_queue.iterator();
        while (it.next()) |qnode| {
            if (qnode.value.dispatch_id != job_id) continue;
            var req = qnode.value;
            qnode.value = undefined;
            self.dispatch_queue.remove(qnode);
            req.deinit(self.gpa);
            break;
        }
    }

    /// Queue a message for delivery to the agent by its writer thread,
    /// transferring ownership of `message` to the writer queue on success.
    ///
    /// Remove agent if the connection can no longer accept frames.
    fn sendMessageOwned(
        self: *RemoteManager,
        agent: *AgentHandle,
        message: []u8,
    ) !void {
        agent.workers.outbox.enqueueOwned(message) catch |err| switch (err) {
            error.FrameTooLarge => return err,
            else => {
                const fd = agent.connection.conn.stream.socket.handle;
                self.removeAgentByFd(fd);
                return error.NotConnected;
            },
        };
    }

    /// Find an agent based on the spec
    fn findAgent(self: *RemoteManager, spec: RemoteRunSpec) ?*AgentHandle {
        var it = self.agents.valueIterator();
        while (it.next()) |agent| {
            if (!matchesAgentSpec(agent, spec)) continue;
            return agent;
        }
        return null;
    }

    /// Check if the agent matches the given spec.
    fn matchesAgentSpec(agent: *AgentHandle, spec: RemoteRunSpec) bool {
        if (!std.mem.eql(u8, agent.name orelse return false, spec.name))
            return false;

        // Check if the address matches
        if (spec.addr) |want_ip| {
            const a = agent.connection.conn.address;
            const b = std.Io.net.IpAddress.parseIp4(want_ip, 0) catch return false;
            return switch (a) {
                .ip4 => |a_ip4| switch (b) {
                    .ip4 => |b_ip4| @as(u32, @bitCast(a_ip4.bytes)) == @as(u32, @bitCast(b_ip4.bytes)),
                    else => false,
                },
                .ip6 => false,
            };
        }
        return true;
    }

    /// Save a new remote agent.
    fn newAgent(self: *RemoteManager, conn: Connection.ConnInfo) !void {
        const fd = conn.stream.socket.handle;
        const res = try self.agents.getOrPut(self.gpa, fd);
        if (res.found_existing) return;
        errdefer {
            _ = self.agents.remove(fd);
            self.agent_count.store(self.agents.count(), .seq_cst);
        }

        var connection: Connection = try .initConn(self.io, conn);
        errdefer connection.deinit();

        const workers = try Connection.Workers.start(
            self.io,
            self.gpa,
            &connection,
            .{ .ptr = self, .push = pushIncoming, .malformed = noteMalformedIncoming },
            .{ .ptr = self, .callback = workerExited },
            null,
        );
        errdefer {
            workers.stop(&connection);
            workers.deinit(self.gpa);
        }

        res.value_ptr.* = .{
            .connection = connection,
            .workers = workers,
            .last_heartbeat = std.Io.Timestamp.now(self.io, .real).toSeconds(),
        };
        self.agent_count.store(self.agents.count(), .seq_cst);
        self.emitEvent(.agent_changed) catch |err|
            log.warn("Failed to emit agent_changed: {s}", .{@errorName(err)});
    }

    /// Fail a dispatched job whose runner disconnected while executing the job.
    fn failDisconnectedJob(self: *RemoteManager, req: DispatchRequest) void {
        defer req.deinit(self.gpa);
        log.warn("Remote runner disconnected. Failing job '{s}' ({x})", .{
            req.job_name,
            req.dispatch_id,
        });
        const event = self.makeJobFinishedEvent(
            req.task_id,
            req.dispatch_id,
            false,
            ResultError.RunnerNotConnected,
            "Remote runner disconnected while executing job",
            std.Io.Timestamp.now(self.io, .real).toMilliseconds(),
        ) catch {
            log.warn("Failed to report remote job {x} as failed", .{req.dispatch_id});
            return;
        };
        self.emitEvent(event) catch {};
    }

    /// Fail a dispatched job whose workspace transfer was interrupted
    /// by the agent disconnecting.
    fn failInterruptedSync(self: *RemoteManager, req: DispatchRequest) void {
        defer req.deinit(self.gpa);
        log.warn(
            "Remote runner disconnected during the workspace sync of job '{s}' ({x})",
            .{ req.job_name, req.dispatch_id },
        );
        const event = self.makeJobFinishedEvent(
            req.task_id,
            req.dispatch_id,
            false,
            ResultError.SyncFailed,
            "Remote runner disconnected during the workspace transfer",
            std.Io.Timestamp.now(self.io, .real).toMilliseconds(),
        ) catch {
            log.warn("Failed to report remote job {x} as failed", .{req.dispatch_id});
            return;
        };
        self.emitEvent(event) catch {};
    }

    /// Settle post-job work and free the removed dispatch entry.
    fn dropDispatchEntry(self: *RemoteManager, req: *DispatchRequest) void {
        const workspace_pull = if (req.sync) |spec| spec.pullsWorkspace() else false;
        if (req.result_emitted and (workspace_pull or req.artifact_pull != null)) {
            const event: RemoteEvent = .{ .post_job_finished = .{
                .task_id = req.task_id,
                .dispatch_id = req.dispatch_id,
                .success = req.job_success,
                .workspace = req.artifact_workspace,
            } };
            req.task_id = &.{};
            req.artifact_workspace = null;
            self.emitEvent(event) catch {};
        }
        req.deinit(self.gpa);
    }

    fn failJobsForAgent(self: *RemoteManager, fd: std.Io.net.Socket.Handle) void {
        // Fail the agent's in-flight transfers, stopping their producers
        while (true) {
            var sync_it = self.syncs.iterator();
            const sync_id: ?u64 = blk: while (sync_it.next()) |entry| {
                if (!self.syncSentOver(entry.value_ptr.*, fd)) continue;
                break :blk entry.key_ptr.*;
            } else null;
            const job_id = sync_id orelse break;
            if (self.takeSync(job_id)) |st| {
                defer st.deinit(self.gpa);
                self.emitSyncTerminal(st, .failed);
            }
        }
        // Fail jobs
        while (true) {
            var it = self.dispatched_jobs.iterator();
            const job_id = blk: while (it.next()) |entry| {
                const job_fd = entry.value_ptr.agent_fd orelse continue;
                if (job_fd != fd) continue;
                break :blk entry.key_ptr.*;
            } else break;
            const kv = self.dispatched_jobs.fetchRemove(job_id) orelse continue;
            var req = kv.value;
            self.closeTerminal(job_id);
            if (req.result_emitted or req.currentPhase() != .none) {
                self.dropDispatchEntry(&req);
                continue;
            }
            if (req.sync != null and req.run_job_payload != null) {
                self.failInterruptedSync(req);
            } else {
                self.failDisconnectedJob(req);
            }
        }
    }

    /// Remove a connected agent using the socket
    fn removeAgentByFd(self: *RemoteManager, fd: std.Io.net.Socket.Handle) void {
        self.failJobsForAgent(fd);

        // Transfers borrow the agent connection, so none must remain
        var sync_it = self.syncs.iterator();
        while (sync_it.next()) |entry| {
            std.debug.assert(!self.syncSentOver(entry.value_ptr.*, fd));
        }

        var kv = self.agents.fetchRemove(fd);
        if (kv) |*e| {
            log.info("Remote agent disconnected (fd={d}, name={s})", .{
                fdNum(fd),
                e.value.name orelse "unregistered",
            });
            e.value.deinit(self.gpa);
            self.agent_count.store(self.agents.count(), .seq_cst);
            self.emitEvent(.agent_changed) catch {};
        }
    }
};

/// Numeric value of a socket handle.
fn fdNum(fd: std.Io.net.Socket.Handle) usize {
    return switch (@typeInfo(std.Io.net.Socket.Handle)) {
        .pointer => @intFromPtr(fd),
        else => @intCast(fd),
    };
}

/// Coerce an integer into a socket handle. Test-only.
fn fdHandle(v: anytype) std.Io.net.Socket.Handle {
    const Handle = std.Io.net.Socket.Handle;
    return switch (@typeInfo(Handle)) {
        .pointer => @ptrFromInt(@as(usize, @intCast(v))),
        else => v,
    };
}

/// Serialize and send one protocol message over a test writer.
fn sendProtocolMsg(
    writer: *Connection.Writer,
    gpa: std.mem.Allocator,
    msg: protocol.Msg,
) !void {
    const payload = try msg.serialize(gpa);
    defer gpa.free(payload);
    try writer.sendFrame(payload);
}

/// Read exactly one frame and require it to carry `tag`.
fn expectNextMsg(
    gpa: std.mem.Allocator,
    reader: *Connection.Reader,
    comptime tag: std.meta.Tag(protocol.Msg),
) !protocol.OwnedMsg {
    const frame = try reader.readNextFrame();
    const owned = try gpa.dupe(u8, frame);
    const msg = try protocol.parseOwned(gpa, owned);
    if (std.meta.activeTag(msg.msg) != tag) {
        msg.deinit();
        return error.UnexpectedMessage;
    }
    return msg;
}

const testutil = @import("../testing/utils.zig");
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

test "sync_transfer_thread_queues_frames_in_order" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    // Source workspace with one file spanning several chunks.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const content = try gpa.alloc(u8, 3 * protocol.SYNC_CHUNK_SIZE);
    defer gpa.free(content);
    for (content, 0..) |*byte, i| byte.* = @truncate(i);
    const source_root = try testutil.tmpSourceRoot(io, gpa, tmp.dir, "big.bin", content);
    defer gpa.free(source_root);

    // A one-frame budget forces the producer to wait between chunks
    var agent = try FakeAgent.init(io, gpa, protocol.SYNC_CHUNK_SIZE + 512);
    defer agent.deinit(gpa);

    const manager = try RemoteManager.init(io, gpa);
    defer manager.deinit();

    const st = try testTransfer(io, gpa, agent.writer, source_root, 7);
    try manager.syncs.put(manager.gpa, 7, st);
    try st.spawnProducer();

    // Drain frames while the producer runs
    var frames: std.ArrayList([]u8) = .empty;
    defer {
        for (frames.items) |frame| gpa.free(frame);
        frames.deinit(gpa);
    }
    var waited: usize = 0;
    while (st.producer.status.load(.acquire) == .running) {
        try expect(waited < 5000);
        waited += 1;
        while (agent.writer.send_queue.tryPop()) |frame|
            try frames.append(gpa, frame);
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    while (agent.writer.send_queue.tryPop()) |frame|
        try frames.append(gpa, frame);

    try expect(st.producer.status.load(.acquire) == .ended);
    try expect(st.sender().?.pending == null);
    // 3 chunk frames + file_done + manifest page + sync_end
    try expect(frames.items.len == 6);

    // The queued frames must reproduce the source in order.
    var received: std.ArrayList(u8) = .empty;
    defer received.deinit(gpa);
    for (frames.items) |frame| {
        const msg = try protocol.Msg.parse(frame);
        switch (msg) {
            .file_chunk => |c| {
                try expect(c.offset == received.items.len);
                try expectEqualStrings("big.bin", c.path);
                try received.appendSlice(gpa, c.data);
            },
            .file_done => |f| {
                try expect(std.mem.eql(u8, received.items, content));
                try expectEqualStrings("big.bin", f.path);
                var digest: protocol.Digest = undefined;
                protocol.Hash.hash(content, &digest, .{});
                const hex = protocol.hexDigest(digest);
                try expectEqualStrings(&hex, f.hash.?);
            },
            .manifest => |m| {
                try expect(m.job_id == 7);
                try expect(m.total_entries == 1);
                try expect(m.entries.len() == 1);
                const entry = m.entries.at(0).?;
                try expectEqualStrings("big.bin", entry.path);
                try expect(entry.size == content.len);
                try expect(entry.mtime_ms != 0);
            },
            .sync_end => |e| try expect(e.job_id == 7),
            else => return error.Unexpected,
        }
    }
    try expect(std.mem.eql(u8, received.items, content));
}

test "sync_transfer_persistent_serves_requests" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    // Source workspace with a small file and one spanning several chunks.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const content = try gpa.alloc(u8, 3 * protocol.SYNC_CHUNK_SIZE);
    defer gpa.free(content);
    for (content, 0..) |*byte, i| byte.* = @truncate(i);
    const source_root = try testutil.tmpSourceRoot(io, gpa, tmp.dir, "big.bin", content);
    defer gpa.free(source_root);
    // A second, small file served first.
    try testutil.writeFileInDir(io, tmp.dir, "small.txt", "tiny");

    var agent = try FakeAgent.init(io, gpa, 4 * 1024 * 1024);
    defer agent.deinit(gpa);

    const manager = try RemoteManager.init(io, gpa);
    defer manager.deinit();

    const st = try testTransferServe(
        io,
        gpa,
        agent.writer,
        source_root,
        8,
        .requests,
    );
    try manager.syncs.put(manager.gpa, 8, st);
    try st.spawnProducer();

    // Drain frames until the manifest page arrived
    var frames: std.ArrayList([]u8) = .empty;
    defer {
        for (frames.items) |frame| gpa.free(frame);
        frames.deinit(gpa);
    }
    var manifest_seen = false;
    var waited: usize = 0;
    while (!manifest_seen) {
        try expect(waited < 5000);
        waited += 1;
        while (agent.writer.send_queue.tryPop()) |frame| {
            const msg = try protocol.Msg.parse(frame);
            manifest_seen = manifest_seen or msg == .manifest;
            try frames.append(gpa, frame);
        }
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }

    // Ask for both files
    if (st.inbox) |*inbox| {
        try inbox.append(gpa, try gpa.dupe(u8, "small.txt"));
        try inbox.append(gpa, try gpa.dupe(u8, "big.bin"));
    }

    waited = 0;
    while (st.sender().?.files < 2) {
        try expect(waited < 5000);
        waited += 1;
        while (agent.writer.send_queue.tryPop()) |frame|
            try frames.append(gpa, frame);
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    while (agent.writer.send_queue.tryPop()) |frame|
        try frames.append(gpa, frame);

    st.requestStop();
    st.join();
    try expect(st.producer.status.load(.acquire) == .running);
    try expect(manager.syncs.count() == 1);

    // Persistent mode queues the manifest pages first, then only the
    // requested files.
    var seen_small = false;
    var seen_big = false;
    var received: std.ArrayList(u8) = .empty;
    defer received.deinit(gpa);
    for (frames.items) |frame| {
        const msg = try protocol.Msg.parse(frame);
        switch (msg) {
            .manifest => |m| {
                try expect(m.total_entries == 2);
            },
            .file_chunk => |c| {
                if (!std.mem.eql(u8, c.path, "big.bin")) continue;
                try expect(c.offset == received.items.len);
                try received.appendSlice(gpa, c.data);
            },
            .file_done => |f| {
                if (std.mem.eql(u8, f.path, "small.txt")) {
                    seen_small = true;
                    continue;
                }
                try expectEqualStrings("big.bin", f.path);
                try expect(std.mem.eql(u8, received.items, content));
                seen_big = true;
            },
            .sync_end => return error.Unexpected,
            else => {},
        }
    }
    try expect(seen_small and seen_big);
    try expect(st.sender().?.files_total.? == 2);
    try expect(st.sender().?.bytes_total.? == 4 + content.len);
}

test "pull disconnect settles pending artifacts without repeating the job result" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    // A destination root with one file
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dest_root = try testutil.tmpSourceRoot(io, gpa, tmp.dir, "out.txt", "output");
    defer gpa.free(dest_root);

    var sink = testutil.RemoteEventSink.init(io, gpa);
    defer sink.deinit();

    const writer = try gpa.create(Connection.Writer);
    writer.* = .init(io, gpa, undefined);
    defer {
        writer.deinit();
        gpa.destroy(writer);
    }

    const manager = try RemoteManager.init(io, gpa);
    defer manager.deinit();
    manager.setEventSink(.{ .ptr = &sink, .emit = testutil.RemoteEventSink.emit });

    const st = try testPullTransfer(io, gpa, writer, dest_root, 7);
    try manager.syncs.put(manager.gpa, 7, st);
    var req: DispatchRequest = .{
        .dispatch_id = 7,
        .task_id = try manager.gpa.dupe(u8, "pull-task"),
        .job_name = try manager.gpa.dupe(u8, "build"),
        .agent = .{ .name = try manager.gpa.dupe(u8, "runner1") },
        .sync = .{
            .root = try manager.gpa.dupe(u8, dest_root),
            .mode = .persistent,
            .direction = .pull,
        },
        .agent_fd = fdHandle(1),
        .result_emitted = true,
        .job_success = true,
        .artifact_pull = try (ArtifactPull{
            .specs = &.{.{ .name = "output", .path = "out.txt" }},
            .store = dest_root,
        }).dupe(gpa),
    };
    // The job finished and its result was emitted before the pull
    req.pushPhase(.workspace_pull);
    req.pushPhase(.artifacts);
    _ = req.nextPhase();
    try manager.dispatched_jobs.put(manager.gpa, 7, req);

    manager.failJobsForAgent(fdHandle(1));
    try expect(manager.syncs.count() == 0);
    try expect(manager.dispatched_jobs.count() == 0);

    // The pull reports its own terminal event; no job result is
    // emitted a second time.
    var saw_failed = false;
    var settled_artifacts = false;
    while (sink.queue.pop()) |event| {
        defer event.deinit(gpa);
        switch (event) {
            .sync_progress => |p| {
                try expect(p.phase == .failed);
                try expect(p.direction == .pull);
                saw_failed = true;
            },
            .post_job_finished => |pulled| {
                try expect(!settled_artifacts);
                try expect(pulled.dispatch_id == 7 and pulled.success and pulled.workspace == null);
                settled_artifacts = true;
            },
            .job_finished => return error.Unexpected,
            else => {},
        }
    }
    try expect(saw_failed and settled_artifacts);
}

test "sync_transfer_persistent_multi_page_manifest" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    // A source root of long-named files whose manifest cannot fit one
    // page: `queueManifest` must split it at MANIFEST_PAGE_BUDGET.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const count: usize = 1000;
    for (0..count) |i| {
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(
            &name_buf,
            "padded-entry-{d:0>6}-with-a-long-name.bin",
            .{i},
        );
        try testutil.writeFileInDir(io, tmp.dir, name, "x");
    }
    const source_root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(source_root);

    var agent = try FakeAgent.init(io, gpa, 4 * 1024 * 1024);
    defer agent.deinit(gpa);

    const manager = try RemoteManager.init(io, gpa);
    defer manager.deinit();

    const st = try testTransferServe(
        io,
        gpa,
        agent.writer,
        source_root,
        9,
        .requests,
    );
    try manager.syncs.put(manager.gpa, 9, st);
    try st.spawnProducer();

    // Drain frames until every manifest page arrived
    var frames: std.ArrayList([]u8) = .empty;
    defer {
        for (frames.items) |frame| gpa.free(frame);
        frames.deinit(gpa);
    }
    var manifest_frames: usize = 0;
    var waited: usize = 0;
    while (manifest_frames < 2) {
        try expect(waited < 5000);
        waited += 1;
        while (agent.writer.send_queue.tryPop()) |frame| {
            const msg = try protocol.Msg.parse(frame);
            if (msg == .manifest) manifest_frames += 1;
            try frames.append(gpa, frame);
        }
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    while (agent.writer.send_queue.tryPop()) |frame|
        try frames.append(gpa, frame);

    // Every page promises the full entry count and the pages tile all
    // entries without duplicates; persistent mode queues no file data
    // and no sync_end before the first request.
    var declared_paths: std.ArrayList([]const u8) = .empty;
    defer declared_paths.deinit(gpa);
    var seen = std.StringHashMap(void).init(gpa);
    defer seen.deinit();
    var total_declared: u32 = 0;
    for (frames.items) |frame| {
        const msg = try protocol.Msg.parse(frame);
        switch (msg) {
            .manifest => |m| {
                try expect(m.total_entries == count);
                total_declared += @as(u32, @intCast(m.entries.len()));
                var it = m.entries.iterator();
                while (it.next()) |entry| {
                    const gop = try seen.getOrPut(entry.path);
                    try expect(!gop.found_existing);
                    try declared_paths.append(gpa, entry.path);
                }
            },
            .file_done => return error.Unexpected,
            .sync_end => return error.Unexpected,
            else => {},
        }
    }
    try expect(total_declared == count);

    // Serve every declared path through the request inbox
    for (declared_paths.items) |path|
        if (st.inbox) |*inbox| try inbox.append(gpa, try gpa.dupe(u8, path));

    waited = 0;
    while (st.sender().?.files < count) {
        try expect(waited < 5000);
        waited += 1;
        while (agent.writer.send_queue.tryPop()) |frame|
            try frames.append(gpa, frame);
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    while (agent.writer.send_queue.tryPop()) |frame|
        try frames.append(gpa, frame);

    st.requestStop();
    st.join();
    try expect(st.producer.status.load(.acquire) == .running);

    // Every requested file was served exactly once and the transfer
    // still never sends sync_end.
    var done_count: usize = 0;
    var sync_end_count: usize = 0;
    for (frames.items) |frame| {
        const msg = try protocol.Msg.parse(frame);
        switch (msg) {
            .file_done => done_count += 1,
            .sync_end => sync_end_count += 1,
            else => {},
        }
    }
    try expect(done_count == count);
    try expect(sync_end_count == 0);
    try expect(st.sender().?.files_total.? == count);
    try expect(st.sender().?.bytes_total.? == count);
}

test "sync_transfer_fails_on_closed_queue" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    // Source workspace with one file spanning several chunks.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const content = try gpa.alloc(u8, 3 * protocol.SYNC_CHUNK_SIZE);
    defer gpa.free(content);
    for (content, 0..) |*byte, i| byte.* = @truncate(i);
    const source_root = try testutil.tmpSourceRoot(io, gpa, tmp.dir, "big.bin", content);
    defer gpa.free(source_root);

    var sink = testutil.RemoteEventSink.init(io, gpa);
    defer sink.deinit();

    // A one-frame budget parks the producer with a pending frame
    var agent = try FakeAgent.init(io, gpa, protocol.SYNC_CHUNK_SIZE + 512);
    defer agent.deinit(gpa);

    const manager = try RemoteManager.init(io, gpa);
    defer manager.deinit();
    manager.setEventSink(.{ .ptr = &sink, .emit = testutil.RemoteEventSink.emit });

    try putTestDispatch(manager, 7, source_root, fdHandle(1));

    const st = try testTransfer(io, gpa, agent.writer, source_root, 7);
    try manager.syncs.put(manager.gpa, 7, st);
    try st.spawnProducer();

    var waited: usize = 0;
    while (st.sender().?.pending == null) {
        try expect(waited < 5000);
        waited += 1;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }

    // Once the queue is closed, the producer reports the failure and
    // the sweep removes the transfer and fails the dispatch.
    agent.writer.closeQueue();
    waited = 0;
    while (st.producer.status.load(.acquire) == .running) {
        try expect(waited < 5000);
        waited += 1;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try expect(st.producer.status.load(.acquire) == .failed);

    manager.sweepSyncs();
    try expect(manager.syncs.count() == 0);

    var finished = try sink.waitJobFinished(io);
    defer finished.deinit(gpa);
    try expect(!finished.job_finished.success);
    try expect(finished.job_finished.result.err.? == error.SyncFailed);
    try expectEqualStrings("connection closed", finished.job_finished.result.msg.?);
}

/// Create one push transfer over `source_root` without spawning its
/// producer thread.
fn testTransfer(
    io: std.Io,
    gpa: std.mem.Allocator,
    writer: *Connection.Writer,
    source_root: []const u8,
    job_id: u64,
) !*sync.Transfer {
    return testTransferServe(io, gpa, writer, source_root, job_id, .stream);
}

/// Create one push transfer with an explicit serving model.
fn testTransferServe(
    io: std.Io,
    gpa: std.mem.Allocator,
    writer: *Connection.Writer,
    source_root: []const u8,
    job_id: u64,
    serve: sync.Transfer.Serve,
) !*sync.Transfer {
    const wire_link = try sync.WireLink.init(gpa, writer, job_id, .none);
    const st = try sync.Transfer.init(io, gpa, .{
        .sender = try sync.Sender.init(io, gpa, source_root, &.{}),
    }, .{
        .id = job_id,
        .link = wire_link.link(),
        .serve = serve,
    });
    return st;
}

/// Create one pull transfer collecting into `dest_root`.
fn testPullTransfer(
    io: std.Io,
    gpa: std.mem.Allocator,
    writer: *Connection.Writer,
    dest_root: []const u8,
    job_id: u64,
) !*sync.Transfer {
    const wire_link = try sync.WireLink.init(gpa, writer, job_id, .none);
    var ws = try sync.openDestination(io, gpa, dest_root);
    errdefer ws.deinit();
    const st = try sync.Transfer.init(io, gpa, .{
        .receiver = try sync.Receiver.init(io, gpa, ws, .{
            .task_id = "pull-task",
            .job_name = "build",
            .deletes = false,
        }),
    }, .{
        .id = job_id,
        .link = wire_link.link(),
    });
    return st;
}

/// A fake agent with a bounded writer queue and no worker threads.
const FakeAgent = struct {
    writer: *Connection.Writer,

    fn init(
        io: std.Io,
        gpa: std.mem.Allocator,
        budget_bytes: usize,
    ) !FakeAgent {
        const writer = try gpa.create(Connection.Writer);
        errdefer gpa.destroy(writer);
        writer.* = .init(io, gpa, undefined);
        writer.send_queue.budget_bytes = budget_bytes;
        return .{ .writer = writer };
    }

    fn deinit(self: *FakeAgent, gpa: std.mem.Allocator) void {
        self.writer.deinit();
        gpa.destroy(self.writer);
    }
};

/// Register a dispatched sync job with owned request fields.
fn putTestDispatch(
    manager: *RemoteManager,
    job_id: u64,
    source_root: []const u8,
    agent_fd: std.Io.net.Socket.Handle,
) !void {
    try manager.dispatched_jobs.put(manager.gpa, job_id, .{
        .dispatch_id = job_id,
        .task_id = try manager.gpa.dupe(u8, "stall-task"),
        .job_name = try manager.gpa.dupe(u8, "build"),
        .agent = .{ .name = try manager.gpa.dupe(u8, "runner1") },
        .sync = .{
            .root = try manager.gpa.dupe(u8, source_root),
            .mode = .ephemeral,
            .direction = .push,
        },
        .agent_fd = agent_fd,
    });
}

test "sync_stall_reaper_fails_and_disconnects" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    // Standalone writers for transfers without a live agent connection.
    const writer2 = try gpa.create(Connection.Writer);
    writer2.* = .init(io, gpa, undefined);
    defer {
        writer2.deinit();
        gpa.destroy(writer2);
    }
    const writer3 = try gpa.create(Connection.Writer);
    writer3.* = .init(io, gpa, undefined);
    defer {
        writer3.deinit();
        gpa.destroy(writer3);
    }

    // Source workspace with one file.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const source_root = try testutil.tmpSourceRoot(io, gpa, tmp.dir, "f.bin", "data");
    defer gpa.free(source_root);

    var sink = testutil.RemoteEventSink.init(io, gpa);
    defer sink.deinit();

    const manager = try RemoteManager.init(io, gpa);
    defer manager.deinit();
    manager.setEventSink(.{ .ptr = &sink, .emit = testutil.RemoteEventSink.emit });

    const listen_addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);

    var client = try Connection.init(io);
    try client.connect(server.socket.address);
    defer client.deinit();

    const agent_stream = try server.accept(io);
    const agent_fd = agent_stream.socket.handle;

    var agent_connection = try Connection.initConn(io, .{
        .stream = agent_stream,
        .address = agent_stream.socket.address,
    });
    const workers = try Connection.Workers.start(
        io,
        gpa,
        &agent_connection,
        .{ .ptr = manager, .push = pushIncoming, .malformed = noteMalformedIncoming },
        .{ .ptr = manager, .callback = workerExited },
        null,
    );
    try manager.agents.put(manager.gpa, agent_fd, .{
        .connection = agent_connection,
        .workers = workers,
        .last_heartbeat = 0,
    });

    try putTestDispatch(manager, 7, source_root, agent_fd);

    const stalled = try testTransfer(io, gpa, &workers.outbox, source_root, 7);
    try manager.syncs.put(manager.gpa, 7, stalled);

    const unacked = try testTransfer(io, gpa, writer2, source_root, 8);
    try manager.syncs.put(manager.gpa, 8, unacked);
    try putTestDispatch(manager, 8, source_root, fdHandle(2));

    const fresh = try testTransfer(io, gpa, writer3, source_root, 9);
    try manager.syncs.put(manager.gpa, 9, fresh);

    const now_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    stalled.last_activity_ms.store(now_ms - SYNC_STALL_TIMEOUT_MS - 1, .release);
    unacked.last_activity_ms.store(now_ms - SYNC_STALL_TIMEOUT_MS - 1, .release);

    manager.reapStalledSyncs();

    // Stalled and unacked transfers are gone, the progressing one
    // survives, and the stalled agent is disconnected.
    try expect(manager.syncs.get(7) == null);
    try expect(manager.syncs.get(8) == null);
    try expect(manager.syncs.get(9) != null);
    try expect(manager.dispatched_jobs.count() == 0);
    try expect(manager.agents.count() == 0);

    // Two SyncFailed results, two failed sync transfers and one
    // agent_changed from the disconnect
    var job_finished_count: usize = 0;
    var agent_changed_count: usize = 0;
    var sync_failed_count: usize = 0;
    while (sink.queue.pop()) |event| {
        defer event.deinit(gpa);
        switch (event) {
            .job_finished => |finished| {
                job_finished_count += 1;
                try expect(!finished.success);
                try expect(finished.result.err != null);
                try expect(finished.result.err.? == error.SyncFailed);
                try expectEqualStrings(
                    "workspace transfer stalled",
                    finished.result.msg.?,
                );
            },
            .agent_changed => agent_changed_count += 1,
            .sync_progress => |progress| {
                try expect(progress.phase == .failed);
                try expectEqualStrings("stall-task", progress.task_id);
                sync_failed_count += 1;
            },
            .job_started, .job_output, .post_job_finished => {},
        }
    }
    try expect(sync_failed_count == 2);
    try expect(job_finished_count == 2);
    try expect(agent_changed_count == 1);
}
