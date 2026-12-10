//! The program behind `zig build preview` (see `addPreview` in build.zig): one
//! window showing `previews.preview_<Name>`, the app's own component.

const std = @import("std");
const builtin = @import("builtin");
const fw = @import("celeris").framework;
const protocol = @import("celeris").preview_protocol;
// With -Dpreview-file, the module is a generated root that points at the file.
const root = @import("previews");
const previews = if (@hasDecl(root, "celeris_preview_file")) root.celeris_preview_file else root;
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
    const argv = try init.minimal.args.toSlice(arena);
    const args = protocol.parseArgs(@ptrCast(argv[1..])) catch {
        std.log.err("usage: preview [--parent <hwnd> --bounds <x> <y> <w> <h>]", .{});
        std.process.exit(2);
    };
    const dir = args.dir orelse blk: {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const len = try std.process.executableDirPath(init.io, &buf);
        break :blk try arena.dupe(u8, buf[0..len]);
    };

    var router = fw.events.EventRouter.init(std.heap.c_allocator);
    defer router.deinit();

    // Embedding is Windows only: elsewhere the flags are ignored.
    const embed: ?fw.Embed = if (builtin.os.tag != .windows) null else if (args.parent) |parent| .{
        .parent = parent,
        .x = args.bounds.?.x,
        .y = args.bounds.?.y,
        .w = args.bounds.?.w,
        .h = args.bounds.?.h,
    } else null;
    // Commands posted before the window exists wait for the loop to start.
    if (embed != null) (try std.Thread.spawn(.{}, readCommands, .{init.io})).detach();

    var app: Preview = .{};
    try fw.runApp(&app, &router, .{
        .title = "Preview: " ++ name,
        .activate = false,
        .embed = embed,
        .position_file = if (embed != null) null else try std.fs.path.join(arena, &.{ dir, name ++ ".position" }),
    });
}

/// Reads the parent's commands until stdin closes, which ends the preview: a
/// parent that is gone must not leave the process behind.
fn readCommands(io: std.Io) void {
    var buf: [256]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(io, &buf);
    while (true) {
        const line = reader.interface.takeDelimiter('\n') catch |err| switch (err) {
            error.ReadFailed => break,
            // Too long to be a command: skip it, do not close.
            error.StreamTooLong => {
                std.log.warn("preview: ignored an overlong line", .{});
                _ = reader.interface.discardDelimiterInclusive('\n') catch break;
                continue;
            },
        } orelse break;
        const command = protocol.parseCommand(line) orelse {
            std.log.warn("preview: ignored command '{s}'", .{line});
            continue;
        };
        post(command);
    }
    post(null);
}

var mutex: std.atomic.Mutex = .unlocked;
var pending: protocol.Pending = .{};
/// A task that will apply `pending` is already queued.
var scheduled = false;

fn lock() void {
    while (!mutex.tryLock()) std.atomic.spinLoopHint();
}

/// Records one command (null: close) for the UI thread.
fn post(command: ?protocol.Command) void {
    lock();
    if (command) |c| pending.add(c) else pending.close = true;
    const queued = scheduled;
    scheduled = true;
    mutex.unlock();
    if (!queued) fw.application.postTask(apply, {});
}

fn apply() void {
    lock();
    const now = pending;
    pending = .{};
    scheduled = false;
    mutex.unlock();

    if (now.close) return fw.embedded.close();
    if (now.bounds) |b| fw.embedded.setBounds(b.x, b.y, b.w, b.h);
    if (now.visible) |v| fw.embedded.setVisible(v);
}
