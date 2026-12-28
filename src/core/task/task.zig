const std = @import("std");
const date = @import("../util/date.zig");

const yaml_indent_spaces = 2;

pub const Task = struct {
    /// ID of the task.
    id: Id = .{},
    /// Name of the task.
    name: []const u8,
    /// Original YAML value, retained for serialization.
    cwd: ?[]const u8 = null,
    /// Absolute directory captured at load time.
    effective_cwd: ?[]const u8 = null,
    /// Task-level workspace sync spec for remote jobs.
    sync: ?SyncSpec = null,
    /// Path of the task file for this task.
    file_path: ?[]const u8 = null,
    /// All task triggers. Any trigger firing runs the task.
    triggers: std.ArrayListUnmanaged(Trigger) = .empty,
    /// All the jobs for the task. Mapped by the job names.
    jobs: std.StringArrayHashMapUnmanaged(Job),

    pub fn init(gpa: std.mem.Allocator, name: []const u8) !*Task {
        const task = try gpa.create(Task);
        task.* = .{
            .name = try gpa.dupe(u8, name),
            .jobs = .{},
        };
        return task;
    }

    pub fn deinit(self: *Task, gpa: std.mem.Allocator) void {
        var it = self.jobs.iterator();
        while (it.next()) |entry| entry.value_ptr.*.deinit(gpa);
        self.jobs.deinit(gpa);

        if (self.cwd) |path| gpa.free(path);
        if (self.effective_cwd) |path| gpa.free(path);
        if (self.file_path) |path| gpa.free(path);
        if (self.sync) |s| s.deinit(gpa);
        for (self.triggers.items) |trigger| trigger.deinit(gpa);
        self.triggers.deinit(gpa);
        gpa.free(self.name);
        gpa.destroy(self);
    }

    /// Check if the task has any triggers.
    pub fn hasTriggers(self: *const Task) bool {
        return self.triggers.items.len > 0;
    }

    /// Add a new trigger for the task. The trigger fields should be
    /// allocated before.
    pub fn addTrigger(self: *Task, gpa: std.mem.Allocator, trigger: Trigger) !void {
        errdefer trigger.deinit(gpa);
        try self.triggers.append(gpa, trigger);
    }

    pub fn findJob(self: *Task, job_name: []const u8) ?*Job {
        return self.jobs.getPtr(job_name);
    }

    /// Add a new job for the task. The job fields should be allocated before.
    pub fn addJob(self: *Task, gpa: std.mem.Allocator, job: Job) !void {
        const gop = try self.jobs.getOrPut(gpa, job.name);
        if (gop.found_existing) return error.DuplicateJobName;
        gop.value_ptr.* = job;
    }

    pub fn workingDir(self: *const Task) ?[]const u8 {
        return self.effective_cwd orelse self.cwd;
    }

    /// Resolve task-defined watches against the execution directory.
    pub fn resolveWatchPaths(self: *Task, io: std.Io, gpa: std.mem.Allocator) !void {
        for (self.triggers.items) |*t| {
            if (t.* != .watch) continue;
            const resolved = try t.watch.resolve(io, gpa, self.workingDir());
            gpa.free(t.watch.path);
            t.watch = resolved;
        }
    }

    /// Convert a task to YAML.
    pub fn toYaml(task: *const Task, gpa: std.mem.Allocator) ![]const u8 {
        var output: std.Io.Writer.Allocating = .init(gpa);
        defer output.deinit();
        const writer = &output.writer;

        try appendYamlField(writer, 0, "name", task.name);
        if (task.id.custom) try appendYamlField(writer, 0, "id", task.id.fmt());
        if (task.cwd) |cwd| try appendYamlField(writer, 0, "cwd", cwd);
        if (task.sync) |s| try appendYamlSyncBlock(writer, 0, s);

        if (task.triggers.items.len > 0) {
            try writer.writeAll("on:\n");
            // Group triggers by kind
            var scratch: [64]u8 = undefined;
            const kinds = std.meta.tags(Trigger.Kind);
            inline for (kinds) |kind| {
                const count = countKind(task.triggers.items, kind);
                if (count != 0) blk: {
                    const key = @tagName(kind);
                    if (count == 1) {
                        // Find the single trigger of this kind
                        for (task.triggers.items) |trigger| {
                            if (trigger != kind) continue;
                            switch (trigger) {
                                .watch => |w| if (!w.recursive) {
                                    try appendYamlField(writer, 1, key, w.path);
                                } else {
                                    try appendYamlKey(writer, 1, key);
                                    try appendYamlField(writer, 2, "path", w.path);
                                    try writer.writeAll("    recursive: true\n");
                                },
                                .interval => |i| try appendYamlField(
                                    writer,
                                    1,
                                    key,
                                    try i.fmt(&scratch),
                                ),
                                .time => |time| try appendYamlField(
                                    writer,
                                    1,
                                    key,
                                    try time.fmt(&scratch),
                                ),
                            }
                            break;
                        }
                    } else {
                        try appendYamlKey(writer, 1, key);
                        for (task.triggers.items) |trigger| {
                            if (trigger != kind) continue;
                            try appendYamlTriggerListValue(writer, 2, trigger);
                        }
                    }
                    break :blk;
                }
            }
        }

        if (task.jobs.count() > 0) {
            try writer.writeAll("\njobs:\n");
            var it = task.jobs.iterator();
            while (it.next()) |e| {
                const job = e.value_ptr.*;
                try writer.writeAll("  ");
                try writer.writeAll(job.name);
                try writer.writeAll(":\n");

                if (job.steps.len == 0) {
                    try writer.writeAll("    steps: []\n");
                } else {
                    try writer.writeAll("    steps:\n");
                    for (job.steps) |step| switch (step) {
                        .command => |c| {
                            if (c.exit_code == 0) {
                                try writer.writeAll("      - command: ");
                                try appendYamlQuotedLine(writer, c.value);
                            } else {
                                try writer.writeAll("      - command:\n");
                                try writer.writeAll("          run: ");
                                try appendYamlQuotedLine(writer, c.value);
                                try writer.print("          exit_code: {d}\n", .{c.exit_code});
                            }
                        },
                    };
                }

                switch (job.run_on) {
                    .local => try writer.writeAll("    run_on: local\n"),
                    .remote => |r| {
                        try writer.writeAll("    run_on:\n      type: remote\n");
                        try appendYamlField(writer, 3, "name", r.name);
                        if (r.addr) |addr| try appendYamlField(writer, 3, "addr", addr);
                    },
                }

                if (job.sync) |s| try appendYamlSyncBlock(writer, 2, s);
                if (job.artifacts.len > 0) {
                    try appendYamlKey(writer, 2, "artifacts");
                    for (job.artifacts) |artifact| {
                        try writer.splatByteAll(' ', yaml_indent_spaces * 3);
                        try writer.writeAll("- name: ");
                        try appendYamlQuotedLine(writer, artifact.name);
                        try writer.splatByteAll(' ', yaml_indent_spaces * 4);
                        try writer.writeAll("path: ");
                        try appendYamlQuotedLine(writer, artifact.path);
                        if (artifact.when != .success) {
                            try writer.splatByteAll(' ', yaml_indent_spaces * 4);
                            try writer.writeAll("when: ");
                            try writer.writeAll(@tagName(artifact.when));
                            try writer.writeByte('\n');
                        }
                    }
                }

                if (job.deps) |deps| {
                    try writer.writeAll("    deps: [");
                    for (deps, 0..) |dep, i| {
                        if (i > 0) try writer.writeAll(", ");
                        try appendYamlQuotedString(writer, dep);
                    }
                    try writer.writeAll("]\n");
                }
            }
        }

        return try output.toOwnedSlice();
    }

    fn appendYamlField(
        writer: *std.Io.Writer,
        indent_level: usize,
        key: []const u8,
        value: []const u8,
    ) !void {
        try writer.splatByteAll(' ', yaml_indent_spaces * indent_level);
        try writer.writeAll(key);
        try writer.writeAll(": ");
        try appendYamlQuotedLine(writer, value);
    }

    fn appendYamlKey(
        writer: *std.Io.Writer,
        indent_level: usize,
        key: []const u8,
    ) !void {
        try writer.splatByteAll(' ', yaml_indent_spaces * indent_level);
        try writer.writeAll(key);
        try writer.writeAll(":\n");
    }

    /// Write a list item value of a trigger under its key.
    fn appendYamlTriggerListValue(
        writer: *std.Io.Writer,
        indent_level: usize,
        trigger: Trigger,
    ) !void {
        var scratch: [64]u8 = undefined;
        try writer.splatByteAll(' ', yaml_indent_spaces * indent_level);
        switch (trigger) {
            .watch => |w| {
                if (!w.recursive) {
                    try writer.writeAll("- ");
                    try appendYamlQuotedLine(writer, w.path);
                } else {
                    // Map item
                    try writer.writeAll("- ");
                    try appendYamlField(writer, 0, "path", w.path);
                    try writer.splatByteAll(
                        ' ',
                        yaml_indent_spaces * (indent_level + 1),
                    );
                    try writer.writeAll("recursive: true\n");
                }
            },
            .interval => |i| {
                try writer.writeAll("- ");
                try appendYamlQuotedLine(writer, try i.fmt(&scratch));
            },
            .time => |time| {
                try writer.writeAll("- ");
                try appendYamlQuotedLine(writer, try time.fmt(&scratch));
            },
        }
    }

    fn appendYamlQuotedLine(writer: *std.Io.Writer, value: []const u8) !void {
        try appendYamlQuotedString(writer, value);
        try writer.writeByte('\n');
    }

    /// Write a `sync` configuration block under its key.
    fn appendYamlSyncBlock(
        writer: *std.Io.Writer,
        indent_level: usize,
        config: SyncSpec,
    ) !void {
        try appendYamlKey(writer, indent_level, "sync");
        try appendYamlField(writer, indent_level + 1, "root", config.root);
        try writer.splatByteAll(' ', yaml_indent_spaces * (indent_level + 1));
        try writer.writeAll("mode: ");
        try writer.writeAll(@tagName(config.mode));
        try writer.writeByte('\n');
        try writer.splatByteAll(' ', yaml_indent_spaces * (indent_level + 1));
        try writer.writeAll("direction: ");
        try writer.writeAll(@tagName(config.direction));
        try writer.writeByte('\n');
        if (config.exclude.len > 0) {
            try writer.splatByteAll(' ', yaml_indent_spaces * (indent_level + 1));
            try writer.writeAll("exclude: [");
            for (config.exclude, 0..) |pattern, i| {
                if (i > 0) try writer.writeAll(", ");
                try appendYamlQuotedString(writer, pattern);
            }
            try writer.writeAll("]\n");
        }
    }

    fn appendYamlQuotedString(writer: *std.Io.Writer, value: []const u8) !void {
        try writer.writeByte('"');
        for (value) |char| switch (char) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0...8, 11...12, 14...31, 127 => {
                try writer.print("\\x{x:0>2}", .{char});
            },
            else => try writer.writeByte(char),
        };
        try writer.writeByte('"');
    }
};

pub const Trigger = union(enum) {
    watch: WatchSpec,
    interval: date.Time,
    time: date.Time,

    pub const Kind = std.meta.Tag(@This());

    pub const WatchSpec = struct {
        /// File path or directory to watch.
        path: []const u8,
        /// If `path` is a directory, watch all subdirectories too.
        recursive: bool = false,

        /// Return an owned copy with the path resolved against base.
        pub fn resolve(self: WatchSpec, io: std.Io, gpa: std.mem.Allocator, base: ?[]const u8) !WatchSpec {
            return .{
                .path = try normalizePath(io, gpa, self.path, .{ .base = base }),
                .recursive = self.recursive,
            };
        }
    };

    /// Check if the two triggers are equal. Watch paths are compared
    /// literally.
    pub fn eql(self: Trigger, other: Trigger) bool {
        if (std.meta.activeTag(self) != std.meta.activeTag(other)) return false;
        switch (self) {
            .watch => |w| return w.recursive == other.watch.recursive and
                std.mem.eql(u8, w.path, other.watch.path),
            .interval => |i| return std.meta.eql(i, other.interval),
            .time => |t| return std.meta.eql(t, other.time),
        }
    }

    /// Allocate a copy of the trigger.
    pub fn dupe(self: Trigger, gpa: std.mem.Allocator) !Trigger {
        switch (self) {
            .watch => |w| return .{ .watch = .{
                .path = try gpa.dupe(u8, w.path),
                .recursive = w.recursive,
            } },
            .interval => |i| return .{ .interval = i },
            .time => |t| return .{ .time = t },
        }
    }

    pub fn deinit(self: Trigger, gpa: std.mem.Allocator) void {
        switch (self) {
            .watch => |w| gpa.free(w.path),
            else => {},
        }
    }
};

/// Build the execution directory without following symlinks.
/// The caller owns the returned absolute path.
pub fn resolveCwd(
    io: std.Io,
    gpa: std.mem.Allocator,
    declared: ?[]const u8,
    caller: ?[]const u8,
) ![]u8 {
    if (declared) |path| {
        if (std.fs.path.isAbsolute(path)) return gpa.dupe(u8, path);
    }
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = caller orelse blk: {
        const n = std.Io.Dir.cwd().realPathFile(io, ".", &buf) catch return error.CwdUnavailable;
        break :blk buf[0..n];
    };
    if (!std.fs.path.isAbsolute(base)) return error.InvalidCallerCwd;
    return if (declared) |path| std.fs.path.join(gpa, &.{ base, path }) else gpa.dupe(u8, base);
}

pub const NormalizePathOptions = struct {
    /// Directory that relative paths resolve against. Defaults to the
    /// current working directory.
    base: ?[]const u8 = null,
};

/// Normalize a path to an absolute path.
pub fn normalizePath(
    io: std.Io,
    gpa: std.mem.Allocator,
    path: []const u8,
    options: NormalizePathOptions,
) ![]u8 {
    const lexical: []u8 = blk: {
        if (std.fs.path.isAbsolute(path)) {
            break :blk try std.fs.path.resolve(gpa, &.{path});
        }
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const base_dir: []const u8 = options.base orelse cwd: {
            const n = std.Io.Dir.cwd().realPathFile(io, ".", &cwd_buf) catch
                return error.CwdUnavailable;
            break :cwd cwd_buf[0..n];
        };
        const joined = try std.fs.path.join(gpa, &.{ base_dir, path });
        defer gpa.free(joined);
        break :blk try std.fs.path.resolve(gpa, &.{joined});
    };
    errdefer gpa.free(lexical);

    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real_len = std.Io.Dir.cwd().realPathFile(io, lexical, &real_buf) catch
        return lexical;
    const real = try gpa.dupe(u8, real_buf[0..real_len]);
    gpa.free(lexical);
    return real;
}

/// Count the triggers of the given kind.
fn countKind(triggers: []const Trigger, kind: Trigger.Kind) usize {
    var count: usize = 0;
    for (triggers) |trigger| {
        if (trigger == kind) count += 1;
    }
    return count;
}

/// When a declared artifact is collected.
pub const ArtifactWhen = enum(u8) {
    /// Collect only when the job succeeded. (Default)
    success = 0,
    /// Collect on every terminal result, including failures.
    always = 1,
    /// Collect only when the job failed.
    failure = 2,
};

/// A declared, named output of a job.
pub const ArtifactSpec = struct {
    /// Store name of the artifact.
    name: []const u8,
    /// Glob (`/`-separated) selecting the artifact files.
    path: []const u8,
    /// Collection policy of the artifact.
    when: ArtifactWhen = .success,

    /// Allocate a copy of the spec.
    pub fn dupe(self: ArtifactSpec, gpa: std.mem.Allocator) !ArtifactSpec {
        const name = try gpa.dupe(u8, self.name);
        errdefer gpa.free(name);
        const path = try gpa.dupe(u8, self.path);
        errdefer gpa.free(path);
        return .{ .name = name, .path = path, .when = self.when };
    }

    pub fn deinit(self: ArtifactSpec, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.path);
    }

    /// Whether an artifact of a job with the terminal `success` result
    /// is collected.
    pub fn isSelected(self: ArtifactSpec, success: bool) bool {
        return switch (self.when) {
            .always => true,
            .success => success,
            .failure => !success,
        };
    }
};

/// Deinitialize a slice of artifact specs.
pub fn freeArtifactSpecs(gpa: std.mem.Allocator, specs: []const ArtifactSpec) void {
    for (specs) |spec| spec.deinit(gpa);
    if (specs.len > 0) gpa.free(specs);
}

/// Workspace sync mode of remote jobs.
pub const SyncMode = enum(u8) {
    /// No transfer (dispatch only).
    none = 0,
    /// A transfer into a per-run staging dir. Deleted after the run.
    ephemeral = 1,
    /// A transfer into a reused workspace. Only changes are sent.
    persistent = 2,
};

/// Direction of a workspace sync.
pub const SyncDirection = enum(u8) {
    /// Manager sends the workspace to the agent before the job runs.
    push = 1,
    /// Agent sends workspace results back to the manager.
    pull = 2,
    /// Push before the run and pull after it. Run as two one-way
    /// transfers over the same root.
    both = 3,
};

/// Compression of bulk data in transit between manager and runner.
pub const SyncCompression = enum(u8) {
    none = 0,
    zlib = 1,
};

/// Workspace sync specification of remote jobs.
pub const SyncSpec = struct {
    /// Manager-side root of the transfer, relative to the task cwd.
    /// This is the source for push and the destination for pull.
    root: []const u8 = ".",
    /// Workspace lifetime on the agent.
    mode: SyncMode = .ephemeral,
    /// Which way data flows for this transfer.
    direction: SyncDirection = .push,
    /// Override the runner connection's compression default.
    compression: ?SyncCompression = null,
    /// Glob patterns (`/`-separated, workspace-relative) excluded
    /// from the transfer.
    exclude: []const []const u8 = &.{},

    /// Allocate a copy of the spec.
    pub fn dupe(self: SyncSpec, gpa: std.mem.Allocator) !SyncSpec {
        const root = try gpa.dupe(u8, self.root);
        errdefer gpa.free(root);
        var exclude: []const []const u8 = &.{};
        if (self.exclude.len > 0) {
            const patterns = try gpa.alloc([]const u8, self.exclude.len);
            errdefer gpa.free(patterns);
            var owned: usize = 0;
            errdefer for (patterns[0..owned]) |pattern| gpa.free(pattern);
            for (self.exclude, 0..) |pattern, i| {
                patterns[i] = try gpa.dupe(u8, pattern);
                owned = i + 1;
            }
            exclude = patterns;
        }
        return .{
            .root = root,
            .mode = self.mode,
            .direction = self.direction,
            .compression = self.compression,
            .exclude = exclude,
        };
    }

    pub fn deinit(self: SyncSpec, gpa: std.mem.Allocator) void {
        gpa.free(self.root);
        for (self.exclude) |pattern| gpa.free(pattern);
        if (self.exclude.len > 0) gpa.free(self.exclude);
    }

    pub fn pullsWorkspace(self: SyncSpec) bool {
        return self.mode != .none and
            (self.direction == .pull or self.direction == .both);
    }
};

pub const RemoteRunSpec = struct {
    /// Registered agent name.
    name: []const u8,
    /// Optional address of the runner agent (IPv4).
    addr: ?[]const u8 = null,
};

pub const RunLocation = union(enum) {
    local,
    remote: RemoteRunSpec,

    /// Allocate the needed fields.
    pub fn dupe(rl: RunLocation, gpa: std.mem.Allocator) !RunLocation {
        return switch (rl) {
            .local => .local,
            .remote => |r| .{ .remote = .{
                .name = try gpa.dupe(u8, r.name),
                .addr = if (r.addr) |a| try gpa.dupe(u8, a) else null,
            } },
        };
    }

    pub fn deinit(rl: RunLocation, gpa: std.mem.Allocator) void {
        switch (rl) {
            .remote => |r| {
                gpa.free(r.name);
                if (r.addr) |a| gpa.free(a);
            },
            else => {},
        }
    }
};

pub const Job = struct {
    name: []const u8,
    steps: []Step = undefined,
    deps: ?[]const []const u8 = null,
    run_on: RunLocation = .local,
    /// Job-level sync spec. Overrides the task-level `sync`.
    sync: ?SyncSpec = null,
    /// Declared outputs of the job, collected after the job finishes.
    artifacts: []ArtifactSpec = &.{},

    pub fn deinit(self: Job, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        self.run_on.deinit(gpa);
        if (self.sync) |s| s.deinit(gpa);
        freeArtifactSpecs(gpa, self.artifacts);
        if (self.deps) |deps| {
            for (deps) |dep| gpa.free(dep);
            gpa.free(deps);
        }
        for (self.steps) |step| step.deinit(gpa);
        gpa.free(self.steps);
    }
};

/// One step of a job.
pub const Step = union(enum) {
    command: CommandStep,

    pub const CommandStep = struct {
        value: []const u8,
        /// The expected exit code of the command step.
        exit_code: i32 = 0,

        /// Check if the given process exit code matches the expected exit code.
        pub fn success(self: CommandStep, code: i32) bool {
            return self.exit_code == code;
        }
    };

    pub fn deinit(self: Step, gpa: std.mem.Allocator) void {
        switch (self) {
            .command => |c| gpa.free(c.value),
        }
    }

    pub fn copy(self: Step, gpa: std.mem.Allocator) !Step {
        return switch (self) {
            .command => |c| .{ .command = .{
                .value = try gpa.dupe(u8, c.value),
                .exit_code = c.exit_code,
            } },
        };
    }
};

pub const Id = struct {
    value: u64 = 0,
    bytes: [MAX_LEN]u8 = @splat(0),
    len: u8 = 0,
    custom: bool = false,

    pub const MAX_LEN = 16;

    fn validateCustom(raw: []const u8) !void {
        if (raw.len == 0) return error.EmptyIdValue;
        if (raw.len > MAX_LEN) return error.IdTooLong;
        for (raw) |c| {
            if (std.ascii.isAlphanumeric(c)) continue;
            switch (c) {
                '_', '-', '.' => continue,
                else => return error.InvalidIdCharacter,
            }
        }
    }

    /// Make a custom ID from a string value.
    pub fn fromCustom(raw: []const u8) !Id {
        const trimmed = std.mem.trim(u8, raw, " \t\n\r");
        try validateCustom(trimmed);
        var id: Id = .{
            .value = std.hash.XxHash64.hash(0, trimmed),
            .len = @intCast(trimmed.len),
            .custom = true,
        };
        @memcpy(id.bytes[0..trimmed.len], trimmed);
        return id;
    }

    /// Derive the ID from the task file path.
    pub fn fromPath(path: []const u8) Id {
        var id: Id = .{ .value = std.hash.XxHash64.hash(0, path) };
        const hex = std.fmt.bufPrint(&id.bytes, "{x}", .{id.value}) catch unreachable;
        id.len = @intCast(hex.len);
        return id;
    }

    /// The returned slice borrows this ID's storage.
    pub fn fmt(self: *const Id) []const u8 {
        if (self.len == 0) return "0";
        return self.bytes[0..self.len];
    }
};

test "task_to_yaml" {
    const gpa = std.testing.allocator;
    var t = try Task.init(gpa, "test");
    defer t.deinit(gpa);
    t.id = try .fromCustom("custom-id");
    try t.addTrigger(gpa, .{
        .watch = .{ .path = try gpa.dupe(u8, "src/main.zig") },
    });

    var steps = try std.ArrayList(Step).initCapacity(gpa, 2);

    try t.addJob(gpa, .{
        .name = try gpa.dupe(u8, "job1"),
        .run_on = .local,
        .steps = try steps.toOwnedSlice(gpa),
    });

    try steps.append(gpa, .{ .command = .{
        .value = try gpa.dupe(u8, "ls"),
    } });
    try steps.append(gpa, .{ .command = .{
        .value = try gpa.dupe(u8, "echo"),
    } });
    var deps1 = try gpa.alloc([]const u8, 1);
    deps1[0] = try gpa.dupe(u8, t.jobs.values()[0].name);
    try t.addJob(gpa, .{
        .name = try gpa.dupe(u8, "job2"),
        .run_on = .local,
        .steps = try steps.toOwnedSlice(gpa),
        .deps = deps1,
    });

    try steps.append(gpa, .{ .command = .{
        .value = try gpa.dupe(u8, "zig build"),
    } });
    var deps = try gpa.alloc([]const u8, 2);
    deps[0] = try gpa.dupe(u8, t.jobs.values()[0].name);
    deps[1] = try gpa.dupe(u8, t.jobs.values()[1].name);
    try t.addJob(gpa, .{
        .name = try gpa.dupe(u8, "job3"),
        .run_on = .{ .remote = .{
            .name = try gpa.dupe(u8, "runner1"),
            .addr = try gpa.dupe(u8, "127.0.0.1"),
        } },
        .steps = try steps.toOwnedSlice(gpa),
        .deps = deps,
    });

    const expected_str =
        \\name: "test"
        \\id: "custom-id"
        \\on:
        \\  watch: "src/main.zig"
        \\
        \\jobs:
        \\  job1:
        \\    steps: []
        \\    run_on: local
        \\  job2:
        \\    steps:
        \\      - command: "ls"
        \\      - command: "echo"
        \\    run_on: local
        \\    deps: ["job1"]
        \\  job3:
        \\    steps:
        \\      - command: "zig build"
        \\    run_on:
        \\      type: remote
        \\      name: "runner1"
        \\      addr: "127.0.0.1"
        \\    deps: ["job1", "job2"]
        \\
    ;

    const task_str = try t.toYaml(gpa);
    defer gpa.free(task_str);
    try std.testing.expectEqualStrings(expected_str, task_str);
}

test "task_to_yaml_escaped" {
    const gpa = std.testing.allocator;
    var t = try Task.init(gpa, "task: \"quoted\"\\name");
    defer t.deinit(gpa);
    t.id = try .fromCustom("id-value");
    t.cwd = try gpa.dupe(u8, ".");
    try t.addTrigger(gpa, .{ .interval = .{ .h = 0, .min = 0, .sec = 1, .ms = 234 } });

    var deps = try gpa.alloc([]const u8, 1);
    deps[0] = try gpa.dupe(u8, "job:one");
    var steps = try gpa.alloc(Step, 1);
    steps[0] = .{ .command = .{
        .value = try gpa.dupe(u8, "printf \\\"hello\\\"\\nnext"),
    } };
    try t.addJob(gpa, .{
        .name = try gpa.dupe(u8, "job-one"),
        .steps = steps,
        .deps = deps,
        .run_on = .{ .remote = .{
            .name = try gpa.dupe(u8, "runner:one"),
        } },
    });

    const expected =
        \\name: "task: \"quoted\"\\name"
        \\id: "id-value"
        \\cwd: "."
        \\on:
        \\  interval: "00:00:01.234"
        \\
        \\jobs:
        \\  job-one:
        \\    steps:
        \\      - command: "printf \\\"hello\\\"\\nnext"
        \\    run_on:
        \\      type: remote
        \\      name: "runner:one"
        \\    deps: ["job:one"]
        \\
    ;

    const text = try t.toYaml(gpa);
    defer gpa.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

test "task_to_yaml_multiple_triggers" {
    const gpa = std.testing.allocator;
    var t = try Task.init(gpa, "multi");
    defer t.deinit(gpa);
    try t.addTrigger(gpa, .{ .time = .{ .h = 8, .min = 30, .sec = 0, .ms = 0 } });
    try t.addTrigger(gpa, .{ .time = .{ .h = 17, .min = 45, .sec = 0, .ms = 0 } });
    try t.addTrigger(gpa, .{
        .watch = .{ .path = try gpa.dupe(u8, "src") },
    });
    try t.addTrigger(gpa, .{
        .watch = .{
            .path = try gpa.dupe(u8, "docs"),
            .recursive = true,
        },
    });

    const expected =
        \\name: "multi"
        \\on:
        \\  watch:
        \\    - "src"
        \\    - path: "docs"
        \\      recursive: true
        \\  time:
        \\    - "08:30:00"
        \\    - "17:45:00"
        \\
    ;
    const text = try t.toYaml(gpa);
    defer gpa.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

test "task_to_yaml_sync" {
    const gpa = std.testing.allocator;
    var t = try Task.init(gpa, "sync-task");
    defer t.deinit(gpa);
    t.sync = .{
        .root = try gpa.dupe(u8, "src"),
        .mode = .persistent,
        .exclude = try ownedExclude(gpa, &.{ ".zig-cache", "node_modules" }),
    };

    var steps = try gpa.alloc(Step, 1);
    steps[0] = .{ .command = .{ .value = try gpa.dupe(u8, "ls") } };
    try t.addJob(gpa, .{
        .name = try gpa.dupe(u8, "job1"),
        .steps = steps,
        .sync = .{ .root = try gpa.dupe(u8, ".") },
    });

    const expected =
        \\name: "sync-task"
        \\sync:
        \\  root: "src"
        \\  mode: persistent
        \\  direction: push
        \\  exclude: [".zig-cache", "node_modules"]
        \\
        \\jobs:
        \\  job1:
        \\    steps:
        \\      - command: "ls"
        \\    run_on: local
        \\    sync:
        \\      root: "."
        \\      mode: ephemeral
        \\      direction: push
        \\
    ;

    const text = try t.toYaml(gpa);
    defer gpa.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

/// Allocate owned copies of the given glob patterns.
fn ownedExclude(gpa: std.mem.Allocator, patterns: []const []const u8) ![]const []const u8 {
    const out = try gpa.alloc([]const u8, patterns.len);
    for (patterns, 0..) |pattern, i| out[i] = try gpa.dupe(u8, pattern);
    return out;
}

test "task_to_yaml_exit_code" {
    const gpa = std.testing.allocator;
    var t = try Task.init(gpa, "exit-task");
    defer t.deinit(gpa);

    var steps = try gpa.alloc(Step, 2);
    steps[0] = .{ .command = .{
        .value = try gpa.dupe(u8, "echo"),
    } };
    steps[1] = .{ .command = .{
        .value = try gpa.dupe(u8, "grep -q match file.txt"),
        .exit_code = 1,
    } };
    try t.addJob(gpa, .{
        .name = try gpa.dupe(u8, "job1"),
        .steps = steps,
    });

    const expected =
        \\name: "exit-task"
        \\
        \\jobs:
        \\  job1:
        \\    steps:
        \\      - command: "echo"
        \\      - command:
        \\          run: "grep -q match file.txt"
        \\          exit_code: 1
        \\    run_on: local
        \\
    ;

    const text = try t.toYaml(gpa);
    defer gpa.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

test "task_to_yaml_artifacts" {
    const gpa = std.testing.allocator;
    var t = try Task.init(gpa, "artifact-task");
    defer t.deinit(gpa);

    var steps = try gpa.alloc(Step, 1);
    steps[0] = .{ .command = .{ .value = try gpa.dupe(u8, "zig build") } };
    const artifacts = try gpa.alloc(ArtifactSpec, 2);
    artifacts[0] = .{
        .name = try gpa.dupe(u8, "out"),
        .path = try gpa.dupe(u8, "zig-out/bin"),
    };
    artifacts[1] = .{
        .name = try gpa.dupe(u8, "logs"),
        .path = try gpa.dupe(u8, "build/logs/*.log"),
        .when = .always,
    };
    try t.addJob(gpa, .{
        .name = try gpa.dupe(u8, "job1"),
        .steps = steps,
        .artifacts = artifacts,
    });

    const expected =
        \\name: "artifact-task"
        \\
        \\jobs:
        \\  job1:
        \\    steps:
        \\      - command: "zig build"
        \\    run_on: local
        \\    artifacts:
        \\      - name: "out"
        \\        path: "zig-out/bin"
        \\      - name: "logs"
        \\        path: "build/logs/*.log"
        \\        when: always
        \\
    ;

    const text = try t.toYaml(gpa);
    defer gpa.free(text);
    try std.testing.expectEqualStrings(expected, text);
}
