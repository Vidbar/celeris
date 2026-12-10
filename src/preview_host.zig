//! The program behind `zig build preview` (see `addPreview` in build.zig): one
//! window showing `previews.preview_<Name>`, the app's own component.

const std = @import("std");
const fw = @import("celeris").framework;
const previews = @import("previews");
const name: []const u8 = @import("preview_options").name;

const prefix = "preview_";
const Preview = if (@hasDecl(previews, prefix ++ name))
    @field(previews, prefix ++ name)
else
    @compileError("no preview named '" ++ name ++ "'. Available: " ++ available);

const available = blk: {
    var list: []const u8 = "";
    for (@typeInfo(previews).@"struct".decl_names) |decl| {
        if (!std.mem.startsWith(u8, decl, prefix)) continue;
        list = list ++ (if (list.len == 0) "" else ", ") ++ decl[prefix.len..];
    }
    break :blk if (list.len == 0) "none (declare `pub const preview_<Name>`)" else list;
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    // `zig build preview` runs the cached binary and passes the directory of the
    // installed one; started from there, the program finds it by itself.
    const args = try init.minimal.args.toSlice(arena);
    const dir = if (args.len > 1) args[1] else blk: {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const len = try std.process.executableDirPath(init.io, &buf);
        break :blk try arena.dupe(u8, buf[0..len]);
    };

    var router = fw.events.EventRouter.init(std.heap.c_allocator);
    defer router.deinit();

    var app: Preview = .{};
    try fw.runApp(&app, &router, .{
        .title = "Preview: " ++ name,
        .activate = false,
        .position_file = try std.fs.path.join(arena, &.{ dir, name ++ ".position" }),
    });
}
