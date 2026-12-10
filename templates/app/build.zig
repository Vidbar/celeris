const std = @import("std");
const celeris_build = @import("celeris"); // Celeris' build.zig

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const celeris = b.dependency("celeris", .{ .target = target, .optimize = optimize });

    const exe = b.addExecutable(.{
        .name = "celeris_app",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    exe.root_module.addImport("celeris", celeris.module("celeris"));
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    b.step("run", "Run the app").dependOn(&run.step);
    // Installs wgpu_native.dll / libwgpu_native.so next to your exe and puts it
    // on the run step's PATH.
    celeris_build.addRuntimeDeps(b, celeris, exe, run);

    // `zig build preview -Dpreview=Hello`: one component of src/previews.zig in
    // its own window, built into zig-out/preview/.
    _ = celeris_build.addPreview(b, celeris, .{
        .root_source_file = b.path("src/previews.zig"),
        .target = target,
        .optimize = optimize,
    });
}
