//! Collection of declared job artifacts.

const std = @import("std");
const data = @import("storage/data.zig");
const task_types = @import("task/task.zig");
const paths = @import("util/paths.zig");
const glob = @import("remote/glob.zig");

const ArtifactSpec = task_types.ArtifactSpec;
const ArtifactRecord = data.ArtifactRecord;

const log = std.log.scoped(.artifacts);

pub const Count = struct {
    files: usize = 0,
    bytes: u64 = 0,
};

/// One workspace file selected for collection.
pub const SelectedFile = struct {
    /// Index of the artifact spec that selected the file.
    spec_index: usize,
    /// An owned `/`-separated workspace-relative path of the file.
    path: []u8,
    /// Size of the file in bytes.
    size: u64,

    pub fn deinit(self: SelectedFile, gpa: std.mem.Allocator) void {
        gpa.free(self.path);
    }
};

/// Free a slice of selected files.
pub fn freeSelectedFiles(gpa: std.mem.Allocator, files: []SelectedFile) void {
    for (files) |file| file.deinit(gpa);
    if (files.len > 0) gpa.free(files);
}

pub fn isActive(spec: ArtifactSpec, success: bool) bool {
    if (!spec.isSelected(success)) return false;
    paths.validateComponent(spec.name) catch return false;
    return true;
}

const CopyPolicy = enum { best_effort, strict };

/// Walk the workspace and collect the files selected by the artifact globs.
///
/// `excludes` holds `/`-separated workspace-relative directory prefixes
/// whose contents are never selected.
pub fn selectFiles(
    io: std.Io,
    gpa: std.mem.Allocator,
    workspace: *const std.Io.Dir,
    specs: []const ArtifactSpec,
    excludes: []const []const u8,
    success: bool,
) error{ OutOfMemory, Canceled }![]SelectedFile {
    return selectFilesWithPolicy(io, gpa, workspace, specs, excludes, success, .best_effort);
}

fn selectFilesWithPolicy(
    io: std.Io,
    gpa: std.mem.Allocator,
    workspace: *const std.Io.Dir,
    specs: []const ArtifactSpec,
    excludes: []const []const u8,
    success: bool,
    comptime policy: CopyPolicy,
) ![]SelectedFile {
    // Indices of the specs active for the outcome
    var active: std.ArrayList(usize) = .empty;
    defer active.deinit(gpa);
    for (specs, 0..) |spec, i| {
        if (!isActive(spec, success)) continue;
        try active.append(gpa, i);
    }
    if (active.items.len == 0) return &.{};

    var files: std.ArrayList(SelectedFile) = .empty;
    errdefer {
        for (files.items) |file| file.deinit(gpa);
        files.deinit(gpa);
    }

    var walker = try workspace.walk(gpa);
    defer walker.deinit();

    while (true) {
        const entry = walker.next(io) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => {
                if (policy == .strict) return err;
                log.warn("Failed to walk artifact workspace: {s}", .{@errorName(err)});
                continue;
            },
        } orelse break;
        try selectEntry(io, gpa, workspace, specs, active.items, excludes, entry, &files, policy);
    }

    return try files.toOwnedSlice(gpa);
}

/// Match one walked file against the active specs and record every
/// artifact that collects it.
fn selectEntry(
    io: std.Io,
    gpa: std.mem.Allocator,
    workspace: *const std.Io.Dir,
    specs: []const ArtifactSpec,
    active: []const usize,
    excludes: []const []const u8,
    entry: std.Io.Dir.Walker.Entry,
    files: *std.ArrayList(SelectedFile),
    comptime policy: CopyPolicy,
) !void {
    if (entry.kind != .file) return;

    const entry_path_wire = try paths.toWireRelPath(gpa, entry.path);
    defer gpa.free(entry_path_wire);
    if (isExcluded(excludes, entry_path_wire)) return;

    // Stat each file once, after finding its first matching declaration.
    var size: ?u64 = null;
    for (active) |i| {
        const spec = specs[i];
        if (!matchesGlob(spec.path, entry_path_wire)) continue;

        // Lazily check the file size
        if (size == null) {
            const stat = workspace.statFile(io, entry.path, .{}) catch |err| {
                if (policy == .strict) return err;
                if (err == error.Canceled) return error.Canceled;
                log.warn(
                    "Failed to stat artifact file '{s}': {s}",
                    .{ entry_path_wire, @errorName(err) },
                );
                break;
            };
            size = stat.size;
        }
        const path = try gpa.dupe(u8, entry_path_wire);
        errdefer gpa.free(path);
        try files.append(gpa, .{
            .spec_index = i,
            .path = path,
            .size = size.?,
        });
    }
}

/// Collect the artifacts of a finished job from its workspace.
///
/// Returns one record per artifact that collected at least one file,
/// or null when nothing was collected.
pub fn collect(
    io: std.Io,
    gpa: std.mem.Allocator,
    workspace: []const u8,
    dest_dir: []const u8,
    specs: []const ArtifactSpec,
    success: bool,
) error{ OutOfMemory, Canceled }!?[]ArtifactRecord {
    return collectFromTree(io, gpa, workspace, dest_dir, specs, success, .best_effort);
}

/// Materialize a downloaded tree into a staging directory. A failed
/// copy aborts publication of the stage.
pub fn collectDownloaded(
    io: std.Io,
    gpa: std.mem.Allocator,
    workspace: []const u8,
    dest_dir: []const u8,
    specs: []const ArtifactSpec,
    success: bool,
) !?[]ArtifactRecord {
    return collectFromTree(io, gpa, workspace, dest_dir, specs, success, .strict);
}

fn collectFromTree(
    io: std.Io,
    gpa: std.mem.Allocator,
    workspace: []const u8,
    dest_dir: []const u8,
    specs: []const ArtifactSpec,
    success: bool,
    comptime policy: CopyPolicy,
) !?[]ArtifactRecord {
    var excludes: []const []const u8 = &.{};
    const dest_prefix = try dirPrefixIn(gpa, workspace, dest_dir);
    defer if (dest_prefix) |prefix| gpa.free(prefix);
    if (dest_prefix) |prefix| excludes = &.{prefix};

    const cwd = std.Io.Dir.cwd();
    var dir = cwd.openDir(io, workspace, .{
        .iterate = true,
    }) catch |err| switch (err) {
        error.FileNotFound => if (policy == .strict) return err else return null,
        error.Canceled => return error.Canceled,
        else => {
            if (policy == .strict) return err;
            log.warn(
                "Failed to open artifact workspace '{s}': {s}",
                .{ workspace, @errorName(err) },
            );
            return null;
        },
    };
    defer dir.close(io);

    const files = try selectFilesWithPolicy(io, gpa, &dir, specs, excludes, success, policy);
    defer freeSelectedFiles(gpa, files);
    if (files.len == 0) return null;

    const counts = try gpa.alloc(Count, specs.len);
    defer gpa.free(counts);
    @memset(counts, .{});

    // Copy the selected files to the destination directory
    for (files) |file| {
        const name = specs[file.spec_index].name;
        storeOne(io, gpa, &dir, dest_dir, name, file) catch |err| {
            if (policy == .strict) return err;
            if (err == error.Canceled) return error.Canceled;
            log.warn(
                "Failed to collect artifact '{s}' file '{s}': {s}",
                .{ name, file.path, @errorName(err) },
            );
            continue;
        };
        counts[file.spec_index].files += 1;
        counts[file.spec_index].bytes += file.size;
    }

    return try buildRecords(gpa, specs, counts);
}

/// Copy one selected file into the store of its artifact.
fn storeOne(
    io: std.Io,
    gpa: std.mem.Allocator,
    workspace: *const std.Io.Dir,
    dest_dir: []const u8,
    name: []const u8,
    file: SelectedFile,
) !void {
    const store_rel = try storeRelPath(gpa, name, file.path);
    defer gpa.free(store_rel);
    const dest = try paths.nativeRelPath(gpa, dest_dir, store_rel);
    defer gpa.free(dest);

    const source_rel = try paths.toNativeRelPath(gpa, file.path);
    defer gpa.free(source_rel);
    try workspace.copyFile(source_rel, .cwd(), dest, io, .{ .make_path = true });
}

/// `/`-separated store-relative path of an artifact file:
/// `<name>/<workspace-relative path>`.
pub fn storeRelPath(
    gpa: std.mem.Allocator,
    name: []const u8,
    wire_rel: []const u8,
) (error{OutOfMemory} || paths.PathError)![]u8 {
    try paths.validateComponent(name);
    return std.fmt.allocPrint(gpa, "{s}/{s}", .{ name, wire_rel });
}

/// Build the metadata records of collected artifacts.
pub fn buildRecords(
    gpa: std.mem.Allocator,
    specs: []const ArtifactSpec,
    counts: []const Count,
) error{OutOfMemory}!?[]ArtifactRecord {
    std.debug.assert(specs.len == counts.len);
    var records: std.ArrayList(ArtifactRecord) = try .initCapacity(gpa, specs.len);
    errdefer {
        for (records.items) |record| record.deinit(gpa);
        records.deinit(gpa);
    }
    for (specs, counts) |spec, count| {
        if (count.files == 0) continue;
        records.appendAssumeCapacity(.{
            .name = try gpa.dupe(u8, spec.name),
            .files = count.files,
            .bytes = count.bytes,
        });
    }
    if (records.items.len == 0) {
        records.deinit(gpa);
        return null;
    }
    return try records.toOwnedSlice(gpa);
}

pub const matchesGlob = glob.matchPathOrAncestor;

/// The directory as a `/`-separated path relative to the workspace, or
/// null when the directory is not inside the workspace.
fn dirPrefixIn(
    gpa: std.mem.Allocator,
    workspace: []const u8,
    abs_dir: []const u8,
) error{OutOfMemory}!?[]u8 {
    if (!paths.containsPath(workspace, abs_dir)) return null;
    const rel = try std.fs.path.relative(gpa, workspace, null, workspace, abs_dir);
    defer gpa.free(rel);
    return try paths.toWireRelPath(gpa, rel);
}

/// Check whether a path is the excluded prefix or lies inside any of
/// them. An empty prefix excludes everything.
fn isExcluded(excludes: []const []const u8, path: []const u8) bool {
    for (excludes) |p| {
        if (p.len == 0) return true;
        if (!std.mem.startsWith(u8, path, p)) continue;
        if (path.len == p.len or path[p.len] == '/') return true;
    }
    return false;
}

const utils = @import("testing/utils.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

fn createTestWorkspace(io: std.Io, dir: std.Io.Dir) !void {
    try utils.writeFileInDir(io, dir, "build/output/app.bin", "BIN");
    try utils.writeFileInDir(io, dir, "build/output/sub/deep.txt", "DEEP");
    try utils.writeFileInDir(io, dir, "build/logs/a.log", "A");
    try utils.writeFileInDir(io, dir, "src/main.zig", "SRC");
}

fn testSpecs() [4]ArtifactSpec {
    return .{
        .{ .name = "out", .path = "build/output" },
        .{ .name = "logs", .path = "build/logs/*.log" },
        .{ .name = "src", .path = "src/*.zig", .when = .always },
        .{ .name = "failed-only", .path = "**", .when = .failure },
    };
}

/// Find a selected file by spec index and workspace path.
fn findSelected(
    files: []const SelectedFile,
    specs: []const ArtifactSpec,
    name: []const u8,
    path: []const u8,
) ?SelectedFile {
    for (files) |file| {
        if (file.spec_index >= specs.len) continue;
        if (!std.mem.eql(u8, specs[file.spec_index].name, name)) continue;
        if (std.mem.eql(u8, file.path, path)) return file;
    }
    return null;
}

test "select_files" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createTestWorkspace(io, tmp.dir);
    // An excluded directory is never selected
    try utils.writeFileInDir(io, tmp.dir, "skip/x.bin", "SKIP");
    var dir = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);

    const specs = testSpecs();
    const excludes = [_][]const u8{"skip"};
    const files = try selectFiles(io, gpa, &dir, &specs, &excludes, true);
    defer freeSelectedFiles(gpa, files);

    // One entry per (artifact, file) pair
    try expectEqual(4, files.len);

    const app = findSelected(files, &specs, "out", "build/output/app.bin").?;
    try expectEqualStrings("build/output/app.bin", app.path);
    try expectEqual(3, app.size);

    try expect(findSelected(files, &specs, "out", "build/output/sub/deep.txt") != null);
    try expect(findSelected(files, &specs, "logs", "build/logs/a.log") != null);
    try expect(findSelected(files, &specs, "src", "src/main.zig") != null);

    // A successful job skips the failure-only artifact.
    try expect(findSelected(files, &specs, "failed-only", "src/main.zig") == null);
}

test "select_files_multiple_specs" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try utils.writeFileInDir(io, tmp.dir, "a/x.txt", "X");
    var dir = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);

    // Both artifacts select the same file.
    const specs = [_]ArtifactSpec{
        .{ .name = "first", .path = "a/**" },
        .{ .name = "second", .path = "**/x.txt" },
    };
    const files = try selectFiles(io, gpa, &dir, &specs, &.{}, true);
    defer freeSelectedFiles(gpa, files);

    try expectEqual(2, files.len);
    try expectEqualStrings("first", specs[files[0].spec_index].name);
    try expectEqualStrings("second", specs[files[1].spec_index].name);
    try expectEqualStrings("a/x.txt", files[0].path);
    try expectEqualStrings("a/x.txt", files[1].path);
}

test "collect_selected_artifacts" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try createTestWorkspace(io, tmp.dir);

    const dest = try std.fs.path.join(gpa, &.{ root, "store" });
    defer gpa.free(dest);

    const specs = testSpecs();
    const records = (try collect(io, gpa, root, dest, &specs, true)).?;
    defer ArtifactRecord.freeSlice(gpa, records);

    try expectEqual(3, records.len);
    try expectEqualStrings("out", records[0].name);
    try expectEqual(2, records[0].files);
    try expectEqual(7, records[0].bytes);
    try expectEqualStrings("logs", records[1].name);
    try expectEqual(1, records[1].files);
    try expectEqual(1, records[1].bytes);
    try expectEqualStrings("src", records[2].name);
    try expectEqual(1, records[2].files);
    try expectEqual(3, records[2].bytes);

    try utils.expectFile(io, gpa, dest, "out/build/output/app.bin", "BIN");
    try utils.expectFile(io, gpa, dest, "out/build/output/sub/deep.txt", "DEEP");
    try utils.expectFile(io, gpa, dest, "logs/build/logs/a.log", "A");
    try utils.expectFile(io, gpa, dest, "src/src/main.zig", "SRC");

    // A successful job leaves no files for the failure-only artifact.
    const missing = try std.fs.path.join(gpa, &.{ dest, "failed-only" });
    defer gpa.free(missing);
    try expect(std.Io.Dir.cwd().statFile(io, missing, .{}) == error.FileNotFound);

    const records_fail = (try collect(io, gpa, root, dest, &specs, false)).?;
    defer ArtifactRecord.freeSlice(gpa, records_fail);

    // The always artifact collected on the failed job
    try expectEqual(2, records_fail.len);
    try expectEqualStrings("src", records_fail[0].name);
    try expectEqual(1, records_fail[0].files);
    try expectEqual(3, records_fail[0].bytes);
    try expectEqualStrings("failed-only", records_fail[1].name);
    try expectEqual(4, records_fail[1].files);
    try expectEqual(11, records_fail[1].bytes);
    try utils.expectFile(io, gpa, dest, "failed-only/build/output/app.bin", "BIN");
}

test "collect_excludes_destination" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try utils.writeFileInDir(io, tmp.dir, "a.txt", "hello");

    const dest = try std.fs.path.join(gpa, &.{ root, ".ztask", "store" });
    defer gpa.free(dest);
    // File inside the destination dir
    try utils.writeFileInDir(io, tmp.dir, ".ztask/store/test.bin", "TEST");

    const specs = [_]ArtifactSpec{.{ .name = "all", .path = "**" }};

    const records = (try collect(io, gpa, root, dest, &specs, true)).?;
    defer ArtifactRecord.freeSlice(gpa, records);

    // Only the workspace file is collected
    try expectEqual(1, records.len);
    try expectEqual(1, records[0].files);
    try utils.expectFile(io, gpa, dest, "all/a.txt", "hello");

    // The store was not collected into itself
    const nested = try std.fs.path.join(gpa, &.{ dest, "all", ".ztask" });
    defer gpa.free(nested);
    try expect(std.Io.Dir.cwd().statFile(io, nested, .{}) == error.FileNotFound);
}

test "collect_missing_workspace" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const missing = try std.fs.path.join(gpa, &.{ root, "missing" });
    defer gpa.free(missing);
    const dest = try std.fs.path.join(gpa, &.{ root, "store" });
    defer gpa.free(dest);

    const specs = testSpecs();
    const records = try collect(io, gpa, missing, dest, &specs, true);
    try expect(records == null);
}

test "is_excluded" {
    const excludes = [_][]const u8{"store"};
    try expect(isExcluded(&excludes, "store"));
    try expect(isExcluded(&excludes, "store/a.txt"));
    try expect(!isExcluded(&excludes, "store2/a.txt"));
    try expect(!isExcluded(&excludes, "a.txt"));

    // An empty prefix excludes everything.
    const everything = [_][]const u8{""};
    try expect(isExcluded(&everything, "a.txt"));
}

test "matches_glob" {
    // File paths match directly
    try expect(matchesGlob("build/logs/*.log", "build/logs/a.log"));
    try expect(matchesGlob("build/output", "build/output"));
    try expect(matchesGlob("**/*.log", "x/y/a.log"));
    try expect(matchesGlob("**", "a/b/c"));

    // Directory globs collect the subtree under them
    try expect(matchesGlob("build/output", "build/output/app.bin"));
    try expect(matchesGlob("build/*", "build/out/nested/x"));

    // Non-matches
    try expect(!matchesGlob("build/output", "build/other/app.bin"));
    try expect(!matchesGlob("build/logs/*.log", "build/logs/sub/a.log"));
    try expect(!matchesGlob("*.log", "x/a.log"));
    try expect(!matchesGlob("build/out*", "build/other/app.bin"));
}
