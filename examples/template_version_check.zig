//! Build-time guard for templates/app/template.json: its `zig fetch` post-action
//! must point at the tag of the version in the root build.zig.zon, so the
//! release bump cannot forget it. Run by `zig build test`.
//!
//! Usage: template_version_check <build.zig.zon> <templates/app/template.json>

const std = @import("std");

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        std.debug.print("usage: template_version_check <build.zig.zon> <template.json>\n", .{});
        return 2;
    }
    const cwd = std.Io.Dir.cwd();
    const zon = try cwd.readFileAlloc(init.io, args[1], arena, .limited(1 << 20));
    const tpl = try cwd.readFileAlloc(init.io, args[2], arena, .limited(1 << 20));

    const key = ".version = \"";
    const at = (std.mem.indexOf(u8, zon, key) orelse {
        std.debug.print("template_version_check: no .version in {s}\n", .{args[1]});
        return 1;
    }) + key.len;
    const end = std.mem.indexOfScalarPos(u8, zon, at, '"') orelse return 1;
    const version = zon[at..end];

    const want = try std.fmt.allocPrint(arena, "archive/refs/tags/v{s}.tar.gz", .{version});
    if (std.mem.indexOf(u8, tpl, want) == null) {
        std.debug.print("template_version_check: {s} does not fetch v{s}; update its post-action URL to ...{s}\n", .{ args[2], version, want });
        return 1;
    }
    return 0;
}
