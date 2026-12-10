//! What a parent process says to an embedded preview: the command line of
//! `preview_host.zig` and the lines it reads from stdin.

const std = @import("std");

pub const Bounds = struct { x: i32, y: i32, w: u32, h: u32 };

pub const Command = union(enum) {
    bounds: Bounds,
    show,
    hide,
};

/// The commands not yet applied. Only the latest bounds and visibility matter,
/// so a parent dragging a splitter faster than the preview paints leaves no
/// backlog behind.
pub const Pending = struct {
    bounds: ?Bounds = null,
    visible: ?bool = null,
    close: bool = false,

    pub fn add(self: *Pending, command: Command) void {
        switch (command) {
            .bounds => |b| self.bounds = b,
            .show => self.visible = true,
            .hide => self.visible = false,
        }
    }
};

pub const Args = struct {
    /// Where the installed preview lives (passed by `zig build preview`).
    dir: ?[]const u8 = null,
    /// The parent's HWND.
    parent: ?usize = null,
    bounds: ?Bounds = null,
};

fn boundsOf(words: [4][]const u8) ?Bounds {
    return .{
        .x = std.fmt.parseInt(i32, words[0], 10) catch return null,
        .y = std.fmt.parseInt(i32, words[1], 10) catch return null,
        .w = std.fmt.parseInt(u31, words[2], 10) catch return null,
        .h = std.fmt.parseInt(u31, words[3], 10) catch return null,
    };
}

/// `args` without the program name. `--parent` and `--bounds` go together.
pub fn parseArgs(args: []const []const u8) error{InvalidArguments}!Args {
    var out: Args = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--parent")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            const hwnd = std.fmt.parseInt(usize, args[i + 1], 0) catch return error.InvalidArguments;
            if (hwnd == 0) return error.InvalidArguments;
            out.parent = hwnd;
            i += 1;
        } else if (std.mem.eql(u8, arg, "--bounds")) {
            if (i + 4 >= args.len) return error.InvalidArguments;
            out.bounds = boundsOf(args[i + 1 ..][0..4].*) orelse return error.InvalidArguments;
            i += 4;
        } else if (std.mem.startsWith(u8, arg, "--") or out.dir != null) {
            return error.InvalidArguments;
        } else {
            out.dir = arg;
        }
    }
    if ((out.parent == null) != (out.bounds == null)) return error.InvalidArguments;
    return out;
}

/// One stdin line: `bounds x y w h`, `show` or `hide`. Null for anything else.
pub fn parseCommand(line: []const u8) ?Command {
    var it = std.mem.tokenizeAny(u8, line, " \t\r");
    const verb = it.next() orelse return null;
    const command: Command = if (std.mem.eql(u8, verb, "show"))
        .show
    else if (std.mem.eql(u8, verb, "hide"))
        .hide
    else if (std.mem.eql(u8, verb, "bounds")) blk: {
        var words: [4][]const u8 = undefined;
        for (&words) |*word| word.* = it.next() orelse return null;
        break :blk .{ .bounds = boundsOf(words) orelse return null };
    } else return null;
    return if (it.next() == null) command else null;
}

test "parseCommand reads the three commands and rejects the rest" {
    try std.testing.expectEqual(Command.show, parseCommand("show\r").?);
    try std.testing.expectEqual(Command.hide, parseCommand("  hide ").?);
    try std.testing.expectEqual(
        Bounds{ .x = -4, .y = 10, .w = 300, .h = 200 },
        parseCommand("bounds -4 10 300 200\r").?.bounds,
    );
    for ([_][]const u8{ "", "show now", "bounds 1 2 3", "bounds 1 2 -3 4", "bounds 1 2 3 4 5", "quit" }) |bad| {
        try std.testing.expectEqual(@as(?Command, null), parseCommand(bad));
    }
}

test "Pending keeps only the latest bounds and visibility" {
    var p: Pending = .{};
    for ([_][]const u8{ "bounds 0 0 1 1", "hide", "bounds 0 0 2 2", "show" }) |line| p.add(parseCommand(line).?);
    try std.testing.expectEqual(@as(u32, 2), p.bounds.?.w);
    try std.testing.expectEqual(@as(?bool, true), p.visible);
}

test "parseArgs takes the install dir and the embedding flags" {
    const plain = try parseArgs(&.{"zig-out/preview"});
    try std.testing.expectEqualStrings("zig-out/preview", plain.dir.?);
    try std.testing.expectEqual(@as(?usize, null), plain.parent);

    const child = try parseArgs(&.{ "--parent", "0x1F0A", "--bounds", "0", "0", "640", "480" });
    try std.testing.expectEqual(@as(?usize, 0x1F0A), child.parent);
    try std.testing.expectEqual(@as(u32, 480), child.bounds.?.h);

    try std.testing.expectError(error.InvalidArguments, parseArgs(&.{ "--parent", "12" }));
    try std.testing.expectError(error.InvalidArguments, parseArgs(&.{ "--bounds", "0", "0", "1", "1" }));
    try std.testing.expectError(error.InvalidArguments, parseArgs(&.{ "--parent", "0", "--bounds", "0", "0", "1", "1" }));
    try std.testing.expectError(error.InvalidArguments, parseArgs(&.{"--nope"}));
}
