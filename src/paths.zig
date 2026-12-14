//! String-level path helpers.

const std = @import("std");

pub const PathError = error{InvalidPath};

/// Validate a single path component usable as a directory or file name.
pub fn validateComponent(comp: []const u8) PathError!void {
    if (comp.len == 0) return error.InvalidPath;
    if (std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, ".."))
        return error.InvalidPath;
    for (comp) |c| switch (c) {
        '/', '\\', ':', 0...0x1f, 0x7f => return error.InvalidPath,
        else => {},
    };
}

/// Validate a workspace-relative file path.
pub fn validateRelPath(path: []const u8) PathError!void {
    if (path.len == 0) return error.InvalidPath;
    if (path[0] == '/') return error.InvalidPath;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |comp| try validateComponent(comp);
}

/// Join a `/`-separated workspace-relative path onto `base` using the
/// platform's native separators.
pub fn nativeRelPath(
    gpa: std.mem.Allocator,
    base: []const u8,
    rel: []const u8,
) error{OutOfMemory}![]u8 {
    if (rel.len == 0) return gpa.dupe(u8, base);
    const start_idx: usize = if (base.len != 0) base.len + 1 else 0;
    const out = try gpa.alloc(u8, start_idx + rel.len);
    errdefer gpa.free(out);
    const sep = std.fs.path.sep;
    @memcpy(out[0..base.len], base);
    if (base.len != 0) out[base.len] = sep;
    for (rel, 0..) |c, i| out[start_idx + i] = if (c == '/') sep else c;
    return out;
}

/// Convert a `/`-separated relative path to native separators.
pub fn toNativeRelPath(gpa: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]u8 {
    return nativeRelPath(gpa, "", path);
}

/// Convert a native path to `/`-separated form.
pub fn toWireRelPath(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    const out = try gpa.dupe(u8, path);
    if (std.fs.path.sep == '/') return out;
    for (out) |*c| {
        if (c.* == std.fs.path.sep) c.* = '/';
    }
    return out;
}

/// Lightly sanitize a display name into a single safe path component.
pub fn sanitizeComponent(gpa: std.mem.Allocator, name: []const u8) error{OutOfMemory}![]u8 {
    const mapped = try gpa.alloc(u8, name.len);
    defer gpa.free(mapped);
    var len: usize = 0;
    for (name) |c| {
        mapped[len] = switch (c) {
            '/', '\\', ':', 0...0x1f, 0x7f => '_',
            else => c,
        };
        len += 1;
    }
    const trimmed = std.mem.trimStart(u8, std.mem.trimEnd(u8, mapped, " ."), " ");
    if (trimmed.len == 0 or
        std.mem.eql(u8, trimmed, ".") or
        std.mem.eql(u8, trimmed, ".."))
        return gpa.dupe(u8, "_");
    return gpa.dupe(u8, trimmed);
}

/// Check whether `path` is `base` itself or lies inside `base`.
///
/// Both paths must be absolute and free of `.`/`..` components.
pub fn containsPath(base: []const u8, path: []const u8) bool {
    var comps = std.mem.splitAny(u8, path, "/\\");
    while (comps.next()) |comp| {
        if (std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) return false;
    }
    if (std.mem.eql(u8, base, path)) return true;
    if (!std.mem.startsWith(u8, path, base)) return false;
    if (base.len == 1 and (base[0] == '/' or base[0] == '\\')) return true;
    return path.len > base.len and
        (path[base.len] == '/' or path[base.len] == '\\');
}

const expect = std.testing.expect;
const expectError = std.testing.expectError;
const expectEqualStrings = std.testing.expectEqualStrings;

test "validate_component" {
    try validateComponent("build");
    try validateComponent("a.b-c_d");
    try validateComponent("my job (2)");

    try expectError(error.InvalidPath, validateComponent(""));
    try expectError(error.InvalidPath, validateComponent("."));
    try expectError(error.InvalidPath, validateComponent(".."));
    try expectError(error.InvalidPath, validateComponent("a/b"));
    try expectError(error.InvalidPath, validateComponent("a\\b"));
    try expectError(error.InvalidPath, validateComponent("a:b"));
    try expectError(error.InvalidPath, validateComponent("a\x00b"));
    try expectError(error.InvalidPath, validateComponent("a\nb"));
    try expectError(error.InvalidPath, validateComponent("../x"));
    try expectError(error.InvalidPath, validateComponent("/abs"));
}

test "sanitize_component" {
    const gpa = std.testing.allocator;
    try expectSanitized(gpa, "build", "build");
    try expectSanitized(gpa, "my job", "my job");
    try expectSanitized(gpa, "a/b\\c:d", "a_b_c_d");
    try expectSanitized(gpa, "name.", "name");
    try expectSanitized(gpa, " trailing ", "trailing");
    try expectSanitized(gpa, "", "_");
    try expectSanitized(gpa, ".", "_");
    try expectSanitized(gpa, "..", "_");
    try expectSanitized(gpa, "e\x01rror", "e_rror");
}

fn expectSanitized(gpa: std.mem.Allocator, name: []const u8, want: []const u8) !void {
    const got = try sanitizeComponent(gpa, name);
    defer gpa.free(got);
    try expect(std.mem.eql(u8, got, want));
}

test "validate_rel_path" {
    try validateRelPath("file.txt");
    try validateRelPath("a/b/c.txt");
    try validateRelPath("a/long name.v2");

    try expectError(error.InvalidPath, validateRelPath(""));
    try expectError(error.InvalidPath, validateRelPath("/abs"));
    try expectError(error.InvalidPath, validateRelPath("../up"));
    try expectError(error.InvalidPath, validateRelPath("a/../b"));
    try expectError(error.InvalidPath, validateRelPath("a//b"));
    try expectError(error.InvalidPath, validateRelPath("a/"));
    try expectError(error.InvalidPath, validateRelPath("."));
    try expectError(error.InvalidPath, validateRelPath("a\\b"));
    try expectError(error.InvalidPath, validateRelPath("a:b"));
}

test "to_native_rel_path" {
    const gpa = std.testing.allocator;
    const native = try toNativeRelPath(gpa, "a/b/c.txt");
    defer gpa.free(native);
    const s: []const u8 = &[1]u8{std.fs.path.sep};
    try expectEqualStrings(native, "a" ++ s ++ "b" ++ s ++ "c.txt");
}

test "contains_path" {
    try expect(containsPath("/ws", "/ws"));
    try expect(containsPath("/ws", "/ws/a"));
    try expect(containsPath("/ws", "/ws/a/b.txt"));
    try expect(containsPath("/", "/anything"));
    try expect(!containsPath("/ws", "/ws2"));
    try expect(!containsPath("/ws", "/x/ws"));
    try expect(!containsPath("/ws", "/ws/../x"));

    // Windows-style real paths (backslash separators)
    try expect(containsPath("C:\\ws", "C:\\ws"));
    try expect(containsPath("C:\\ws", "C:\\ws\\a"));
    try expect(containsPath("C:\\ws", "C:\\ws\\a\\b.txt"));
    try expect(!containsPath("C:\\ws", "C:\\ws2"));
    try expect(!containsPath("C:\\ws", "C:\\ws\\..\\x"));
}
