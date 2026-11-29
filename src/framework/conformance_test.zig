//! Common control props conformance (see docs/plans/2026-11-28-common-control-props.md).
//!
//! Every interactive control (marker `pub const interactive = true`) must declare
//! `tooltip` and `aria_label` as `?[]const u8` AND forward both to one node. The
//! control list is derived from `framework.zig`'s public decls (top level, and one
//! level inside each module), so a new control can't be left out of a hand-kept list.
//! Known limits: a control not re-exported from `framework.zig`, or generic (a
//! function returning a type, like `VirtualGrid`), is not reached — VirtualGrid has
//! its own test. A type with neither `on_click` nor `disabled` and no marker is not
//! flagged.

const std = @import("std");
const fw = @import("../framework.zig");
const component = @import("component.zig");
const reg = @import("../core/registry.zig");
const ts = @import("test_support.zig");

/// Every component type (has `build`) reachable from `framework.zig`, deduplicated
/// (a type exported both at top level and inside its module appears once).
const controls: []const type = blk: {
    @setEvalBranchQuota(100_000);
    var list: []const type = &.{};
    for (std.meta.declarations(fw)) |name| {
        if (!isStructType(fw, name)) continue;
        const v = @field(fw, name);
        list = addUnique(list, v);
        for (std.meta.declarations(v)) |inner| {
            if (!isStructType(v, inner)) continue;
            list = addUnique(list, @field(v, inner));
        }
    }
    break :blk list;
};

fn isStructType(comptime NS: type, comptime name: []const u8) bool {
    if (@TypeOf(@field(NS, name)) != type) return false;
    return @typeInfo(@field(NS, name)) == .@"struct";
}

fn addUnique(comptime list: []const type, comptime T: type) []const type {
    if (!@hasDecl(T, "build")) return list;
    for (list) |U| if (U == T) return list;
    return list ++ [_]type{T};
}

fn isInteractive(comptime T: type) bool {
    return @hasDecl(T, "interactive") and T.interactive;
}

test "interactive controls declare tooltip and aria_label (comptime)" {
    comptime for (controls) |T| {
        if (isInteractive(T)) {
            for (.{ "tooltip", "aria_label" }) |field| {
                if (!@hasField(T, field) or @FieldType(T, field) != ?[]const u8)
                    @compileError(@typeName(T) ++ " is interactive but lacks `" ++ field ++ ": ?[]const u8 = null`");
            }
            if (!@hasDecl(T, "test_props"))
                @compileError(@typeName(T) ++ " is interactive but lacks `pub const test_props`");
        } else if ((@hasField(T, "on_click") or @hasField(T, "disabled")) and !@hasDecl(T, "interactive")) {
            @compileError(@typeName(T) ++ " has on_click/disabled but no `pub const interactive` marker " ++
                "(set it to true, or to false with a comment saying why it is not a control)");
        }
    };
}

test "interactive controls forward tooltip and aria_label to one node (runtime)" {
    var checked: usize = 0;
    inline for (controls) |T| {
        if (comptime isInteractive(T)) {
            expectForwards(T) catch |e| {
                std.debug.print("{s}: tooltip/aria_label not forwarded to one node\n", .{@typeName(T)});
                return e;
            };
            checked += 1;
        }
    }
    // Guards the walk itself: if it silently found nothing, the test would pass vacuously.
    try std.testing.expect(checked >= 9);
}

fn expectForwards(comptime T: type) !void {
    var env = ts.Harness.init(std.testing.allocator);
    defer env.deinit();
    env.wire();
    const Build = struct {
        fn run(e: *ts.Harness) !*T {
            var b = component.UIBuilder.init(&e.registry, &e.store);
            var ctx = component.BuildContext{ .builder = &b, .router = &e.router, .mounts = &e.mounts };
            _ = try b.openNodeKeyed(.box, null);
            try ctx.mountOwned(T, T.test_props);
            b.close();
            const anchor = e.registry.getNode(0).?.first_child;
            return @ptrCast(@alignCast(e.mounts.get(anchor).?.component_ptr));
        }
    };
    const inst = try Build.run(&env);
    // Fields absent from init_props persist across re-mounts, so set them on the
    // instance and rebuild: the build must forward them.
    inst.tooltip = "tip-probe";
    inst.aria_label = "name-probe";
    _ = try Build.run(&env);
    for (env.registry.nodes.items, 0..) |n, i| {
        if (!n.alive) continue;
        const id: reg.NodeId = @intCast(i);
        const tip = env.store.getModifier(id, .tooltip) orelse continue;
        const name = env.store.getModifier(id, .label) orelse continue;
        if (std.mem.eql(u8, tip.string, "tip-probe") and std.mem.eql(u8, name.string, "name-probe")) return;
    }
    return error.NotForwarded;
}
