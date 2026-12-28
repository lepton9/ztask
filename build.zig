const std = @import("std");
const zon = @import("build.zig.zon");

const targets: []const std.Target.Query = &.{
    .{ .cpu_arch = .x86_64, .os_tag = .linux },
    .{ .cpu_arch = .aarch64, .os_tag = .linux },
    .{ .cpu_arch = .x86_64, .os_tag = .windows },
    .{ .cpu_arch = .aarch64, .os_tag = .windows },
};

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const modules = Modules.init(b, target, optimize, true);
    if (!b.isRoot()) return;

    const version = buildVersion(b);
    const exe = try setupExe(b, target, optimize, version, modules);
    b.installArtifact(exe);

    // Run step
    const run_step = b.step("run", "Run the executable");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    // Testing
    const test_step = b.step("test", "Run tests");
    const tests = setupTests(b, exe.root_module, modules);
    for (tests) |suite| {
        const run_tests = b.addRunArtifact(suite);
        test_step.dependOn(&run_tests.step);
        run_tests.addPassthruArgs();
    }

    // CI
    const ci_step = b.step("ci", "Build for all platforms and run tests");
    try setupCi(b, ci_step, version);
    ci_step.dependOn(test_step);

    // Release
    const release_step = b.step("release", "Create release builds");
    try setupRelease(b, release_step, version);

    // Check step
    const check_step = b.step("check", "Check for compilation errors");
    check_step.dependOn(&exe.step);
    for (tests) |suite| check_step.dependOn(&suite.step);
}

const Modules = struct {
    core: *std.Build.Module,
    terminal: *std.Build.Module,

    fn init(
        b: *std.Build,
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        publish: bool,
    ) Modules {
        const terminal = b.createModule(.{
            .root_source_file = b.path("src/terminal/backend.zig"),
            .target = target,
            .optimize = optimize,
        });
        const deps = .{ .target = target, .optimize = optimize };
        const options: std.Build.Module.CreateOptions = .{
            .root_source_file = b.path("src/core/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "terminal_backend", .module = terminal },
                .{ .name = "yaml", .module = b.dependency("yaml", deps).module("yaml") },
                .{ .name = "nightwatch", .module = b.dependency("nightwatch", deps).module("nightwatch") },
            },
        };
        // Only the requested target is exported to package consumers.
        const core = if (publish) b.addModule("ztask", options) else b.createModule(options);
        return .{ .core = core, .terminal = terminal };
    }
};

fn setupExe(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    version: []const u8,
    modules: Modules,
) !*std.Build.Step.Compile {
    const options = b.addOptions();
    options.addOption([]const u8, "PROGRAM_NAME", @tagName(zon.name));

    const zcli = try b.dependencyLazy("zcli", .{
        .target = target,
        .optimize = optimize,
        .version_tag = version,
    });
    const zcli_mod = zcli.module("zcli");

    const vaxis = try b.dependencyLazy("vaxis", .{
        .target = target,
        .optimize = optimize,
    });
    const vaxis_mod = vaxis.module("vaxis");

    // Main executable
    const exe = b.addExecutable(.{
        .name = "ztask",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/client/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "ztask", .module = modules.core },
                .{ .name = "zcli", .module = zcli_mod },
                .{ .name = "vaxis", .module = vaxis_mod },
                .{ .name = "terminal_backend", .module = modules.terminal },
            },
        }),
    });
    exe.root_module.addOptions("build_options", options);
    return exe;
}

fn setupTests(
    b: *std.Build,
    client: *std.Build.Module,
    modules: Modules,
) [4]*std.Build.Step.Compile {
    const integration = b.createModule(.{
        .root_source_file = b.path("tests/root.zig"),
        .target = modules.core.resolved_target,
        .optimize = modules.core.optimize,
        .imports = &.{.{ .name = "ztask", .module = modules.core }},
    });
    return .{
        b.addTest(.{ .name = "core-tests", .root_module = modules.core }),
        b.addTest(.{ .name = "client-tests", .root_module = client }),
        b.addTest(.{ .name = "terminal-tests", .root_module = modules.terminal }),
        b.addTest(.{ .name = "integration-tests", .root_module = integration }),
    };
}

fn setupCi(b: *std.Build, step: *std.Build.Step, version: []const u8) !void {
    for (targets) |t| {
        const target = b.resolveTargetQuery(t);
        const optimize: std.builtin.OptimizeMode = .Debug;
        const modules = Modules.init(b, target, optimize, false);
        const exe = try setupExe(b, target, optimize, version, modules);
        const tests = setupTests(b, exe.root_module, modules);
        step.dependOn(&exe.step);
        for (tests) |suite| step.dependOn(&suite.step);
    }
}

fn setupRelease(b: *std.Build, step: *std.Build.Step, version: []const u8) !void {
    for (targets) |t| {
        const target = b.resolveTargetQuery(t);
        const optimize: std.builtin.OptimizeMode = .ReleaseFast;
        const modules = Modules.init(b, target, optimize, false);
        const exe = try setupExe(b, target, optimize, version, modules);

        switch (t.os_tag.?) {
            .windows, .macos => {
                const archive_name = b.fmt("ztask-{s}-{s}.zip", .{
                    version,
                    t.zigTriple(b.allocator) catch unreachable,
                });

                const zip = b.addSystemCommand(&.{ "zip", "-9", "-q", "-j" });
                const archive = zip.addOutputFileArg(archive_name);
                zip.addDirectoryArg(exe.getEmittedBin());
                _ = zip.captureStdOut(.{});

                step.dependOn(&b.addInstallFileWithDir(
                    archive,
                    .{ .custom = "releases" },
                    archive_name,
                ).step);
            },
            else => {
                const archive_name = b.fmt("ztask-{s}-{s}.tar.xz", .{
                    version,
                    t.zigTriple(b.allocator) catch unreachable,
                });

                const tar = b.addSystemCommand(&.{ "tar", "-cJf" });

                const archive = tar.addOutputFileArg(archive_name);
                tar.addArg("-C");

                tar.addDirectoryArg(exe.getEmittedBinDirectory());
                tar.addArg("ztask");
                _ = tar.captureStdOut(.{});

                step.dependOn(&b.addInstallFileWithDir(
                    archive,
                    .{ .custom = "releases" },
                    archive_name,
                ).step);
            },
        }
    }
}

fn buildVersion(b: *std.Build) []const u8 {
    const version_tag = b.fmt("v{s}", .{zon.version});
    const git_describe = runGitDescribe(b, version_tag) catch return zon.version;
    defer b.allocator.free(git_describe);

    const text = std.mem.trim(u8, git_describe, "\n");
    const hash_separator = std.mem.lastIndexOf(u8, text, "-g") orelse
        return zon.version;
    const count_separator = std.mem.lastIndexOfScalar(u8, text[0..hash_separator], '-') orelse
        return zon.version;
    const tag_name = text[0..count_separator];
    const count = text[count_separator + 1 .. hash_separator];
    const hash_end = if (std.mem.endsWith(u8, text, "-dirty"))
        text.len - "-dirty".len
    else
        text.len;
    const hash = text[hash_separator + 2 .. hash_end];

    if (!std.mem.eql(u8, tag_name, version_tag) and
        !std.mem.eql(u8, tag_name, zon.version)) return zon.version;

    const not_dirty = hash_end == text.len;
    if (std.mem.eql(u8, count, "0")) return if (not_dirty)
        zon.version
    else
        b.fmt("{s}-dev+{s}.dirty", .{ zon.version, hash });

    const dirty = if (not_dirty) "" else ".dirty";
    return b.fmt("{s}-dev.{s}+{s}{s}", .{ zon.version, count, hash, dirty });
}

fn runGitDescribe(b: *std.Build, version_tag: []const u8) ![]u8 {
    const result = try std.process.run(b.allocator, b.graph.io, .{
        .argv = &.{
            "git",
            "describe",
            "--tags",
            "--long",
            "--dirty",
            "--match",
            version_tag,
            "--match",
            zon.version,
        },
    });
    defer b.allocator.free(result.stderr);

    switch (result.term) {
        .exited => |code| if (code != 0) {
            b.allocator.free(result.stdout);
            return error.GitCommandFailed;
        },
        else => {
            b.allocator.free(result.stdout);
            return error.GitCommandFailed;
        },
    }

    return result.stdout;
}
