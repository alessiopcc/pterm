/// Application lifecycle: init, run, deinit.
///
/// Multi-pane architecture:
/// App owns TabManager, PaneRegistry, Compositor, and shared FontGrid.
/// Each pane has its own TermIO + PTY. The render thread uses Compositor
/// to iterate visible panes and render each in its own viewport/scissor rect.
///
/// Thread model:
///   Main thread:   GLFW events, input dispatch, OSC title updates, pane operations
///   Render thread: GL context, Compositor.renderFrame, buffer swap
///
/// Input routing:
///   GLFW user pointer -> *App
///   Key/char events -> focused pane's Surface (VT encoding + keybinding dispatch)
///   Mouse clicks -> hit-test tab bar / pane borders / pane area
const builtin = @import("builtin");
const std = @import("std");
const pio = @import("pio");
const glfw = @import("zglfw");
const gl = @import("gl");
const Config = @import("config").Config;
const Surface = @import("surface").Surface;
const termio_mod = @import("termio");
const pty_mod = @import("pty");
const shell_mod = @import("shell");
const window_mod = @import("window");
const fontgrid_mod = @import("fontgrid");
const font_types = @import("font_types");
const observer_mod = @import("observer");
const renderer_types = @import("renderer_types");
const watcher_mod = @import("watcher");
const FileWatcher = watcher_mod.FileWatcher;
const cli_mod = @import("cli");
const layout_mod = @import("layout");
const opengl_backend_mod = @import("opengl_backend");
const render_state = @import("render_state");
const theme_mod = @import("theme");
const keybindings = @import("keybindings");
const callbacks = @import("callbacks.zig");
const agents = @import("agents.zig");
const utils = @import("utils.zig");

const TermIO = termio_mod.TermIO;
const TermIOConfig = termio_mod.TermIOConfig;
const Pty = pty_mod.Pty;
const Window = window_mod.Window;
const FontGrid = fontgrid_mod.FontGrid;
const FontMetrics = font_types.FontMetrics;
const FontConfig = font_types.FontConfig;
const OpenGLBackend = opengl_backend_mod.OpenGLBackend;
const RendererPalette = theme_mod.RendererPalette;
const layout_types = @import("layout_types");
const RendererRect = layout_types.Rect;

const search_mod = @import("search");
const SearchState = search_mod.SearchState.SearchState;
const SearchOverlay = search_mod.SearchOverlay.SearchOverlay;
const SearchColors = search_mod.SearchOverlay.SearchColors;
const matcher = search_mod.matcher;

const url_mod = @import("url");
const UrlDetector = url_mod.UrlDetector;
const UrlState = url_mod.UrlState.UrlState;
const open_url = @import("open_url");
const version_check_mod = @import("version_check");
const VersionCheck = version_check_mod.VersionCheck;

const bell_state_mod = @import("bell_state");
const BellState = bell_state_mod.BellState;
const system_beep = @import("system_beep");

const AgentState = @import("agent_state").AgentState;
const process_monitor = @import("process_monitor");
const notification_manager_mod = @import("notification_manager");
const NotificationManager = notification_manager_mod.NotificationManager;
const status_bar_mod = @import("status_bar_renderer");
const StatusBarRenderer = status_bar_mod.StatusBarRenderer;

const TabManager = layout_mod.TabManager.TabManager;
const Tab = layout_mod.Tab.Tab;
const PaneTree = layout_mod.PaneTree;
const PaneNode = PaneTree.PaneNode;
const tree_ops = layout_mod.tree_ops;
const Rect = layout_mod.Rect.Rect;
const Compositor = layout_mod.Compositor.Compositor;
const PaneRegistry = layout_mod.Compositor.PaneRegistry;
const PaneState = layout_mod.Compositor.PaneState;
const TabBarRenderer = layout_mod.TabBarRenderer.TabBarRenderer;
const LayoutPreset = layout_mod.LayoutPreset;
const PresetPicker = layout_mod.PresetPicker.PresetPicker;
const ShellPicker = layout_mod.ShellPicker.ShellPicker;
const ConfirmPrompt = layout_mod.ConfirmPrompt.ConfirmPrompt;
const ShellPickerColors = layout_mod.ShellPicker.ShellPickerColors;
const ShellInfo = shell_mod.ShellInfo;

/// A mouse press sent to a pane's app: the pane and the 0-based cell.
pub const MousePress = struct {
    pane_id: u32,
    col: u16,
    row: u16,
};

pub const AppOptions = struct {
    perf_logging: bool = false,
    debug_keys: bool = false,
    layout_name: ?[]const u8 = null,
    /// Current build version (e.g., "1.1.0"). Used by the GitHub release checker.
    version: []const u8 = "",
};

/// Per-pane data: holds the TermIO, PTY, and Surface state for one terminal pane.
pub const PaneData = struct {
    surface: Surface,
    termio: TermIO,
    pty: Pty,
    pane_id: u32,
    tab_index: u32,

    /// CWD tracked via OSC 7 or inherited from parent pane.
    cwd: [256]u8,
    cwd_len: std.atomic.Value(u32),

    /// Process name for tab title (e.g., "bash", "zsh", "powershell").
    process_name: [64]u8,
    process_name_len: u32,

    /// Screen change callback pointer for this pane (static per-pane).
    screen_change_fn: ?*const fn () void,

    /// Per-pane row cache for dirty-row rendering optimization.
    row_cache: render_state.RowCache,

    /// Per-pane search state (independent per pane).
    search_state: SearchState = .{},

    /// Per-pane URL hover state (underline + hand cursor on hover).
    url_state: UrlState = .{},

    /// Per-pane bell state (per-pane flash + badge).
    bell_state: BellState = .{},

    /// Set by the parse thread when the pane prints; the render thread moves
    /// it to the tab's activity dot under `pane_mutex`. The parse thread
    /// can't touch the tabs array: it may move while a tab is added.
    activity_pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// Per-pane agent monitoring state (independent per pane).
    agent_state: AgentState = .{},

    /// Wall-clock timestamp (ns) of the most recent raw output event.
    /// Used to classify the pane as "working" (recent output) vs quiet.
    /// Written by the parser/reader thread, read by the render thread.
    /// i64 (not i128) — atomic ops on i128 hit a Zig 0.15.2 backend bug on
    /// x86_64-linux Debug. i64 nanoseconds gives ~292 years of range.
    last_output_ns: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),

    /// Render-thread only: timestamp of last foreground-process poll.
    last_process_poll_ns: i64 = 0,

    /// Render-thread only: an agent process was in the foreground at the last
    /// state update (detects the agent exiting).
    was_agent: bool = false,

    /// An agent process is running in this pane. Not the foreground leaf, which
    /// flips between the agent and its short-lived helpers (git, bash, ...).
    /// Windows: an agent name is among the shell's descendants. POSIX: sticky,
    /// set when an agent name is in the foreground, cleared when the shell is.
    /// Render thread writes; main thread and parse thread read.
    agent_present: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// Render-thread only: the shell itself is in the foreground (nothing
    /// running in it), per the last foreground-process poll.
    at_shell: bool = true,
    /// Render-thread only: something was running in the shell at the
    /// previous state update (detects any agent exiting, whatever its name).
    was_busy: bool = false,

    /// Live working folder of the pane's shell (polled with the foreground
    /// process; render thread writes, main thread reads). Guarded by cwd_mutex.
    live_cwd: [256]u8 = undefined,
    live_cwd_len: usize = 0,
    cwd_mutex: pio.Mutex = .{},

    /// Suppress agent state transitions during resize (PTY redraws cause
    /// false positives). Time-based: resize sets `suppress_until_ns = now +
    /// SUPPRESS_DURATION_NS` and all checks compare wall-clock to that.
    /// Using a deadline (vs "500ms of PTY silence") means animated TUIs
    /// like claude, whose spinners keep the PTY busy, still un-suppress on
    /// schedule.
    suppress_until_ns: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),

    /// Scrollback viewport offset: 0 = live (bottom), >0 = scrolled up N lines into history.
    scroll_offset: u32 = 0,

    /// The last finished frame, kept while the program redraws under
    /// synchronized output (mode 2026), so the half-drawn screen is never
    /// shown. Cells are owned by `held_alloc`. Guarded by the terminal mutex.
    held_frame: ?render_state.Snapshot = null,
    held_alloc: ?std.mem.Allocator = null,
    /// When the hold began, for the timeout. Guarded by the terminal mutex.
    held_since_ns: i64 = 0,

    /// Longest a program may hold the screen before pterm draws anyway.
    pub const max_hold_ns: i64 = std.time.ns_per_s;

    /// The frame to draw instead of the live screen, if a hold is on and
    /// hasn't timed out. Call with the terminal mutex held.
    pub fn heldFrame(self: *const PaneData, now_ns: i64) ?render_state.Snapshot {
        const frame = self.held_frame orelse return null;
        if (now_ns - self.held_since_ns > max_hold_ns) return null;
        return frame;
    }

    /// Drop the held frame. Call with the terminal mutex held, or once the
    /// parse thread has stopped.
    pub fn releaseHeldFrame(self: *PaneData) void {
        if (self.held_frame) |f| if (self.held_alloc) |a| a.free(f.cells);
        self.held_frame = null;
    }

    /// Copy the pane's current folder (live, else the start folder) into buf.
    pub fn currentFolder(self: *PaneData, buf: []u8) []const u8 {
        self.cwd_mutex.lock();
        defer self.cwd_mutex.unlock();
        const src = if (self.live_cwd_len > 0) self.live_cwd[0..self.live_cwd_len] else self.cwd[0..self.cwd_len.load(.acquire)];
        const n = @min(buf.len, src.len);
        @memcpy(buf[0..n], src[0..n]);
        return buf[0..n];
    }

    pub fn isAgentOutputSuppressed(self: *const PaneData, now_ns: i64) bool {
        return now_ns < self.suppress_until_ns.load(.acquire);
    }

    pub fn suppressAgentOutputUntil(self: *PaneData, deadline_ns: i64) void {
        self.suppress_until_ns.store(deadline_ns, .release);
    }
};

/// Resize-suppression window: agent state transitions are blocked this long
/// after a resize so PTY redraws don't flip the state to waiting spuriously.
pub const SUPPRESS_DURATION_NS: i64 = 1_000_000_000; // 1 second

// Static state vars are in callbacks.zig (callbacks.g_reload_app, callbacks.g_screen_change_app).

pub const App = struct {
    window: Window,
    tab_manager: TabManager,
    pane_registry: PaneRegistry,
    compositor: Compositor,
    font_grid: *FontGrid,
    /// Separate font grid for chrome (tab bar / status bar). Always rasterized at
    /// the configured font size — never touched by content zoom. Rebuilt only on DPI change.
    chrome_font_grid: *FontGrid,
    allocator: std.mem.Allocator,
    config: Config,
    config_path: ?[]const u8,
    config_watcher: ?FileWatcher,

    // Pane data storage (heap-allocated, referenced from PaneRegistry)
    pane_data: std.AutoHashMapUnmanaged(u32, *PaneData),

    // Render thread state
    frame_requested: std.atomic.Value(bool),
    should_quit: std.atomic.Value(bool),
    render_thread: ?std.Thread,
    gl_procs: gl.ProcTable,

    // Resize state (main thread -> render thread)
    pending_resize: std.atomic.Value(bool),
    new_fb_width: std.atomic.Value(u32),
    new_fb_height: std.atomic.Value(u32),

    // Font change state (main thread -> render thread)
    pending_font_change: std.atomic.Value(bool),
    new_font_size: std.atomic.Value(u32),

    // DPI change state (main thread -> render thread)
    pending_dpi_change: std.atomic.Value(bool),
    new_dpi_scale: std.atomic.Value(u32), // DPI scale * 100 (fixed-point)

    // Chrome cell dimensions: cell size at the configured (unzoomed) font size.
    // Used for titlebar/tabbar/statusbar sizing so zoom doesn't affect chrome.
    // Updated only when DPI changes, not on zoom.
    chrome_cell_height: f32,
    chrome_cell_width: f32,

    // Runtime color palette
    renderer_palette: RendererPalette,

    // Keybinding map (shared across all panes)
    keybinding_map: keybindings.KeybindingMap,
    last_mods: keybindings.Modifiers,

    // Diagnostics
    perf_logging: bool,
    debug_keys: bool,
    debug_key_file: ?std.Io.File,
    frame_count: u64,

    // Wall-clock timer for periodic tab title updates
    last_title_update: i64,
    last_agent_poll_tick: i64 = 0,

    // Cursor blink state (global, applies to focused pane)
    cursor_blink_timer: i128,
    cursor_visible: bool,
    focused: bool,

    // Frame arena for per-frame allocations
    frame_arena: std.heap.ArenaAllocator,

    // (agent detection is per-pane via ProcessMonitor; no shared state needed)

    /// Notification manager: per-pane cooldown, focus suppression, OS notification dispatch.
    notification_manager: NotificationManager,

    // Layout preset picker overlay
    preset_picker: PresetPicker,

    // Shell picker overlay
    shell_picker: ShellPicker,
    // "Close tab with N panes?" prompt and the tab it is about. The tab count
    // is kept so a prompt is dropped if tabs closed while it was open.
    confirm_prompt: ConfirmPrompt,
    confirm_close_tab: ?struct { idx: usize, tab_count: usize } = null,
    swallow_next_char: bool = false,
    available_shells: ?[]ShellInfo = null,
    available_shell_display: [16][128]u8 = undefined,
    available_shell_display_slices: [16][]const u8 = undefined,

    // Pending --layout activation (from CLI flag)
    pending_layout_name: ?[]const u8,

    // Pending pane operations (main thread -> render thread, mutex-protected)
    pending_ops: std.ArrayListUnmanaged(PaneOp),

    // Agent overview (sidebar + board)
    /// Sidebar currently shown (main thread decides, render thread reads).
    sidebar_shown: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// User toggle overriding [sidebar] visible; null = follow config.
    sidebar_user: ?bool = null,
    /// Board overlay open.
    board_visible: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Sidebar collapsed to a strip of state dots.
    sidebar_collapsed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Home folder, for "~" in displayed paths ("" if unknown).
    home_dir: []const u8 = "",
    /// When the sidebar last had an agent to show (auto-hide delay).
    sidebar_last_agent_ms: i64 = 0,
    /// Board selection (main thread).
    board_sel: @import("agent_overview").Board.Selection = .{},
    pending_ops_mutex: pio.Mutex,

    /// Protects pane_data and tab_manager from concurrent access
    /// between the main thread (input/close) and render thread.
    pane_mutex: pio.Mutex,

    // Border drag state (mouse resize)
    border_drag_active: bool,
    border_drag_branch: ?*PaneNode,
    border_drag_start_pos: f64,
    border_drag_start_ratio: f32,
    border_drag_is_vertical: bool,
    /// The dragged split's children at drag start: a layout change that
    /// reuses the split's memory (close promoting a nested split) changes them.
    border_drag_children: [2]?*PaneNode = .{ null, null },
    /// Per mouse button (left, right, middle): the pane whose app got its
    /// press and the cell it was at, or null when pterm handled it. The
    /// release goes the same way, even when focus has changed since.
    mouse_press: [3]?MousePress = .{ null, null, null },

    // Window drag from the title bar. Windows hands the drag to the OS; other
    // platforms move the window by hand once the cursor passes a threshold.
    window_drag_active: bool,
    window_drag_moved: bool,
    window_drag_screen_x: i32,
    window_drag_screen_y: i32,

    // Title bar double-click detection (maximize/restore)
    titlebar_last_click_time: i128,
    titlebar_last_click_x: i32 = 0,
    titlebar_last_click_y: i32 = 0,

    // Window control hover state (0=none, 1=minimize, 2=maximize, 3=close)
    hovered_control: u8,

    // Last position GLFW reported, in event order. Clicks hit-test here, not
    // at wherever the mouse is by the time the click is handled.
    last_cursor_pos: ?[2]f64 = null,

    // Scroll not yet applied, in wheel notches. Touchpads send fractions of
    // a notch; they add up here until they make a whole line. Main thread.
    scroll_remainder: f64 = 0,

    // Suppress activity for N frames after resize (async redraws cause false positives)
    suppress_activity_frames: std.atomic.Value(u32),

    // URL hover cursor (pointing hand on URL hover)
    hand_cursor: ?*glfw.Cursor,

    // Text selection drag state (mouse click-drag to select text)
    text_select_active: bool,
    text_select_pane_id: ?u32,
    text_select_click_count: u8, // 1=normal, 2=word, 3=line
    text_select_last_click_time: i128,
    text_select_pending: bool, // true = click registered, waiting for drag to start selection
    text_select_start_row: u32,
    text_select_start_col: u16,

    // Window edge resize state (frameless window)
    window_resize_active: bool,
    window_resize_edge: WindowEdge,
    window_resize_start_screen_x: i32,
    window_resize_start_screen_y: i32,
    window_resize_start_win_x: i32,
    window_resize_start_win_y: i32,
    window_resize_start_win_w: u32,
    window_resize_start_win_h: u32,

    /// GitHub release checker: background thread sets a flag when a newer
    /// version is available. Painted as a clickable notification in the
    /// status bar's bottom-right.
    version_check: VersionCheck,
    /// Stable storage for the running build's version string (passed via
    /// AppOptions). VersionCheck holds a slice into this so it must outlive
    /// the worker thread.
    version_string_buf: [32]u8,
    version_string_len: u32,

    pub const WindowEdge = packed struct {
        left: bool = false,
        right: bool = false,
        top: bool = false,
        bottom: bool = false,
    };

    pub const PaneOp = union(enum) {
        split: struct { direction: PaneTree.SplitDirection },
        close_pane: u32,
        new_tab: void,
        close_tab: usize,
        switch_tab: usize,
    };

    pub fn init(allocator: std.mem.Allocator, config: Config, options: AppOptions) !App {
        // Create font grid with dpi_scale=1.0 initially to get base metrics for window sizing.
        // After window creation, we re-initialize with the actual DPI scale.
        const font_config = FontConfig{
            .family = config.font_family(),
            .size_pt = config.font_size_pt(),
            .dpi_scale = 1.0,
            .fallback = config.font_fallback(),
        };

        const font_grid = try allocator.create(FontGrid);
        errdefer allocator.destroy(font_grid);
        font_grid.* = try FontGrid.init(allocator, font_config);
        errdefer font_grid.deinit();

        // Create TabManager and first tab
        var tab_manager = TabManager.init(allocator);
        errdefer tab_manager.deinit();
        _ = try tab_manager.createTab();

        // Create Window (pane TermIO/PTY created later in start())
        var metrics = font_grid.getMetrics();
        // Add chrome height (title bar + tab bar) to window size so content area
        // fits exactly rows * cell_height without cell-grid rounding gaps.
        const chrome_h = TabBarRenderer.computeHeight(metrics.cell_height);
        var window = try Window.init(window_mod.WindowConfig{
            .cols = config.cols(),
            .rows = config.rows(),
            .cell_width = metrics.cell_width,
            .cell_height = metrics.cell_height,
            .grid_padding = config.grid_padding(),
            .chrome_height = chrome_h,
            .title = "PTerm",
        });
        errdefer window.deinit();

        // Re-initialize font grid with actual DPI scale from the window
        const actual_dpi = window.getContentScale();
        if (actual_dpi > 1.01 or actual_dpi < 0.99) {
            // DPI differs from 1.0 — rebuild font grid with correct scale
            font_grid.deinit();
            font_grid.* = try FontGrid.init(allocator, FontConfig{
                .family = config.font_family(),
                .size_pt = config.font_size_pt(),
                .dpi_scale = actual_dpi,
                .fallback = config.font_fallback(),
            });
            metrics = font_grid.getMetrics();
        }

        // Create chrome font grid (independent of content zoom — always cfg size at current DPI).
        const chrome_font_grid = try allocator.create(FontGrid);
        errdefer allocator.destroy(chrome_font_grid);
        chrome_font_grid.* = try FontGrid.init(allocator, FontConfig{
            .family = config.font_family(),
            .size_pt = config.font_size_pt(),
            .dpi_scale = actual_dpi,
            .fallback = config.font_fallback(),
        });
        errdefer chrome_font_grid.deinit();

        // Build keybinding map
        const user_bindings: ?[]const keybindings.UserBinding = if (config.keybindings.len > 0)
            @ptrCast(config.keybindings)
        else
            null;
        var kb_map = try keybindings.buildMap(allocator, user_bindings);
        errdefer kb_map.deinit();

        // Build compositor
        const compositor = Compositor.init(allocator);

        // Copy the version string into stable storage owned by the App.
        var version_string_buf: [32]u8 = @as([32]u8, @splat(0));
        const version_copy_len = @min(options.version.len, version_string_buf.len);
        @memcpy(version_string_buf[0..version_copy_len], options.version[0..version_copy_len]);

        // NOTE: Do NOT set GLFW callbacks or start threads here.
        // Call app.start() after init returns to set up callbacks at stable addresses.

        return App{
            .window = window,
            .tab_manager = tab_manager,
            .pane_registry = .{},
            .compositor = compositor,
            .font_grid = font_grid,
            .chrome_font_grid = chrome_font_grid,
            .allocator = allocator,
            .config = config,
            .config_path = null,
            .config_watcher = null,
            .pane_data = .empty,
            .frame_requested = std.atomic.Value(bool).init(true),
            .should_quit = std.atomic.Value(bool).init(false),
            .render_thread = null,
            .gl_procs = undefined,
            .pending_resize = std.atomic.Value(bool).init(false),
            .new_fb_width = std.atomic.Value(u32).init(0),
            .new_fb_height = std.atomic.Value(u32).init(0),
            .pending_font_change = std.atomic.Value(bool).init(false),
            .new_font_size = std.atomic.Value(u32).init(@intFromFloat(config.font_size_pt() * 100.0)),
            .pending_dpi_change = std.atomic.Value(bool).init(false),
            .new_dpi_scale = std.atomic.Value(u32).init(@intFromFloat(actual_dpi * 100.0)),
            .chrome_cell_height = metrics.cell_height,
            .chrome_cell_width = metrics.cell_width,
            .renderer_palette = theme_mod.buildRendererPaletteFromConfig(config.colors, config.theme),
            .keybinding_map = kb_map,
            .last_mods = .{},
            .perf_logging = options.perf_logging,
            .debug_keys = options.debug_keys,
            .debug_key_file = if (options.debug_keys)
                std.Io.Dir.cwd().createFile(pio.io, "pterm_debug.log", .{}) catch null
            else
                null,
            .frame_count = 0,
            .last_title_update = pio.milliTimestamp(),
            .cursor_blink_timer = pio.nanoTimestamp(),
            .cursor_visible = true,
            .focused = true,
            .frame_arena = std.heap.ArenaAllocator.init(allocator),
            .notification_manager = NotificationManager.init(
                config.agent.notification_cooldown,
                config.agent.notifications,
                config.agent.suppress_when_focused,
                config.agent.notification_sound,
            ),
            .preset_picker = .{},
            .shell_picker = .{},
            .confirm_prompt = .{},
            .pending_layout_name = options.layout_name,
            .pending_ops = .empty,
            .pending_ops_mutex = .{},
            .pane_mutex = .{},
            .text_select_active = false,
            .text_select_pane_id = null,
            .text_select_click_count = 0,
            .text_select_last_click_time = 0,
            .text_select_pending = false,
            .text_select_start_row = 0,
            .text_select_start_col = 0,
            .border_drag_active = false,
            .border_drag_branch = null,
            .border_drag_start_pos = 0,
            .border_drag_start_ratio = 0,
            .border_drag_is_vertical = false,
            .window_drag_active = false,
            .window_drag_moved = false,
            .window_drag_screen_x = 0,
            .window_drag_screen_y = 0,
            .titlebar_last_click_time = 0,
            .hovered_control = 0,
            .suppress_activity_frames = std.atomic.Value(u32).init(0),
            .hand_cursor = glfw.Cursor.createStandard(.hand) catch null,
            .window_resize_active = false,
            .window_resize_edge = .{},
            .window_resize_start_screen_x = 0,
            .window_resize_start_screen_y = 0,
            .window_resize_start_win_x = 0,
            .window_resize_start_win_y = 0,
            .window_resize_start_win_w = 0,
            .window_resize_start_win_h = 0,
            .version_check = .{},
            .version_string_buf = version_string_buf,
            .version_string_len = @intCast(version_copy_len),
        };
    }

    /// Start all threads and wire GLFW callbacks.
    /// Must be called after init() returns and the App struct is at its final address.
    pub fn start(self: *App) !void {
        self.sidebar_collapsed.store(self.config.sidebar.collapsed, .release);
        self.home_dir = pio.getEnvVarOwned(self.allocator, if (builtin.os.tag == .windows) "USERPROFILE" else "HOME") catch "";
        self.notification_manager.setKindMask(AgentState.State.maskFromNames(self.config.agent.notify_on));

        // Create first pane (TermIO + PTY + Surface)
        const first_tab = self.tab_manager.getActiveTab() orelse return error.NoTab;
        const pane_id = try self.createPane(null, null, null);

        // Update the tab's root leaf to use this pane_id
        first_tab.root.leaf.pane_id = pane_id;
        first_tab.focused_pane_id = pane_id;
        first_tab.next_pane_id = pane_id + 1;

        // Set GLFW callbacks routing to App
        self.window.setUserPointer(@ptrCast(self));
        self.window.setCallbacks(.{
            .key_callback = callbacks.keyCallback,
            .char_callback = callbacks.charCallback,
            .framebuffer_size_callback = callbacks.framebufferSizeCallback,
            .focus_callback = callbacks.focusCallback,
            .scroll_callback = callbacks.scrollCallback,
            .mouse_button_callback = callbacks.mouseButtonCallback,
            .cursor_pos_callback = callbacks.cursorPosCallback,
            .content_scale_callback = callbacks.contentScaleCallback,
            .drop_callback = callbacks.dropCallback,
        });

        // Activate --layout preset BEFORE starting the render thread to avoid
        // racing on tab tree mutations (the render thread walks active_tab.root).
        if (self.pending_layout_name) |name| {
            self.activatePresetByName(name);
            self.pending_layout_name = null;

            // Close the default tab (tab 0) — layout replaces it at startup
            if (self.tab_manager.tabCount() > 1) {
                // Destroy panes in the default tab before removing it
                switch (self.tab_manager.tabs.items[0].root.*) {
                    .leaf => |leaf| self.destroyPane(leaf.pane_id),
                    .branch => {}, // default tab is always a single leaf
                }
                _ = self.tab_manager.closeTab(0);
                self.tab_manager.switchTab(0);
            }
        }

        // Detach GL context from main thread
        Window.detachContext();

        // Start render thread
        self.render_thread = try std.Thread.spawn(.{}, renderThreadMain, .{self});

        // Start all pane TermIOs and wire per-pane screen change callbacks
        callbacks.g_screen_change_app = self;
        var it = self.pane_data.iterator();
        while (it.next()) |entry| {
            const pane = entry.value_ptr.*;
            if (pane.termio.reader == null or pane.termio.parser != null) continue;
            try pane.termio.start();
            pane.termio.terminal.observer.onScreenChange = &callbacks.screenChangeCallback;
            pane.termio.terminal.observer.screen_change_ctx = @ptrCast(pane);
        }

        // Kick off the GitHub release version check on a detached worker thread.
        if (self.version_string_len > 0) {
            self.version_check.start(
                self.allocator,
                self.version_string_buf[0..self.version_string_len],
            );
        }

        // Initialize config file watcher
        if (self.config_path) |path| {
            callbacks.g_reload_app = self;
            self.config_watcher = FileWatcher.init(
                self.allocator,
                &.{path},
                callbacks.configReloadCallback,
            ) catch null;
        }
    }

    /// Create a new pane with its own TermIO + PTY.
    /// Returns the pane_id.
    pub fn createPane(
        self: *App,
        working_dir: ?[]const u8,
        shell_override: ?[]const u8,
        shell_args_override: ?[]const []const u8,
    ) !u32 {
        var termio = try TermIO.init(self.allocator, TermIOConfig{
            .cols = self.config.cols(),
            .rows = self.config.rows(),
            .scrollback_lines = self.config.scrollback_lines(),
        });
        errdefer termio.deinit();

        var pty = try Pty.init(self.allocator, .{
            .cols = self.config.cols(),
            .rows = self.config.rows(),
        });
        errdefer pty.deinit();

        // per-pane shell override > global config > auto-detect
        // if per-pane shell not specified, inherit global [shell] config
        const effective_program = shell_override orelse self.config.shell.program;
        const effective_args = shell_args_override orelse self.config.shell.args;
        const shell_config = shell_mod.resolveShell(
            self.allocator,
            effective_program,
            effective_args,
        );
        defer shell_config.deinit();

        // Resolve working directory: explicit arg > config > inherit CWD
        const effective_wd: ?[]const u8 = working_dir orelse self.config.shell.working_dir;

        // Expand ~ prefix to home directory
        var home_buf: [512]u8 = undefined;
        var expanded_wd: ?[]const u8 = effective_wd;
        if (effective_wd) |wd| {
            if (wd.len > 0 and wd[0] == '~') {
                const home_env = if (@import("builtin").os.tag == .windows) "USERPROFILE" else "HOME";
                if (pio.getEnvVarOwned(self.allocator, home_env)) |home| {
                    defer self.allocator.free(home);
                    const rest = if (wd.len > 1) wd[1..] else "";
                    if (home.len + rest.len < home_buf.len) {
                        @memcpy(home_buf[0..home.len], home);
                        @memcpy(home_buf[home.len .. home.len + rest.len], rest);
                        expanded_wd = home_buf[0 .. home.len + rest.len];
                    }
                } else |_| {}
            }
        }

        // pass working_dir to PTY spawn for per-pane CWD
        var wd_buf: [1024]u8 = undefined;
        const wd_z: ?[*:0]const u8 = if (expanded_wd) |wd| blk: {
            if (wd.len < wd_buf.len) {
                @memcpy(wd_buf[0..wd.len], wd);
                wd_buf[wd.len] = 0;
                break :blk wd_buf[0..wd.len :0];
            }
            break :blk null;
        } else null;
        try pty.spawn(shell_config.path, shell_config.args, wd_z);
        termio.attachPty(&pty);

        // Allocate PaneData
        const pd = try self.allocator.create(PaneData);
        errdefer self.allocator.destroy(pd);

        // Generate unique pane ID
        const pane_id = utils.generatePaneId(self);

        // Create lightweight Surface for this pane
        const surface = try Surface.init(self.allocator, self.config, &self.window, &termio, .{
            .perf_logging = self.perf_logging,
            .debug_keys = self.debug_keys,
        });

        // Determine process name from shell
        var proc_name_buf: [64]u8 = @as([64]u8, @splat(0));
        var proc_name_len: u32 = 0;
        {
            const shell_path_slice = std.mem.span(shell_config.path);
            // Extract basename from shell path
            const base = if (std.mem.lastIndexOfScalar(u8, shell_path_slice, '/')) |idx|
                shell_path_slice[idx + 1 ..]
            else if (std.mem.lastIndexOfScalar(u8, shell_path_slice, '\\')) |idx|
                shell_path_slice[idx + 1 ..]
            else
                shell_path_slice;
            // Strip .exe extension on Windows
            const name = if (std.mem.endsWith(u8, base, ".exe"))
                base[0 .. base.len - 4]
            else
                base;
            const copy_len = @min(name.len, proc_name_buf.len);
            @memcpy(proc_name_buf[0..copy_len], name[0..copy_len]);
            proc_name_len = @intCast(copy_len);
        }

        // Initialize CWD from working_dir, or detect from current process directory
        var cwd_buf: [256]u8 = @as([256]u8, @splat(0));
        var cwd_len: u32 = 0;
        if (expanded_wd) |wd| {
            const copy_len = @min(wd.len, cwd_buf.len);
            @memcpy(cwd_buf[0..copy_len], wd[0..copy_len]);
            cwd_len = @intCast(copy_len);
        } else {
            // Detect CWD from the current process (shell inherits this)
            if (std.Io.Dir.cwd().realPath(pio.io, &cwd_buf)) |resolved_len| {
                cwd_len = @intCast(resolved_len);
            } else |_| {}
        }

        pd.* = .{
            .surface = surface,
            .termio = termio,
            .pty = pty,
            .pane_id = pane_id,
            .tab_index = 0,
            .cwd = cwd_buf,
            .cwd_len = std.atomic.Value(u32).init(cwd_len),
            .process_name = proc_name_buf,
            .process_name_len = proc_name_len,
            .screen_change_fn = null,
            .row_cache = .{},
        };

        // Fix up internal pointers to point to PaneData's copies (not the stack locals)
        pd.surface.termio = &pd.termio;
        pd.surface.window = &self.window;

        // Re-attach PTY pointer: termio.pty and the PtyReader both hold pointers to the
        // old stack-local pty. Now that pty lives inside PaneData, re-attach so all
        // pointers reference the stable heap location.
        pd.termio.attachPty(&pd.pty);

        // Wire bell, agent output and agent status callbacks.
        callbacks.wireObserver(pd, self.config.agent.protocol);

        // Create PaneState for registry
        const ps = try self.allocator.create(PaneState);
        errdefer self.allocator.destroy(ps);
        ps.* = .{
            .user_data = @ptrCast(pd),
            .bounds = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
        };

        try self.pane_data.put(self.allocator, pane_id, pd);
        try self.pane_registry.put(self.allocator, pane_id, ps);

        return pane_id;
    }

    /// Destroy a pane: stop its TermIO, deinit PTY, remove from registries.
    pub fn destroyPane(self: *App, pane_id: u32) void {
        // Clean up notification cooldown entry for this pane
        self.notification_manager.removePane(pane_id);

        if (self.pane_data.get(pane_id)) |pd| {
            // Stop TermIO threads
            pd.termio.stop();
            pd.releaseHeldFrame();

            // Free per-pane row cache
            pd.row_cache.invalidate();

            // Free per-pane search and URL state
            pd.search_state.deinit(self.allocator);
            pd.url_state.deinit();

            // Deinit in reverse order
            pd.surface.deinit();
            pd.pty.deinit();
            pd.termio.deinit();

            self.allocator.destroy(pd);
        }
        _ = self.pane_data.remove(pane_id);

        if (self.pane_registry.get(pane_id)) |ps| {
            self.allocator.destroy(ps);
        }
        _ = self.pane_registry.remove(pane_id);
    }

    pub fn deinit(self: *App) void {
        if (self.home_dir.len > 0) self.allocator.free(self.home_dir);
        // Detach version-check worker so a stuck network fetch doesn't block exit.
        self.version_check.deinit();

        // Free cached shell list
        self.closeShellPicker();

        // Stop config watcher
        if (self.config_watcher) |*w| {
            w.deinit();
            self.config_watcher = null;
        }

        // Stop render thread
        self.should_quit.store(true, .release);
        if (self.render_thread) |thread| {
            thread.join();
        }
        self.render_thread = null;

        // Stop all pane TermIOs and clean up
        var it = self.pane_data.iterator();
        while (it.next()) |entry| {
            const pd = entry.value_ptr.*;
            pd.termio.stop();
            pd.search_state.deinit(self.allocator);
            pd.url_state.deinit();
            pd.surface.deinit();
            pd.pty.deinit();
            pd.termio.deinit();
            self.allocator.destroy(pd);
        }
        self.pane_data.deinit(self.allocator);

        // Clean up PaneState entries
        var ps_it = self.pane_registry.iterator();
        while (ps_it.next()) |entry| {
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.pane_registry.deinit(self.allocator);

        // Clean up notification manager
        self.notification_manager.deinit(self.allocator);

        // Clean up remaining resources
        self.pending_ops.deinit(self.allocator);
        self.tab_manager.deinit();
        self.compositor.deinit();
        self.keybinding_map.deinit();
        if (self.debug_key_file) |f| f.close(pio.io);
        self.frame_arena.deinit();
        self.font_grid.deinit();
        self.allocator.destroy(self.font_grid);
        self.chrome_font_grid.deinit();
        self.allocator.destroy(self.chrome_font_grid);
        // Free config arena (all heap strings from Config.load)
        self.config.deinit();
        self.window.deinit();
    }

    /// Main thread event loop.
    pub fn run(self: *App) !void {
        while (!self.window.shouldClose()) {
            // Reap panes whose child process has exited (e.g. shell ran `exit` or Ctrl+D).
            self.reapExitedPanes();

            // Apply pending OSC title from focused pane
            if (self.getFocusedPaneData()) |pd| {
                pd.surface.applyPendingTitle();
            }

            // Poll config file watcher
            if (self.config_watcher) |*w| {
                w.poll();
            }

            // Periodic tab title update based on wall-clock timer.
            // Only request a frame when a title actually changed -- avoids
            // waking the renderer at 1Hz forever on idle terminals.
            const now_ms = pio.milliTimestamp();
            const interval_ms = @max(100, self.config.window.tab_title_interval);
            if (now_ms - self.last_title_update >= interval_ms) {
                self.last_title_update = now_ms;
                if (self.updateTabTitles()) {
                    self.requestFrame();
                }
            }

            // Show/hide the agent sidebar (auto mode follows agent panes).
            agents.updateSidebarVisibility(self);

            // Periodic frame request so the render thread re-polls foreground
            // process names even when nothing else is happening. Without this
            // a pane that becomes an agent while idle stays stuck in `idle`
            // until the user types or output arrives.
            if (self.config.agent.enabled) {
                const agent_poll_ms = @max(100, self.config.agent.poll_interval_ms);
                if (now_ms - self.last_agent_poll_tick >= agent_poll_ms) {
                    self.last_agent_poll_tick = now_ms;
                    self.requestFrame();
                }
            }

            // Block until a GLFW event arrives or the timeout fires so the
            // main thread sleeps when idle instead of spinning. Timeout keeps
            // the config watcher and tab-title refresh responsive.
            Window.waitEventsTimeout(0.1);
        }
    }

    // -- Delegated modules --
    // Input handling, action dispatch, rendering, and callbacks are in separate files.
    // These re-exports maintain the public API on the App struct.

    const input = @import("input.zig");
    const actions = @import("actions.zig");
    const render = @import("render.zig");

    pub fn handleKeyInput(self: *App, key: glfw.Key, action: glfw.Action, mods: glfw.Mods) void {
        input.handleKeyInput(self, key, action, mods);
    }
    pub fn handleCharInput(self: *App, codepoint: u32) void {
        input.handleCharInput(self, codepoint);
    }
    pub fn handleMouseButton(self: *App, button: glfw.MouseButton, action_val: glfw.Action, mods: glfw.Mods) void {
        input.handleMouseButton(self, button, action_val, mods);
    }
    pub fn handleCursorPos(self: *App, xpos: f64, ypos: f64) void {
        input.handleCursorPos(self, xpos, ypos);
    }
    pub fn handleSearchKeyInput(self: *App, pd: *PaneData, key: glfw.Key, mods: glfw.Mods) void {
        input.handleSearchKeyInput(self, pd, key, mods);
    }
    pub fn handlePickerInput(self: *App, key: glfw.Key) void {
        input.handlePickerInput(self, key);
    }
    pub fn handleShellPickerInput(self: *App, key: glfw.Key) void {
        input.handleShellPickerInput(self, key);
    }

    pub fn dispatchAction(self: *App, action_val: keybindings.Action) void {
        actions.dispatchAction(self, action_val);
    }
    pub fn actionNewTab(self: *App) void {
        actions.actionNewTab(self);
    }
    pub fn actionCloseTab(self: *App) void {
        actions.actionCloseTab(self);
    }
    pub fn actionCloseTabByIndex(self: *App, idx: usize) void {
        actions.actionCloseTabByIndex(self, idx);
    }
    pub fn switchToTab(self: *App, idx: usize) void {
        actions.switchToTab(self, idx);
    }
    pub fn focusDirection(self: *App, direction: PaneTree.FocusDirection) void {
        actions.focusDirection(self, direction);
    }
    pub fn actionSplit(self: *App, direction: PaneTree.SplitDirection) void {
        actions.actionSplit(self, direction);
    }
    pub fn actionClosePane(self: *App) void {
        actions.actionClosePane(self);
    }
    pub fn actionZoomPane(self: *App) void {
        actions.actionZoomPane(self);
    }
    pub fn actionResizePane(self: *App, direction: PaneTree.FocusDirection) void {
        actions.actionResizePane(self, direction);
    }
    pub fn actionSwapDirectional(self: *App, direction: PaneTree.FocusDirection) void {
        actions.actionSwapDirectional(self, direction);
    }
    pub fn actionRotateSplit(self: *App) void {
        actions.actionRotateSplit(self);
    }
    pub fn actionBreakOut(self: *App) void {
        actions.actionBreakOut(self);
    }
    pub fn resizeAllPanes(self: *App) void {
        actions.resizeAllPanes(self);
    }
    pub fn enterAgentMode(self: *App) void {
        actions.enterAgentMode(self);
    }
    pub fn exitAgentMode(self: *App) void {
        actions.exitAgentMode(self);
    }
    pub fn advanceAgentSource(self: *App) void {
        actions.advanceAgentSource(self);
    }
    pub fn updateTabTitles(self: *App) bool {
        return actions.updateTabTitles(self);
    }
    pub fn actionOpenShellPicker(self: *App) void {
        actions.actionOpenShellPicker(self);
    }
    pub fn closeShellPicker(self: *App) void {
        actions.closeShellPicker(self);
    }
    pub fn respawnShell(self: *App, pd: *PaneData, shell_name: []const u8) !void {
        try actions.respawnShell(self, pd, shell_name);
    }
    pub fn activatePreset(self: *App, preset: *const LayoutPreset.LayoutPreset, replace: bool) void {
        actions.activatePreset(self, preset, replace);
    }
    pub fn activatePresetByName(self: *App, name: []const u8) void {
        actions.activatePresetByName(self, name);
    }
    pub fn changeFontSize(self: *App, delta: f32) void {
        actions.changeFontSize(self, delta);
    }
    pub fn resetFontSize(self: *App) void {
        actions.resetFontSize(self);
    }

    /// Cursor position for the event being handled (see `last_cursor_pos`).
    pub fn cursorPos(self: *App) [2]f64 {
        return self.last_cursor_pos orelse self.window.handle.getCursorPos();
    }

    pub fn requestFrame(self: *App) void {
        self.frame_requested.store(true, .release);
    }

    /// Scan all panes for processes that have exited (reader thread detected
    /// pipe break) and close them. Called from the main event loop.
    pub fn reapExitedPanes(self: *App) void {
        var exited: [32]u32 = undefined;
        var exited_count: usize = 0;
        {
            self.pane_mutex.lock();
            defer self.pane_mutex.unlock();
            var it = self.pane_data.iterator();
            while (it.next()) |entry| {
                if (exited_count >= exited.len) break;
                if (entry.value_ptr.*.termio.hasPtyExited()) {
                    exited[exited_count] = entry.key_ptr.*;
                    exited_count += 1;
                }
            }
        }
        for (exited[0..exited_count]) |pane_id| {
            actions.actionClosePaneById(self, pane_id);
        }
    }

    pub fn queueOp(self: *App, op: PaneOp) void {
        self.pending_ops_mutex.lock();
        defer self.pending_ops_mutex.unlock();
        self.pending_ops.append(self.allocator, op) catch {};
        self.requestFrame();
    }

    pub fn getFocusedPaneData(self: *App) ?*PaneData {
        const tab = self.tab_manager.getActiveTab() orelse return null;
        return self.pane_data.get(tab.focused_pane_id);
    }

    /// Full content rect (window minus tab bar minus status bar). Used by the
    /// agent focus mode to size and hit-test the source pane fullscreen.
    pub fn contentRect(self: *App) Rect {
        const fb = self.window.getFramebufferSize();
        return agents.contentRectFor(self, fb.width, fb.height);
    }

    /// Effective on-screen bounds for a pane. In agent focus mode, the source
    /// pane occupies the full content rect; all other panes are invisible
    /// (returns null). In normal mode, returns the leaf's tiled bounds.
    pub fn getEffectivePaneBounds(self: *App, pane_id: u32) ?Rect {
        if (self.tab_manager.agent_mode_active) {
            const src = self.tab_manager.agent_source orelse return null;
            if (src.pane_id != pane_id) return null;
            return self.contentRect();
        }
        const tab = self.tab_manager.getActiveTab() orelse return null;
        const leaf = tree_ops.findLeaf(tab.root, pane_id) orelse return null;
        return leaf.leaf.bounds;
    }

    fn renderThreadMain(self: *App) void {
        render.renderThreadMain(self);
    }

    // Re-exported types for other modules
    pub const BorderHit = input.BorderHit;
};
