pub const builder = @import("framework/builder.zig");
pub const application = @import("framework/application.zig");
pub const runApp = application.runApp;
/// Native OS file dialogs (open / save / pick-folder), window-scoped.
pub const dialogs = application.dialogs;
/// Window controls: the `runApp`-owned window (the escape hatch for apps that set
/// `hide_app_bar` and mount their own title bar), plus `window.open` for a second
/// window with its own component tree.
pub const window = application.window;
pub const WindowOptions = application.WindowOptions;
pub const WindowHandle = application.WindowHandle;
pub const Placement = application.Placement;
/// Window geometry in logical px, as returned by `window.bounds()` / `workArea()`.
pub const Rect = @import("platform/platform.zig").Rect;
pub const CornerPreference = @import("platform/platform.zig").CornerPreference;
pub const ThemeSource = application.ThemeSource;
/// A secondary window bound to a signal — the declarative form of `window.open`.
pub const overlay_window = @import("framework/overlay_window.zig");
pub const OverlayWindow = overlay_window.OverlayWindow;
pub const signals = @import("core/signals.zig");
/// Vertex type for `NodeType.path` nodes (`b.path(...)`). See `core/path.zig`.
pub const PathVertex = @import("core/path.zig").PathVertex;
pub const component = @import("framework/component.zig");
pub const events = @import("framework/events.zig");
pub const scroll_view = @import("framework/scroll_view.zig");
pub const scrollbar = @import("framework/scrollbar.zig");
pub const Scrollbar = scrollbar.Scrollbar;
pub const virtual_list = @import("framework/virtual_list.zig");
pub const virtual_grid = @import("framework/virtual_grid.zig");
pub const VirtualGrid = virtual_grid.VirtualGrid;
pub const CellCoord = virtual_grid.CellCoord;
pub const CellRange = virtual_grid.CellRange;
pub const progress = @import("framework/progress.zig");
pub const tooltip = @import("framework/tooltip.zig");
pub const toast = @import("framework/toast.zig");
pub const tree_list = @import("framework/tree_list.zig");
pub const text_input = @import("framework/text_input.zig");
/// Text metrics that layout uses — the stable, public door to them. A component
/// that sizes rows to text (a virtualized list, a code view) uses these instead of
/// hardcoding px, so its rows match what the text nodes actually measure.
pub const text = struct {
    const t = @import("render/text.zig");
    /// Default line-height multiplier (1.55): a line slot is `font_size × this`.
    pub const default_line_height = t.LINE_HEIGHT_FACTOR;
    /// Height of one line slot at `font_size` with the default line height.
    pub const lineHeight = t.lineHeight;
    /// Height of one line slot at `font_size` with an explicit multiplier — the
    /// same value a text node with `.line_height = factor` measures per line.
    pub const lineHeightWith = t.lineHeightWith;
    /// The type of a text block's vertical geometry (baseline, caret band, …) in a
    /// box. Get one from `TextMeasure.vertical` / `verticalWith` (engine-exact) or
    /// `fw.builder.verticalFallback` / `verticalFallbackWith`.
    pub const VerticalLayout = t.VerticalLayout;
    /// Face selection bits (bold / mono / italic) — `b.fontBold` / `fontMono` / `fontItalic`.
    pub const FontRole = t.FontRole;
    /// Underline / strikethrough / overline set — `b.textDecoration`, `.text_decoration`.
    pub const TextDecoration = t.TextDecoration;
    pub const UnderlineStyle = t.UnderlineStyle;
    /// Alpha of faint text (SGR 2) — `b.textFaint`.
    pub const faint_opacity = t.FAINT_OPACITY;
    /// Shear of synthetic italic (tan 14°) when a role has no italic face.
    pub const synthetic_italic_shear = t.SYNTHETIC_ITALIC_SHEAR;
};
pub const theme = @import("framework/theme.zig");
pub const color = @import("core/color.zig");
pub const tonal_palette = @import("core/tonal_palette.zig");
pub const color_scheme = @import("framework/color_scheme.zig");
pub const tree_view = @import("framework/tree_view.zig");
pub const column_header = @import("framework/column_header.zig");
pub const Column = column_header.Column;
pub const ColumnHeader = column_header.ColumnHeader;
pub const split_pane = @import("framework/split_pane.zig");
pub const tabs = @import("framework/tabs.zig");
pub const stack = @import("framework/stack.zig");
pub const grid = @import("framework/grid.zig");
pub const text_area = @import("framework/text_area.zig");
pub const button = @import("framework/button.zig");
pub const icon_button = @import("framework/icon_button.zig");
/// Helpers for testing YOUR widgets and apps headlessly: find nodes by role or
/// name, click, type, and assert on the same accessibility tree screen readers see.
pub const testkit = @import("framework/testkit.zig");
pub const icons = @import("framework/icons.zig");
pub const checkbox = @import("framework/checkbox.zig");
pub const radio = @import("framework/radio.zig");
pub const radio_group = @import("framework/radio_group.zig");
pub const slider = @import("framework/slider.zig");
pub const dropdown = @import("framework/dropdown.zig");
pub const dialog = @import("framework/dialog.zig");
/// Turns the engine's routine stderr diagnostics on or off (off by default;
/// `CELERIS_LOG` also enables them). Warnings are always printed.
pub const setVerboseLogging = @import("core/log.zig").setVerbose;
pub const menu = @import("framework/menu.zig");
pub const app_bar = @import("framework/app_bar.zig");
pub const window_chrome = @import("framework/window_chrome.zig");
pub const bottom_bar = @import("framework/bottom_bar.zig");
pub const status_bar = @import("framework/status_bar.zig");

test {
    // Force analysis of every framework module so their unit tests are
    // discovered by the test runner.
    @import("std").testing.refAllDecls(@This());
}

/// A property value (color, dimension, keyword, …) — what `signals.bindStyle` /
/// `bindLayout` signals carry.
pub const PropValue = @import("core/properties.zig").PropValue;
pub const Window = @import("framework/window.zig").Window;

// ── Common control props conformance ─────────────────────────────────────────
// Every interactive control (marker `pub const interactive = true`) must declare
// `tooltip` and `aria_label` as `?[]const u8` AND forward them to its accessible
// node. The control list is derived from this file's public decls, so a new
// control can't be forgotten in a hand-kept list. See
// docs/plans/2026-11-28-common-control-props.md.

const std_ = @import("std");

/// Calls `f(T)` for every component type (has `build`) reachable from this file:
/// directly, or one level inside a module namespace.
fn forEachControl(comptime f: fn (comptime type) void) void {
    @setEvalBranchQuota(100_000);
    const Self = @This();
    inline for (comptime std_.meta.declarations(Self)) |name| {
        if (comptime !isStructType(Self, name)) continue;
        const v = @field(Self, name);
        if (comptime @hasDecl(v, "build")) f(v);
        inline for (comptime std_.meta.declarations(v)) |inner| {
            if (comptime !isStructType(v, inner)) continue;
            const w = @field(v, inner);
            if (comptime @hasDecl(w, "build")) f(w);
        }
    }
}

fn isStructType(comptime NS: type, comptime name: []const u8) bool {
    if (@TypeOf(@field(NS, name)) != type) return false;
    return @typeInfo(@field(NS, name)) == .@"struct";
}

fn isInteractive(comptime T: type) bool {
    return @hasDecl(T, "interactive") and T.interactive;
}

fn checkControlShape(comptime T: type) void {
    if (isInteractive(T)) {
        inline for (.{ "tooltip", "aria_label" }) |field| {
            if (!@hasField(T, field) or @FieldType(T, field) != ?[]const u8)
                @compileError(@typeName(T) ++ " is interactive but lacks `" ++ field ++ ": ?[]const u8 = null`");
        }
        if (!@hasDecl(T, "test_props"))
            @compileError(@typeName(T) ++ " is interactive but lacks `pub const test_props`");
    } else if (@hasField(T, "on_click") or @hasField(T, "disabled")) {
        // Looks like a control (clickable / disable-able) but isn't marked.
        if (!@hasDecl(T, "interactive"))
            @compileError(@typeName(T) ++ " has on_click/disabled but no `pub const interactive` marker " ++
                "(set it to true, or to false with a comment saying why it is not a control)");
    }
}

test "interactive controls declare tooltip and aria_label (comptime)" {
    @setEvalBranchQuota(100_000);
    comptime forEachControl(checkControlShape);
}

fn expectForwards(comptime T: type) void {
    if (comptime !isInteractive(T)) return;
    expectForwardsImpl(T) catch |e| {
        std_.debug.print("{s}: tooltip/aria_label not forwarded to one node ({s})\n", .{ @typeName(T), @errorName(e) });
        @panic("common-props forwarding");
    };
}

fn expectForwardsImpl(comptime T: type) !void {
    const ts = @import("framework/test_support.zig");
    var env = ts.Harness.init(std_.testing.allocator);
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
        const id: @import("core/registry.zig").NodeId = @intCast(i);
        const tip = env.store.getModifier(id, .tooltip) orelse continue;
        const name = env.store.getModifier(id, .label) orelse continue;
        if (std_.mem.eql(u8, tip.string, "tip-probe") and std_.mem.eql(u8, name.string, "name-probe")) return;
    }
    return error.NotForwarded;
}

test "interactive controls forward tooltip and aria_label to one node (runtime)" {
    forEachControl(expectForwards);
}
