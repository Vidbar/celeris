//! Linux windowing backend — Wayland (libdecor for decorations + xdg-shell,
//! wayland-client for surfaces/input, xkbcommon for keyboard). X11 is not
//! supported by design.
//!
//! Multi-window model: connection-global state (display, seat, pointer,
//! keyboard, shm, clipboard, xkb, libdecor) lives in `conn`; each window has its
//! own `Window` (surface + frame + size). Wayland's C listeners are bare function
//! pointers, so events are routed to the right window two ways: libdecor frame
//! callbacks receive the `*Window` as user-data, and pointer/keyboard enter events
//! carry a `wl_surface` we match back to a window (`conn.pointer_focus` /
//! `conn.keyboard_focus`). The engine pumps events once per frame via
//! `pollSystemEvents` (non-blocking `libdecor_dispatch`); listeners translate
//! Wayland events into `platform.InputEvent`s using the same key codes the widgets
//! expect (ASCII codepoint for char_input; Windows-VK-style codes for key_down —
//! see keysym.keyVk — so TextInput/TextArea behave identically across platforms).

const std = @import("std");
const log = @import("../core/log.zig");
const platform = @import("platform.zig");
const xdg_portal = @import("xdg_portal.zig");
const keysym = @import("keysym.zig");

const c = @import("c_wayland"); // wayland, libdecor, xkbcommon, text-input-v3 (see build.zig)

// ── Connection-global state (one per process) ─────────────────────────────────
const Conn = struct {
    display: ?*c.wl_display = null,
    registry: ?*c.wl_registry = null,
    compositor: ?*c.wl_compositor = null,
    seat: ?*c.wl_seat = null,
    pointer: ?*c.wl_pointer = null,
    keyboard: ?*c.wl_keyboard = null,
    shm: ?*c.wl_shm = null,
    output: ?*c.wl_output = null,
    // Clipboard (wl_data_device_manager).
    data_mgr: ?*c.wl_data_device_manager = null,
    data_device: ?*c.wl_data_device = null,
    clip_offer: ?*c.wl_data_offer = null, // current selection (for paste)
    clip_has_utf8: bool = false,
    clip_has_plain: bool = false,
    pending_has_utf8: bool = false,
    pending_has_plain: bool = false,
    pending_has_uri: bool = false,
    // Drag-and-drop (incoming): the active drag offer + where the pointer is.
    dnd_offer: ?*c.wl_data_offer = null,
    dnd_window: ?*Window = null,
    dnd_x: f32 = 0,
    dnd_y: f32 = 0,
    data_source: ?*c.wl_data_source = null, // our copy source
    clip_set_text: ?[]u8 = null, // text our source serves (page_allocator-owned)
    /// Integer output (DPI) scale; the buffer is rendered at logical × this.
    buffer_scale: i32 = 1,
    decor: ?*c.libdecor = null,
    xkb_ctx: ?*c.xkb_context = null,
    xkb_keymap: ?*c.xkb_keymap = null,
    xkb_state: ?*c.xkb_state = null,

    // Cursor (lazily created on first setCursor).
    cursor_theme: ?*c.wl_cursor_theme = null,
    cursor_surface: ?*c.wl_surface = null,
    pointer_enter_serial: u32 = 0,
    last_serial: u32 = 0,

    /// The window currently under the pointer / holding keyboard focus, resolved
    /// from the wl_surface in enter events. Input is emitted for these.
    pointer_focus: ?*Window = null,
    keyboard_focus: ?*Window = null,

    input_cb: ?platform.InputCallback = null,
    input_ctx: ?*anyopaque = null,
    resize_cb: ?platform.ResizeCallback = null,

    // IME (zwp_text_input_v3). Enabled only while an editable widget is focused
    // (driven by the engine via setImeActive). preedit/commit/done are double-
    // buffered: events accumulate until `done`, then flush to the engine.
    text_input_mgr: ?*c.zwp_text_input_manager_v3 = null,
    text_input: ?*c.zwp_text_input_v3 = null,
    ime_active: bool = false,
    ime_window: ?*Window = null,
    preedit_buf: [512]u8 = undefined,
    preedit_len: usize = 0,
    commit_buf: [512]u8 = undefined,
    commit_len: usize = 0,
    commit_pending: bool = false,
};

var conn: Conn = .{};

// ── Per-window state ──────────────────────────────────────────────────────────
const Window = struct {
    surface: ?*c.wl_surface = null,
    frame: ?*c.libdecor_frame = null,
    /// Owner window for a dialog/child (libdecor_frame_set_parent), null = top-level.
    parent: ?*Window = null,
    width: u32 = 800,
    height: u32 = 600,
    open: bool = true,
    configured: bool = false,
    ptr_x: f32 = 0,
    ptr_y: f32 = 0,
    title_buf: [256]u8 = undefined,
};

/// Live windows, for surface→window routing and last-window connection teardown.
var g_windows: [16]?*Window = @splat(null);

fn registerWindow(win: *Window) void {
    for (&g_windows) |*slot| {
        if (slot.* == null) {
            slot.* = win;
            return;
        }
    }
}
fn unregisterWindow(win: *Window) void {
    for (&g_windows) |*slot| {
        if (slot.* == win) slot.* = null;
    }
}
fn windowForSurface(surf: ?*c.wl_surface) ?*Window {
    if (surf == null) return null;
    for (g_windows) |slot| {
        if (slot) |w| {
            if (w.surface == surf) return w;
        }
    }
    return null;
}
fn anyWindowOpen() bool {
    for (g_windows) |slot| {
        if (slot) |w| {
            if (w.open) return true;
        }
    }
    return false;
}

fn nativeHandle(win: *Window) platform.NativeWindowHandle {
    return .{ .linux = .{ .display = @ptrCast(conn.display), .surface = @ptrCast(win.surface) } };
}

/// Effective Shift/Ctrl/Alt from the keyboard's xkb state (all false until a
/// keymap arrives). Pointer events carry it so shift-click / shift-drag work.
fn xkbMods() struct { shift: bool, ctrl: bool, alt: bool } {
    const s = conn.xkb_state orelse return .{ .shift = false, .ctrl = false, .alt = false };
    return .{
        .shift = c.xkb_state_mod_name_is_active(s, c.XKB_MOD_NAME_SHIFT, c.XKB_STATE_MODS_EFFECTIVE) == 1,
        .ctrl = c.xkb_state_mod_name_is_active(s, c.XKB_MOD_NAME_CTRL, c.XKB_STATE_MODS_EFFECTIVE) == 1,
        .alt = c.xkb_state_mod_name_is_active(s, c.XKB_MOD_NAME_ALT, c.XKB_STATE_MODS_EFFECTIVE) == 1,
    };
}

fn emit(win: *Window, ev_type: platform.InputEventType, x: f32, y: f32, key_code: u32, scroll_delta: f32) void {
    if (conn.input_cb) |cb| {
        const m = xkbMods();
        cb(conn.input_ctx, .{
            .native_handle = nativeHandle(win),
            .event_type = ev_type,
            .x = x,
            .y = y,
            .key_code = key_code,
            .scroll_delta = scroll_delta,
            .shift_held = m.shift,
            .ctrl_held = m.ctrl,
            .alt_held = m.alt,
        });
    }
}

fn fixedToF32(v: c.wl_fixed_t) f32 {
    return @as(f32, @floatFromInt(v)) / 256.0;
}

// ── Registry ────────────────────────────────────────────────────────────────

fn registryGlobal(data: ?*anyopaque, reg: ?*c.wl_registry, name: u32, iface_c: [*c]const u8, version: u32) callconv(.c) void {
    _ = data;
    _ = version;
    const iface = std.mem.span(iface_c);
    if (std.mem.eql(u8, iface, "wl_compositor")) {
        conn.compositor = @ptrCast(@alignCast(c.wl_registry_bind(reg, name, &c.wl_compositor_interface, 4)));
    } else if (std.mem.eql(u8, iface, "wl_seat")) {
        conn.seat = @ptrCast(@alignCast(c.wl_registry_bind(reg, name, &c.wl_seat_interface, 5)));
        _ = c.wl_seat_add_listener(conn.seat, &seat_listener, null);
    } else if (std.mem.eql(u8, iface, "wl_shm")) {
        conn.shm = @ptrCast(@alignCast(c.wl_registry_bind(reg, name, &c.wl_shm_interface, 1)));
    } else if (std.mem.eql(u8, iface, "wl_output") and conn.output == null) {
        conn.output = @ptrCast(@alignCast(c.wl_registry_bind(reg, name, &c.wl_output_interface, 2)));
        _ = c.wl_output_add_listener(conn.output, &output_listener, null);
    } else if (std.mem.eql(u8, iface, "wl_data_device_manager")) {
        conn.data_mgr = @ptrCast(@alignCast(c.wl_registry_bind(reg, name, &c.wl_data_device_manager_interface, 3)));
    } else if (std.mem.eql(u8, iface, "zwp_text_input_manager_v3")) {
        conn.text_input_mgr = @ptrCast(@alignCast(c.wl_registry_bind(reg, name, &c.zwp_text_input_manager_v3_interface, 1)));
    }
}

// ── IME (zwp_text_input_v3) ───────────────────────────────────────────────────

fn copyCStr(dst: []u8, src: [*c]const u8) usize {
    if (src == null) return 0;
    const s = std.mem.span(src);
    const n = @min(s.len, dst.len);
    @memcpy(dst[0..n], s[0..n]);
    return n;
}

fn emitIme(ev_type: platform.InputEventType, text: []const u8) void {
    const win = conn.ime_window orelse conn.keyboard_focus orelse return;
    if (conn.input_cb) |cb| {
        cb(conn.input_ctx, .{ .native_handle = nativeHandle(win), .event_type = ev_type, .text = text });
    }
}

fn tiEnter(_: ?*anyopaque, _: ?*c.zwp_text_input_v3, surf: ?*c.wl_surface) callconv(.c) void {
    conn.ime_window = windowForSurface(surf);
}
fn tiLeave(_: ?*anyopaque, _: ?*c.zwp_text_input_v3, surf: ?*c.wl_surface) callconv(.c) void {
    if (conn.ime_window == windowForSurface(surf)) conn.ime_window = null;
}
fn tiPreedit(_: ?*anyopaque, _: ?*c.zwp_text_input_v3, text: [*c]const u8, _: i32, _: i32) callconv(.c) void {
    conn.preedit_len = copyCStr(&conn.preedit_buf, text);
}
fn tiCommit(_: ?*anyopaque, _: ?*c.zwp_text_input_v3, text: [*c]const u8) callconv(.c) void {
    conn.commit_len = copyCStr(&conn.commit_buf, text);
    conn.commit_pending = true;
}
fn tiDeleteSurrounding(_: ?*anyopaque, _: ?*c.zwp_text_input_v3, _: u32, _: u32) callconv(.c) void {
    // Not handled yet (surrounding-text deletion) — preedit/commit cover the
    // common case; revisit with full surrounding-text support.
}
fn tiDone(_: ?*anyopaque, _: ?*c.zwp_text_input_v3, _: u32) callconv(.c) void {
    // Double-buffered: flush the accumulated commit (if any) then the preedit, and
    // reset for the next cycle (an absent preedit_string this round means empty).
    if (conn.commit_pending) {
        emitIme(.ime_commit, conn.commit_buf[0..conn.commit_len]);
        conn.commit_pending = false;
        conn.commit_len = 0;
    }
    emitIme(.ime_preedit, conn.preedit_buf[0..conn.preedit_len]);
    conn.preedit_len = 0;
}
const text_input_listener = c.zwp_text_input_v3_listener{
    .enter = tiEnter,
    .leave = tiLeave,
    .preedit_string = tiPreedit,
    .commit_string = tiCommit,
    .delete_surrounding_text = tiDeleteSurrounding,
    .done = tiDone,
};

// ── Clipboard (wl_data_device) ──────────────────────────────────────────────
const MIME_UTF8 = "text/plain;charset=utf-8";
const MIME_PLAIN = "text/plain";
const MIME_URI = "text/uri-list";

// Incoming selection (paste): an offer is announced, its mime types arrive, then
// it becomes the selection.
fn doOffer(_: ?*anyopaque, offer: ?*c.wl_data_offer, mime_c: [*c]const u8) callconv(.c) void {
    _ = offer;
    const m = std.mem.span(mime_c);
    if (std.mem.eql(u8, m, MIME_UTF8)) conn.pending_has_utf8 = true else if (std.mem.eql(u8, m, MIME_PLAIN)) conn.pending_has_plain = true else if (std.mem.eql(u8, m, MIME_URI)) conn.pending_has_uri = true;
}
fn doSourceActions(_: ?*anyopaque, _: ?*c.wl_data_offer, _: u32) callconv(.c) void {}
fn doAction(_: ?*anyopaque, _: ?*c.wl_data_offer, _: u32) callconv(.c) void {}
const data_offer_listener = c.wl_data_offer_listener{
    .offer = doOffer,
    .source_actions = doSourceActions,
    .action = doAction,
};

fn ddDataOffer(_: ?*anyopaque, _: ?*c.wl_data_device, offer: ?*c.wl_data_offer) callconv(.c) void {
    conn.pending_has_utf8 = false;
    conn.pending_has_plain = false;
    conn.pending_has_uri = false;
    _ = c.wl_data_offer_add_listener(offer, &data_offer_listener, null);
}

/// Preferred drag mime given what the current offer advertises.
fn dndMime() [*:0]const u8 {
    return if (conn.pending_has_uri) MIME_URI else if (conn.pending_has_utf8) MIME_UTF8 else MIME_PLAIN;
}
fn ddSelection(_: ?*anyopaque, _: ?*c.wl_data_device, offer: ?*c.wl_data_offer) callconv(.c) void {
    if (conn.clip_offer) |old| {
        if (old != offer) c.wl_data_offer_destroy(old);
    }
    conn.clip_offer = offer;
    if (offer != null) {
        conn.clip_has_utf8 = conn.pending_has_utf8;
        conn.clip_has_plain = conn.pending_has_plain;
    }
}
fn ddEnter(_: ?*anyopaque, _: ?*c.wl_data_device, serial: u32, surf: ?*c.wl_surface, x: c.wl_fixed_t, y: c.wl_fixed_t, offer: ?*c.wl_data_offer) callconv(.c) void {
    conn.dnd_offer = offer;
    conn.dnd_window = windowForSurface(surf);
    const s: f32 = @floatFromInt(conn.buffer_scale);
    conn.dnd_x = fixedToF32(x) * s;
    conn.dnd_y = fixedToF32(y) * s;
    if (offer) |o| {
        c.wl_data_offer_accept(o, serial, dndMime());
        c.wl_data_offer_set_actions(o, 1, 1); // DND_ACTION_COPY
    }
}
fn ddLeave(_: ?*anyopaque, _: ?*c.wl_data_device) callconv(.c) void {
    conn.dnd_offer = null;
    conn.dnd_window = null;
}
fn ddMotion(_: ?*anyopaque, _: ?*c.wl_data_device, _: u32, x: c.wl_fixed_t, y: c.wl_fixed_t) callconv(.c) void {
    const s: f32 = @floatFromInt(conn.buffer_scale);
    conn.dnd_x = fixedToF32(x) * s;
    conn.dnd_y = fixedToF32(y) * s;
}
fn ddDrop(_: ?*anyopaque, _: ?*c.wl_data_device) callconv(.c) void {
    const offer = conn.dnd_offer orelse return;
    const win = conn.dnd_window orelse return;
    var fds: [2]i32 = undefined;
    if (std.os.linux.pipe2(&fds, .{}) != 0) return;
    c.wl_data_offer_receive(offer, dndMime(), fds[1]);
    _ = std.os.linux.close(fds[1]);
    if (conn.display) |d| _ = c.wl_display_roundtrip(d);
    var buf: [4096]u8 = undefined;
    var n: usize = 0;
    while (n < buf.len) {
        const r = std.os.linux.read(fds[0], buf[n..].ptr, buf.len - n);
        if (r == 0 or r > buf.len) break; // 0 = EOF; >len = errno-encoded error
        n += r;
    }
    _ = std.os.linux.close(fds[0]);
    c.wl_data_offer_finish(offer);
    c.wl_data_offer_destroy(offer);
    conn.dnd_offer = null;
    // Deliver the drop to the engine at the pointer position with the payload.
    if (conn.input_cb) |cb| {
        cb(conn.input_ctx, .{ .native_handle = nativeHandle(win), .event_type = .drop, .x = conn.dnd_x, .y = conn.dnd_y, .text = buf[0..n] });
    }
}
const data_device_listener = c.wl_data_device_listener{
    .data_offer = ddDataOffer,
    .enter = ddEnter,
    .leave = ddLeave,
    .motion = ddMotion,
    .drop = ddDrop,
    .selection = ddSelection,
};

// Outgoing selection (copy): our source serves the text when another app pastes.
fn dsSend(_: ?*anyopaque, _: ?*c.wl_data_source, _: [*c]const u8, fd: i32) callconv(.c) void {
    if (conn.clip_set_text) |t| _ = std.os.linux.write(fd, t.ptr, t.len);
    _ = std.os.linux.close(fd);
}
fn dsCancelled(_: ?*anyopaque, source: ?*c.wl_data_source) callconv(.c) void {
    if (conn.data_source == source) conn.data_source = null;
    c.wl_data_source_destroy(source);
    if (conn.clip_set_text) |t| {
        std.heap.page_allocator.free(t);
        conn.clip_set_text = null;
    }
}
fn dsTarget(_: ?*anyopaque, _: ?*c.wl_data_source, _: [*c]const u8) callconv(.c) void {}
fn dsDndDropPerformed(_: ?*anyopaque, _: ?*c.wl_data_source) callconv(.c) void {}
fn dsDndFinished(_: ?*anyopaque, _: ?*c.wl_data_source) callconv(.c) void {}
fn dsAction(_: ?*anyopaque, _: ?*c.wl_data_source, _: u32) callconv(.c) void {}
const data_source_listener = c.wl_data_source_listener{
    .target = dsTarget,
    .send = dsSend,
    .cancelled = dsCancelled,
    .dnd_drop_performed = dsDndDropPerformed,
    .dnd_finished = dsDndFinished,
    .action = dsAction,
};

// ── Output (DPI scale) ──────────────────────────────────────────────────────
fn oGeometry(_: ?*anyopaque, _: ?*c.wl_output, _: i32, _: i32, _: i32, _: i32, _: i32, _: [*c]const u8, _: [*c]const u8, _: i32) callconv(.c) void {}
fn oMode(_: ?*anyopaque, _: ?*c.wl_output, _: u32, _: i32, _: i32, _: i32) callconv(.c) void {}
fn oDone(_: ?*anyopaque, _: ?*c.wl_output) callconv(.c) void {}
fn oScale(_: ?*anyopaque, _: ?*c.wl_output, factor: i32) callconv(.c) void {
    conn.buffer_scale = if (factor > 0) factor else 1;
}
fn oName(_: ?*anyopaque, _: ?*c.wl_output, _: [*c]const u8) callconv(.c) void {}
fn oDescription(_: ?*anyopaque, _: ?*c.wl_output, _: [*c]const u8) callconv(.c) void {}
const output_listener = c.wl_output_listener{
    .geometry = oGeometry,
    .mode = oMode,
    .done = oDone,
    .scale = oScale,
    .name = oName,
    .description = oDescription,
};
fn registryRemove(data: ?*anyopaque, reg: ?*c.wl_registry, name: u32) callconv(.c) void {
    _ = data;
    _ = reg;
    _ = name;
}
const registry_listener = c.wl_registry_listener{ .global = registryGlobal, .global_remove = registryRemove };

// ── Seat ────────────────────────────────────────────────────────────────────

fn seatCaps(data: ?*anyopaque, seat: ?*c.wl_seat, caps: u32) callconv(.c) void {
    _ = data;
    if (caps & c.WL_SEAT_CAPABILITY_POINTER != 0 and conn.pointer == null) {
        conn.pointer = c.wl_seat_get_pointer(seat);
        _ = c.wl_pointer_add_listener(conn.pointer, &pointer_listener, null);
    }
    if (caps & c.WL_SEAT_CAPABILITY_KEYBOARD != 0 and conn.keyboard == null) {
        conn.keyboard = c.wl_seat_get_keyboard(seat);
        _ = c.wl_keyboard_add_listener(conn.keyboard, &keyboard_listener, null);
    }
}
fn seatName(data: ?*anyopaque, seat: ?*c.wl_seat, name: [*c]const u8) callconv(.c) void {
    _ = data;
    _ = seat;
    _ = name;
}
const seat_listener = c.wl_seat_listener{ .capabilities = seatCaps, .name = seatName };

// ── Pointer ─────────────────────────────────────────────────────────────────

fn pEnter(data: ?*anyopaque, p: ?*c.wl_pointer, serial: u32, surf: ?*c.wl_surface, sx: c.wl_fixed_t, sy: c.wl_fixed_t) callconv(.c) void {
    _ = data;
    _ = p;
    conn.last_serial = serial;
    conn.pointer_enter_serial = serial; // wl_pointer.set_cursor must use this serial
    conn.pointer_focus = windowForSurface(surf);
    // Wayland pointer coords are surface-local (logical); scale to physical so the
    // engine's uniform "physical in, /scale -> logical" model holds across OSes.
    const s: f32 = @floatFromInt(conn.buffer_scale);
    if (conn.pointer_focus) |w| {
        w.ptr_x = fixedToF32(sx) * s;
        w.ptr_y = fixedToF32(sy) * s;
    }
}
fn pLeave(data: ?*anyopaque, p: ?*c.wl_pointer, serial: u32, surf: ?*c.wl_surface) callconv(.c) void {
    _ = data;
    _ = p;
    conn.last_serial = serial;
    const win = windowForSurface(surf);
    // Tell the engine the pointer left the window so it clears hover state
    // (Win32 parity: TrackMouseEvent → WM_MOUSELEAVE).
    if (win) |w| emit(w, .mouse_leave, w.ptr_x, w.ptr_y, 0, 0);
    if (conn.pointer_focus == win) conn.pointer_focus = null;
}
fn pMotion(data: ?*anyopaque, p: ?*c.wl_pointer, time: u32, sx: c.wl_fixed_t, sy: c.wl_fixed_t) callconv(.c) void {
    _ = data;
    _ = p;
    _ = time;
    const win = conn.pointer_focus orelse return;
    const s: f32 = @floatFromInt(conn.buffer_scale);
    win.ptr_x = fixedToF32(sx) * s;
    win.ptr_y = fixedToF32(sy) * s;
    emit(win, .mouse_move, win.ptr_x, win.ptr_y, 0, 0);
}
fn pButton(data: ?*anyopaque, p: ?*c.wl_pointer, serial: u32, time: u32, button: u32, state: u32) callconv(.c) void {
    // Mouse capture during drags: Wayland gives us this for free. While a button
    // is held the compositor keeps an implicit pointer grab on the focused surface —
    // motion outside the surface still arrives (pMotion), and wl_pointer.leave is not
    // sent until the button is released — so slider/sash/scrollbar drags that exit the
    // window keep updating with no extra work (unlike Win32, which needs SetCapture).
    _ = data;
    _ = p;
    _ = time;
    conn.last_serial = serial;
    if (button != 0x110) return; // BTN_LEFT only
    const win = conn.pointer_focus orelse return;
    if (state == c.WL_POINTER_BUTTON_STATE_PRESSED) {
        emit(win, .mouse_down, win.ptr_x, win.ptr_y, 0, 0);
    } else {
        emit(win, .mouse_up, win.ptr_x, win.ptr_y, 0, 0);
    }
}
fn pAxis(data: ?*anyopaque, p: ?*c.wl_pointer, time: u32, axis: u32, value: c.wl_fixed_t) callconv(.c) void {
    _ = data;
    _ = p;
    _ = time;
    const win = conn.pointer_focus orelse return;
    if (axis > 1) return;
    // Axis 0 = vertical (positive = down → invert: engine up = +, like
    // win32); axis 1 = horizontal (positive = right, matches the engine's dx
    // convention — no inversion). shift_held lets the engine apply the
    // Shift+wheel → horizontal convention. emit() has no dx/shift slots, so
    // call the input callback directly.
    const m = xkbMods();
    if (conn.input_cb) |cb| {
        cb(conn.input_ctx, .{
            .native_handle = nativeHandle(win),
            .event_type = .scroll,
            .x = win.ptr_x,
            .y = win.ptr_y,
            .scroll_delta = if (axis == 0) -fixedToF32(value) / 10.0 else 0,
            .scroll_dx = if (axis == 1) fixedToF32(value) / 10.0 else 0,
            .shift_held = m.shift,
            .ctrl_held = m.ctrl,
            .alt_held = m.alt,
        });
    }
}
fn pFrame(data: ?*anyopaque, p: ?*c.wl_pointer) callconv(.c) void {
    _ = data;
    _ = p;
}
fn pAxisSource(data: ?*anyopaque, p: ?*c.wl_pointer, source: u32) callconv(.c) void {
    _ = data;
    _ = p;
    _ = source;
}
fn pAxisStop(data: ?*anyopaque, p: ?*c.wl_pointer, time: u32, axis: u32) callconv(.c) void {
    _ = data;
    _ = p;
    _ = time;
    _ = axis;
}
fn pAxisDiscrete(data: ?*anyopaque, p: ?*c.wl_pointer, axis: u32, discrete: i32) callconv(.c) void {
    _ = data;
    _ = p;
    _ = axis;
    _ = discrete;
}
fn pAxisValue120(data: ?*anyopaque, p: ?*c.wl_pointer, axis: u32, value120: i32) callconv(.c) void {
    _ = data;
    _ = p;
    _ = axis;
    _ = value120;
}
fn pAxisRelDir(data: ?*anyopaque, p: ?*c.wl_pointer, axis: u32, direction: u32) callconv(.c) void {
    _ = data;
    _ = p;
    _ = axis;
    _ = direction;
}
const pointer_listener = c.wl_pointer_listener{
    .enter = pEnter,
    .leave = pLeave,
    .motion = pMotion,
    .button = pButton,
    .axis = pAxis,
    .frame = pFrame,
    .axis_source = pAxisSource,
    .axis_stop = pAxisStop,
    .axis_discrete = pAxisDiscrete,
    .axis_value120 = pAxisValue120,
    .axis_relative_direction = pAxisRelDir,
};

// ── Keyboard ────────────────────────────────────────────────────────────────

// keysym.zig hard-codes the X11 keysym numbers so its tests run on every OS;
// make sure they agree with the xkbcommon headers we actually build against.
comptime {
    for (.{
        .{ keysym.BackSpace, c.XKB_KEY_BackSpace },       .{ keysym.Tab, c.XKB_KEY_Tab },
        .{ keysym.ISO_Left_Tab, c.XKB_KEY_ISO_Left_Tab }, .{ keysym.Return, c.XKB_KEY_Return },
        .{ keysym.Escape, c.XKB_KEY_Escape },             .{ keysym.Home, c.XKB_KEY_Home },
        .{ keysym.Left, c.XKB_KEY_Left },                 .{ keysym.Up, c.XKB_KEY_Up },
        .{ keysym.Right, c.XKB_KEY_Right },               .{ keysym.Down, c.XKB_KEY_Down },
        .{ keysym.Page_Up, c.XKB_KEY_Page_Up },           .{ keysym.Page_Down, c.XKB_KEY_Page_Down },
        .{ keysym.End, c.XKB_KEY_End },                   .{ keysym.Insert, c.XKB_KEY_Insert },
        .{ keysym.Delete, c.XKB_KEY_Delete },             .{ keysym.KP_Enter, c.XKB_KEY_KP_Enter },
        .{ keysym.KP_Home, c.XKB_KEY_KP_Home },           .{ keysym.KP_Left, c.XKB_KEY_KP_Left },
        .{ keysym.KP_Up, c.XKB_KEY_KP_Up },               .{ keysym.KP_Right, c.XKB_KEY_KP_Right },
        .{ keysym.KP_Down, c.XKB_KEY_KP_Down },           .{ keysym.KP_Page_Up, c.XKB_KEY_KP_Page_Up },
        .{ keysym.KP_Page_Down, c.XKB_KEY_KP_Page_Down }, .{ keysym.KP_End, c.XKB_KEY_KP_End },
        .{ keysym.KP_Insert, c.XKB_KEY_KP_Insert },       .{ keysym.KP_Delete, c.XKB_KEY_KP_Delete },
        .{ keysym.F1, c.XKB_KEY_F1 },                     .{ keysym.F12, c.XKB_KEY_F12 },
        .{ keysym.space, c.XKB_KEY_space },               .{ keysym.Shift_L, c.XKB_KEY_Shift_L },
        .{ keysym.Shift_R, c.XKB_KEY_Shift_R },           .{ keysym.Control_L, c.XKB_KEY_Control_L },
        .{ keysym.Control_R, c.XKB_KEY_Control_R },       .{ keysym.Alt_L, c.XKB_KEY_Alt_L },
        .{ keysym.Alt_R, c.XKB_KEY_Alt_R },               .{ keysym.Super_L, c.XKB_KEY_Super_L },
        .{ keysym.Super_R, c.XKB_KEY_Super_R },
    }) |pair| {
        if (pair[0] != pair[1]) @compileError("keysym.zig constant disagrees with xkbcommon");
    }
}

fn kKeymap(data: ?*anyopaque, kb: ?*c.wl_keyboard, format: u32, fd: i32, size: u32) callconv(.c) void {
    _ = data;
    _ = kb;
    defer _ = std.os.linux.close(fd); // std.posix.close removed in Zig 0.16
    if (format != c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1) return;
    const map = std.posix.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0) catch return;
    defer std.posix.munmap(map);
    if (conn.xkb_ctx == null) return;
    const keymap = c.xkb_keymap_new_from_string(conn.xkb_ctx, @ptrCast(map.ptr), c.XKB_KEYMAP_FORMAT_TEXT_V1, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return;
    const state = c.xkb_state_new(keymap) orelse {
        c.xkb_keymap_unref(keymap);
        return;
    };
    if (conn.xkb_state) |old| c.xkb_state_unref(old);
    if (conn.xkb_keymap) |old| c.xkb_keymap_unref(old);
    conn.xkb_keymap = keymap;
    conn.xkb_state = state;
}
fn kEnter(data: ?*anyopaque, kb: ?*c.wl_keyboard, serial: u32, surf: ?*c.wl_surface, keys: ?*c.wl_array) callconv(.c) void {
    _ = data;
    _ = kb;
    _ = keys;
    conn.last_serial = serial;
    conn.keyboard_focus = windowForSurface(surf);
    if (conn.keyboard_focus) |win| emitKeyboardFocus(win, true);
}
fn kLeave(data: ?*anyopaque, kb: ?*c.wl_keyboard, serial: u32, surf: ?*c.wl_surface) callconv(.c) void {
    _ = data;
    _ = kb;
    conn.last_serial = serial;
    const win = windowForSurface(surf);
    if (conn.keyboard_focus == win) conn.keyboard_focus = null;
    if (win) |w| emitKeyboardFocus(w, false);
}
fn emitKeyboardFocus(win: *Window, has: bool) void {
    if (conn.input_cb) |cb| cb(conn.input_ctx, .{ .native_handle = nativeHandle(win), .event_type = .keyboard_focus, .has_keyboard = has });
}
fn emitKey(win: *Window, ev_type: platform.InputEventType, key_code: u32, shift: bool, ctrl: bool, alt: bool) void {
    if (conn.input_cb) |cb| {
        cb(conn.input_ctx, .{
            .native_handle = nativeHandle(win),
            .event_type = ev_type,
            .key_code = key_code,
            .shift_held = shift,
            .ctrl_held = ctrl,
            .alt_held = alt,
        });
    }
}

/// The key's keysym at shift `level` in the active layout, ignoring modifiers;
/// 0 when the key has no symbol there. Feeds `keysym.keyVk`.
fn levelSym(xkb_state: *c.xkb_state, keycode: u32, level: u32) u32 {
    const keymap = conn.xkb_keymap orelse return 0;
    const layout = c.xkb_state_key_get_layout(xkb_state, keycode);
    var syms: [*c]const c.xkb_keysym_t = undefined;
    const n = c.xkb_keymap_key_get_syms_by_level(keymap, keycode, layout, level, &syms);
    return if (n > 0) @intCast(syms[0]) else 0;
}

fn kKey(data: ?*anyopaque, kb: ?*c.wl_keyboard, serial: u32, time: u32, key: u32, state: u32) callconv(.c) void {
    _ = data;
    _ = kb;
    _ = time;
    conn.last_serial = serial;
    const win = conn.keyboard_focus orelse return;
    const xkb_state = conn.xkb_state orelse return;
    const keycode = key + 8; // evdev → xkb
    const sym = c.xkb_state_key_get_one_sym(xkb_state, keycode);
    const ctrl = c.xkb_state_mod_name_is_active(xkb_state, c.XKB_MOD_NAME_CTRL, c.XKB_STATE_MODS_EFFECTIVE) == 1;
    const shift = c.xkb_state_mod_name_is_active(xkb_state, c.XKB_MOD_NAME_SHIFT, c.XKB_STATE_MODS_EFFECTIVE) == 1;
    const alt = c.xkb_state_mod_name_is_active(xkb_state, c.XKB_MOD_NAME_ALT, c.XKB_STATE_MODS_EFFECTIVE) == 1;
    const pressed = state == c.WL_KEYBOARD_KEY_STATE_PRESSED;
    const vk = keysym.keyVk(@intCast(sym), levelSym(xkb_state, keycode, 0), levelSym(xkb_state, keycode, 1));
    if (pressed) {
        emitKey(win, .key_down, vk, shift, ctrl, alt);
        const cp = c.xkb_state_key_get_utf32(xkb_state, keycode);
        if (cp >= 32 and cp <= 126) emitKey(win, .char_input, cp, shift, ctrl, alt);
    } else {
        emitKey(win, .key_up, vk, shift, ctrl, alt);
    }
}
fn kMods(data: ?*anyopaque, kb: ?*c.wl_keyboard, serial: u32, dep: u32, lat: u32, lock: u32, group: u32) callconv(.c) void {
    _ = data;
    _ = kb;
    _ = serial;
    if (conn.xkb_state) |s| _ = c.xkb_state_update_mask(s, dep, lat, lock, 0, 0, group);
}
fn kRepeat(data: ?*anyopaque, kb: ?*c.wl_keyboard, rate: i32, delay: i32) callconv(.c) void {
    _ = data;
    _ = kb;
    _ = rate;
    _ = delay;
}
const keyboard_listener = c.wl_keyboard_listener{
    .keymap = kKeymap,
    .enter = kEnter,
    .leave = kLeave,
    .key = kKey,
    .modifiers = kMods,
    .repeat_info = kRepeat,
};

// ── libdecor ──────────────────────────────────────────────────────────────────

fn decorError(ctx: ?*c.libdecor, err: c.libdecor_error, message: [*c]const u8) callconv(.c) void {
    _ = ctx;
    _ = err;
    log.warn("wayland: libdecor error: {s}\n", .{message});
}
var decor_iface = c.libdecor_interface{
    .@"error" = decorError,
    .reserved0 = null,
    .reserved1 = null,
    .reserved2 = null,
    .reserved3 = null,
    .reserved4 = null,
    .reserved5 = null,
    .reserved6 = null,
    .reserved7 = null,
    .reserved8 = null,
    .reserved9 = null,
};

/// The frame callbacks receive the owning `*Window` as user-data (passed to
/// libdecor_decorate), so each window configures/closes independently.
fn winFromData(data: ?*anyopaque) ?*Window {
    return @ptrCast(@alignCast(data orelse return null));
}

fn frameConfigure(frame: ?*c.libdecor_frame, config: ?*c.libdecor_configuration, data: ?*anyopaque) callconv(.c) void {
    const win = winFromData(data) orelse return;
    var w: c_int = 0;
    var h: c_int = 0;
    if (c.libdecor_configuration_get_content_size(config, frame, &w, &h) and w > 0 and h > 0) {
        win.width = @intCast(w);
        win.height = @intCast(h);
    }
    const st = c.libdecor_state_new(@intCast(win.width), @intCast(win.height));
    c.libdecor_frame_commit(frame, st, config);
    c.libdecor_state_free(st);
    win.configured = true;
    // The buffer is rendered at logical × scale; tell the compositor so it maps
    // the HiDPI buffer back to the logical window size.
    if (win.surface) |surf| c.wl_surface_set_buffer_scale(surf, conn.buffer_scale);
    // Report physical pixels to the engine (it divides by scale → logical), so
    // the resize path matches the win32 (physical-in) contract.
    const sc: u32 = @intCast(conn.buffer_scale);
    if (conn.resize_cb) |cb| cb(nativeHandle(win), win.width * sc, win.height * sc, @floatFromInt(conn.buffer_scale));
}
fn frameClose(frame: ?*c.libdecor_frame, data: ?*anyopaque) callconv(.c) void {
    _ = frame;
    if (winFromData(data)) |win| win.open = false;
}
fn frameCommit(frame: ?*c.libdecor_frame, data: ?*anyopaque) callconv(.c) void {
    _ = frame;
    if (winFromData(data)) |win| {
        if (win.surface) |s| c.wl_surface_commit(s);
    }
}
fn frameDismiss(frame: ?*c.libdecor_frame, seat_name: [*c]const u8, data: ?*anyopaque) callconv(.c) void {
    _ = frame;
    _ = seat_name;
    _ = data;
}
var frame_iface = c.libdecor_frame_interface{
    .configure = frameConfigure,
    .close = frameClose,
    .commit = frameCommit,
    .dismiss_popup = frameDismiss,
    .reserved0 = null,
    .reserved1 = null,
    .reserved2 = null,
    .reserved3 = null,
    .reserved4 = null,
    .reserved5 = null,
    .reserved6 = null,
    .reserved7 = null,
    .reserved8 = null,
    .reserved9 = null,
};

// ── Clipboard public API (wl_data_device) ─────────────────────────────────────

pub fn clipboardSetText(text: []const u8) bool {
    const mgr = conn.data_mgr orelse return false;
    const dd = conn.data_device orelse return false;
    const a = std.heap.page_allocator;
    if (conn.clip_set_text) |old| a.free(old);
    conn.clip_set_text = a.dupe(u8, text) catch {
        conn.clip_set_text = null;
        return false;
    };
    if (conn.data_source) |old| c.wl_data_source_destroy(old);
    const src = c.wl_data_device_manager_create_data_source(mgr) orelse return false;
    conn.data_source = src;
    _ = c.wl_data_source_add_listener(src, &data_source_listener, null);
    c.wl_data_source_offer(src, MIME_UTF8);
    c.wl_data_source_offer(src, MIME_PLAIN);
    c.wl_data_device_set_selection(dd, src, conn.last_serial);
    if (conn.display) |d| _ = c.wl_display_flush(d);
    return true;
}

pub fn clipboardGetText(allocator: std.mem.Allocator) ?[]u8 {
    const offer = conn.clip_offer orelse return null;
    const display = conn.display orelse return null;
    const mime: [*:0]const u8 = if (conn.clip_has_utf8) MIME_UTF8 else if (conn.clip_has_plain) MIME_PLAIN else return null;

    var fds: [2]i32 = undefined;
    if (std.os.linux.pipe2(&fds, .{}) != 0) return null;
    c.wl_data_offer_receive(offer, mime, fds[1]);
    _ = std.os.linux.close(fds[1]); // we only read; the compositor/source writes the other end
    _ = c.wl_display_roundtrip(display); // send the request; run our own send() if we own the selection

    var buf = std.array_list.Managed(u8).init(allocator);
    errdefer buf.deinit();
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = std.os.linux.read(fds[0], &chunk, chunk.len);
        if (n == 0 or n > chunk.len) break; // 0 = EOF; >len = errno-encoded error
        buf.appendSlice(chunk[0..n]) catch break;
    }
    _ = std.os.linux.close(fds[0]);
    if (buf.items.len == 0) {
        buf.deinit();
        return null;
    }
    return buf.toOwnedSlice() catch null;
}

/// Candidate cursor names per shape (freedesktop name first, X11 fallback) — themes
/// vary, so try a couple and use the first the theme provides.
fn cursorNames(cursor: platform.CursorType) []const [*:0]const u8 {
    return switch (cursor) {
        .default => &.{ "default", "left_ptr" },
        .pointer => &.{ "pointer", "hand2", "hand1" },
        .text => &.{ "text", "xterm" },
        .resize_ew => &.{ "ew-resize", "sb_h_double_arrow" },
        .resize_ns => &.{ "ns-resize", "sb_v_double_arrow" },
    };
}

/// Sets the pointer cursor via a wl_cursor_theme buffer. The theme + cursor
/// surface are created lazily on first use. No-op until a pointer + shm exist.
pub fn setCursor(cursor: platform.CursorType) void {
    const ptr = conn.pointer orelse return;
    const shm = conn.shm orelse return;
    const compositor = conn.compositor orelse return;

    if (conn.cursor_surface == null) conn.cursor_surface = c.wl_compositor_create_surface(compositor);
    const surf = conn.cursor_surface orelse return;
    if (conn.cursor_theme == null) conn.cursor_theme = c.wl_cursor_theme_load(null, 24, shm);
    const theme = conn.cursor_theme orelse return;

    var wc: ?*c.wl_cursor = null;
    for (cursorNames(cursor)) |n| {
        wc = c.wl_cursor_theme_get_cursor(theme, n);
        if (wc != null) break;
    }
    const cur = wc orelse return;
    if (cur.*.image_count == 0) return;
    const img = cur.*.images[0] orelse return;
    const buf = c.wl_cursor_image_get_buffer(img) orelse return;

    c.wl_pointer_set_cursor(ptr, conn.pointer_enter_serial, surf, @intCast(img.*.hotspot_x), @intCast(img.*.hotspot_y));
    c.wl_surface_attach(surf, buf, 0, 0);
    c.wl_surface_damage(surf, 0, 0, @intCast(img.*.width), @intCast(img.*.height));
    c.wl_surface_commit(surf);
}

/// File dialogs via the XDG Desktop Portal (see xdg_portal.zig). Returns null if
/// no portal backend / session bus / libdbus is available. `filter`/`default_name`
/// aren't passed to the portal yet (it shows all files).
pub fn openFileDialog(allocator: std.mem.Allocator, owner: ?*anyopaque, title: ?[]const u8, filter: ?[]const u8) ?[]u8 {
    _ = owner;
    _ = filter;
    return xdg_portal.fileDialog(allocator, title, false, false);
}

pub fn saveFileDialog(allocator: std.mem.Allocator, owner: ?*anyopaque, title: ?[]const u8, filter: ?[]const u8, default_name: ?[]const u8) ?[]u8 {
    _ = owner;
    _ = filter;
    _ = default_name;
    return xdg_portal.fileDialog(allocator, title, true, false);
}

/// Folder picker via the XDG portal FileChooser.OpenFile with the `directory`
/// option set. Same null-degradation as the file dialogs.
pub fn pickDirectory(allocator: std.mem.Allocator, owner: ?*anyopaque, title: ?[]const u8, initial_dir: ?[]const u8) ?[]u8 {
    _ = owner;
    _ = initial_dir;
    return xdg_portal.fileDialog(allocator, title, false, true);
}

// ── Window controls (vtable) ──────────────────────────────────────────────────

/// Tears down the shared Wayland connection — called only when the LAST window
/// closes, so the display/seat/etc. outlive individual windows.
/// Alt chords already arrive as ordinary key events on Wayland.
pub fn setAltCaptureActive(active: bool) void {
    _ = active;
}

/// Enables/disables IME for the focused seat. The engine calls this when focus
/// moves to/from an editable widget so the compositor only composes in text
/// fields. No-op if the compositor lacks zwp_text_input_v3.
pub fn setImeActive(active: bool) void {
    const ti = conn.text_input orelse return;
    if (active == conn.ime_active) return;
    conn.ime_active = active;
    if (active) c.zwp_text_input_v3_enable(ti) else c.zwp_text_input_v3_disable(ti);
    c.zwp_text_input_v3_commit(ti);
    if (conn.display) |d| _ = c.wl_display_flush(d);
}

fn teardownConn() void {
    if (conn.text_input) |t| c.zwp_text_input_v3_destroy(t);
    if (conn.text_input_mgr) |m| c.zwp_text_input_manager_v3_destroy(m);
    if (conn.decor) |d| c.libdecor_unref(d);
    if (conn.xkb_state) |s| c.xkb_state_unref(s);
    if (conn.xkb_keymap) |k| c.xkb_keymap_unref(k);
    if (conn.xkb_ctx) |x| c.xkb_context_unref(x);
    if (conn.cursor_theme) |t| c.wl_cursor_theme_destroy(t);
    if (conn.cursor_surface) |s| c.wl_surface_destroy(s);
    // Destroy Wayland proxies in reverse creation order before disconnecting,
    // so the connection teardown doesn't strand live child objects.
    if (conn.data_source) |s| c.wl_data_source_destroy(s);
    if (conn.clip_offer) |o| c.wl_data_offer_destroy(o);
    if (conn.data_device) |d| c.wl_data_device_destroy(d);
    if (conn.data_mgr) |m| c.wl_data_device_manager_destroy(m);
    if (conn.clip_set_text) |t| std.heap.page_allocator.free(t);
    if (conn.shm) |s| c.wl_shm_destroy(s);
    if (conn.pointer) |p| c.wl_pointer_destroy(p);
    if (conn.keyboard) |k| c.wl_keyboard_destroy(k);
    if (conn.seat) |s| c.wl_seat_destroy(s);
    if (conn.output) |o| c.wl_output_destroy(o);
    if (conn.compositor) |co| c.wl_compositor_destroy(co);
    if (conn.registry) |r| c.wl_registry_destroy(r);
    if (conn.display) |d| c.wl_display_disconnect(d);
    conn = .{};
}

fn winDeinit(ptr: *anyopaque) void {
    const win: *Window = @ptrCast(@alignCast(ptr));
    unregisterWindow(win);
    // Drop dangling focus pointers so a later event can't dereference freed memory.
    if (conn.pointer_focus == win) conn.pointer_focus = null;
    if (conn.keyboard_focus == win) conn.keyboard_focus = null;

    if (win.frame) |f| c.libdecor_frame_unref(f);
    if (win.surface) |s| c.wl_surface_destroy(s);

    // Last window out tears down the shared connection.
    var any = false;
    for (g_windows) |slot| {
        if (slot != null) any = true;
    }
    if (!any) teardownConn();

    std.heap.page_allocator.destroy(win);
}
fn winStartDrag(ptr: *anyopaque) void {
    const win: *Window = @ptrCast(@alignCast(ptr));
    if (win.frame) |f| {
        if (conn.seat) |s| c.libdecor_frame_move(f, s, conn.last_serial);
    }
}
fn winClose(ptr: *anyopaque) void {
    const win: *Window = @ptrCast(@alignCast(ptr));
    win.open = false;
}
fn winMaximize(ptr: *anyopaque) void {
    const win: *Window = @ptrCast(@alignCast(ptr));
    if (win.frame) |f| c.libdecor_frame_set_maximized(f);
}
fn winMinimize(ptr: *anyopaque) void {
    const win: *Window = @ptrCast(@alignCast(ptr));
    if (win.frame) |f| c.libdecor_frame_set_minimized(f);
}
/// Copies `title` into the window's NUL-terminated buffer, cut on a UTF-8
/// boundary, and hands it to libdecor (which forwards it to xdg_toplevel and
/// redraws its own decoration title).
fn applyTitle(win: *Window, title: []const u8) void {
    const t = platform.utf8Truncate(title, win.title_buf.len - 1);
    @memcpy(win.title_buf[0..t.len], t);
    win.title_buf[t.len] = 0;
    if (win.frame) |f| c.libdecor_frame_set_title(f, @ptrCast(&win.title_buf));
}
fn winSetTitle(ptr: *anyopaque, title: []const u8) void {
    applyTitle(@ptrCast(@alignCast(ptr)), title);
}
const vtable = platform.PlatformWindow.VTable{
    .deinit = winDeinit,
    .startDrag = winStartDrag,
    .close = winClose,
    .maximize = winMaximize,
    .minimize = winMinimize,
    .setTitle = winSetTitle,
};

/// Wayland gives clients no say over their position on screen, and no global
/// work-area query — anchored overlay placement falls back to the caller's
/// explicit `.position` there. (The rest of the window-control vtable is null for the same
/// reason: stacking and placement belong to the compositor.)
pub fn workArea() ?platform.Rect {
    return null;
}

// ── Public API ────────────────────────────────────────────────────────────────

pub fn setResizeCallback(cb: platform.ResizeCallback) void {
    conn.resize_cb = cb;
}

/// Wayland tells a client nothing about where its window is.
pub fn setMovedCallback(_: platform.MovedCallback) void {}

pub fn positionOnScreen(_: i32, _: i32, _: u32) bool {
    return true;
}

/// Not wired yet on Wayland: libdecor's close request already routes through the
/// frame handler, so a secondary window's close is a follow-up there.
pub fn setCloseRequestCallback(cb: platform.CloseRequestCallback) void {
    _ = cb;
}

/// Connects to the compositor and binds globals. Idempotent: a no-op once the
/// connection exists, so the 2nd+ window reuses it.
fn ensureConnection() !void {
    if (conn.display != null) return;

    // wl_display_connect uses $XDG_RUNTIME_DIR/$WAYLAND_DISPLAY. (Under WSLg that
    // must be /mnt/wslg/runtime-dir; the /run/user/N symlink isn't connectable.)
    conn.display = c.wl_display_connect(null) orelse {
        log.warn("wayland: wl_display_connect failed (check WAYLAND_DISPLAY / XDG_RUNTIME_DIR)\n", .{});
        return error.NoWaylandDisplay;
    };
    conn.registry = c.wl_display_get_registry(conn.display);
    _ = c.wl_registry_add_listener(conn.registry, &registry_listener, null);
    _ = c.wl_display_roundtrip(conn.display); // resolve globals (compositor, seat, output)
    if (conn.compositor == null) return error.NoWaylandCompositor;
    _ = c.wl_display_roundtrip(conn.display); // collect wl_output.scale for the bound output

    if (conn.data_mgr != null and conn.seat != null) {
        conn.data_device = c.wl_data_device_manager_get_data_device(conn.data_mgr, conn.seat);
        _ = c.wl_data_device_add_listener(conn.data_device, &data_device_listener, null);
    }

    // IME: one text-input object per seat (if the compositor supports v3).
    if (conn.text_input_mgr != null and conn.seat != null) {
        conn.text_input = c.zwp_text_input_manager_v3_get_text_input(conn.text_input_mgr, conn.seat);
        _ = c.zwp_text_input_v3_add_listener(conn.text_input, &text_input_listener, null);
    }

    conn.xkb_ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS);

    conn.decor = c.libdecor_new(conn.display, &decor_iface) orelse return error.LibdecorInitFailed;
}

pub fn initWindow(config: platform.WindowConfig) !platform.PlatformWindow {
    try ensureConnection();

    const win = try std.heap.page_allocator.create(Window);
    errdefer std.heap.page_allocator.destroy(win);
    win.* = .{ .width = config.width, .height = config.height };

    win.surface = c.wl_compositor_create_surface(conn.compositor) orelse return error.SurfaceCreateFailed;
    win.frame = c.libdecor_decorate(conn.decor, win.surface, &frame_iface, @ptrCast(win)) orelse return error.DecorateFailed;
    c.libdecor_frame_set_app_id(win.frame, "celeris");

    // NUL-terminated per-window buffer, cut on a UTF-8 boundary.
    applyTitle(win, config.title);

    // Owner relationship: a child/dialog is parented to its owner's frame so the
    // compositor stacks/positions it correctly. (True modal input-blocking is
    // enforced engine-side in c_api via hasAliveModalChild.)
    if (config.parent) |ph| {
        if (parentWindowFor(ph)) |pw| {
            if (pw.frame) |pf| {
                win.parent = pw;
                c.libdecor_frame_set_parent(win.frame, pf);
            }
        }
    }

    registerWindow(win);
    c.libdecor_frame_map(win.frame);

    // Pump until the first configure so the content size is known before the
    // wgpu surface is created against it.
    var tries: u32 = 0;
    while (!win.configured and tries < 200) : (tries += 1) {
        _ = c.libdecor_dispatch(conn.decor, 20);
    }

    if (win.surface) |surf| c.wl_surface_set_buffer_scale(surf, conn.buffer_scale);

    return platform.PlatformWindow{
        .width = win.width,
        .height = win.height,
        .scale = @floatFromInt(conn.buffer_scale),
        .handle = nativeHandle(win),
        .ptr = win,
        .vtable = &vtable,
    };
}

/// Resolves a parent window from a native handle (matches by wl_surface).
fn parentWindowFor(handle: platform.NativeWindowHandle) ?*Window {
    return switch (handle) {
        .linux => |l| windowForSurface(@ptrCast(@alignCast(l.surface))),
        else => null,
    };
}

pub fn pollSystemEvents(ctx: ?*anyopaque, input_cb: ?platform.InputCallback) bool {
    conn.input_cb = input_cb;
    conn.input_ctx = ctx;
    if (conn.decor) |d| _ = c.libdecor_dispatch(d, 0); // non-blocking
    // The app keeps running while any window is open; quits when the last closes.
    return anyWindowOpen();
}

/// eventfd a worker writes to so `wake()` can interrupt an idle `waitEvents`
/// poll. -1 until first use.
var g_wake_fd: i32 = -1;

fn ensureWakeFd() i32 {
    if (@atomicLoad(i32, &g_wake_fd, .acquire) >= 0) return g_wake_fd;
    // EFD_NONBLOCK (0x800) | EFD_CLOEXEC (0x80000).
    const rc = std.os.linux.eventfd(0, 0x80800);
    if (std.os.linux.errno(rc) != .SUCCESS) return -1; // E.init removed in Zig 0.16
    @atomicStore(i32, &g_wake_fd, @intCast(rc), .release);
    return g_wake_fd;
}

/// Blocks until a Wayland event arrives, `wake()` is called, or `timeout_ms`
/// elapses. Falls back to a plain timeout if the display/fd isn't available.
pub fn waitEvents(timeout_ms: u32) void {
    const d = conn.display orelse {
        // std.Thread.sleep was removed in Zig 0.16; use the raw syscall like the rest of this file.
        const ts: std.os.linux.timespec = .{ .sec = @intCast(timeout_ms / 1000), .nsec = @intCast((timeout_ms % 1000) * std.time.ns_per_ms) };
        _ = std.os.linux.nanosleep(&ts, null);
        return;
    };
    _ = c.wl_display_flush(d);
    const wl_fd: i32 = c.wl_display_get_fd(d);
    const wfd = ensureWakeFd();
    var fds = [_]std.posix.pollfd{
        .{ .fd = wl_fd, .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = wfd, .events = std.posix.POLL.IN, .revents = 0 },
    };
    // If the wake fd failed, poll only the display fd (count = 1).
    const n: usize = if (wfd >= 0) 2 else 1;
    _ = std.posix.poll(fds[0..n], @intCast(timeout_ms)) catch return;
    // Drain the wake fd so the next idle wait blocks again.
    if (n == 2 and (fds[1].revents & std.posix.POLL.IN) != 0) {
        var buf: u64 = 0;
        _ = std.posix.read(wfd, std.mem.asBytes(&buf)) catch {};
    }
}

/// Wakes an idle `waitEvents` from any thread (thread-safe). No-op before the
/// wake fd exists.
pub fn wake() void {
    const fd = @atomicLoad(i32, &g_wake_fd, .acquire);
    if (fd < 0) return;
    const one: u64 = 1;
    _ = std.os.linux.write(fd, std.mem.asBytes(&one), @sizeOf(u64)); // std.posix.write removed in Zig 0.16
}
