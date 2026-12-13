/// E2E tests: Platform-specific PTY verification.
///
/// On Windows: verifies ConPTY creation and resize.
/// On Unix: verifies posix PTY creation and resize.
/// Uses builtin.os.tag for conditional compilation.
const std = @import("std");
const pio = @import("pio");
const builtin = @import("builtin");
const testing = std.testing;
const pty_mod = @import("pty");
const Pty = pty_mod.Pty;
const PtyConfig = pty_mod.PtyConfig;

test "PTY creation succeeds on current platform" {
    var p = try Pty.init(testing.allocator, .{ .cols = 80, .rows = 24 });

    const shell_path: [*:0]const u8 = if (comptime builtin.os.tag == .windows)
        "cmd.exe"
    else
        "/bin/sh";
    try p.spawn(shell_path, null, null);

    // Verify child process was created
    const pid = p.getChildPid();
    try testing.expect(pid != null);

    p.deinit();
}

test "PTY resize works on current platform" {
    var p = try Pty.init(testing.allocator, .{ .cols = 80, .rows = 24 });

    const shell_path: [*:0]const u8 = if (comptime builtin.os.tag == .windows)
        "cmd.exe"
    else
        "/bin/sh";
    try p.spawn(shell_path, null, null);

    // Wait for shell to start
    pio.sleep(300 * std.time.ns_per_ms);

    // Resize should succeed without error
    try p.resize(120, 40);

    // Resize to small size should also work
    try p.resize(40, 10);

    // Resize back to standard
    try p.resize(80, 24);

    p.deinit();
}

test "PTY read produces output after spawn" {
    var p = try Pty.init(testing.allocator, .{ .cols = 80, .rows = 24 });

    const shell_path: [*:0]const u8 = if (comptime builtin.os.tag == .windows)
        "cmd.exe"
    else
        "/bin/sh";
    try p.spawn(shell_path, null, null);

    // Read some output (shell prompt, VT sequences)
    var buf: [4096]u8 = undefined;
    var total: usize = 0;
    const deadline = pio.milliTimestamp() + 3000;

    while (pio.milliTimestamp() < deadline and total == 0) {
        if (comptime builtin.os.tag == .windows) {
            // Windows: PeekNamedPipe before ReadFile to avoid blocking forever
            const PeekNamedPipe = @extern(*const fn (
                std.os.windows.HANDLE,
                ?[*]u8,
                std.os.windows.DWORD,
                ?*std.os.windows.DWORD,
                ?*std.os.windows.DWORD,
                ?*std.os.windows.DWORD,
            ) callconv(.c) c_int, .{ .name = "PeekNamedPipe", .library_name = "kernel32" });

            var avail: std.os.windows.DWORD = 0;
            const peek_ok = PeekNamedPipe(p.output_read, null, 0, null, &avail, null);
            if (peek_ok != 0 and avail > 0) {
                const n = p.read(buf[total..]) catch |err| {
                    if (err == error.ReadFailed) {
                        pio.sleep(100 * std.time.ns_per_ms);
                        continue;
                    }
                    return err;
                };
                total += n;
            } else {
                pio.sleep(100 * std.time.ns_per_ms);
            }
        } else {
            const n = p.read(buf[total..]) catch |err| {
                if (err == error.ReadFailed) {
                    pio.sleep(100 * std.time.ns_per_ms);
                    continue;
                }
                return err;
            };
            total += n;
        }
        if (total == 0) {
            pio.sleep(100 * std.time.ns_per_ms);
        }
    }

    try testing.expect(total > 0);

    p.deinit();
}

test "ConPTY specific: creation with different sizes" {
    if (comptime builtin.os.tag != .windows) {
        // This test only runs on Windows
        return;
    }

    // Test with various terminal sizes
    const sizes = [_][2]u16{
        .{ 80, 24 },
        .{ 120, 40 },
        .{ 40, 10 },
        .{ 200, 60 },
    };

    for (sizes) |size| {
        var p = try Pty.init(testing.allocator, .{ .cols = size[0], .rows = size[1] });
        try p.spawn("cmd.exe", null, null);
        const pid = p.getChildPid();
        try testing.expect(pid != null);
        p.deinit();
    }
}

test "ConPTY specific: uses Microsoft's ConPTY on x86_64" {
    if (comptime builtin.os.tag != .windows or builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    Pty.testing.resetEmbeddedApi();
    defer Pty.testing.resetEmbeddedApi();

    var p = try Pty.init(testing.allocator, .{ .cols = 80, .rows = 24 });
    defer p.deinit();
    // The Windows built-in ConPTY drops mouse modes some apps request, so
    // falling back to it silently would bring that back.
    try testing.expect(p.usesEmbeddedConpty());
    try p.spawn("cmd.exe", null, null);
    try p.resize(100, 30);
}

/// Stands in for a Microsoft ConPTY that loads but can't create a console.
const FailingConpty = if (builtin.os.tag == .windows) struct {
    const T = Pty.testing;
    var creates: u32 = 0;
    var resizes: u32 = 0;
    var closes: u32 = 0;

    fn create(_: T.Coord, _: T.Handle, _: T.Handle, _: T.Dword, _: *T.Hpcon) callconv(.winapi) T.Hresult {
        creates += 1;
        return @bitCast(@as(u32, 0x80004005)); // E_FAIL
    }
    fn resize(_: T.Hpcon, _: T.Coord) callconv(.winapi) T.Hresult {
        resizes += 1;
        return 0;
    }
    fn close(_: T.Hpcon) callconv(.winapi) void {
        closes += 1;
    }
    const api = T.Api{ .create = &create, .resize = &resize, .close = &close };
} else void;

test "ConPTY specific: falls back to the built-in ConPTY when Microsoft's fails" {
    // Only the x86_64 build carries Microsoft's ConPTY; others never try it.
    if (comptime builtin.os.tag != .windows or builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    Pty.testing.setEmbeddedApi(FailingConpty.api);
    defer Pty.testing.resetEmbeddedApi();

    var p = try Pty.init(testing.allocator, .{ .cols = 80, .rows = 24 });
    try testing.expectEqual(@as(u32, 1), FailingConpty.creates);
    try testing.expect(!p.usesEmbeddedConpty());
    try p.spawn("cmd.exe", null, null);
    try p.resize(100, 30);
    p.deinit();
    // Resize and close went to the implementation that created the console.
    try testing.expectEqual(@as(u32, 0), FailingConpty.resizes);
    try testing.expectEqual(@as(u32, 0), FailingConpty.closes);

    // Later consoles don't try it again.
    var q = try Pty.init(testing.allocator, .{ .cols = 80, .rows = 24 });
    defer q.deinit();
    try testing.expectEqual(@as(u32, 1), FailingConpty.creates);
    try testing.expect(!q.usesEmbeddedConpty());
    try q.spawn("cmd.exe", null, null);
}

test "Posix PTY specific: creation with different sizes" {
    if (comptime builtin.os.tag == .windows) {
        // This test only runs on Unix
        return;
    }

    const sizes = [_][2]u16{
        .{ 80, 24 },
        .{ 120, 40 },
        .{ 40, 10 },
        .{ 200, 60 },
    };

    for (sizes) |size| {
        var p = try Pty.init(testing.allocator, .{ .cols = size[0], .rows = size[1] });
        try p.spawn("/bin/sh", null, null);
        const pid = p.getChildPid();
        try testing.expect(pid != null);
        p.deinit();
    }
}
