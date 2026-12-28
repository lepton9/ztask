const std = @import("std");
const data = @import("../storage/data.zig");
const paths = @import("../util/paths.zig");
const protocol = @import("protocol.zig");

const log = std.log.scoped(.workspace);

pub const WORKSPACES_DIR: []const u8 = "workspaces";
pub const PERSISTENT_DIR: []const u8 = "persistent";
pub const EPHEMERAL_DIR: []const u8 = "ephemeral";
pub const MANIFEST_SUFFIX: []const u8 = ".manifest.json";

const validateComponent = paths.validateComponent;
const validateRelPath = paths.validateRelPath;
const containsPath = paths.containsPath;

/// Deletion policy of a workspace tree.
pub const Lifetime = enum {
    /// Removed after use.
    ephemeral,
    /// No deletion after use.
    persistent,

    /// Map a wire workspace mode.
    pub inline fn fromWorkspaceMode(mode: protocol.WorkspaceMode) Lifetime {
        return if (mode == .persistent) .persistent else .ephemeral;
    }

    /// Fixed top-level directory of the lifetime under `workspaces/`.
    pub inline fn dirName(self: Lifetime) []const u8 {
        return switch (self) {
            .persistent => PERSISTENT_DIR,
            .ephemeral => EPHEMERAL_DIR,
        };
    }
};

/// Agent workspace storage rooted at the agent data directory.
pub const Store = struct {
    /// Owned root data directory.
    root_dir: []const u8,

    /// Initialize the store and create the lifetime roots on disk.
    pub fn init(io: std.Io, gpa: std.mem.Allocator, root_dir: []const u8) !Store {
        for ([_]Lifetime{ .persistent, .ephemeral }) |lifetime| {
            const path = try lifetimeRootPath(gpa, root_dir, lifetime);
            defer gpa.free(path);
            var dir = try data.openDir(io, path, .{ .create = true });
            dir.close(io);
        }
        return .{ .root_dir = try gpa.dupe(u8, root_dir) };
    }

    pub fn deinit(self: *Store, gpa: std.mem.Allocator) void {
        gpa.free(self.root_dir);
    }

    /// Return the workspace directory based on the lifetime.
    ///
    /// - persistent: `workspaces/persistent/<task_id>/<job_name>`
    /// - ephemeral:  `workspaces/ephemeral/<task_id>/<job_name>/<run_id>`
    ///
    /// Both name components are validated before joining.
    pub fn workspaceDir(
        self: *const Store,
        gpa: std.mem.Allocator,
        lifetime: Lifetime,
        task_id: []const u8,
        job_name: []const u8,
        run_id: ?u64,
    ) ![]u8 {
        try validateComponent(task_id);
        try validateComponent(job_name);
        var buf: [20]u8 = undefined;
        var run_str: []const u8 = "";

        std.debug.assert(lifetime == .persistent or run_id != null);

        if (lifetime == .ephemeral) if (run_id) |id| {
            run_str = std.fmt.bufPrint(&buf, "{d}", .{id}) catch unreachable;
        };
        return std.fs.path.join(gpa, &.{
            self.root_dir, WORKSPACES_DIR, lifetime.dirName(), task_id, job_name, run_str,
        });
    }

    /// Create the workspace dir of a task job and return its path.
    pub fn createWorkspaceDir(
        self: *const Store,
        io: std.Io,
        gpa: std.mem.Allocator,
        lifetime: Lifetime,
        task_id: []const u8,
        job_name: []const u8,
        run_id: ?u64,
    ) ![]u8 {
        const path = try self.workspaceDir(gpa, lifetime, task_id, job_name, run_id);
        errdefer gpa.free(path);
        var dir = try data.openDir(io, path, .{ .create = true });
        dir.close(io);
        return path;
    }

    /// Return an allocated manifest file path.
    ///
    /// `workspaces/persistent/<task_id>/<job_name>.manifest.json`.
    pub fn manifestPath(
        self: *const Store,
        gpa: std.mem.Allocator,
        task_id: []const u8,
        job_name: []const u8,
    ) ![]u8 {
        try validateComponent(task_id);
        try validateComponent(job_name);
        const file = try std.fmt.allocPrint(gpa, "{s}{s}", .{
            job_name, MANIFEST_SUFFIX,
        });
        defer gpa.free(file);
        const persistent_root = try lifetimeRootPath(gpa, self.root_dir, .persistent);
        defer gpa.free(persistent_root);
        return std.fs.path.join(gpa, &.{ persistent_root, task_id, file });
    }

    /// Reclaim every non-persistent workspace.
    pub fn gc(self: *const Store, io: std.Io, gpa: std.mem.Allocator) void {
        // TODO: handle multiple remote agents modifying the same workspace dir

        // Ephemeral staging never survives a restart
        const ephemeral = lifetimeRootPath(gpa, self.root_dir, .ephemeral) catch return;
        defer gpa.free(ephemeral);
        deleteTreeReclaim(io, ephemeral);

        const workspaces = workspacesPath(gpa, self.root_dir) catch return;
        defer gpa.free(workspaces);
        var dir = std.Io.Dir.openDirAbsolute(io, workspaces, .{
            .iterate = true,
        }) catch return;
        defer dir.close(io);

        var stale: std.ArrayList([]u8) = .empty;
        defer {
            for (stale.items) |path| gpa.free(path);
            stale.deinit(gpa);
        }
        var it = dir.iterate();
        while (true) {
            const entry = it.next(io) catch null orelse break;
            // Only the fixed lifetime roots are known
            if (std.mem.eql(u8, entry.name, PERSISTENT_DIR)) continue;
            if (std.mem.eql(u8, entry.name, EPHEMERAL_DIR)) continue;
            const path = std.fs.path.join(gpa, &.{ workspaces, entry.name }) catch continue;
            stale.append(gpa, path) catch {
                gpa.free(path);
                continue;
            };
        }

        for (stale.items) |path| deleteTreeReclaim(io, path);
    }
};

/// Path of the workspace root directory under a data dir.
fn workspacesPath(gpa: std.mem.Allocator, data_dir: []const u8) ![]u8 {
    return std.fs.path.join(gpa, &.{ data_dir, WORKSPACES_DIR });
}

/// Root directory of a lifetime: `<data_dir>/workspaces/<dirName>`.
fn lifetimeRootPath(gpa: std.mem.Allocator, data_dir: []const u8, lifetime: Lifetime) ![]u8 {
    return std.fs.path.join(gpa, &.{ data_dir, WORKSPACES_DIR, lifetime.dirName() });
}

/// Delete a tree at `path`. Missing paths are ignored.
fn deleteTreeReclaim(io: std.Io, path: []const u8) void {
    std.Io.Dir.cwd().deleteTree(io, path) catch |err| {
        log.warn("Failed to reclaim stale workspace dir '{s}': {s}", .{
            path, @errorName(err),
        });
        return;
    };
    log.debug("Reclaimed stale workspace dir '{s}'", .{path});
}

/// Verify that `rel_path` cannot escape `root_dir` through symlinks.
///
/// Every existing path component of `root_dir/rel_path` must resolve
/// inside the real path of `root_dir`.
pub fn ensureNoSymlinkEscape(
    io: std.Io,
    gpa: std.mem.Allocator,
    root_dir: []const u8,
    rel_path: []const u8,
) !void {
    try validateRelPath(rel_path);

    const root_real = try std.Io.Dir.cwd().realPathFileAlloc(io, root_dir, gpa);
    defer gpa.free(root_real);
    return ensureNoSymlinkEscapeReal(io, gpa, root_real, rel_path);
}

/// Verify that `rel_path` cannot escape a resolved root through symlinks.
pub fn ensureNoSymlinkEscapeReal(
    io: std.Io,
    gpa: std.mem.Allocator,
    root_real: []const u8,
    rel_path: []const u8,
) !void {
    try validateRelPath(rel_path);

    const cwd = std.Io.Dir.cwd();
    var prefix: std.ArrayListUnmanaged(u8) = .empty;
    defer prefix.deinit(gpa);
    var full: std.ArrayListUnmanaged(u8) = .empty;
    defer full.deinit(gpa);
    const sep = std.fs.path.sep;
    var it = std.mem.splitScalar(u8, rel_path, '/');

    while (it.next()) |comp| {
        if (prefix.items.len != 0) try prefix.append(gpa, '/');
        try prefix.appendSlice(gpa, comp);

        full.clearRetainingCapacity();
        try full.appendSlice(gpa, root_real);
        try full.append(gpa, sep);
        try full.appendSlice(gpa, prefix.items);

        if (cwd.realPathFileAlloc(io, full.items, gpa)) |real| {
            defer gpa.free(real);
            if (!containsPath(root_real, real)) return error.SymlinkEscape;
            continue;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }

        // TODO: handle dangling symlinks that end up inside the root
        // The component does not resolve
        var link_buf: [std.fs.max_path_bytes]u8 = undefined;
        _ = cwd.readLink(io, full.items, &link_buf) catch |err| switch (err) {
            error.FileNotFound, error.NotLink => break,
            else => return err,
        };
        return error.SymlinkEscape;
    }
}

const testutil = @import("../testing/utils.zig");
const TestEnv = testutil.TestEnv;

const expect = std.testing.expect;
const expectError = std.testing.expectError;

test "lifetime_from_workspace_mode" {
    try expect(Lifetime.fromWorkspaceMode(.persistent) == .persistent);
    try expect(Lifetime.fromWorkspaceMode(.ephemeral) == .ephemeral);
    try expect(Lifetime.fromWorkspaceMode(.none) == .ephemeral);
}

test "store_layout" {
    var env: TestEnv = try .init();
    defer env.deinit();
    const io = env.io;
    const gpa = env.gpa;

    var store = try Store.init(io, gpa, env.data_dir);
    defer store.deinit(gpa);

    // Both lifetime roots were created on disk
    const persistent_stat = try env.dir.statFile(io, "ztask-data/workspaces/persistent", .{});
    try expect(persistent_stat.kind == .directory);
    const ephemeral_stat = try env.dir.statFile(io, "ztask-data/workspaces/ephemeral", .{});
    try expect(ephemeral_stat.kind == .directory);

    const root = try store.workspaceDir(gpa, .persistent, "task1", "build", null);
    defer gpa.free(root);
    const expected_root = try env.workspacePath("task1", "build");
    defer gpa.free(expected_root);
    try std.testing.expectEqualStrings(expected_root, root);

    const staging = try store.workspaceDir(gpa, .ephemeral, "task1", "build", 42);
    defer gpa.free(staging);
    const expected_staging = try env.stagingPath("task1", "build", 42);
    defer gpa.free(expected_staging);
    try std.testing.expectEqualStrings(expected_staging, staging);

    const manifest = try store.manifestPath(gpa, "task1", "build");
    defer gpa.free(manifest);
    const expected_manifest = try std.fs.path.join(gpa, &.{ env.data_dir, "workspaces", "persistent", "task1", "build.manifest.json" });
    defer gpa.free(expected_manifest);
    try std.testing.expectEqualStrings(expected_manifest, manifest);

    // Workspace roots are created on demand
    const created_root = try store.createWorkspaceDir(io, gpa, .persistent, "task1", "build2", null);
    defer gpa.free(created_root);
    const root_stat = try env.dir.statFile(io, "ztask-data/workspaces/persistent/task1/build2", .{});
    try expect(root_stat.kind == .directory);

    // Staging dirs are created on demand
    const created = try store.createWorkspaceDir(io, gpa, .ephemeral, "task1", "build", 7);
    defer gpa.free(created);
    const staging_stat = try env.dir.statFile(io, "ztask-data/workspaces/ephemeral/task1/build/7", .{});
    try expect(staging_stat.kind == .directory);

    // Invalid components are rejected before any path is built
    try expectError(error.InvalidPath, store.workspaceDir(gpa, .persistent, "../x", "build", null));
    try expectError(error.InvalidPath, store.workspaceDir(gpa, .ephemeral, "task1", "a/b", 1));
    try expectError(error.InvalidPath, store.manifestPath(gpa, "task1", ".."));
}

test "symlink_escape" {
    var env: TestEnv = try .init();
    defer env.deinit();
    const io = env.io;
    const gpa = env.gpa;

    const root = try std.fs.path.join(gpa, &.{ env.path, "ws" });
    defer gpa.free(root);
    var dir = try data.openDir(io, root, .{ .create = true });
    dir.close(io);

    try env.dir.writeFile(io, .{ .sub_path = "ws/a.txt", .data = "x" });
    try env.dir.createDirPath(io, "ws/real_dir");
    try env.dir.writeFile(io, .{ .sub_path = "ws/real_dir/f.txt", .data = "x" });
    try env.dir.symLink(io, "real_dir", "ws/inner", .{ .is_directory = true });

    // Regular paths and internal symlinks are fine
    try ensureNoSymlinkEscape(io, gpa, root, "a.txt");
    try ensureNoSymlinkEscape(io, gpa, root, "real_dir/f.txt");
    try ensureNoSymlinkEscape(io, gpa, root, "inner/f.txt");
    try ensureNoSymlinkEscape(io, gpa, root, "new_dir/new_file.txt");

    // Use the temporary parent as an existing directory outside the workspace.
    try env.dir.symLink(io, env.path, "ws/outside", .{ .is_directory = true });
    try expectError(error.SymlinkEscape, ensureNoSymlinkEscape(io, gpa, root, "outside"));
    try expectError(error.SymlinkEscape, ensureNoSymlinkEscape(io, gpa, root, "outside/ws"));

    // Relative symlink escaping the root
    try env.dir.symLink(io, "..", "ws/updir", .{ .is_directory = true });
    try expectError(error.SymlinkEscape, ensureNoSymlinkEscape(io, gpa, root, "updir"));

    // Symlink in a parent chain
    try expectError(error.SymlinkEscape, ensureNoSymlinkEscape(io, gpa, root, "outside/x/y"));

    // Dangling symlinks pointing outside
    const missing = try std.fs.path.join(gpa, &.{ env.path, "missing" });
    defer gpa.free(missing);
    try env.dir.symLink(io, missing, "ws/dangling", .{});
    try expectError(error.SymlinkEscape, ensureNoSymlinkEscape(io, gpa, root, "dangling"));

    try env.dir.symLink(io, ".." ++ std.fs.path.sep_str ++ "missing", "ws/dangling_rel", .{});
    try expectError(error.SymlinkEscape, ensureNoSymlinkEscape(io, gpa, root, "dangling_rel"));

    // A dangling symlink inside the root
    try env.dir.symLink(io, "not_created_yet", "ws/dangling_internal", .{});
    try expectError(error.SymlinkEscape, ensureNoSymlinkEscape(io, gpa, root, "dangling_internal"));

    // Invalid rel paths are rejected
    try expectError(error.InvalidPath, ensureNoSymlinkEscape(io, gpa, root, "../x"));
}
