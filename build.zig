const std = @import("std");

/// Applies the include paths, native libraries, and C/C++ sources every Celeris
/// artifact needs, onto a module. Single source of truth for the dependency set.
fn linkNativeDeps(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) void {
    mod.addIncludePath(b.path("vendor"));
    mod.addIncludePath(b.path("vendor/wgpu-native/include/webgpu"));
    mod.addIncludePath(b.path("vendor/wgpu-native/include/wgpu"));

    switch (target.result.os.tag) {
        .windows => {
            mod.addLibraryPath(b.path("vendor/wgpu-native/lib"));
            mod.linkSystemLibrary("wgpu_native", .{});
            mod.linkSystemLibrary("user32", .{});
            mod.linkSystemLibrary("gdi32", .{});
            mod.linkSystemLibrary("kernel32", .{});
            mod.linkSystemLibrary("comdlg32", .{}); // GetOpenFileNameW / GetSaveFileNameW
            mod.linkSystemLibrary("ole32", .{}); // IFileOpenDialog (folder picker) + CoTaskMemFree
            mod.linkSystemLibrary("imm32", .{}); // IME composition (WM_IME_*)
            mod.linkSystemLibrary("dwmapi", .{}); // window corner preference (Win11)
            mod.linkSystemLibrary("dwrite", .{}); // hinted glyph rasterization (render/dwrite.zig)
        },
        .linux => {
            const libdir = b.path("vendor/wgpu-native/linux-x86_64/lib");
            mod.addLibraryPath(libdir);
            mod.addRPath(libdir);
            mod.linkSystemLibrary("wgpu_native", .{});
            // Wayland windowing backend (platform/linux.zig).
            mod.addIncludePath(.{ .cwd_relative = "/usr/include/libdecor-0" });
            mod.linkSystemLibrary("wayland-client", .{});
            mod.linkSystemLibrary("wayland-cursor", .{});
            mod.linkSystemLibrary("xkbcommon", .{});
            mod.linkSystemLibrary("decor-0", .{});
            // IME: generate the zwp_text_input_v3 client glue with wayland-scanner
            // (the protocol isn't in wayland-client core).
            const ti_xml = "/usr/share/wayland-protocols/unstable/text-input/text-input-unstable-v3.xml";
            const ti_code = b.addSystemCommand(&.{ "wayland-scanner", "private-code", ti_xml });
            const ti_c = ti_code.addOutputFileArg("text-input-unstable-v3-protocol.c");
            const ti_header = b.addSystemCommand(&.{ "wayland-scanner", "client-header", ti_xml });
            const ti_h = ti_header.addOutputFileArg("text-input-unstable-v3-client-protocol.h");
            mod.addCSourceFile(.{ .file = ti_c, .flags = &.{} });
            mod.addIncludePath(ti_h.dirname());
            const wl = addCHeader(b, mod, target, optimize, "c_wayland", &.{ "wayland-client.h", "wayland-cursor.h", "libdecor-0/libdecor.h", "xkbcommon/xkbcommon.h", "text-input-unstable-v3-client-protocol.h" });
            wl.addIncludePath(ti_h.dirname());
            wl.addIncludePath(.{ .cwd_relative = "/usr/include/libdecor-0" });
        },
        else => {},
    }

    mod.addCSourceFile(.{ .file = b.path("vendor/stb_truetype_impl.c"), .flags = &.{} });
    mod.addCSourceFile(.{ .file = b.path("vendor/stb_image_impl.c"), .flags = &.{} });

    // HarfBuzz (text shaping) — vendored amalgamation, C++.
    mod.addIncludePath(b.path("vendor/harfbuzz/src"));
    mod.addCSourceFile(.{ .file = b.path("vendor/harfbuzz/src/harfbuzz.cc"), .flags = &.{"-std=c++17"} });

    // C headers as importable modules (Zig 0.17 removed @cImport).
    _ = addCHeader(b, mod, target, optimize, "c_hb", &.{ "hb.h", "hb-ot.h" });
    _ = addCHeader(b, mod, target, optimize, "c_stbtt", &.{"stb_truetype.h"});
    _ = addCHeader(b, mod, target, optimize, "c_stbi", &.{"stb_image.h"});
    _ = addCHeader(b, mod, target, optimize, "c_wgpu", &.{ "webgpu.h", "wgpu.h" });
}

/// Translates a generated header that #includes `headers` and exposes it to
/// `mod` as `@import(name)`. Include paths mirror linkNativeDeps'. Returns the
/// step so callers can add platform-specific include paths.
fn addCHeader(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    name: []const u8,
    headers: []const []const u8,
) *std.Build.Step.TranslateC {
    var src: std.ArrayList(u8) = .empty;
    for (headers) |h| src.print(b.allocator, "#include <{s}>\n", .{h}) catch @panic("OOM");
    const wf = b.addWriteFiles();
    const header = wf.add(b.fmt("{s}.h", .{name}), src.items);
    const tc = b.addTranslateC(.{ .root_source_file = header, .target = target, .optimize = optimize });
    tc.addIncludePath(b.path("vendor"));
    tc.addIncludePath(b.path("vendor/harfbuzz/src"));
    tc.addIncludePath(b.path("vendor/wgpu-native/include/webgpu"));
    tc.addIncludePath(b.path("vendor/wgpu-native/include/wgpu"));
    mod.addImport(name, tc.createModule());
    return tc;
}

/// Prepends `owner`'s vendored wgpu runtime directory to a run step's PATH so
/// the child finds wgpu_native.dll. (Zig 0.17 removed Run.addPathDir and only
/// auto-adds DLLs that are build artifacts; `owner.root` is the absolute
/// package root, for the main build and for dependencies alike.)
fn addWgpuToPath(owner: *std.Build, run: *std.Build.Step.Run) void {
    const dir = owner.root.join(owner.allocator, "vendor/wgpu-native/lib") catch @panic("OOM");
    const abs = owner.fmt("{f}", .{dir});
    const env = run.getEnvMap();
    const new = if (env.get("PATH")) |old| owner.fmt("{s};{s}", .{ abs, old }) else abs;
    env.put("PATH", new) catch @panic("OOM");
}

/// Wires the wgpu runtime library into a consumer's build so apps run without
/// manual DLL copying. Call from the consumer's build.zig after creating the
/// exe and its run step:
///
///     const celeris = b.dependency("celeris", .{ .target = target, .optimize = optimize });
///     exe.root_module.addImport("celeris", celeris.module("celeris"));
///     @import("celeris").addRuntimeDeps(b, celeris, exe, run);
///
/// Windows: installs wgpu_native.dll next to the exe (zig-out/bin) and puts it
/// on the run step's PATH. Linux: the vendored .so + rpath already handle it,
/// but the .so is installed too so zig-out/bin stays self-contained.
/// `run` is optional — pass null if you only install.
pub fn addRuntimeDeps(
    b: *std.Build,
    dep: *std.Build.Dependency,
    exe: *std.Build.Step.Compile,
    run: ?*std.Build.Step.Run,
) void {
    switch (exe.rootModuleTarget().os.tag) {
        .windows => {
            const dll = dep.path("vendor/wgpu-native/lib/wgpu_native.dll");
            b.getInstallStep().dependOn(&b.addInstallBinFile(dll, "wgpu_native.dll").step);
            if (run) |r| addWgpuToPath(dep.builder, r);
        },
        .linux => {
            const so = dep.path("vendor/wgpu-native/linux-x86_64/lib/libwgpu_native.so");
            b.getInstallStep().dependOn(&b.addInstallBinFile(so, "libwgpu_native.so").step);
        },
        else => {},
    }
}

pub const PreviewOptions = struct {
    /// The app's file of `pub const preview_<Name>` components, and the default
    /// of -Dpreview-file. Its directory bounds what -Dpreview-file can name.
    root_source_file: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
};

/// Adds the steps `preview` (run) and `preview-install` (build only) to a
/// consumer's build; `-Dpreview=<Name>` picks the component. The program goes to
/// zig-out/preview/, never zig-out/bin. `-Dpreview-file=<path>` (relative to the
/// build root) takes the component from another file under the same directory:
/// a generated `.celeris_preview_root_<hash>.zig` is written there (ignore it in
/// git), so the file's relative imports keep working. Returns the module of the previews file,
/// so the app can add the imports its components need:
///
///     const previews = @import("celeris").addPreview(b, celeris, .{
///         .root_source_file = b.path("src/previews.zig"),
///         .target = target,
///         .optimize = optimize,
///     });
pub fn addPreview(b: *std.Build, dep: *std.Build.Dependency, options: PreviewOptions) *std.Build.Module {
    const file = b.option([]const u8, "preview-file", "File declaring preview_<Name>, relative to the build root");
    const name_option = b.option([]const u8, "preview", "Component to preview: previews.preview_<Name>");
    // Without -Dpreview nothing writes the generated root, so do not point at it.
    const redirect: PreviewRedirect = if (file != null and name_option != null) previewRedirect(b, options.root_source_file, file.?) else .none;
    const previews = b.createModule(.{
        .root_source_file = switch (redirect) {
            .generated => |g| b.path(g.root),
            else => options.root_source_file,
        },
        .target = options.target,
        .optimize = options.optimize,
    });
    previews.addImport("celeris", dep.module("celeris"));

    const run_step = b.step("preview", "Run the component preview named by -Dpreview=<Name>");
    const install_step = b.step("preview-install", "Build the preview into zig-out/preview without running it");
    const name = name_option orelse {
        const fail = b.addFail("pass -Dpreview=<Name> to choose the component to preview");
        run_step.dependOn(&fail.step);
        install_step.dependOn(&fail.step);
        return previews;
    };

    if (redirect == .invalid) {
        const fail = b.addFail(redirect.invalid);
        run_step.dependOn(&fail.step);
        install_step.dependOn(&fail.step);
        return previews;
    }

    const host = b.createModule(.{
        .root_source_file = dep.path("src/preview_host.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    host.addImport("celeris", dep.module("celeris"));
    host.addImport("previews", previews);
    const host_options = b.addOptions();
    host_options.addOption([]const u8, "name", name);
    host.addOptions("preview_options", host_options);

    const exe = b.addExecutable(.{ .name = "preview", .root_module = host });
    // No console of its own: one popping up would take the focus.
    exe.subsystem = .windows;
    if (redirect == .generated) {
        const write = b.addUpdateSourceFiles();
        write.addBytesToSource(redirect.generated.contents, redirect.generated.root);
        exe.step.dependOn(&write.step);
    }
    const dir: std.Build.InstallDir = .{ .custom = "preview" };
    install_step.dependOn(&b.addInstallArtifact(exe, .{ .dest_dir = .{ .override = dir } }).step);

    const run = b.addRunArtifact(exe);
    run.addDirectoryArg(b.graph.path(.install_prefix, "preview"));
    run.addPassthruArgs(); // zig build preview ... -- --parent <hwnd> --bounds x y w h
    run_step.dependOn(&run.step);

    // The runtime library next to the installed preview, as addRuntimeDeps does
    // for zig-out/bin.
    switch (exe.rootModuleTarget().os.tag) {
        .windows => {
            const dll = dep.path("vendor/wgpu-native/lib/wgpu_native.dll");
            install_step.dependOn(&b.addInstallFileWithDir(dll, dir, "wgpu_native.dll").step);
            addWgpuToPath(dep.builder, run);
        },
        .linux => {
            const so = dep.path("vendor/wgpu-native/linux-x86_64/lib/libwgpu_native.so");
            install_step.dependOn(&b.addInstallFileWithDir(so, dir, "libwgpu_native.so").step);
        },
        else => {},
    }
    return previews;
}

const PreviewRedirect = union(enum) {
    /// Use `PreviewOptions.root_source_file` itself.
    none,
    /// A module root, written next to it, that points at the chosen file.
    generated: struct { root: []const u8, contents: []const u8 },
    /// Why the chosen file cannot be used.
    invalid: []const u8,
};

/// A relative path with `/` separators and no `.` or empty parts; null when it is
/// absolute or climbs with `..`.
fn normalizePath(b: *std.Build, path: []const u8) ?[]const u8 {
    if (std.fs.path.isAbsolute(path)) return null;
    var out: std.ArrayList(u8) = .empty;
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return null;
        if (std.mem.eql(u8, part, ".")) continue;
        if (out.items.len > 0) out.append(b.allocator, '/') catch @panic("OOM");
        out.appendSlice(b.allocator, part) catch @panic("OOM");
    }
    return out.items;
}

/// A Zig module only imports files under its root file's directory, so rooting
/// the module at the chosen file would break its `@import("../...")`. The root
/// goes in the default previews file's directory instead.
fn previewRedirect(b: *std.Build, default: std.Build.LazyPath, file: []const u8) PreviewRedirect {
    const base = switch (default) {
        .src_path => |p| if (p.owner == b) normalizePath(b, p.sub_path) else null,
        else => null,
    } orelse return .{ .invalid = "-Dpreview-file needs PreviewOptions.root_source_file to come from b.path()" };
    const dir = std.fs.path.dirnamePosix(base) orelse "";
    const rest = normalizePath(b, file) orelse "";
    if (std.mem.eql(u8, rest, base)) return .none;

    const prefix = if (dir.len == 0) "" else b.fmt("{s}/", .{dir});
    const inside = std.mem.startsWith(u8, rest, prefix) and
        std.mem.endsWith(u8, rest, ".zig") and std.mem.indexOfScalar(u8, rest, '"') == null;
    if (!inside) return .{ .invalid = b.fmt("-Dpreview-file={s}: pass a .zig file under {s}/, relative to the build root", .{ file, if (dir.len == 0) "." else dir }) };

    return .{
        .generated = .{
            // One root per file: builds of two previews at once must not share it.
            .root = b.fmt("{s}.celeris_preview_root_{x}.zig", .{ prefix, std.hash.Wyhash.hash(0, rest) }),
            .contents = b.fmt(
                "// Generated by `zig build preview -Dpreview-file`; safe to delete.\n" ++
                    "pub const celeris_preview_file = @import(\"{s}\");\n",
                .{rest[prefix.len..]},
            ),
        },
    };
}

const ExampleApp = struct {
    name: []const u8,
    root: []const u8,
    step: []const u8,
    desc: []const u8,
};

const example_apps = [_]ExampleApp{
    .{ .name = "headless_test", .root = "examples/headless_test.zig", .step = "headless", .desc = "Run the headless C-API smoke test (no GPU window)" },
    .{ .name = "dashboard", .root = "examples/dashboard.zig", .step = "dashboard", .desc = "Run the dashboard example (every widget, reactive component model)" },
    .{ .name = "counter", .root = "examples/counter.zig", .step = "counter", .desc = "Run the canonical counter example (new component/signal model) — pinned verbatim in docs/FRAMEWORK_API.md" },
    .{ .name = "devtools", .root = "src/devtools/inspector.zig", .step = "devtools", .desc = "Run the DevTools inspector (inspects a second engine live)" },
    .{ .name = "thread_test", .root = "examples/thread_test.zig", .step = "thread_test", .desc = "Test background threads and celeris_post_task" },
    .{ .name = "tree_bench", .root = "examples/tree_bench.zig", .step = "tree_bench", .desc = "Large virtualized TreeView for re-measuring bake/render cost" },
    .{ .name = "explorer", .root = "examples/explorer.zig", .step = "explorer", .desc = "VS Code-style explorer: one-line rows, preview click, context menu, start-aligned header" },
    .{ .name = "selector_actions", .root = "examples/selector_actions.zig", .step = "selector_actions", .desc = "Selector with actions recipe: Button + Menu (header, radio items, command row) next to a toolbar-sized Dropdown" },
    .{ .name = "debugger_variables", .root = "examples/debugger_variables.zig", .step = "debugger_variables", .desc = "Debugger Variables view: TreeView columns, resizable ColumnHeader, lazy branches, two-axis scroll" },
    .{ .name = "titlebar_proto", .root = "examples/titlebar_proto.zig", .step = "titlebar_proto", .desc = "App-composed custom window caption via the app_bar slot" },
    .{ .name = "restyle_inspector", .root = "examples/restyle_inspector.zig", .step = "restyle_inspector", .desc = "Live editable style inspector" },
    .{ .name = "property_panel", .root = "examples/property_panel.zig", .step = "property_panel", .desc = "Key/value property panel recipe (DevTools inspector pane) — referenced in docs/FRAMEWORK_API.md" },
    .{ .name = "replay_evidence", .root = "examples/replay_evidence.zig", .step = "replay_evidence", .desc = "Session replay with per-frame evidence + repo link, plus a steppable execution trace with breakpoints" },
    .{ .name = "overlay_bar", .root = "examples/overlay_bar.zig", .step = "overlay_bar", .desc = "Always-on-top secondary window with its own component tree" },
    .{ .name = "fuzz_api", .root = "examples/fuzz_api.zig", .step = "fuzz_api", .desc = "Adversarial C-API smoke test (invalid handles, bad UTF-8, NaN, cycles)" },
    .{ .name = "perf_bench", .root = "examples/perf_bench.zig", .step = "perf_bench", .desc = "Headless build+layout throughput bench (no window; unattended)" },
    .{ .name = "uia_showcase", .root = "examples/uia_showcase.zig", .step = "uia_showcase", .desc = "Widgets exercising UIA action patterns (Invoke/Toggle/Value/Expand/Selection) for Inspect.exe/NVDA validation" },
    .{ .name = "path_demo", .root = "examples/path_demo.zig", .step = "path_demo", .desc = "NodeType.path visual check: diagonal / cubic / elbow / connection / closed triangle at 3 scales" },
    .{ .name = "resize_list", .root = "examples/resize_list.zig", .step = "resize_list", .desc = "on_resize: full-window VirtualList(fill) that tracks the window height" },
    .{ .name = "window_edge", .root = "examples/window_edge.zig", .step = "window_edge", .desc = "Manual check: .round + window_outline shows one continuous edge, no white strip" },
    .{ .name = "rounded_clip", .root = "examples/rounded_clip.zig", .step = "rounded_clip", .desc = "Manual check: overflowHidden + radius clips children to the rounded shape" },
    .{ .name = "text_styles", .root = "examples/text_styles.zig", .step = "text_styles", .desc = "Text styles at three sizes: italic (real/synthetic), underline styles + color, strikethrough, overline, faint" },
    .{ .name = "alt_focus", .root = "examples/alt_focus.zig", .step = "alt_focus", .desc = "Alt chords (capturesAltKeys) and programmatic focus (requestFocus) side by side" },
    .{ .name = "virtual_grid", .root = "examples/virtual_grid.zig", .step = "virtual_grid", .desc = "VirtualGrid: 100k x 40 windowed grid over a pull source, frozen header, keyboard cell nav" },
    .{ .name = "celeris_app", .root = "templates/app/src/main.zig", .step = "template_app", .desc = "Run the project template (templates/app); scripts/template_check.sh builds it as a dependent" },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Opt-in zone profiler (src/core/profiler.zig). Off by default so release
    // builds carry zero instrumentation; `zig build -Dprofiling ...` turns it on.
    // At runtime it still does nothing until the host sets CELERIS_TRACE.
    const profiling = b.option(bool, "profiling", "Compile in the zone profiler (Chrome Trace export)") orelse false;
    const build_opts = b.addOptions();
    build_opts.addOption(bool, "profiling", profiling);

    // ─── Engine module shared by all executables ──────────────────────────────
    const m_engine = b.addModule("celeris", .{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
    });
    m_engine.addOptions("build_options", build_opts);
    // Codicons icon font (CC BY 4.0), embedded into the binary — icons are PUA
    // glyphs rendered through the normal text stack, no runtime asset needed.
    m_engine.addAnonymousImport("codicon_ttf", .{ .root_source_file = b.path("vendor/codicons/codicon.ttf") });
    linkNativeDeps(b, m_engine, target, optimize);

    // ─── Shared library (celeris.dll) ─────────────────────────────────────────
    const lib = b.addLibrary(.{
        .name = "celeris",
        .root_module = m_engine,
        .linkage = .dynamic,
    });
    b.installArtifact(lib);

    // Ship the C-ABI header next to the library so host bindings have the contract.
    b.installFile("include/celeris.h", "include/celeris.h");

    // Ship the wgpu_native runtime DLL next to the installed binaries so the
    // Windows loader finds it via the executable's directory. (Windows only —
    // Linux links libwgpu_native.so via rpath from the vendored .so.)
    if (target.result.os.tag == .windows) {
        b.installBinFile("vendor/wgpu-native/lib/wgpu_native.dll", "wgpu_native.dll");
    }

    // For a distributable bundle the runtime .so sits next to the executable.
    if (target.result.os.tag == .linux) m_engine.addRPath(.{ .cwd_relative = "$ORIGIN" });

    // ─── Distribution bundle ───────────────────────────────────────────────────
    // `zig build dist` produces a self-contained, runnable zig-out/bin: the
    // example executables + the wgpu runtime lib, co-located. Zip zig-out/bin and ship it.
    const dist_step = b.step("dist", "Build a self-contained runnable bundle in zig-out/bin");
    switch (target.result.os.tag) {
        .windows => dist_step.dependOn(&b.addInstallBinFile(b.path("vendor/wgpu-native/lib/wgpu_native.dll"), "wgpu_native.dll").step),
        .linux => dist_step.dependOn(&b.addInstallBinFile(b.path("vendor/wgpu-native/linux-x86_64/lib/libwgpu_native.so"), "libwgpu_native.so").step),
        else => {},
    }

    // ─── Example / tool executables ───────────────────────────────────────────
    const examples_step = b.step("examples", "Compile all example executables without running them");
    for (example_apps) |app| {
        const exe_mod = b.createModule(.{
            .root_source_file = b.path(app.root),
            .target = target,
            .optimize = optimize,
        });
        exe_mod.addImport("celeris", m_engine);
        const exe = b.addExecutable(.{ .name = app.name, .root_module = exe_mod });
        examples_step.dependOn(&exe.step);
        dist_step.dependOn(&b.addInstallArtifact(exe, .{}).step);

        const run = b.addRunArtifact(exe);
        run.step.dependOn(b.getInstallStep());
        addWgpuToPath(b, run);
        b.step(app.step, app.desc).dependOn(&run.step);
    }

    // ─── fuzz_api as a test gate, always in Debug ──────────────────────────────
    // `zig build test` should catch what fuzz_api catches (three real defects —
    // a crash and two leaks — came out of one manual run of it) without anyone
    // remembering to run it separately. Leak detection specifically needs
    // Debug: `EngineGpa` in c_api.zig picks a DebugAllocator vs. release's
    // `std.heap.c_allocator` off the *module's own* comptime `optimize`, so a
    // fuzz binary built through the top-level `-Doptimize` flag would silently
    // stop catching leaks the moment someone ran `zig build test -Doptimize=
    // ReleaseFast`. A second engine module pinned to `.Debug` keeps the gate
    // meaningful regardless of what flag the rest of the build used.
    const m_engine_debug = b.createModule(.{ // build-internal; not offered to dependents
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = .debug,
        .link_libc = true,
        .link_libcpp = true,
    });
    m_engine_debug.addOptions("build_options", build_opts);
    m_engine_debug.addAnonymousImport("codicon_ttf", .{ .root_source_file = b.path("vendor/codicons/codicon.ttf") });
    linkNativeDeps(b, m_engine_debug, target, .debug);

    const fuzz_api_gate_mod = b.createModule(.{
        .root_source_file = b.path("examples/fuzz_api.zig"),
        .target = target,
        .optimize = .debug,
    });
    fuzz_api_gate_mod.addImport("celeris", m_engine_debug);
    const fuzz_api_gate_exe = b.addExecutable(.{ .name = "fuzz_api_ci", .root_module = fuzz_api_gate_mod });
    const run_fuzz_api_gate = b.addRunArtifact(fuzz_api_gate_exe);
    run_fuzz_api_gate.step.dependOn(b.getInstallStep());
    addWgpuToPath(b, run_fuzz_api_gate);

    // ─── Unit tests ───────────────────────────────────────────────────────────
    const tf = b.option([]const u8, "tf", "test filter") orelse "";
    const main_tests = b.addTest(.{ .root_module = m_engine, .filters = if (tf.len > 0) &.{tf} else &.{} });
    const run_main_tests = b.addRunArtifact(main_tests);
    addWgpuToPath(b, run_main_tests);

    const fmt_step = b.addFmt(.{
        .paths = b.pathList(&.{ "src", "examples", "templates", "build.zig" }),
    });
    const check_fmt = b.addFmt(.{
        .paths = b.pathList(&.{ "src", "examples", "templates", "build.zig" }),
        .check = true,
    });
    b.step("fmt", "Format all source files").dependOn(&fmt_step.step);

    // ─── C host smoke test ─────────────────────────────────────────────────────
    // A plain C program built against include/celeris.h and linked to the shared
    // library: fails the build if the header stops compiling, declares a symbol
    // the library doesn't export, or the string-keyed property surface regresses.
    const c_smoke_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    c_smoke_mod.addCSourceFile(.{ .file = b.path("examples/c_smoke.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    c_smoke_mod.addIncludePath(b.path("include"));
    c_smoke_mod.linkLibrary(lib);
    const c_smoke_exe = b.addExecutable(.{ .name = "c_smoke", .root_module = c_smoke_mod });
    const run_c_smoke = b.addRunArtifact(c_smoke_exe);
    addWgpuToPath(b, run_c_smoke);
    run_c_smoke.expectExitCode(0);

    // ─── Docs guard: the Quick Start snippet must match examples/counter.zig ─────
    const doc_check_exe = b.addExecutable(.{ .name = "doc_snippet_check", .root_module = b.createModule(.{
        .root_source_file = b.path("examples/doc_snippet_check.zig"),
        .target = b.graph.host,
    }) });
    const run_doc_check = b.addRunArtifact(doc_check_exe);
    run_doc_check.addFileArg(b.path("docs/FRAMEWORK_API.md"));
    run_doc_check.addFileArg(b.path("examples/counter.zig"));
    run_doc_check.addArg("This is `examples/counter.zig` verbatim");
    run_doc_check.expectExitCode(0);
    const run_readme_check = b.addRunArtifact(doc_check_exe);
    run_readme_check.addFileArg(b.path("README.md"));
    run_readme_check.addFileArg(b.path("templates/app/build.zig"));
    run_readme_check.addArg("This is `templates/app/build.zig` verbatim");
    run_readme_check.expectExitCode(0);

    // ─── Template guard: templates/app/template.json fetches this release ──────
    const tpl_check_exe = b.addExecutable(.{ .name = "template_version_check", .root_module = b.createModule(.{
        .root_source_file = b.path("examples/template_version_check.zig"),
        .target = b.graph.host,
    }) });
    const run_tpl_check = b.addRunArtifact(tpl_check_exe);
    run_tpl_check.addFileArg(b.path("build.zig.zon"));
    run_tpl_check.addFileArg(b.path("templates/app/template.json"));
    run_tpl_check.expectExitCode(0);

    const test_step = b.step("test", "Run all unit tests");
    test_step.dependOn(&run_doc_check.step);
    test_step.dependOn(&run_tpl_check.step);
    test_step.dependOn(&run_readme_check.step);
    test_step.dependOn(&run_main_tests.step);
    test_step.dependOn(&run_c_smoke.step);
    test_step.dependOn(&run_fuzz_api_gate.step);
    test_step.dependOn(&check_fmt.step);
}
