const std = @import("std");
const task = @import("task.zig");
const date = @import("../util/date.zig");
const paths = @import("../util/paths.zig");
const yaml = @import("yaml");

const Task = task.Task;

pub const ParseError = error{
    InvalidFileFormat,
    MissingRequiredField,
    EmptyTaskFile,
    UnnamedTask,
    InvalidId,
    InvalidTaskCwd,
    CwdNotFound,
    CwdNotDirectory,
    UnknownDependency,
    DuplicateJobName,
    DuplicateKey,
    InvalidStep,
    InvalidStepKind,
    InvalidFieldType,
    InvalidFieldName,
    InvalidFieldValue,
    InvalidTrigger,
    InvalidTriggerHour,
    InvalidTriggerMin,
    InvalidTriggerSec,
    InvalidTriggerMs,
    MissingRunLocation,
    InvalidRunOnType,
    InvalidRemoteRunner,
    MissingRunnerName,
    InvalidRunnerAddr,
    InvalidRunnerType,
    InvalidRunnerName,
    InvalidExitCode,
    InvalidSyncRoot,
    InvalidSyncMode,
    InvalidSyncDirection,
    InvalidSyncCompression,
    InvalidSyncExclude,
    InvalidArtifactName,
    InvalidArtifactPath,
    InvalidArtifactWhen,
    DuplicateArtifactName,
};

const VALID_TASK_FIELDS = makeVoidSet(
    &[_][]const u8{ "name", "id", "on", "jobs", "cwd", "sync" },
);
const VALID_TRIGGER_FIELDS = makeVoidSet(
    &[_][]const u8{ "watch", "time", "interval" },
);
const VALID_WATCH_FIELDS = makeVoidSet(
    &[_][]const u8{ "path", "recursive" },
);
const VALID_JOB_FIELDS = makeVoidSet(
    &[_][]const u8{ "steps", "deps", "run_on", "sync", "artifacts" },
);
const VALID_RUN_LOC_FIELDS = makeVoidSet(
    &[_][]const u8{ "type", "name", "addr" },
);
const VALID_SYNC_FIELDS = makeVoidSet(
    &[_][]const u8{ "root", "mode", "direction", "compression", "exclude" },
);
const VALID_ARTIFACT_FIELDS = makeVoidSet(
    &[_][]const u8{ "name", "path", "when" },
);
const VALID_STEP_FIELDS = makeVoidSet(
    &[_][]const u8{ "run", "exit_code" },
);

/// Optional diagnostics for parsing.
pub const ParseDiag = struct {
    err: ?anyerror = null,
    /// Field path that caused the error.
    field: ?[]u8 = null,
    /// Additional error info.
    message: ?[]u8 = null,

    pub fn deinit(self: *ParseDiag, gpa: std.mem.Allocator) void {
        if (self.field) |f| gpa.free(f);
        if (self.message) |m| gpa.free(m);
        self.* = .{};
    }

    /// Allocate memory for the field path where the error occurred
    /// and additional error information.
    fn set(
        self: *ParseDiag,
        gpa: std.mem.Allocator,
        err: anyerror,
        field: ?[]const u8,
        message: ?[]const u8,
    ) !void {
        self.err = err;

        if (self.field) |f| gpa.free(f);
        self.field = if (field) |s| try gpa.dupe(u8, s) else null;

        if (self.message) |m| gpa.free(m);
        self.message = if (message) |s| try gpa.dupe(u8, s) else null;
    }

    /// Allocate memory for the field path where the error occurred
    /// and store additional error information.
    fn setOwned(
        self: *ParseDiag,
        gpa: std.mem.Allocator,
        err: anyerror,
        field: ?[]const u8,
        owned_message: ?[]u8,
    ) !void {
        self.err = err;

        if (self.field) |f| gpa.free(f);
        self.field = if (field) |s| try gpa.dupe(u8, s) else null;

        if (self.message) |m| gpa.free(m);
        self.message = owned_message;
    }

    /// Allocate memory for the field path where the error occurred
    /// and additional error information.
    fn setFmt(
        self: *ParseDiag,
        gpa: std.mem.Allocator,
        err: anyerror,
        field: ?[]const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) !void {
        const msg = try std.fmt.allocPrint(gpa, fmt, args);
        try self.setOwned(gpa, err, field, msg);
    }
};

fn diagSet(
    diag: ?*ParseDiag,
    gpa: std.mem.Allocator,
    err: anyerror,
    field: ?[]const u8,
    message: ?[]const u8,
) void {
    const d = diag orelse return;
    d.set(gpa, err, field, message) catch {};
}

fn diagSetFmt(
    diag: ?*ParseDiag,
    gpa: std.mem.Allocator,
    err: anyerror,
    field: ?[]const u8,
    comptime fmt: []const u8,
    args: anytype,
) void {
    const d = diag orelse return;
    d.setFmt(gpa, err, field, fmt, args) catch {};
}

const ParseCtx = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    diag: ?*ParseDiag,

    /// Prefix path parts. Only joined and allocated on error.
    parts: [16][]const u8 = undefined,
    parts_len: u8 = 0,

    fn init(io: std.Io, gpa: std.mem.Allocator, diag: ?*ParseDiag) ParseCtx {
        return .{ .io = io, .gpa = gpa, .diag = diag };
    }

    /// Add a path part to the context.
    fn at(self: ParseCtx, part: []const u8) ParseCtx {
        std.debug.assert(self.parts_len < self.parts.len);
        var out = self;
        if (out.parts_len < out.parts.len) {
            out.parts[out.parts_len] = part;
            out.parts_len += 1;
        }
        return out;
    }

    /// Allocate a field path from the existing parts and add
    /// the leaf to the end of the path.
    ///
    /// Only used when `diag != null`.
    /// Does not add the leaf to the end of the parts list in context.
    fn joinAlloc(self: ParseCtx, leaf: ?[]const u8) error{OutOfMemory}!?[]u8 {
        if (self.diag == null) return null;

        const seg_n: usize = @as(usize, self.parts_len) + @intFromBool(leaf != null);
        if (seg_n == 0) return null;

        var total: usize = 0;
        for (self.parts[0..self.parts_len]) |p| total += p.len;
        if (leaf) |l| total += l.len;
        total += seg_n - 1; // For '.' separators

        const buf = try self.gpa.alloc(u8, total);

        var i: usize = 0;
        for (self.parts[0..self.parts_len]) |p| {
            if (i > 0) {
                buf[i] = '.';
                i += 1;
            }
            @memcpy(buf[i .. i + p.len], p);
            i += p.len;
        }
        if (leaf) |l| {
            if (i > 0) {
                buf[i] = '.';
                i += 1;
            }
            @memcpy(buf[i .. i + l.len], l);
            i += l.len;
        }
        return buf;
    }

    /// Allocate error diagnostics at the current location if `diag` is not null.
    /// Returns the same error.
    fn fail(self: ParseCtx, err: ParseError, leaf: ?[]const u8, msg: []const u8) ParseError {
        const tmp = self.joinAlloc(leaf) catch null;
        defer if (tmp) |t| self.gpa.free(t);
        const field: ?[]const u8 = if (tmp) |t| t else leaf;
        diagSet(self.diag, self.gpa, err, field, msg);
        return err;
    }

    /// Allocate error diagnostics at the given list index of a field.
    /// Returns the same error.
    ///
    /// The field path is pointed at the failing list item. An error message
    /// recorded while parsing the item itself is preserved.
    fn failIndex(
        self: ParseCtx,
        err: ParseError,
        comptime field: []const u8,
        index: usize,
    ) ParseError {
        // Copy the previous message
        const message: ?[]u8 = if (self.diag) |d|
            (if (d.message) |m| self.gpa.dupe(u8, m) catch null else null)
        else
            null;
        defer if (message) |m| self.gpa.free(m);

        const leaf = std.fmt.allocPrint(
            self.gpa,
            "{s}[{d}]",
            .{ field, index },
        ) catch return self.fail(err, field, message orelse "");
        defer self.gpa.free(leaf);

        const tmp = self.joinAlloc(leaf) catch null;
        defer if (tmp) |t| self.gpa.free(t);
        const field_path: ?[]const u8 = if (tmp) |t| t else leaf;
        diagSet(self.diag, self.gpa, err, field_path, message);
        return err;
    }

    /// Allocate error diagnostics at the current location if `diag` is not null.
    /// Returns the same error.
    fn failf(
        self: ParseCtx,
        err: ParseError,
        leaf: ?[]const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) ParseError {
        const tmp = self.joinAlloc(leaf) catch null;
        defer if (tmp) |t| self.gpa.free(t);
        const field: ?[]const u8 = if (tmp) |t| t else leaf;
        diagSetFmt(self.diag, self.gpa, err, field, fmt, args);
        return err;
    }
};

fn requireField(
    cx: ParseCtx,
    map: yaml.Yaml.Map,
    comptime field_name: []const u8,
) !yaml.Yaml.Value {
    return requireFieldErr(cx, map, field_name, ParseError.MissingRequiredField);
}

fn requireFieldErr(
    cx: ParseCtx,
    map: yaml.Yaml.Map,
    comptime field_name: []const u8,
    err: ParseError,
) !yaml.Yaml.Value {
    return map.get(field_name) orelse cx.at(field_name).failf(
        err,
        null,
        "Missing required field '{s}'",
        .{field_name},
    );
}

fn requireMap(cx: ParseCtx, v: yaml.Yaml.Value) !yaml.Yaml.Map {
    return v.asMap() orelse
        cx.fail(ParseError.InvalidFieldType, null, "Must be a map");
}

fn requireList(cx: ParseCtx, v: yaml.Yaml.Value) ![]yaml.Yaml.Value {
    return v.asList() orelse
        cx.fail(ParseError.InvalidFieldType, null, "Must be a list");
}

fn requireScalar(cx: ParseCtx, v: yaml.Yaml.Value) ![]const u8 {
    return requireScalarMsg(cx, v, "Must be a string");
}

fn requireScalarMsg(
    cx: ParseCtx,
    v: yaml.Yaml.Value,
    comptime msg: []const u8,
) ![]const u8 {
    return v.asScalar() orelse cx.fail(ParseError.InvalidFieldType, null, msg);
}

fn rejectUnknown(
    cx: ParseCtx,
    map: yaml.Yaml.Map,
    comptime valid_fields: std.StaticStringMap(void),
    err: ParseError,
) !void {
    if (firstUnknownField(map, valid_fields)) |unknown| {
        return cx.failf(err, unknown, "Unknown field '{s}'", .{unknown});
    }
}

/// Generate a static string map from the keys at compile time.
fn makeVoidSet(comptime keys: []const []const u8) std.StaticStringMap(void) {
    comptime var kvs: [keys.len]struct { []const u8, void } = undefined;
    inline for (keys, 0..) |k, i| kvs[i] = .{ k, {} };
    return std.StaticStringMap(void).initComptime(kvs);
}

/// Return the first unknown key in `map` that isn't in `valid_fields`.
fn firstUnknownField(
    map: yaml.Yaml.Map,
    valid_fields: std.StaticStringMap(void),
) ?[]const u8 {
    var it = map.iterator();
    while (it.next()) |e| {
        const field = e.key_ptr.*;
        if (valid_fields.get(field) == null) return field;
    }
    return null;
}

fn parseTask(
    cx: ParseCtx,
    caller_cwd: ?[]const u8,
    map: yaml.Yaml.Map,
) (ParseError || error{OutOfMemory})!*Task {
    try rejectUnknown(cx, map, VALID_TASK_FIELDS, ParseError.InvalidFieldName);

    // Task name
    const name: []const u8 = blk: {
        const nv = try requireField(cx, map, "name");
        const name = try requireScalar(cx.at("name"), nv);
        break :blk try parseStringFieldDiag(name, cx.at("name"));
    };

    // Custom ID
    const id_maybe: ?[]const u8 = blk: {
        const nv = map.get("id") orelse break :blk null;
        const id = try requireScalar(cx.at("id"), nv);
        break :blk try parseStringFieldDiag(id, cx.at("id"));
    };

    const cwd_maybe = if (map.get("cwd")) |nv| blk: {
        const field = cx.at("cwd");
        break :blk try parseStringFieldDiag(try requireScalar(field, nv), field);
    } else null;
    const effective_cwd = try resolveTaskCwd(cx.at("cwd"), cwd_maybe, caller_cwd);
    errdefer cx.gpa.free(effective_cwd);

    // Task-level sync spec
    const task_sync: ?task.SyncSpec = blk: {
        const sync_val = map.get("sync") orelse break :blk null;
        break :blk try parseSyncSpec(cx.at("sync"), sync_val);
    };
    errdefer if (task_sync) |s| s.deinit(cx.gpa);

    // Triggers
    var triggers: std.ArrayList(task.Trigger) = .empty;
    errdefer {
        for (triggers.items) |t| t.deinit(cx.gpa);
        triggers.deinit(cx.gpa);
    }
    if (map.get("on")) |on_val| {
        const on_cx = cx.at("on");
        const on = try requireMap(on_cx, on_val);
        triggers = try parseTriggers(on_cx, on);
    }

    // Parse all jobs
    var jobs = try parseJobs(cx, map);
    errdefer {
        var it = jobs.iterator();
        while (it.next()) |entry| entry.value_ptr.*.deinit(cx.gpa);
        jobs.deinit(cx.gpa);
    }

    const t = try Task.init(cx.gpa, name);
    errdefer t.deinit(cx.gpa);
    if (id_maybe) |id| t.id = task.Id.fromCustom(id) catch |err| {
        return cx.at("id").failf(
            ParseError.InvalidId,
            null,
            "Invalid id value '{s}' ({any})",
            .{ id, err },
        );
    };
    t.cwd = if (cwd_maybe) |cwd| try cx.gpa.dupe(u8, cwd) else null;
    t.effective_cwd = effective_cwd;
    t.sync = task_sync;
    t.triggers = triggers;
    t.jobs = jobs;
    return t;
}

/// Parse the task triggers.
fn parseTriggers(
    cx: ParseCtx,
    map: yaml.Yaml.Map,
) (ParseError || error{OutOfMemory})!std.ArrayListUnmanaged(task.Trigger) {
    var triggers: std.ArrayList(task.Trigger) = .empty;
    errdefer {
        for (triggers.items) |t| t.deinit(cx.gpa);
        triggers.deinit(cx.gpa);
    }

    try rejectUnknown(cx, map, VALID_TRIGGER_FIELDS, ParseError.InvalidTrigger);
    var kinds_seen: usize = 0;

    if (map.get("watch")) |watch_val| {
        kinds_seen += 1;
        const watch_cx = cx.at("watch");
        if (watch_val.asList()) |list| {
            if (list.len == 0) return watch_cx.fail(
                ParseError.InvalidTrigger,
                null,
                "Trigger list must not be empty",
            );
            for (list, 0..) |item, i| {
                const spec = parseWatchSpec(cx.gpa, watch_cx, item) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return cx.failIndex(@errorCast(err), "watch", i),
                };
                errdefer cx.gpa.free(spec.path);
                try triggers.append(cx.gpa, .{ .watch = spec });
            }
        } else {
            const spec = try parseWatchSpec(cx.gpa, watch_cx, watch_val);
            errdefer cx.gpa.free(spec.path);
            try triggers.append(cx.gpa, .{ .watch = spec });
        }
    }
    if (map.get("time")) |time_val| {
        kinds_seen += 1;
        const time_cx = cx.at("time");
        if (time_val.asList()) |list| {
            if (list.len == 0) return time_cx.fail(
                ParseError.InvalidTrigger,
                null,
                "Trigger list must not be empty",
            );
            for (list, 0..) |item, i| {
                const str = item.asScalar() orelse
                    return cx.failIndex(ParseError.InvalidFieldType, "time", i);
                const t = parseTimeDiag(str, time_cx) catch |err|
                    return cx.failIndex(err, "time", i);
                try triggers.append(cx.gpa, .{ .time = t });
            }
        } else {
            const str = try requireScalar(time_cx, time_val);
            const t = try parseTimeDiag(str, time_cx);
            try triggers.append(cx.gpa, .{ .time = t });
        }
    }
    if (map.get("interval")) |interval_val| {
        kinds_seen += 1;
        const interval_cx = cx.at("interval");
        if (interval_val.asList()) |list| {
            if (list.len == 0) return interval_cx.fail(
                ParseError.InvalidTrigger,
                null,
                "Trigger list must not be empty",
            );
            for (list, 0..) |item, i| {
                const str = item.asScalar() orelse
                    return cx.failIndex(ParseError.InvalidFieldType, "interval", i);
                const t = parseTimeDiag(str, interval_cx) catch |err|
                    return cx.failIndex(err, "interval", i);
                try triggers.append(cx.gpa, .{ .interval = t });
            }
        } else {
            const str = try requireScalar(interval_cx, interval_val);
            const t = try parseTimeDiag(str, interval_cx);
            try triggers.append(cx.gpa, .{ .interval = t });
        }
    }

    if (kinds_seen == 0) {
        return cx.fail(
            ParseError.InvalidTrigger,
            null,
            "Trigger must specify one of: watch, time, interval",
        );
    }
    return triggers;
}

/// Parse one watch trigger value. Either a path scalar or a map.
fn parseWatchSpec(
    gpa: std.mem.Allocator,
    watch_cx: ParseCtx,
    value: yaml.Yaml.Value,
) (ParseError || error{OutOfMemory})!task.Trigger.WatchSpec {
    if (value.asScalar()) |path_str| {
        return .{ .path = try gpa.dupe(u8, path_str), .recursive = false };
    }

    const wm = value.asMap() orelse return watch_cx.fail(
        ParseError.InvalidFieldType,
        null,
        "Field 'watch' must be a string, list or map",
    );

    try rejectUnknown(watch_cx, wm, VALID_WATCH_FIELDS, ParseError.InvalidTrigger);
    const path_val = try requireField(watch_cx, wm, "path");
    const path_str = try requireScalar(watch_cx.at("path"), path_val);
    _ = try parseStringFieldDiag(path_str, watch_cx.at("path"));

    var recursive: bool = false;
    if (wm.get("recursive")) |rval| {
        const rstr = try requireScalarMsg(
            watch_cx.at("recursive"),
            rval,
            "Must be a bool",
        );
        const trimmed = std.mem.trim(u8, rstr, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(trimmed, "true") or
            std.mem.eql(u8, trimmed, "1"))
        {
            recursive = true;
        } else if (std.ascii.eqlIgnoreCase(trimmed, "false") or
            std.mem.eql(u8, trimmed, "0"))
        {
            recursive = false;
        } else {
            return watch_cx.at("recursive").failf(
                ParseError.InvalidFieldValue,
                null,
                "Invalid bool value '{s}' (expected true/false)",
                .{rstr},
            );
        }
    }
    return .{ .path = try gpa.dupe(u8, path_str), .recursive = recursive };
}

/// Validate the execution directory while reporting the user-supplied path.
fn resolveTaskCwd(cx_cwd: ParseCtx, declared: ?[]const u8, caller: ?[]const u8) ![]u8 {
    const resolved = task.resolveCwd(cx_cwd.io, cx_cwd.gpa, declared, caller) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return cx_cwd.fail(ParseError.InvalidTaskCwd, null, "Invalid caller working directory"),
    };
    errdefer cx_cwd.gpa.free(resolved);
    if (declared == null and caller == null) return resolved;
    const path = declared orelse resolved;
    const stat = std.Io.Dir.cwd().statFile(cx_cwd.io, resolved, .{}) catch |err| {
        if (err == error.FileNotFound) {
            const fmt = "Working directory path not found: {s}";
            return cx_cwd.failf(ParseError.CwdNotFound, null, fmt, .{path});
        } else {
            const fmt = "Failed to open working directory: {s} ({any})";
            return cx_cwd.failf(ParseError.InvalidTaskCwd, null, fmt, .{ path, err });
        }
    };
    if (stat.kind != .directory) {
        const fmt = "Task working directory must be a directory: {s}";
        return cx_cwd.failf(ParseError.CwdNotDirectory, null, fmt, .{path});
    }
    return resolved;
}

/// Parse a `sync` configuration block.
fn parseSyncSpec(
    cx: ParseCtx,
    value: yaml.Yaml.Value,
) (ParseError || error{OutOfMemory})!task.SyncSpec {
    const map = value.asMap() orelse return cx.fail(
        ParseError.InvalidFieldType,
        null,
        "Field 'sync' must be a map",
    );
    try rejectUnknown(cx, map, VALID_SYNC_FIELDS, ParseError.InvalidFieldName);

    var mode: task.SyncMode = .ephemeral;
    var direction: task.SyncDirection = .push;
    var compression: ?task.SyncCompression = null;
    var exclude: []const []const u8 = &.{};

    const root = blk: {
        const root_val = map.get("root") orelse
            break :blk try cx.gpa.dupe(u8, ".");
        const root_cx = cx.at("root");
        const raw = try requireScalar(root_cx, root_val);
        const root = parseStringField(raw) catch return root_cx.failf(
            ParseError.InvalidSyncRoot,
            null,
            "Invalid sync root '{s}'",
            .{raw},
        );
        break :blk try cx.gpa.dupe(u8, root);
    };
    errdefer cx.gpa.free(root);

    if (map.get("mode")) |mode_val| {
        const mode_cx = cx.at("mode");
        const raw = try requireScalar(mode_cx, mode_val);
        mode = blk: {
            const trimmed = try parseStringField(raw);
            break :blk std.meta.stringToEnum(task.SyncMode, trimmed) orelse
                error.InvalidSyncMode;
        } catch return mode_cx.failf(
            ParseError.InvalidSyncMode,
            null,
            "Invalid sync mode '{s}'",
            .{raw},
        );
    }

    if (map.get("direction")) |direction_val| {
        const direction_cx = cx.at("direction");
        const raw = try requireScalar(direction_cx, direction_val);
        direction = blk: {
            const trimmed = try parseStringField(raw);
            break :blk std.meta.stringToEnum(task.SyncDirection, trimmed) orelse
                error.InvalidSyncDirection;
        } catch return direction_cx.failf(
            ParseError.InvalidSyncDirection,
            null,
            "Invalid sync direction '{s}'",
            .{raw},
        );
    }

    if (map.get("compression")) |compression_val| {
        const compression_cx = cx.at("compression");
        const raw = try requireScalarMsg(compression_cx, compression_val, "Must be a string or bool");
        compression = blk: {
            const trimmed = try parseStringField(raw);
            if (std.ascii.eqlIgnoreCase(trimmed, "true")) break :blk .zlib;
            if (std.ascii.eqlIgnoreCase(trimmed, "false")) break :blk .none;
            break :blk std.meta.stringToEnum(task.SyncCompression, trimmed) orelse
                error.InvalidSyncCompression;
        } catch return compression_cx.failf(
            ParseError.InvalidSyncCompression,
            null,
            "Invalid sync compression '{s}', expected 'true', 'false', 'none', or 'zlib'",
            .{raw},
        );
    }

    if (map.get("exclude")) |exclude_val| {
        const exclude_cx = cx.at("exclude");
        const items = try requireList(exclude_cx, exclude_val);
        var patterns = try cx.gpa.alloc([]const u8, items.len);
        var n: usize = 0;
        errdefer {
            for (0..n) |i| cx.gpa.free(patterns[i]);
            cx.gpa.free(patterns);
        }
        for (items) |item| {
            const raw = try requireScalarMsg(
                exclude_cx,
                item,
                "Exclude pattern must be a string",
            );
            const pattern = parseStringField(raw) catch {
                return exclude_cx.failf(
                    ParseError.InvalidSyncExclude,
                    null,
                    "Invalid exclude pattern '{s}'",
                    .{raw},
                );
            };
            patterns[n] = try cx.gpa.dupe(u8, pattern);
            n += 1;
        }
        exclude = patterns;
    }

    return .{
        .root = root,
        .mode = mode,
        .direction = direction,
        .compression = compression,
        .exclude = exclude,
    };
}

/// Validate an artifact store name.
pub fn validateArtifactName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |char| switch (char) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.' => {},
        else => return false,
    };
    return true;
}

fn validateArtifactPath(path: []const u8) bool {
    paths.validateRelPath(path) catch return false;
    return true;
}

/// Parse an `artifacts` declaration block of a job.
fn parseArtifacts(
    cx: ParseCtx,
    value: yaml.Yaml.Value,
) (ParseError || error{OutOfMemory})![]task.ArtifactSpec {
    const items = try requireList(cx, value);
    var specs: std.ArrayList(task.ArtifactSpec) = try .initCapacity(cx.gpa, items.len);
    var seen_specs: std.StringHashMapUnmanaged(void) = .empty;
    try seen_specs.ensureTotalCapacity(cx.gpa, @intCast(items.len));
    defer seen_specs.deinit(cx.gpa);
    errdefer {
        for (specs.items) |s| s.deinit(cx.gpa);
        specs.deinit(cx.gpa);
    }

    for (items) |item| {
        const map = item.asMap() orelse return cx.fail(
            ParseError.InvalidFieldType,
            null,
            "Each artifact must be a map with 'name' and 'path'",
        );
        try rejectUnknown(cx, map, VALID_ARTIFACT_FIELDS, ParseError.InvalidFieldName);

        const name_cx = cx.at("name");
        const name_raw = try requireScalar(name_cx, map.get("name") orelse
            return name_cx.fail(
                ParseError.InvalidFieldName,
                null,
                "Missing artifact field 'name'",
            ));
        const name = parseStringField(name_raw) catch return name_cx.failf(
            ParseError.InvalidArtifactName,
            null,
            "Invalid artifact name '{s}'",
            .{name_raw},
        );
        if (!validateArtifactName(name)) return name_cx.failf(
            ParseError.InvalidArtifactName,
            null,
            "Invalid artifact name '{s}': use letters, digits, '-', '_' and '.'",
            .{name_raw},
        );

        if (seen_specs.get(name)) |_| return name_cx.failf(
            ParseError.DuplicateArtifactName,
            null,
            "Duplicate artifact name '{s}'",
            .{name},
        );

        const path_cx = cx.at("path");
        const path_raw = try requireScalar(path_cx, map.get("path") orelse
            return path_cx.fail(
                ParseError.InvalidFieldName,
                null,
                "Missing artifact field 'path'",
            ));
        const path = parseStringField(path_raw) catch return path_cx.failf(
            ParseError.InvalidArtifactPath,
            null,
            "Invalid artifact path '{s}'",
            .{path_raw},
        );
        if (!validateArtifactPath(path)) return path_cx.failf(
            ParseError.InvalidArtifactPath,
            null,
            "Invalid artifact path '{s}': must be relative without '..'",
            .{path_raw},
        );

        var when: task.ArtifactWhen = .success;
        if (map.get("when")) |when_val| {
            const when_cx = cx.at("when");
            const when_raw = try requireScalar(when_cx, when_val);
            when = blk: {
                const trimmed = try parseStringField(when_raw);
                break :blk std.meta.stringToEnum(task.ArtifactWhen, trimmed) orelse
                    error.InvalidArtifactWhen;
            } catch return when_cx.failf(
                ParseError.InvalidArtifactWhen,
                null,
                "Invalid artifact when '{s}'",
                .{when_raw},
            );
        }

        const a_name = try cx.gpa.dupe(u8, name);
        errdefer cx.gpa.free(a_name);
        const a_path = try cx.gpa.dupe(u8, path);
        errdefer cx.gpa.free(a_path);
        specs.appendAssumeCapacity(.{
            .name = a_name,
            .path = a_path,
            .when = when,
        });
        seen_specs.putAssumeCapacity(a_name, {});
    }

    return specs.toOwnedSlice(cx.gpa);
}

/// Parse a time from a string.
///
/// Formats:
/// - HH:MM
/// - HH:MM:SS
/// - HH:MM:SS.mmm
pub fn parseTime(str: []const u8) ParseError!date.Time {
    var it = std.mem.splitScalar(u8, str, ':');
    const h_str = it.next() orelse return ParseError.InvalidTriggerHour;
    const m_str = it.next() orelse return ParseError.InvalidTriggerMin;
    const s_str_opt = it.next();
    if (it.next() != null) return ParseError.InvalidTrigger;

    const h_u32 = blk: {
        const h = std.fmt.parseInt(u32, h_str, 10) catch
            return ParseError.InvalidTriggerHour;
        if (h >= 24) return ParseError.InvalidTriggerHour;
        break :blk h;
    };
    const m_u32 = blk: {
        const min = std.fmt.parseInt(u32, m_str, 10) catch
            return ParseError.InvalidTriggerMin;
        if (min >= 60) return ParseError.InvalidTriggerMin;
        break :blk min;
    };

    var s_u32: u32 = 0;
    var ms_u32: u32 = 0;
    if (s_str_opt) |s_str| {
        var sit = std.mem.splitScalar(u8, s_str, '.');
        const sec_str = sit.next() orelse return ParseError.InvalidTrigger;
        const ms_str_opt = sit.next();
        if (sit.next() != null) return ParseError.InvalidTrigger;

        s_u32 = std.fmt.parseInt(u32, sec_str, 10) catch
            return ParseError.InvalidTriggerSec;
        if (s_u32 >= 60) return ParseError.InvalidTriggerSec;

        if (ms_str_opt) |ms_str| {
            ms_u32 = std.fmt.parseInt(u32, ms_str, 10) catch
                return ParseError.InvalidTriggerMs;
            if (ms_u32 >= 1000) return ParseError.InvalidTriggerMs;
        }
    }

    return .{
        .h = @intCast(h_u32),
        .min = @intCast(m_u32),
        .sec = @intCast(s_u32),
        .ms = @intCast(ms_u32),
    };
}

fn parseTimeDiag(str: []const u8, cx: ParseCtx) ParseError!date.Time {
    return parseTime(str) catch |err| {
        return cx.failf(err, null, "Invalid time value '{s}'", .{str});
    };
}

/// Parse all the jobs to a hashmap.
fn parseJobs(cx: ParseCtx, map: yaml.Yaml.Map) !std.StringArrayHashMapUnmanaged(task.Job) {
    var jobs: std.StringArrayHashMapUnmanaged(task.Job) = .{};
    errdefer {
        var it = jobs.iterator();
        while (it.next()) |entry| entry.value_ptr.*.deinit(cx.gpa);
        jobs.deinit(cx.gpa);
    }
    if (map.get("jobs")) |jobs_val| {
        const jobs_map = try requireMap(cx.at("jobs"), jobs_val);

        var it = jobs_map.iterator();
        while (it.next()) |entry| {
            // Parse job
            const job_name = entry.key_ptr.*;
            const job_cx = cx.at("jobs").at(job_name);
            const job_map = entry.value_ptr.*.asMap() orelse
                return job_cx.fail(ParseError.InvalidFieldType, null, "Job must be a map");
            try rejectUnknown(job_cx, job_map, VALID_JOB_FIELDS, ParseError.InvalidFieldName);

            // Check if job already exists
            if (jobs.get(job_name)) |_| return ParseError.DuplicateJobName;

            // Add new job
            const job = try parseJob(job_cx, job_name, job_map);
            try jobs.put(cx.gpa, job.name, job);
        }
    }
    return jobs;
}

/// Parse one job.
fn parseJob(
    cx: ParseCtx,
    name: []const u8,
    map: yaml.Yaml.Map,
) !task.Job {
    // Parse run location
    const run_on: task.RunLocation = blk: {
        const on_val = map.get("run_on") orelse break :blk .local;
        if (on_val.asScalar()) |on_str| {
            break :blk parseRunLocationString(on_str) catch |err| {
                return cx.at("run_on").failf(
                    err,
                    null,
                    "Invalid run_on value '{s}'",
                    .{on_str},
                );
            };
        }
        if (on_val.asMap()) |on_map| {
            break :blk try parseRunLocationMap(cx.at("run_on"), on_map);
        }
        return cx.at("run_on").fail(
            ParseError.InvalidFieldType,
            null,
            "Field 'run_on' must be a string or map",
        );
    };

    // Parse job steps
    const cx_steps = cx.at("steps");
    const step_values: []yaml.Yaml.Value = blk: {
        const steps_value = map.get("steps") orelse break :blk &.{};
        break :blk try requireList(cx_steps, steps_value);
    };

    var steps = try std.ArrayList(task.Step).initCapacity(cx.gpa, 5);
    errdefer {
        for (steps.items) |step| step.deinit(cx.gpa);
        steps.deinit(cx.gpa);
    }
    for (step_values) |v| {
        const s = v.asMap() orelse return cx_steps.fail(
            ParseError.InvalidStep,
            null,
            "Step must be a map",
        );
        var step_it = s.iterator();
        while (step_it.next()) |step_e| {
            const step_kind_str = step_e.key_ptr.*;

            const kind = std.meta.stringToEnum(
                std.meta.Tag(task.Step),
                step_kind_str,
            ) orelse return cx_steps.failf(
                ParseError.InvalidStepKind,
                null,
                "Unknown step kind '{s}'",
                .{step_kind_str},
            );

            const value = step_e.value_ptr.*;

            const step: task.Step = blk: switch (kind) {
                .command => {
                    if (value.asScalar()) |scalar| {
                        break :blk .{ .command = .{
                            .value = try cx_steps.gpa.dupe(u8, scalar),
                        } };
                    }
                    if (value.asMap()) |step_map| {
                        try rejectUnknown(
                            cx_steps,
                            step_map,
                            VALID_STEP_FIELDS,
                            ParseError.InvalidFieldName,
                        );

                        const value_field = try requireField(cx_steps, step_map, "run");
                        const step_value = try requireScalar(cx_steps, value_field);
                        var command: task.Step.CommandStep = .{
                            .value = try cx_steps.gpa.dupe(u8, step_value),
                        };

                        if (step_map.get("exit_code")) |exit_code| {
                            const exit_value = try requireScalar(cx_steps, exit_code);
                            const code = std.fmt.parseInt(i32, exit_value, 10) catch {
                                cx_steps.gpa.free(command.value);
                                return cx_steps.failf(
                                    ParseError.InvalidExitCode,
                                    null,
                                    "Step exit_code must be an integer: '{s}'",
                                    .{exit_value},
                                );
                            };
                            if (code < 0 or code > 255) {
                                cx_steps.gpa.free(command.value);
                                return cx_steps.failf(
                                    ParseError.InvalidExitCode,
                                    null,
                                    "Step exit_code must be between 0 and 255: '{s}'",
                                    .{exit_value},
                                );
                            }
                            command.exit_code = code;
                        }

                        break :blk .{ .command = command };
                    }

                    return cx_steps.fail(
                        ParseError.InvalidFieldType,
                        null,
                        "Command step must be a string or a map",
                    );
                },
            };

            try steps.append(cx.gpa, step);
        }
    }

    // Parse job dependencies
    const deps: ?[]const []const u8 = blk: {
        const deps_values = if (map.get("deps")) |deps|
            try requireList(cx.at("deps"), deps)
        else
            break :blk null;
        var deps = try std.ArrayList([]const u8).initCapacity(cx.gpa, 5);
        errdefer deps.deinit(cx.gpa);
        for (deps_values) |val| {
            const job_dep = try requireScalarMsg(
                cx.at("deps"),
                val,
                "Dependency value must be a string",
            );
            try deps.append(cx.gpa, try cx.gpa.dupe(u8, job_dep));
        }
        break :blk try deps.toOwnedSlice(cx.gpa);
    };
    errdefer if (deps) |d| {
        for (d) |dep| cx.gpa.free(dep);
        cx.gpa.free(d);
    };

    // Job-level sync spec
    const job_sync: ?task.SyncSpec = blk: {
        const sync_val = map.get("sync") orelse break :blk null;
        break :blk try parseSyncSpec(cx.at("sync"), sync_val);
    };
    errdefer if (job_sync) |s| s.deinit(cx.gpa);

    // Declared artifact outputs
    const job_artifacts: []task.ArtifactSpec = blk: {
        const artifacts_val = map.get("artifacts") orelse break :blk &.{};
        break :blk try parseArtifacts(cx.at("artifacts"), artifacts_val);
    };
    errdefer task.freeArtifactSpecs(cx.gpa, job_artifacts);

    return .{
        .name = try cx.gpa.dupe(u8, name),
        .steps = try steps.toOwnedSlice(cx.gpa),
        .run_on = try run_on.dupe(cx.gpa),
        .deps = deps,
        .sync = job_sync,
        .artifacts = job_artifacts,
    };
}

/// Parse a run location from a string.
///
/// Syntax:
/// - local
/// - remote:<name>
/// - remote:<name>@<addr>
fn parseRunLocationString(l: []const u8) ParseError!task.RunLocation {
    if (std.mem.eql(u8, l, "local")) return .local;
    const colon_idx = std.mem.indexOfScalar(u8, l, ':') orelse
        return ParseError.InvalidRemoteRunner;

    if (!std.mem.eql(u8, l[0..colon_idx], "remote"))
        return ParseError.InvalidRunnerType;
    if (colon_idx == l.len) return ParseError.InvalidRunnerName;

    const rest = l[colon_idx + 1 ..];
    if (rest.len == 0) return ParseError.InvalidRunnerName;

    const at_idx = std.mem.indexOfScalar(u8, rest, '@') orelse
        return .{ .remote = .{ .name = rest } };

    // Parse address
    const name = rest[0..at_idx];
    const addr_port = rest[at_idx + 1 ..];
    if (name.len == 0) return ParseError.InvalidRunnerName;
    if (addr_port.len == 0) return ParseError.InvalidRunnerAddr;

    // Validate address (IPv4)
    _ = std.Io.net.IpAddress.parseIp4(addr_port, 0) catch
        return ParseError.InvalidRunnerAddr;
    return .{ .remote = .{ .name = name, .addr = addr_port } };
}

/// Parse map form of the run location.
///
/// Allowed forms:
///
/// run_on:
///   type: local
///
/// run_on:
///   type: remote
///   name: runner1
///   addr: 127.0.0.1
fn parseRunLocationMap(
    cx: ParseCtx,
    map: yaml.Yaml.Map,
) !task.RunLocation {
    const type_val = try requireFieldErr(cx, map, "type", ParseError.MissingRunLocation);
    const run_type = try requireScalar(cx.at("type"), type_val);

    try rejectUnknown(cx, map, VALID_RUN_LOC_FIELDS, ParseError.InvalidFieldName);

    if (std.mem.eql(u8, run_type, "local")) {
        return .local;
    }
    if (std.mem.eql(u8, run_type, "remote")) {
        const remote_name = blk: {
            const name = try requireFieldErr(cx, map, "name", ParseError.MissingRunnerName);
            break :blk try requireScalar(cx.at("name"), name);
        };
        const remote_addr: ?[]const u8 = blk: {
            const a = map.get("addr") orelse break :blk null;
            const addr = try requireScalar(cx.at("addr"), a);
            // Validate address
            _ = std.Io.net.IpAddress.parseIp4(addr, 0) catch {
                return cx.at("addr").failf(
                    ParseError.InvalidRunnerAddr,
                    null,
                    "Invalid runner address '{s}'",
                    .{addr},
                );
            };
            break :blk addr;
        };

        return .{ .remote = .{
            .name = remote_name,
            .addr = remote_addr,
        } };
    }
    return cx.at("type").failf(
        ParseError.InvalidRunOnType,
        null,
        "Invalid run_on type '{s}'",
        .{run_type},
    );
}

pub fn parseStringField(str: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, str, " \t\r\n");
    if (trimmed.len == 0) return ParseError.InvalidFieldValue;
    return trimmed;
}

fn parseStringFieldDiag(str: []const u8, cx: ParseCtx) ![]const u8 {
    return parseStringField(str) catch |err| {
        return cx.failf(err, null, "Invalid string value '{s}'", .{str});
    };
}

/// Parse the task file buffer.
/// Report error diagnostics using `ParseDiag` if not null.
pub fn parseTaskBufferDiag(
    io: std.Io,
    gpa: std.mem.Allocator,
    buf: []const u8,
    diag: ?*ParseDiag,
) (ParseError || error{OutOfMemory})!*Task {
    return parseTaskBufferAt(io, gpa, buf, null, diag);
}

fn parseTaskBufferAt(
    io: std.Io,
    gpa: std.mem.Allocator,
    buf: []const u8,
    caller_cwd: ?[]const u8,
    diag: ?*ParseDiag,
) (ParseError || error{OutOfMemory})!*Task {
    const cx = ParseCtx.init(io, gpa, diag);
    var yaml_parser: yaml.Yaml = .{ .source = buf };
    defer yaml_parser.deinit(gpa);

    yaml_parser.load(gpa) catch |err| return switch (err) {
        error.DuplicateMapKey => cx.fail(
            ParseError.DuplicateKey,
            null,
            "Duplicate key in the map",
        ),
        else => blk: {
            if (yamlParseErrorDetail(gpa, &yaml_parser)) |detail| {
                defer gpa.free(detail);
                break :blk cx.failf(
                    ParseError.InvalidFileFormat,
                    null,
                    "Invalid YAML format: {s}",
                    .{detail},
                );
            }
            break :blk cx.failf(
                ParseError.InvalidFileFormat,
                null,
                "Invalid YAML format: {s}",
                .{@errorName(err)},
            );
        },
    };

    const values = yaml_parser.docs.items;
    if (values.len == 0) {
        return cx.fail(ParseError.EmptyTaskFile, null, "Empty task file");
    }
    const map = values[0].map;
    return parseTask(cx, caller_cwd, map);
}

pub fn parseTaskBuffer(io: std.Io, gpa: std.mem.Allocator, buf: []const u8) !*Task {
    return parseTaskBufferDiag(io, gpa, buf, null);
}

/// Extract the first recorded yaml parse error, if any.
fn yamlParseErrorDetail(gpa: std.mem.Allocator, parser: *yaml.Yaml) ?[]u8 {
    const bundle = parser.parse_errors;
    if (bundle.errorMessageCount() == 0) return null;

    const messages = bundle.getMessages();
    const em = bundle.getErrorMessage(messages[0]);
    const msg = bundle.nullTerminatedString(em.msg);
    if (em.src_loc == .none) return gpa.dupe(u8, msg) catch null;

    const loc = bundle.getSourceLocation(em.src_loc);
    return std.fmt.allocPrint(
        gpa,
        "{s} (line {d}, column {d})",
        .{ msg, loc.line + 1, loc.column + 1 },
    ) catch null;
}

/// Parse a task file into a `Task`.
pub fn loadTask(io: std.Io, gpa: std.mem.Allocator, path: []const u8) !*Task {
    return loadTaskDiag(io, gpa, path, null);
}

/// Parse a task file into a `Task`.
/// Collect extra error info if `diag` is given.
pub fn loadTaskDiag(
    io: std.Io,
    gpa: std.mem.Allocator,
    path: []const u8,
    diag: ?*ParseDiag,
) !*Task {
    return loadTaskAt(io, gpa, path, null, diag);
}

/// Load a task file using caller_cwd as the base for its working directory.
pub fn loadTaskAt(
    io: std.Io,
    gpa: std.mem.Allocator,
    path: []const u8,
    caller_cwd: ?[]const u8,
    diag: ?*ParseDiag,
) !*Task {
    const cwd = std.Io.Dir.cwd();
    const yaml_file = try cwd.readFileAlloc(io, path, gpa, .unlimited);
    defer gpa.free(yaml_file);
    const t = try parseTaskBufferAt(io, gpa, yaml_file, caller_cwd, diag);
    errdefer t.deinit(gpa);
    var real_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real_n = try cwd.realPathFile(io, path, &real_path_buf);
    t.file_path = try gpa.dupe(u8, real_path_buf[0..real_n]);
    if (!t.id.custom)
        t.id = .fromPath(t.file_path orelse unreachable);
    return t;
}

pub fn isTaskFile(file: []const u8) bool {
    const suffix = std.fs.path.extension(file);
    return std.mem.eql(u8, suffix, ".yaml") or
        std.mem.eql(u8, suffix, ".yml");
}

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

test "parse_empty" {
    try std.testing.expect(
        parseTaskBuffer(std.testing.io, std.testing.allocator, "") == ParseError.EmptyTaskFile,
    );
}

test "missing_name" {
    const source =
        \\ on:
        \\   watch: "src/main.zig"
    ;
    try std.testing.expect(
        parseTaskBuffer(std.testing.io, std.testing.allocator, source) ==
            ParseError.MissingRequiredField,
    );
}

test "empty_trigger" {
    const source =
        \\ name: trigger
        \\ on:
        \\ jobs:
        \\   jobname:
        \\     steps: []
    ;
    try std.testing.expect(
        parseTaskBuffer(std.testing.io, std.testing.allocator, source) == ParseError.InvalidTrigger,
    );
}

test "duplicate_job" {
    const source =
        \\ name: test
        \\ jobs:
        \\   jobname:
        \\     steps: []
        \\   jobname:
        \\     steps: []
    ;
    const t = parseTaskBuffer(std.testing.io, std.testing.allocator, source);
    try std.testing.expect(t == ParseError.DuplicateKey);
}

test "parse_artifacts" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const source =
        \\ name: test
        \\ jobs:
        \\   job1:
        \\     steps: []
        \\     artifacts:
        \\       - name: "out"
        \\         path: "build/output"
        \\       - name: "logs"
        \\         path: "build/logs/*.log"
        \\         when: always
    ;
    const t = try parseTaskBuffer(io, gpa, source);
    defer t.deinit(gpa);

    const job = t.jobs.get("job1").?;
    try std.testing.expectEqual(@as(usize, 2), job.artifacts.len);
    try std.testing.expectEqualStrings("out", job.artifacts[0].name);
    try std.testing.expectEqualStrings("build/output", job.artifacts[0].path);
    try std.testing.expectEqual(task.ArtifactWhen.success, job.artifacts[0].when);
    try std.testing.expectEqualStrings("logs", job.artifacts[1].name);
    try std.testing.expectEqualStrings("build/logs/*.log", job.artifacts[1].path);
    try std.testing.expectEqual(task.ArtifactWhen.always, job.artifacts[1].when);
}

test "parse_artifacts_duplicate_name" {
    const source =
        \\ name: test
        \\ jobs:
        \\   job1:
        \\     steps: []
        \\     artifacts:
        \\       - name: "out"
        \\         path: "build/output"
        \\       - name: "out"
        \\         path: "build/logs"
    ;
    try std.testing.expect(
        parseTaskBuffer(std.testing.io, std.testing.allocator, source) ==
            ParseError.DuplicateArtifactName,
    );
}

test "empty_id" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const source = "name: test";
    const t = try parseTaskBuffer(io, gpa, source);
    defer t.deinit(gpa);
    try std.testing.expect(t.id.value == 0);
}

test "parse_task" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const source =
        \\ name: test
        \\ id: 123
        \\ on:
        \\   watch: "src/main.zig"
        \\
        \\ jobs:
        \\   build:
        \\     steps:
        \\       - command: "zig fmt --check ./*.zig src/*.zig"
        \\       - command: "zig build-exe src/main.zig"
        \\     run_on: local
        \\   test:
        \\     steps:
        \\       - command: "./test"
        \\     run_on: remote:runner1
        \\     deps: [build]
        \\   depend:
        \\     deps: [build, test]
    ;
    const t = try parseTaskBuffer(io, gpa, source);
    defer t.deinit(gpa);
    try std.testing.expect(t.id.custom);
    try std.testing.expect(std.mem.eql(u8, t.id.fmt(), "123"));
    try std.testing.expect(std.mem.eql(u8, t.name, "test"));
    try std.testing.expect(t.triggers.items.len == 1);
    try std.testing.expect(t.triggers.items[0] == .watch);
    try std.testing.expectEqualStrings(
        "src/main.zig",
        t.triggers.items[0].watch.path,
    );
    try std.testing.expect(t.jobs.count() == 3);
    const build_job = t.jobs.get("build").?;
    try std.testing.expect(build_job.steps.len == 2);
    try std.testing.expect(std.meta.activeTag(build_job.steps[0]) == .command);
    try std.testing.expect(build_job.run_on == .local);
    const test_job = t.jobs.get("test").?;
    try std.testing.expect(test_job.run_on == .remote);
    try std.testing.expect(std.mem.eql(u8, test_job.run_on.remote.name, "runner1"));
    try std.testing.expect(t.jobs.get("depend").?.deps.?.len == 2);
}

test "parse_step" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const source =
        \\ name: step
        \\ jobs:
        \\   string:
        \\     steps:
        \\       - command: "ls"
        \\       - command: "cmd"
        \\   map:
        \\     steps:
        \\       - command:
        \\           run: "ls"
        \\           exit_code: 0
        \\       - command:
        \\           run: "cmd"
        \\           exit_code: 1
    ;
    const t = try parseTaskBuffer(io, gpa, source);
    defer t.deinit(gpa);

    const job1 = t.jobs.get("string") orelse return error.NoJob;
    const job2 = t.jobs.get("map") orelse return error.NoJob;

    try std.testing.expect(
        std.mem.eql(u8, job1.steps[0].command.value, job2.steps[0].command.value),
    );
    try std.testing.expect(
        std.mem.eql(u8, job1.steps[1].command.value, job2.steps[1].command.value),
    );

    try std.testing.expect(std.meta.activeTag(job1.steps[0]) == .command);
    try std.testing.expect(std.meta.activeTag(job1.steps[1]) == .command);

    try std.testing.expect(job1.steps[0].command.exit_code == 0);
    try std.testing.expect(job1.steps[1].command.exit_code == 0);

    try std.testing.expect(job2.steps[0].command.exit_code == 0);
    try std.testing.expect(job2.steps[1].command.exit_code == 1);
}

test "parse_step_invalid_exit_code" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const negative =
        \\ name: step
        \\ jobs:
        \\   job:
        \\     steps:
        \\       - command:
        \\           run: "cmd"
        \\           exit_code: -1
    ;
    const non_integer =
        \\ name: step
        \\ jobs:
        \\   job:
        \\     steps:
        \\       - command:
        \\           run: "cmd"
        \\           exit_code: "two"
    ;
    const out_of_range =
        \\ name: step
        \\ jobs:
        \\   job:
        \\     steps:
        \\       - command:
        \\           run: "cmd"
        \\           exit_code: 256
    ;
    try expectError(error.InvalidExitCode, parseTaskBuffer(io, gpa, negative));
    try expectError(error.InvalidExitCode, parseTaskBuffer(io, gpa, non_integer));
    try expectError(error.InvalidExitCode, parseTaskBuffer(io, gpa, out_of_range));
}

test "parse_watch_recursive" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const source =
        \\ name: test
        \\ on:
        \\   watch:
        \\     path: "src"
        \\     recursive: true
    ;
    const t = try parseTaskBuffer(io, gpa, source);
    defer t.deinit(gpa);
    try std.testing.expect(t.triggers.items.len == 1);
    try std.testing.expect(t.triggers.items[0] == .watch);
    try std.testing.expectEqualStrings("src", t.triggers.items[0].watch.path);
    try std.testing.expect(t.triggers.items[0].watch.recursive);
}

test "parse_watch_list" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const source =
        \\ name: test
        \\ on:
        \\   watch:
        \\     - "src/main.zig"
        \\     - path: "src"
        \\       recursive: true
        \\     - path: "docs"
    ;
    const t = try parseTaskBuffer(io, gpa, source);
    defer t.deinit(gpa);
    try std.testing.expect(t.triggers.items.len == 3);
    try std.testing.expect(t.triggers.items[0] == .watch);
    try std.testing.expectEqualStrings(
        "src/main.zig",
        t.triggers.items[0].watch.path,
    );
    try std.testing.expect(!t.triggers.items[0].watch.recursive);
    try std.testing.expectEqualStrings("src", t.triggers.items[1].watch.path);
    try std.testing.expect(t.triggers.items[1].watch.recursive);
    try std.testing.expectEqualStrings("docs", t.triggers.items[2].watch.path);
    try std.testing.expect(!t.triggers.items[2].watch.recursive);
}

test "parse_multiple_triggers" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const source =
        \\ name: test
        \\ on:
        \\   time:
        \\     - "08:30"
        \\     - "17:45:30.123"
        \\   interval: "00:01:00"
        \\   watch:
        \\     - "src"
        \\     - "docs"
    ;
    const t = try parseTaskBuffer(io, gpa, source);
    defer t.deinit(gpa);
    try std.testing.expect(t.triggers.items.len == 5);
    // Watch triggers come first, then time, then interval
    try std.testing.expect(t.triggers.items[0] == .watch);
    try std.testing.expectEqualStrings("src", t.triggers.items[0].watch.path);
    try std.testing.expectEqualStrings("docs", t.triggers.items[1].watch.path);
    try std.testing.expect(t.triggers.items[2] == .time);
    try std.testing.expectEqual(@as(u5, 8), t.triggers.items[2].time.h);
    try std.testing.expectEqual(@as(u6, 30), t.triggers.items[2].time.min);
    try std.testing.expectEqual(@as(u5, 17), t.triggers.items[3].time.h);
    try std.testing.expectEqual(@as(u6, 45), t.triggers.items[3].time.min);
    try std.testing.expectEqual(@as(u6, 30), t.triggers.items[3].time.sec);
    try std.testing.expectEqual(@as(u30, 123), t.triggers.items[3].time.ms);
    try std.testing.expect(t.triggers.items[4] == .interval);
    try std.testing.expectEqual(@as(u6, 1), t.triggers.items[4].interval.min);
}

test "parse_empty_watch_list" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const source =
        \\ name: test
        \\ on:
        \\   watch: []
    ;
    try std.testing.expect(
        parseTaskBuffer(io, gpa, source) == ParseError.InvalidTrigger,
    );
}

test "parse_empty_time_list" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const source =
        \\ name: test
        \\ on:
        \\   time: []
    ;
    try std.testing.expect(
        parseTaskBuffer(io, gpa, source) == ParseError.InvalidTrigger,
    );
}

test "parse_empty_trigger_list" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const source =
        \\ name: test
        \\ on:
        \\   interval: []
    ;
    try std.testing.expect(
        parseTaskBuffer(io, gpa, source) == ParseError.InvalidTrigger,
    );
}

test "parse_time_list_item_diagnostics" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const source =
        \\ name: test
        \\ on:
        \\   time:
        \\     - "08:30"
        \\     - "25:99"
    ;
    var diag: ParseDiag = .{};
    defer diag.deinit(gpa);
    try expectError(
        ParseError.InvalidTriggerHour,
        parseTaskBufferDiag(io, gpa, source, &diag),
    );
    try std.testing.expectEqualStrings("on.time[1]", diag.field.?);
}

test "parse_interval_list_item_diagnostics" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const source =
        \\ name: test
        \\ on:
        \\   interval:
        \\     - "xx"
    ;
    var diag: ParseDiag = .{};
    defer diag.deinit(gpa);
    try expectError(
        ParseError.InvalidTriggerMin,
        parseTaskBufferDiag(io, gpa, source, &diag),
    );
    try std.testing.expectEqualStrings("on.interval[0]", diag.field.?);
}

test "parse_time_list_item_type_diagnostics" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const source =
        \\ name: test
        \\ on:
        \\   time:
        \\     - "08:30"
        \\     - path: "not-a-time"
    ;
    var diag: ParseDiag = .{};
    defer diag.deinit(gpa);
    try expectError(
        ParseError.InvalidFieldType,
        parseTaskBufferDiag(io, gpa, source, &diag),
    );
    try std.testing.expectEqualStrings("on.time[1]", diag.field.?);
}

test "parse_run_on" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const source =
        \\ name: test
        \\ jobs:
        \\   job1:
        \\     steps: []
        \\     run_on:
        \\       type: local
        \\   job2:
        \\     steps: []
        \\     run_on: remote:runner1@127.0.0.1
        \\   job3:
        \\     steps: []
        \\     run_on:
        \\       type: remote
        \\       name: runner2
        \\       addr: 192.168.0.1
    ;
    const t = try parseTaskBuffer(io, gpa, source);
    defer t.deinit(gpa);
    const job1 = t.jobs.get("job1").?;
    try std.testing.expect(job1.run_on == .local);

    const job2 = t.jobs.get("job2").?;
    try std.testing.expect(job2.run_on == .remote);
    try std.testing.expect(std.mem.eql(u8, job2.run_on.remote.name, "runner1"));
    try std.testing.expect(std.mem.eql(u8, job2.run_on.remote.addr.?, "127.0.0.1"));

    const job3 = t.jobs.get("job3").?;
    try std.testing.expect(job3.run_on == .remote);
    try std.testing.expect(std.mem.eql(u8, job3.run_on.remote.name, "runner2"));
    try std.testing.expect(std.mem.eql(u8, job3.run_on.remote.addr.?, "192.168.0.1"));
}

test "parse_trigger_time" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const source =
        \\ name: time_trigger
        \\ on:
        \\   time: "17:38"
    ;
    const t = try parseTaskBuffer(io, gpa, source);
    defer t.deinit(gpa);
    try std.testing.expect(t.triggers.items.len == 1);
    try std.testing.expect(t.triggers.items[0] == .time);
    const time = t.triggers.items[0].time;
    try std.testing.expectEqual(@as(u5, 17), time.h);
    try std.testing.expectEqual(@as(u6, 38), time.min);
    try std.testing.expectEqual(@as(u6, 0), time.sec);
    try std.testing.expectEqual(@as(u6, 0), time.ms);
}

test "parse_trigger_interval" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const source =
        \\ name: interval_trigger
        \\ on:
        \\   interval: "00:01:15.001"
    ;
    const t = try parseTaskBuffer(io, gpa, source);
    defer t.deinit(gpa);
    try std.testing.expect(t.triggers.items.len == 1);
    try std.testing.expect(t.triggers.items[0] == .interval);
    const interval = t.triggers.items[0].interval;
    try std.testing.expectEqual(@as(u5, 0), interval.h);
    try std.testing.expectEqual(@as(u6, 1), interval.min);
    try std.testing.expectEqual(@as(u6, 15), interval.sec);
    try std.testing.expectEqual(@as(u6, 1), interval.ms);
}

test "time_error_hour" {
    try expectEqual(parseTime("25:00"), ParseError.InvalidTriggerHour);
    try expectEqual(parseTime("asd:00"), ParseError.InvalidTriggerHour);
    try expectEqual(parseTime(":00"), ParseError.InvalidTriggerHour);
}

test "time_error_min" {
    try expectEqual(parseTime("00:60"), ParseError.InvalidTriggerMin);
    try expectEqual(parseTime("00:asd"), ParseError.InvalidTriggerMin);
    try expectEqual(parseTime("00:"), ParseError.InvalidTriggerMin);
}

test "time_error_sec" {
    try expectEqual(parseTime("00:00:60"), ParseError.InvalidTriggerSec);
    try expectEqual(parseTime("00:00:a"), ParseError.InvalidTriggerSec);
    try expectEqual(parseTime("00:00:"), ParseError.InvalidTriggerSec);
}

test "time_error_ms" {
    try expectEqual(parseTime("00:00:00.1000"), ParseError.InvalidTriggerMs);
    try expectEqual(parseTime("00:00:00.zig"), ParseError.InvalidTriggerMs);
    try expectEqual(parseTime("00:00:00."), ParseError.InvalidTriggerMs);
}

test "parse_sync" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const source =
        \\ name: test
        \\ sync:
        \\   root: "src"
        \\   mode: persistent
        \\   direction: push
        \\   compression: zlib
        \\   exclude:
        \\     - ".zig-cache"
        \\     - "node_modules"
        \\ jobs:
        \\   remote:
        \\     steps: []
        \\     run_on: remote:runner1
        \\     sync:
        \\       root: "out"
        \\       direction: pull
        \\       exclude: ["*.o"]
    ;
    const t = try parseTaskBuffer(io, gpa, source);
    defer t.deinit(gpa);

    const task_sync = t.sync.?;
    try expectEqualStrings("src", task_sync.root);
    try expectEqual(task.SyncMode.persistent, task_sync.mode);
    try expectEqual(task.SyncDirection.push, task_sync.direction);
    try expectEqual(task.SyncCompression.zlib, task_sync.compression);
    try expect(task_sync.exclude.len == 2);
    try expectEqualStrings(".zig-cache", task_sync.exclude[0]);
    try expectEqualStrings("node_modules", task_sync.exclude[1]);

    // A job-level sync overrides the task-level one
    const job_sync = t.jobs.get("remote").?.sync.?;
    try expectEqualStrings("out", job_sync.root);
    try expectEqual(task.SyncMode.ephemeral, job_sync.mode);
    try expectEqual(task.SyncDirection.pull, job_sync.direction);
    try expectEqual(null, job_sync.compression);
    try expect(job_sync.exclude.len == 1);
    try expectEqualStrings("*.o", job_sync.exclude[0]);
}

test "parse_sync_compression_booleans" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "true", "false" }, [_]task.SyncCompression{ .zlib, .none }) |value, expected| {
        const source = try std.fmt.allocPrint(gpa,
            \\ name: test
            \\ sync:
            \\   compression: {s}
            \\ jobs:
            \\   build:
            \\     run_on: remote:runner1
            \\     steps: []
        , .{value});
        defer gpa.free(source);
        const t = try parseTaskBuffer(io, gpa, source);
        defer t.deinit(gpa);
        try expectEqual(@as(?task.SyncCompression, expected), t.sync.?.compression);
    }
}

test "parse_sync_defaults" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const source =
        \\ name: test
        \\ sync:
        \\   mode: ephemeral
        \\ jobs:
        \\   build:
        \\     steps: []
    ;
    const t = try parseTaskBuffer(io, gpa, source);
    defer t.deinit(gpa);
    const task_sync = t.sync.?;
    try expectEqualStrings(".", task_sync.root);
    try expectEqual(task.SyncMode.ephemeral, task_sync.mode);
    try expectEqual(task.SyncDirection.push, task_sync.direction);
    try expect(task_sync.exclude.len == 0);
    // Jobs without a `sync` field inherit the task-level config
    try expect(t.jobs.get("build").?.sync == null);
}

test "parse_sync_none_disables" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const source =
        \\ name: test
        \\ sync:
        \\   root: "src"
        \\ jobs:
        \\   build:
        \\     steps: []
        \\     sync:
        \\       mode: none
    ;
    const t = try parseTaskBuffer(io, gpa, source);
    defer t.deinit(gpa);
    try expectEqual(task.SyncMode.ephemeral, t.sync.?.mode);
    // The job-level `mode: none` opts out of the task-level sync.
    try expectEqual(task.SyncMode.none, t.jobs.get("build").?.sync.?.mode);
}

test "parse_sync_round_trip" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const source =
        \\ name: test
        \\ sync:
        \\   root: "src"
        \\   mode: persistent
        \\   direction: both
        \\   exclude: [".zig-cache", "node_modules"]
        \\ jobs:
        \\   build:
        \\     steps:
        \\       - command: "ls"
        \\     sync:
        \\       root: "out"
    ;
    const t = try parseTaskBuffer(io, gpa, source);
    defer t.deinit(gpa);
    const yaml_text = try t.toYaml(gpa);
    defer gpa.free(yaml_text);
    const t2 = try parseTaskBuffer(io, gpa, yaml_text);
    defer t2.deinit(gpa);

    try expectEqualStrings(t.sync.?.root, t2.sync.?.root);
    try expectEqual(t.sync.?.mode, t2.sync.?.mode);
    try expectEqual(t.sync.?.direction, t2.sync.?.direction);
    try expect(t2.sync.?.exclude.len == 2);
    try expectEqualStrings(".zig-cache", t2.sync.?.exclude[0]);
    try expectEqualStrings("node_modules", t2.sync.?.exclude[1]);
    try expectEqualStrings("out", t2.jobs.get("build").?.sync.?.root);
}

test "parse_sync_invalid" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const bad_mode =
        \\ name: test
        \\ sync:
        \\   mode: bogus
    ;
    try expectError(ParseError.InvalidSyncMode, parseTaskBuffer(io, gpa, bad_mode));

    const bad_direction =
        \\ name: test
        \\ sync:
        \\   direction: sideways
    ;
    try expectError(ParseError.InvalidSyncDirection, parseTaskBuffer(io, gpa, bad_direction));

    const bad_compression =
        \\ name: test
        \\ sync:
        \\   compression: bogus
    ;
    try expectError(ParseError.InvalidSyncCompression, parseTaskBuffer(io, gpa, bad_compression));

    const unknown_field =
        \\ name: test
        \\ sync:
        \\   roots: "src"
    ;
    try expectError(ParseError.InvalidFieldName, parseTaskBuffer(io, gpa, unknown_field));

    const not_a_map =
        \\ name: test
        \\ sync: "src"
    ;
    try expectError(ParseError.InvalidFieldType, parseTaskBuffer(io, gpa, not_a_map));

    const exclude_not_list =
        \\ name: test
        \\ sync:
        \\   exclude: ".zig-cache"
    ;
    try expectError(ParseError.InvalidFieldType, parseTaskBuffer(io, gpa, exclude_not_list));

    const exclude_not_string =
        \\ name: test
        \\ sync:
        \\   exclude:
        \\     - root: x
    ;
    try expectError(ParseError.InvalidFieldType, parseTaskBuffer(io, gpa, exclude_not_string));

    const empty_root =
        \\ name: test
        \\ sync:
        \\   root: " "
    ;
    try expectError(ParseError.InvalidSyncRoot, parseTaskBuffer(io, gpa, empty_root));

    const empty_pattern =
        \\ name: test
        \\ sync:
        \\   exclude: ["  "]
    ;
    try expectError(ParseError.InvalidSyncExclude, parseTaskBuffer(io, gpa, empty_pattern));
}

test "parse_sync_diagnostics" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const source =
        \\ name: test
        \\ sync:
        \\   mode: bogus
    ;
    var diag: ParseDiag = .{};
    defer diag.deinit(gpa);
    try expectError(
        ParseError.InvalidSyncMode,
        parseTaskBufferDiag(io, gpa, source, &diag),
    );
    try std.testing.expectEqualStrings("sync.mode", diag.field.?);
}
