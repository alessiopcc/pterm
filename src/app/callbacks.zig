/// GLFW and observer callbacks extracted from App.zig.
///
/// GLFW callbacks use getUserPointer to recover *App from the window handle.
/// Observer callbacks (bellCallback, agentOutputCallback) receive context
/// pointers passed during TermIO setup. screenChangeCallback and
/// configReloadCallback use module-level static vars (one App per process).
const std = @import("std");
const pio = @import("pio");
const glfw = @import("zglfw");
const app_mod = @import("App.zig");
const App = app_mod.App;
const PaneData = app_mod.PaneData;
const window_mod = @import("window");
const Window = window_mod.Window;
const bell_state_mod = @import("bell_state");
const agent_state_mod = @import("agent_state");
const AgentStateT = agent_state_mod.AgentState;
const BellState = bell_state_mod.BellState;
const cli_mod = @import("cli");
const Config = @import("config").Config;
const theme_mod = @import("theme");
const watcher_mod = @import("watcher");
const FileWatcher = watcher_mod.FileWatcher;
const mouse = @import("mouse");
const clipboard_files = @import("clipboard_files");
const actions = @import("actions.zig");
const layout_mod = @import("layout");
const tree_ops = layout_mod.tree_ops;
const render_state = @import("render_state");

/// Check if the focused pane's terminal has SGR mouse forwarding active.
/// Must be called without the terminal lock held.
fn isMouseForwardingActive(pd: *PaneData) bool {
    const snapshot = pd.termio.lockTerminal();
    const tracking = @constCast(snapshot).isMouseTrackingEnabled();
    const sgr = @constCast(snapshot).isMouseFormatSgr();
    pd.termio.unlockTerminal();
    return tracking and sgr;
}

/// Write an SGR mouse escape sequence to the focused pane's PTY.
fn sendMouseEvent(pd: *PaneData, event: mouse.MouseEvent) void {
    const sgr = mouse.encodeSgrMouse(event);
    if (sgr.len == 0) return;
    var buf: [35]u8 = undefined; // 3 prefix + 32 max params
    buf[0] = 0x1b;
    buf[1] = '[';
    buf[2] = '<';
    @memcpy(buf[3 .. 3 + sgr.len], sgr.buf[0..sgr.len]);
    pd.termio.writeInput(buf[0 .. 3 + sgr.len]) catch {};
}

const Cell = struct { col: u16, row: u16 };

/// The 0-based grid cell of a window position in a pane, clamped to the
/// terminal's grid (the pane's padding maps to the nearest cell). A position
/// outside the pane gives null, or the nearest cell when `clamp` is set (a
/// release after dragging out of the pane). Must be called without the
/// terminal lock held.
fn paneCell(app: *App, pane_id: u32, pd: *PaneData, fb_x: i32, fb_y: i32, clamp: bool) ?Cell {
    const bounds = app.getEffectivePaneBounds(pane_id) orelse return null;
    if (!clamp and !bounds.contains(fb_x, fb_y)) return null;
    const m = app.font_grid.getMetrics();
    const cw: i32 = @intFromFloat(m.cell_width);
    const ch: i32 = @intFromFloat(m.cell_height);
    if (cw <= 0 or ch <= 0) return null;

    const pad: i32 = @intFromFloat(app.config.grid_padding());
    return clampToGrid(pd, @divFloor(fb_x - bounds.x - pad, cw), @divFloor(fb_y - bounds.y - pad, ch));
}

/// The cell nearest to (col, row) in the pane's current terminal grid; null
/// when the grid is empty. Must be called without the terminal lock held.
fn clampToGrid(pd: *PaneData, col: i32, row: i32) ?Cell {
    const snapshot = pd.termio.lockTerminal();
    const screen = @constCast(snapshot).getScreens().active;
    const cols: i32 = @intCast(screen.pages.cols);
    const rows: i32 = @intCast(screen.pages.rows);
    pd.termio.unlockTerminal();
    if (cols == 0 or rows == 0) return null;
    const c = std.math.clamp(col, 0, cols - 1);
    const r = std.math.clamp(row, 0, rows - 1);
    return .{ .col = @intCast(@min(c, 65535)), .row = @intCast(@min(r, 65535)) };
}

/// paneCell for the focused pane, whose data is `pd`.
fn focusedPaneCell(app: *App, pd: *PaneData, fb_x: i32, fb_y: i32) ?Cell {
    const active_tab = app.tab_manager.getActiveTab() orelse return null;
    return paneCell(app, active_tab.focused_pane_id, pd, fb_x, fb_y, false);
}

// Static state for config reload callback (FileWatcher callback has no context pointer).
// Safe because there is exactly one App instance per process.
pub var g_reload_app: ?*App = null;

// Static state for screen change callback (shared across all panes).
pub var g_screen_change_app: ?*App = null;

// -- Static GLFW callbacks --

pub fn keyCallback(handle: *glfw.Window, key: glfw.Key, _: c_int, action: glfw.Action, mods: glfw.Mods) callconv(.c) void {
    const app = Window.getUserPointer(App, handle) orelse return;
    app.handleKeyInput(key, action, mods);
}

pub fn charCallback(handle: *glfw.Window, codepoint: u32) callconv(.c) void {
    const app = Window.getUserPointer(App, handle) orelse return;
    app.handleCharInput(codepoint);
}

pub fn framebufferSizeCallback(handle: *glfw.Window, width: c_int, height: c_int) callconv(.c) void {
    const app = Window.getUserPointer(App, handle) orelse return;
    // Ignore 0x0 (minimized window) — don't store it so restore sees correct old size
    if (width <= 0 or height <= 0) return;
    // Skip if size hasn't actually changed (e.g., restore from minimize)
    // to avoid terminal reflow that repositions cursor to top
    const old_w = app.new_fb_width.load(.acquire);
    const old_h = app.new_fb_height.load(.acquire);
    if (old_w == @as(u32, @intCast(width)) and old_h == @as(u32, @intCast(height))) {
        app.requestFrame(); // Still redraw, just don't resize terminal
        return;
    }
    // Suppress agent state transitions for a fixed window after resize so
    // PTY redraws don't flip state to waiting spuriously.
    {
        app.pane_mutex.lock();
        defer app.pane_mutex.unlock();
        const deadline: i64 = @as(i64, @intCast(pio.nanoTimestamp())) + app_mod.SUPPRESS_DURATION_NS;
        var pd_iter = app.pane_data.iterator();
        while (pd_iter.next()) |entry| {
            entry.value_ptr.*.suppressAgentOutputUntil(deadline);
        }
    }
    app.new_fb_width.store(@intCast(width), .release);
    app.new_fb_height.store(@intCast(height), .release);
    app.pending_resize.store(true, .release);
    app.requestFrame();
}

pub fn contentScaleCallback(handle: *glfw.Window, xscale: f32, _: f32) callconv(.c) void {
    const app = Window.getUserPointer(App, handle) orelse return;
    const scale_fp: u32 = @intFromFloat(xscale * 100.0);
    const old_fp = app.new_dpi_scale.load(.acquire);
    if (scale_fp == old_fp) return;
    app.new_dpi_scale.store(scale_fp, .release);
    app.pending_dpi_change.store(true, .release);
    app.requestFrame();
}

pub fn focusCallback(handle: *glfw.Window, focused: glfw.Bool) callconv(.c) void {
    const app = Window.getUserPointer(App, handle) orelse return;
    app.focused = @backingInt(focused) != 0;
    if (app.focused) {
        app.cursor_blink_timer = pio.nanoTimestamp();
        app.cursor_visible = true;
        // Invalidate row caches to force full redraw after minimize/restore.
        // This avoids triggering pending_resize which would reflow the terminal.
        app.pane_mutex.lock();
        defer app.pane_mutex.unlock();
        var pd_iter = app.pane_data.iterator();
        while (pd_iter.next()) |entry| {
            entry.value_ptr.*.row_cache.invalidate();
        }
    }
    app.requestFrame();
}

pub fn scrollCallback(handle: *glfw.Window, _: f64, yoffset: f64) callconv(.c) void {
    const app = Window.getUserPointer(App, handle) orelse return;
    if (yoffset == 0) return;

    // Add up fractional (touchpad) scrolling; a direction change drops what
    // was left over the other way.
    if ((app.scroll_remainder > 0) != (yoffset > 0)) app.scroll_remainder = 0;
    app.scroll_remainder += yoffset;

    if (app.getFocusedPaneData()) |pd| {
        if (isMouseForwardingActive(pd)) {
            const pos = app.cursorPos();
            const fb_x: i32 = @intFromFloat(pos[0]);
            const fb_y: i32 = @intFromFloat(pos[1]);
            if (focusedPaneCell(app, pd, fb_x, fb_y)) |cell| {
                // Send one scroll event per whole notch (3 lines worth)
                const whole = @trunc(app.scroll_remainder);
                app.scroll_remainder -= whole;
                const notches: u32 = @intFromFloat(@min(@abs(whole), 1000.0));
                const btn: mouse.MouseButton = if (yoffset > 0) .scroll_up else .scroll_down;
                for (0..notches) |_| {
                    sendMouseEvent(pd, .{
                        .button = btn,
                        .action = .press,
                        .col = cell.col + 1, // SGR is 1-based
                        .row = cell.row + 1,
                        .modifiers = .{},
                    });
                }
            } else {
                // Outside the terminal: drop the scroll rather than replay it
                // over the terminal later.
                app.scroll_remainder = 0;
            }
            app.requestFrame();
            return;
        }

        // Normal scrollback behavior
        const old_offset = pd.scroll_offset;
        const lines_f = @trunc(app.scroll_remainder * 3.0);
        app.scroll_remainder -= lines_f / 3.0;
        const lines: i32 = @intFromFloat(std.math.clamp(lines_f, -1_000_000, 1_000_000));
        if (lines == 0) return;
        if (lines > 0) {
            pd.scroll_offset +|= @intCast(lines);
            const snap2 = pd.termio.lockTerminal();
            const screens = @constCast(snap2).getScreens();
            const screen = screens.active;
            const total_rows = screen.pages.total_rows;
            const active_rows = screen.pages.rows;
            pd.termio.unlockTerminal();
            const max_scroll: u32 = if (total_rows > active_rows) @intCast(total_rows - active_rows) else 0;
            pd.scroll_offset = @min(pd.scroll_offset, max_scroll);
        } else {
            const down: u32 = @intCast(-lines);
            if (down >= pd.scroll_offset) {
                pd.scroll_offset = 0;
            } else {
                pd.scroll_offset -= down;
            }
        }
        pd.surface.scroll_offset = pd.scroll_offset;

        // If a text-select drag is active on this pane, scrolling should
        // extend the selection rather than desync it from the content.
        // Selection rows are stored in viewport coordinates, so shift them by
        // the scroll delta to keep them anchored to the same content, then
        // update the endpoint to match the current cursor position.
        const new_offset = pd.scroll_offset;
        // Scrolling while the button is still down in the clicked cell is a
        // drag too: start the selection at the clicked cell (in the old
        // viewport) so the shift below keeps it on the clicked text.
        if (new_offset != old_offset and app.text_select_pending) {
            const active_tab = app.tab_manager.getActiveTab();
            const drag_pid = app.text_select_pane_id;
            if (active_tab != null and drag_pid != null and
                active_tab.?.focused_pane_id == drag_pid.?)
            {
                pd.surface.selection.begin(@intCast(app.text_select_start_row), app.text_select_start_col, .normal);
                app.text_select_active = true;
                app.text_select_pending = false;
            }
        }
        if (new_offset != old_offset and app.text_select_active) {
            const active_tab = app.tab_manager.getActiveTab();
            const drag_pid = app.text_select_pane_id;
            if (active_tab != null and drag_pid != null and
                active_tab.?.focused_pane_id == drag_pid.?)
            {
                if (pd.surface.selection.range) |*r| {
                    const delta: i32 = @as(i32, @intCast(new_offset)) - @as(i32, @intCast(old_offset));
                    r.start_row += delta;
                    r.end_row += delta;
                }
                const pos = app.cursorPos();
                const input = @import("input.zig");
                input.extendTextSelectionAtCursor(app, pos[0], pos[1]);
            }
        }
    }
    app.requestFrame();
}

pub fn mouseButtonCallback(handle: *glfw.Window, button: glfw.MouseButton, action: glfw.Action, mods: glfw.Mods) callconv(.c) void {
    const app = Window.getUserPointer(App, handle) orelse return;

    const btn: mouse.MouseButton = switch (button) {
        .left => .left,
        .right => .right,
        .middle => .middle,
        else => .none,
    };
    const idx: ?usize = switch (button) {
        .left => 0,
        .right => 1,
        .middle => 2,
        else => null,
    };

    // A release goes where its press went. A press that focused another pane
    // was pterm's, so its release must be too, or pterm never sees the button
    // come up and the click's pending selection follows the cursor. A press
    // sent to an app releases in that app's pane, even if focus moved since;
    // at the press's cell when the pane isn't on screen any more (another
    // tab, or hidden by zoom).
    if (action == .release) {
        if (idx) |i| {
            const press = app.mouse_press[i] orelse {
                app.handleMouseButton(button, action, mods);
                return;
            };
            app.mouse_press[i] = null;
            if (app.pane_data.get(press.pane_id)) |pd| {
                if (isMouseForwardingActive(pd)) {
                    const pos = app.cursorPos();
                    // The pane may have shrunk since the press, so keep the
                    // saved cell inside its grid.
                    const cell = paneCell(app, press.pane_id, pd, @intFromFloat(pos[0]), @intFromFloat(pos[1]), true) orelse
                        clampToGrid(pd, press.col, press.row) orelse Cell{ .col = 0, .row = 0 };
                    sendMouseEvent(pd, .{
                        .button = btn,
                        .action = .release,
                        .col = cell.col + 1,
                        .row = cell.row + 1,
                        .modifiers = .{ .shift = mods.shift, .alt = mods.alt, .ctrl = mods.control },
                    });
                    app.requestFrame();
                }
            }
            return;
        }
    }

    if (app.getFocusedPaneData()) |pd| {
        if (isMouseForwardingActive(pd)) {
            const pos = app.cursorPos();
            const fb_x: i32 = @intFromFloat(pos[0]);
            const fb_y: i32 = @intFromFloat(pos[1]);
            if (focusedPaneCell(app, pd, fb_x, fb_y)) |cell| {
                const act: mouse.MouseAction = if (action == .release) .release else .press;
                sendMouseEvent(pd, .{
                    .button = btn,
                    .action = act,
                    .col = cell.col + 1,
                    .row = cell.row + 1,
                    .modifiers = .{
                        .shift = mods.shift,
                        .alt = mods.alt,
                        .ctrl = mods.control,
                    },
                });
                if (action == .press) {
                    if (idx) |i| app.mouse_press[i] = .{ .pane_id = pd.pane_id, .col = cell.col, .row = cell.row };
                }
                app.requestFrame();
                return; // Don't pass to UI handlers
            }
        }
    }

    if (action == .press) {
        if (idx) |i| app.mouse_press[i] = null;
    }
    app.handleMouseButton(button, action, mods);
}

/// Files dropped on the window: paste their paths (quoted where needed) into
/// the pane under the cursor, and focus it, as if typed.
pub fn dropCallback(handle: *glfw.Window, count: i32, paths: [*][*:0]const u8) callconv(.c) void {
    const app = Window.getUserPointer(App, handle) orelse return;
    if (count <= 0) return;
    const n: usize = @intCast(count);

    // GLFW gives the drop point in window coordinates; pane bounds are in
    // framebuffer pixels, which differ on scaled displays (Retina).
    const pos = app.cursorPos();
    const fb = app.window.getFramebufferSize();
    const win = app.window.getSize();
    const sx: f64 = if (win.width > 0) @as(f64, @floatFromInt(fb.width)) / @as(f64, @floatFromInt(win.width)) else 1;
    const sy: f64 = if (win.height > 0) @as(f64, @floatFromInt(fb.height)) / @as(f64, @floatFromInt(win.height)) else 1;
    const pane_id = paneAt(app, @intFromFloat(pos[0] * sx), @intFromFloat(pos[1] * sy)) orelse blk: {
        const tab = app.tab_manager.getActiveTab() orelse return;
        break :blk tab.focused_pane_id;
    };
    const pd = app.pane_data.get(pane_id) orelse return;
    if (app.tab_manager.getActiveTab()) |tab| {
        if (!app.tab_manager.agent_mode_active) tab.focused_pane_id = pane_id;
    }

    const views = app.allocator.alloc([]const u8, n) catch return;
    defer app.allocator.free(views);
    for (views, 0..) |*v, i| v.* = std.mem.span(paths[i]);
    const text = clipboard_files.pathsForPaste(app.allocator, views, actions.pathQuoteStyle(app, pd)) catch return;
    defer app.allocator.free(text);
    @import("input.zig").snapToBottom(app, pd);
    pd.surface.pasteText(text);
    app.requestFrame();
}

/// The visible pane at a window position, if any.
fn paneAt(app: *App, fb_x: i32, fb_y: i32) ?u32 {
    if (app.tab_manager.agent_mode_active) {
        const src = app.tab_manager.agent_source orelse return null;
        return src.pane_id;
    }
    const tab = app.tab_manager.getActiveTab() orelse return null;
    const leaves = tree_ops.collectLeaves(tab.root, app.allocator) catch return null;
    defer app.allocator.free(leaves);
    for (leaves) |pid| {
        const bounds = app.getEffectivePaneBounds(pid) orelse continue;
        if (bounds.contains(fb_x, fb_y)) return pid;
    }
    return null;
}

pub fn cursorPosCallback(handle: *glfw.Window, xpos: f64, ypos: f64) callconv(.c) void {
    const app = Window.getUserPointer(App, handle) orelse return;
    app.last_cursor_pos = .{ xpos, ypos };
    app.handleCursorPos(xpos, ypos);
}

// -- Observer callbacks --

/// Bell callback: invoked from read thread when BEL byte detected in output.
/// Context pointer points to PaneData. Suppresses bell when the pane's agent
/// is in the .working state — TUIs like Claude Code emit BEL several times
/// per second during active output, which would flash the pane continuously.
pub fn bellCallback(ctx: ?*anyopaque) void {
    if (ctx) |c| {
        const pd: *PaneData = @ptrCast(@alignCast(c));
        // An agent ringing the bell wants attention (e.g. Claude Code with
        // preferredNotifChannel = "terminal_bell"): one-shot "needs you".
        // Agents that report status are not affected (reports win). Only
        // while an agent is running in the pane (agent_present).
        var agent_bell = false;
        if (pd.agent_present.load(.acquire)) {
            if (g_screen_change_app) |app| {
                if (app.config.agent.protocol) {
                    pd.agent_state.notifyWaiting("", pio.nanoTimestamp());
                    agent_bell = true;
                }
                app.requestFrame();
            }
        }
        if (pd.agent_state.state.load(.acquire) == .working) return;
        _ = pd.bell_state.trigger();
        // The tab shows an agent's bell as its "needs you" dot, which clears
        // with the agent state. Skip the bell badge, which would stay until
        // the tab is visited.
        if (agent_bell) pd.bell_state.clearBadge();
    }
}

/// Agent output callback: invoked from read thread on every raw output event.
/// Context pointer points to PaneData. Records the output timestamp; the
/// render thread derives state (working/waiting/idle) from this + the
/// foreground-process poll.
pub fn agentOutputCallback(ctx: ?*anyopaque) void {
    if (ctx) |c| {
        const pd: *PaneData = @ptrCast(@alignCast(c));
        const now: i64 = @intCast(pio.nanoTimestamp());
        pd.last_output_ns.store(now, .release);
        if (pd.isAgentOutputSuppressed(now)) return;
        if (g_screen_change_app) |app| {
            if (!app.config.agent.heuristic_fallback) return;
        }
        pd.agent_state.onOutput();
    }
}

/// Program status report (OSC 7501 / OSC 9;4), from the parse thread.
pub fn agentStatusCallback(ctx: ?*anyopaque, report: agent_state_mod.StatusReport) void {
    const pd: *PaneData = @ptrCast(@alignCast(ctx orelse return));
    pd.agent_state.applyStatus(report, pio.nanoTimestamp());
    if (g_screen_change_app) |app| app.requestFrame();
}

/// Desktop notification request (OSC 9 / 777), from the parse thread:
/// a one-shot "needs you" with the program's text.
pub fn agentNotificationCallback(ctx: ?*anyopaque, title: []const u8, body: []const u8) void {
    const pd: *PaneData = @ptrCast(@alignCast(ctx orelse return));
    pd.agent_state.notifyWaiting(if (body.len > 0) body else title, pio.nanoTimestamp());
    if (g_screen_change_app) |app| app.requestFrame();
}

/// Window title changed (OSC 0 / 2), from the parse thread. Agents encode
/// their state in a leading status glyph; see AgentState.classifyTitle.
pub fn agentTitleCallback(ctx: ?*anyopaque, title: []const u8) void {
    const pd: *PaneData = @ptrCast(@alignCast(ctx orelse return));
    pd.agent_state.onTitle(title);
    if (g_screen_change_app) |app| app.requestFrame();
}

/// Shell prompt started (OSC 133;A), from the parse thread.
pub fn agentPromptStartCallback(ctx: ?*anyopaque) void {
    const pd: *PaneData = @ptrCast(@alignCast(ctx orelse return));
    pd.agent_state.onPromptStart();
}

/// Point a pane's terminal observer at the app callbacks. Called when the
/// pane is created and when its shell is respawned. With `protocol` off the
/// pane ignores status reports and does not answer the status query.
/// Surface hook: the quoting for file paths pasted into the pane `ctx`.
fn pathQuoteStyleCallback(ctx: *anyopaque) clipboard_files.QuoteStyle {
    const pd: *PaneData = @ptrCast(@alignCast(ctx));
    const app = g_screen_change_app orelse return .native;
    return actions.pathQuoteStyle(app, pd);
}

pub fn wireObserver(pd: *PaneData, protocol: bool) void {
    pd.surface.path_quote_style_fn = pathQuoteStyleCallback;
    pd.surface.path_quote_style_ctx = @ptrCast(pd);
    const obs = &pd.termio.terminal.observer;
    // Bell: real BELs only (the VT parser excludes OSC terminators).
    obs.onBell = bellCallback;
    obs.bell_ctx = @ptrCast(pd);
    // Agent output timing + status reports / notifications / prompt marks.
    obs.onAgentOutput = agentOutputCallback;
    obs.agent_ctx = @ptrCast(pd);
    obs.onStatus = if (protocol) agentStatusCallback else null;
    obs.onNotification = if (protocol) agentNotificationCallback else null;
    obs.onPromptStart = if (protocol) agentPromptStartCallback else null;
    obs.onTitle = if (protocol) agentTitleCallback else null;
    obs.onRenderHold = renderHoldCallback;
    obs.hold_ctx = @ptrCast(pd);
}

/// Synchronized output began or ended, from the parse thread with the
/// terminal mutex held. On begin, copy the finished frame so the renderer
/// shows it, not the redraw in progress. Without this a program that
/// clears the screen and reprints its history is seen scrolling from the top.
pub fn renderHoldCallback(ctx: ?*anyopaque, held: bool) void {
    const pd: *PaneData = @ptrCast(@alignCast(ctx orelse return));
    const app = g_screen_change_app orelse return;
    pd.releaseHeldFrame();
    if (held) {
        const snap = render_state.snapshotCells(
            app.allocator,
            pd.termio.terminal,
            &app.renderer_palette,
            pd.scroll_offset,
        ) catch return;
        pd.held_frame = snap;
        pd.held_alloc = app.allocator;
        pd.held_since_ns = @truncate(pio.nanoTimestamp());
    }
    app.requestFrame();
}

/// Per-pane screen change callback.
/// Context pointer is the PaneData that produced output.
/// Only marks that pane's tab as having activity (not all tabs).
pub fn screenChangeCallback(ctx: ?*anyopaque) void {
    if (g_screen_change_app) |app| {
        // Skip activity marking during resize cooldown
        if (app.suppress_activity_frames.load(.acquire) == 0) {
            if (ctx) |raw| {
                // The render thread applies this to the tab under pane_mutex.
                const pd: *PaneData = @ptrCast(@alignCast(raw));
                pd.activity_pending.store(true, .release);
            }
        }
        app.requestFrame();
    }
}

/// Config reload callback: invoked by FileWatcher when config file changes.
pub fn configReloadCallback() void {
    const self = g_reload_app orelse return;
    const cli_args = cli_mod.CliArgs{ .config_path = self.config_path };
    const new_config = Config.load(self.allocator, cli_args) catch |err| {
        std.log.warn("Config reload failed: {}", .{err});
        return;
    };
    // The render thread reads the config's strings (agent process names,
    // layout names) and the palette under pane_mutex.
    self.pane_mutex.lock();
    defer self.pane_mutex.unlock();
    self.renderer_palette = theme_mod.buildRendererPaletteFromConfig(new_config.colors, new_config.theme);
    // Update notification manager from new config
    self.notification_manager.updateConfig(
        new_config.agent.notification_cooldown,
        new_config.agent.notifications,
        new_config.agent.suppress_when_focused,
        new_config.agent.notification_sound,
    );
    self.notification_manager.setKindMask(AgentStateT.State.maskFromNames(new_config.agent.notify_on));
    // Free old config's arena (all heap strings freed at once)
    self.config.deinit();
    self.config = new_config;
    self.requestFrame();
    std.log.info("Config hot-reloaded", .{});
}
