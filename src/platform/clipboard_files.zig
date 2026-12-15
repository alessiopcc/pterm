//! Files as text to paste: paths dropped on the window or copied in a file
//! manager, and images copied to the clipboard (saved to a PNG file whose
//! path is pasted). Agents such as Claude Code pick up pasted image paths.
const std = @import("std");
const builtin = @import("builtin");
const pio = @import("pio");

const log = std.log.scoped(.clipboard_files);

/// How paths are quoted when pasted: for the program that will read them.
pub const QuoteStyle = enum {
    /// cmd and Windows programs (agents included; Windows Terminal does the
    /// same): "C:\a b\c.png". cmd still expands %VAR% inside the quotes;
    /// it has no way to stop that in an interactive line.
    windows,
    /// PowerShell: 'C:\a b\c.png'. Single quotes keep $(...), $var and `
    /// literal; a quote inside is doubled.
    powershell,
    /// nushell: 'C:\a b\c.png' (raw; nu's double quotes treat \ as an
    /// escape).
    nu,
    /// POSIX shells: '/a b/c.png', with ' written as '\''.
    posix,
    /// fish: '/a b/c.png'. Its single quotes treat \\ and \' as escapes, so
    /// both are escaped inside them.
    fish,

    pub const native: QuoteStyle = if (builtin.os.tag == .windows) .windows else .posix;
};

/// The quoting for a pane running `shell` (its executable name, any case,
/// with or without ".exe"), or an agent when `agent_running`.
pub fn styleFor(windows: bool, shell: []const u8, agent_running: bool) QuoteStyle {
    const fallback: QuoteStyle = if (windows) .windows else .posix;
    if (agent_running) return fallback;
    const name = if (std.ascii.endsWithIgnoreCase(shell, ".exe")) shell[0 .. shell.len - 4] else shell;
    const eq = std.ascii.eqlIgnoreCase;
    if (eq(name, "pwsh") or eq(name, "powershell")) return .powershell;
    if (eq(name, "nu")) return .nu;
    if (eq(name, "fish")) return .fish;
    for ([_][]const u8{ "bash", "zsh", "sh", "dash", "ksh" }) |posix_shell| {
        if (eq(name, posix_shell)) return .posix;
    }
    return fallback;
}

/// The paths joined by spaces, each quoted when it has characters the
/// reading program would split on or interpret. Paths that can't be pasted
/// safely (see isPastable) are left out. Caller owns the result.
pub fn joinPaths(gpa: std.mem.Allocator, paths: []const []const u8, style: QuoteStyle) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (paths) |p| {
        if (!isPastable(p)) {
            log.warn("not pasting a path with control characters or invalid UTF-8", .{});
            continue;
        }
        if (out.items.len > 0) try out.append(gpa, ' ');
        try appendQuoted(gpa, &out, p, style);
    }
    return out.toOwnedSlice(gpa);
}

/// joinPaths plus a trailing space, so paths pasted or dropped one after
/// another stay separate. error.NothingToPaste when no path is left.
/// Caller owns the result.
pub fn pathsForPaste(gpa: std.mem.Allocator, paths: []const []const u8, style: QuoteStyle) ![]u8 {
    const joined = try joinPaths(gpa, paths, style);
    defer gpa.free(joined);
    if (joined.len == 0) return error.NothingToPaste;
    return std.mem.concat(gpa, u8, &.{ joined, " " });
}

/// Whether `path` can go to the program as typed text. Unix file names may
/// hold control characters; no quoting stops a shell's line editor from
/// acting on them (Ctrl+U erases the opening quote, a newline runs the
/// line) when bracketed paste is off. Invalid UTF-8 is refused too: some
/// terminals take a stray 0x9B as a C1 escape.
fn isPastable(path: []const u8) bool {
    if (path.len == 0 or !std.unicode.utf8ValidateSlice(path)) return false;
    var it = std.unicode.Utf8View.initUnchecked(path).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return false;
    }
    return true;
}

/// PowerShell takes these as single quotes too (U+2018 to U+201B).
fn isPowerShellQuote(path: []const u8, i: usize) usize {
    if (path[i] == '\'') return 1;
    if (i + 2 < path.len and path[i] == 0xe2 and path[i + 1] == 0x80 and
        path[i + 2] >= 0x98 and path[i + 2] <= 0x9b) return 3;
    return 0;
}

fn appendQuoted(gpa: std.mem.Allocator, out: *std.ArrayList(u8), path: []const u8, style: QuoteStyle) !void {
    if (path.len > 0 and isPlain(path, style)) return out.appendSlice(gpa, path);
    switch (style) {
        // Windows paths can't contain ", so wrapping is enough.
        .windows => {
            try out.append(gpa, '"');
            try out.appendSlice(gpa, path);
            try out.append(gpa, '"');
        },
        .powershell => {
            try out.append(gpa, '\'');
            var i: usize = 0;
            while (i < path.len) {
                const q = isPowerShellQuote(path, i);
                if (q > 0) {
                    try out.appendSlice(gpa, path[i..][0..q]);
                    try out.appendSlice(gpa, path[i..][0..q]);
                    i += q;
                } else {
                    try out.append(gpa, path[i]);
                    i += 1;
                }
            }
            try out.append(gpa, '\'');
        },
        // Raw strings can't hold their own delimiter: pick one the path
        // doesn't contain, else an escaped double-quoted string.
        .nu => {
            const delim: ?u8 = if (std.mem.indexOfScalar(u8, path, '\'') == null)
                '\''
            else if (std.mem.indexOfScalar(u8, path, '`') == null)
                '`'
            else
                null;
            if (delim) |d| {
                try out.append(gpa, d);
                try out.appendSlice(gpa, path);
                try out.append(gpa, d);
            } else {
                try out.append(gpa, '"');
                for (path) |c| {
                    if (c == '\\' or c == '"') try out.append(gpa, '\\');
                    try out.append(gpa, c);
                }
                try out.append(gpa, '"');
            }
        },
        .posix => {
            try out.append(gpa, '\'');
            for (path) |c| {
                if (c == '\'') try out.appendSlice(gpa, "'\\''") else try out.append(gpa, c);
            }
            try out.append(gpa, '\'');
        },
        .fish => {
            try out.append(gpa, '\'');
            for (path) |c| {
                if (c == '\'' or c == '\\') try out.append(gpa, '\\');
                try out.append(gpa, c);
            }
            try out.append(gpa, '\'');
        },
    }
}

/// Whether `path` is safe unquoted. cmd splits on , ; = and PowerShell
/// treats , as an array and curly quotes as quotes, so Windows styles allow
/// fewer characters (and PowerShell no non-ASCII).
fn isPlain(path: []const u8, style: QuoteStyle) bool {
    for (path) |c| {
        const ok = std.ascii.isAlphanumeric(c) or switch (c) {
            '_', '-', '.', '/', ':' => true,
            '\\' => style != .posix and style != .fish,
            '@', '+', ',', '=' => style == .posix or style == .fish,
            0x80...0xff => style != .powershell,
            else => false,
        };
        if (!ok) return false;
    }
    return true;
}

/// Encode 8-bit RGBA pixels (rows top to bottom) as a PNG. Caller owns the
/// result.
pub fn encodePng(gpa: std.mem.Allocator, width: u32, height: u32, rgba: []const u8) ![]u8 {
    if (width == 0 or height == 0) return error.EmptyImage;
    const row_len = @as(usize, width) * 4;
    if (rgba.len != row_len * height) return error.BadPixelData;

    // IDAT: zlib stream of the scanlines, each led by filter type 0 (None).
    var z: std.Io.Writer.Allocating = try .initCapacity(gpa, 64 * 1024);
    defer z.deinit();
    {
        const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
        defer gpa.free(window);
        const c = try gpa.create(std.compress.flate.Compress);
        defer gpa.destroy(c);
        c.* = try .init(&z.writer, window, .zlib, .level_5);
        for (0..height) |y| {
            try c.writer.writeByte(0);
            try c.writer.writeAll(rgba[y * row_len ..][0..row_len]);
        }
        try c.finish();
    }

    var out: std.Io.Writer.Allocating = try .initCapacity(gpa, z.written().len + 64);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // RGBA
    ihdr[10] = 0; // deflate
    ihdr[11] = 0; // adaptive filtering
    ihdr[12] = 0; // no interlace
    try writeChunk(w, "IHDR", &ihdr);
    try writeChunk(w, "IDAT", z.written());
    try writeChunk(w, "IEND", "");
    return out.toOwnedSlice();
}

fn writeChunk(w: *std.Io.Writer, kind: *const [4]u8, data: []const u8) !void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(data.len), .big);
    try w.writeAll(&len);
    try w.writeAll(kind);
    try w.writeAll(data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    var crc_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_be, crc.final(), .big);
    try w.writeAll(&crc_be);
}

pub const Image = struct {
    width: u32,
    height: u32,
    /// 8-bit RGBA, rows top to bottom.
    rgba: []u8,
};

/// Decode a packed device-independent bitmap (a BITMAPINFOHEADER or later
/// header, then bit masks or palette, then the pixels), as the Windows
/// clipboard's CF_DIB holds it. Only uncompressed 24- and 32-bit images;
/// other formats give error.UnsupportedBitmap.
pub fn dibToRgba(gpa: std.mem.Allocator, dib: []const u8) !Image {
    if (dib.len < 40) return error.BadBitmap;
    const header_len = std.mem.readInt(u32, dib[0..4], .little);
    const raw_w = std.mem.readInt(i32, dib[4..8], .little);
    const raw_h = std.mem.readInt(i32, dib[8..12], .little);
    const bpp = std.mem.readInt(u16, dib[14..16], .little);
    const compression = std.mem.readInt(u32, dib[16..20], .little);
    const colors_used = std.mem.readInt(u32, dib[32..36], .little);
    if (header_len < 40 or header_len > dib.len) return error.BadBitmap;
    if (raw_w <= 0 or raw_h == 0 or raw_h == std.math.minInt(i32)) return error.BadBitmap;
    const width: u32 = @intCast(raw_w);
    const height: u32 = @abs(raw_h);
    const bottom_up = raw_h > 0;
    if (width > 32768 or height > 32768) return error.ImageTooLarge;

    const bi_rgb = 0;
    const bi_bitfields = 3;
    if (!((bpp == 24 and compression == bi_rgb) or
        (bpp == 32 and (compression == bi_rgb or compression == bi_bitfields))))
        return error.UnsupportedBitmap;

    // Channel masks: inside the header from 52 bytes on (V2: RGB, V3 and up
    // also alpha, at offset 40), or the 12 bytes after a plain 40-byte
    // header; BI_RGB means BGRA bytes.
    var masks = [4]u32{ 0x00ff0000, 0x0000ff00, 0x000000ff, 0xff000000 };
    var masks_end: usize = header_len;
    if (compression == bi_bitfields) {
        const embedded = header_len >= 52;
        const at: usize = if (embedded) 40 else header_len;
        const n: usize = if (header_len >= 56) 4 else 3;
        if (at + n * 4 > dib.len) return error.BadBitmap;
        for (0..n) |i| masks[i] = std.mem.readInt(u32, dib[at + i * 4 ..][0..4], .little);
        if (n == 3) masks[3] = 0;
        if (!embedded) masks_end = header_len + 12;
    }
    for (masks) |m| {
        if (m != 0 and @popCount(m) != 8) return error.UnsupportedBitmap;
    }
    const pixels_at = masks_end + @as(usize, colors_used) * 4;

    const stride = ((@as(usize, width) * bpp + 31) / 32) * 4;
    if (pixels_at > dib.len or dib.len - pixels_at < stride * height) return error.BadBitmap;
    const src = dib[pixels_at..];

    const rgba = try gpa.alloc(u8, @as(usize, width) * height * 4);
    errdefer gpa.free(rgba);
    var any_alpha = false;
    for (0..height) |y| {
        const src_row = src[(if (bottom_up) height - 1 - y else y) * stride ..];
        for (0..width) |x| {
            const o = (y * width + x) * 4;
            if (bpp == 24) {
                rgba[o] = src_row[x * 3 + 2];
                rgba[o + 1] = src_row[x * 3 + 1];
                rgba[o + 2] = src_row[x * 3];
                rgba[o + 3] = 255;
            } else {
                const px = std.mem.readInt(u32, src_row[x * 4 ..][0..4], .little);
                for (0..4) |ch| rgba[o + ch] = channel(px, masks[ch]);
                if (masks[3] == 0) rgba[o + 3] = 255;
                if (rgba[o + 3] != 0) any_alpha = true;
            }
        }
    }
    // Many programs leave the alpha byte of 32-bit BI_RGB bitmaps zero: treat
    // such an image with no alpha at all as opaque rather than invisible. An
    // explicit alpha mask (BI_BITFIELDS) is kept, even if fully transparent.
    if (bpp == 32 and compression == bi_rgb and !any_alpha) {
        var i: usize = 3;
        while (i < rgba.len) : (i += 4) rgba[i] = 255;
    }
    return .{ .width = width, .height = height, .rgba = rgba };
}

fn channel(px: u32, mask: u32) u8 {
    if (mask == 0) return 0;
    return @truncate((px & mask) >> @intCast(@ctz(mask)));
}

/// Text to paste for a clipboard that holds files or an image instead of
/// text: the files' paths, or the path of a PNG the image was saved to.
/// Null when it holds neither, or on platforms without support (only
/// Windows reads files and images from the clipboard). Caller owns it.
pub fn clipboardAsPathText(gpa: std.mem.Allocator, style: QuoteStyle) ?[]u8 {
    if (comptime builtin.os.tag != .windows) return null;
    return win.clipboardAsPathText(gpa, style) catch |err| {
        log.warn("cannot paste the clipboard's files or image: {}", .{err});
        return null;
    };
}

const win = if (builtin.os.tag == .windows) struct {
    const windows = std.os.windows;
    const HANDLE = windows.HANDLE;
    const UINT = c_uint;

    extern "user32" fn OpenClipboard(owner: ?windows.HWND) callconv(.winapi) c_int;
    extern "user32" fn CloseClipboard() callconv(.winapi) c_int;
    extern "user32" fn IsClipboardFormatAvailable(format: UINT) callconv(.winapi) c_int;
    extern "user32" fn GetClipboardData(format: UINT) callconv(.winapi) ?HANDLE;
    extern "user32" fn RegisterClipboardFormatW(name: [*:0]const u16) callconv(.winapi) UINT;
    extern "kernel32" fn GlobalLock(mem: HANDLE) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GlobalUnlock(mem: HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn GlobalSize(mem: HANDLE) callconv(.winapi) usize;
    extern "shell32" fn DragQueryFileW(drop: HANDLE, index: UINT, file: ?[*]u16, len: UINT) callconv(.winapi) UINT;

    const CF_DIB: UINT = 8;
    const CF_HDROP: UINT = 15;

    fn clipboardAsPathText(gpa: std.mem.Allocator, style: QuoteStyle) !?[]u8 {
        // Another program may hold the clipboard for a moment.
        var tries: u8 = 0;
        while (OpenClipboard(null) == 0) : (tries += 1) {
            if (tries == 5) return error.ClipboardBusy;
            pio.sleep(10 * std.time.ns_per_ms);
        }
        defer _ = CloseClipboard();

        if (IsClipboardFormatAvailable(CF_HDROP) != 0) {
            if (GetClipboardData(CF_HDROP)) |h| return try droppedFiles(gpa, h, style);
        }

        // Browsers and the Snipping Tool also put the image as PNG bytes.
        const png_format = RegisterClipboardFormatW(std.unicode.utf8ToUtf16LeStringLiteral("PNG"));
        if (png_format != 0 and IsClipboardFormatAvailable(png_format) != 0) {
            if (GetClipboardData(png_format)) |h| {
                const bytes = lockGlobal(h) orelse return error.ClipboardLockFailed;
                defer _ = GlobalUnlock(h);
                return try saveImage(gpa, bytes, style);
            }
        }
        if (IsClipboardFormatAvailable(CF_DIB) != 0) {
            if (GetClipboardData(CF_DIB)) |h| {
                const dib = lockGlobal(h) orelse return error.ClipboardLockFailed;
                defer _ = GlobalUnlock(h);
                const img = try dibToRgba(gpa, dib);
                defer gpa.free(img.rgba);
                const png = try encodePng(gpa, img.width, img.height, img.rgba);
                defer gpa.free(png);
                return try saveImage(gpa, png, style);
            }
        }
        return null;
    }

    fn lockGlobal(h: HANDLE) ?[]const u8 {
        const p = GlobalLock(h) orelse return null;
        return @as([*]const u8, @ptrCast(p))[0..GlobalSize(h)];
    }

    fn droppedFiles(gpa: std.mem.Allocator, h: HANDLE, style: QuoteStyle) !?[]u8 {
        const count = DragQueryFileW(h, 0xFFFFFFFF, null, 0);
        if (count == 0) return null;
        var paths: std.ArrayList([]u8) = .empty;
        defer {
            for (paths.items) |p| gpa.free(p);
            paths.deinit(gpa);
        }
        var buf: [32768]u16 = undefined;
        for (0..count) |i| {
            const n = DragQueryFileW(h, @intCast(i), &buf, buf.len);
            if (n == 0) continue;
            try paths.append(gpa, try std.unicode.wtf16LeToWtf8Alloc(gpa, buf[0..n]));
        }
        if (paths.items.len == 0) return null;
        const views = try gpa.alloc([]const u8, paths.items.len);
        defer gpa.free(views);
        for (paths.items, views) |p, *v| v.* = p;
        return try pathsForPaste(gpa, views, style);
    }

    /// Save PNG bytes as %TEMP%\pterm\clipboard-<ms>.png and return the
    /// path, quoted for pasting.
    fn saveImage(gpa: std.mem.Allocator, png: []const u8, style: QuoteStyle) !?[]u8 {
        if (png.len < 8 or !std.mem.eql(u8, png[0..8], "\x89PNG\r\n\x1a\n")) return error.NotPng;
        const temp = try pio.getEnvVarOwned(gpa, "TEMP");
        defer gpa.free(temp);
        const dir_path = try std.fmt.allocPrint(gpa, "{s}\\pterm", .{temp});
        defer gpa.free(dir_path);
        const cwd = std.Io.Dir.cwd();
        try cwd.createDirPath(pio.io, dir_path);
        const dir = try cwd.openDir(pio.io, dir_path, .{});
        defer dir.close(pio.io);
        var name_buf: [64]u8 = undefined;
        // Wall-clock milliseconds, so names don't repeat after a restart.
        // Created exclusively: a path already pasted (by this or another
        // window) never changes under it; a taken name gets a suffix.
        const now_ms = @divFloor(std.Io.Clock.real.now(pio.io).toNanoseconds(), std.time.ns_per_ms);
        var name: []const u8 = undefined;
        var attempt: u32 = 0;
        const file = while (true) : (attempt += 1) {
            name = if (attempt == 0)
                try std.fmt.bufPrint(&name_buf, "clipboard-{d}.png", .{now_ms})
            else
                try std.fmt.bufPrint(&name_buf, "clipboard-{d}-{d}.png", .{ now_ms, attempt });
            break dir.createFile(pio.io, name, .{ .exclusive = true }) catch |err| switch (err) {
                error.PathAlreadyExists => if (attempt < 100) continue else return err,
                else => return err,
            };
        };
        {
            defer file.close(pio.io);
            errdefer dir.deleteFile(pio.io, name) catch {};
            try file.writeStreamingAll(pio.io, png);
        }
        const full = try std.fmt.allocPrint(gpa, "{s}\\{s}", .{ dir_path, name });
        defer gpa.free(full);
        return try pathsForPaste(gpa, &.{full}, style);
    }
} else struct {};

test "pathsForPaste ends with a space" {
    const gpa = std.testing.allocator;
    const t = try pathsForPaste(gpa, &.{ "a.png", "b c.png" }, .posix);
    defer gpa.free(t);
    try std.testing.expectEqualStrings("a.png 'b c.png' ", t);
}

test "joinPaths quotes only paths that need it" {
    const gpa = std.testing.allocator;
    const w = try joinPaths(gpa, &.{ "C:\\img\\a.png", "C:\\My Files\\b (1).png" }, .windows);
    defer gpa.free(w);
    try std.testing.expectEqualStrings("C:\\img\\a.png \"C:\\My Files\\b (1).png\"", w);

    const p = try joinPaths(gpa, &.{ "/tmp/a.png", "/tmp/it's here.png", "/tmp/back\\slash" }, .posix);
    defer gpa.free(p);
    try std.testing.expectEqualStrings("/tmp/a.png '/tmp/it'\\''s here.png' '/tmp/back\\slash'", p);
}

test "PowerShell quoting keeps $ and backticks literal and doubles quotes" {
    const gpa = std.testing.allocator;
    const t = try joinPaths(gpa, &.{ "C:\\img\\$(whoami).png", "C:\\it's `x`.png", "C:\\a,b.png", "C:\\x\u{2019}y.png" }, .powershell);
    defer gpa.free(t);
    try std.testing.expectEqualStrings("'C:\\img\\$(whoami).png' 'C:\\it''s `x`.png' 'C:\\a,b.png' 'C:\\x\u{2019}\u{2019}y.png'", t);
}

test "nu quoting uses raw strings, falling back to an escaped one" {
    const gpa = std.testing.allocator;
    const t = try joinPaths(gpa, &.{ "C:\\a b\\c.png", "C:\\it's.png", "C:\\it's `x`.png" }, .nu);
    defer gpa.free(t);
    try std.testing.expectEqualStrings("'C:\\a b\\c.png' `C:\\it's.png` \"C:\\\\it's `x`.png\"", t);
}

test "paths with control characters or invalid UTF-8 are not pasted" {
    const gpa = std.testing.allocator;
    const t = try pathsForPaste(gpa, &.{
        "/tmp/\x15printf MARKER\nignored",
        "/tmp/ok.png",
        "/tmp/esc\x1b[201~.png",
        "/tmp/del\x7f.png",
        "/tmp/c1\u{9b}.png",
        "/tmp/bad\xff.png",
        "/tmp/caf\u{e9}.png",
    }, .posix);
    defer gpa.free(t);
    try std.testing.expectEqualStrings("/tmp/ok.png /tmp/caf\u{e9}.png ", t);
    try std.testing.expectError(error.NothingToPaste, pathsForPaste(gpa, &.{"/tmp/a\nb"}, .posix));
}

test "fish quoting escapes backslashes and quotes inside single quotes" {
    const gpa = std.testing.allocator;
    const t = try joinPaths(gpa, &.{ "/a b/c.png", "/it's/x\\y.png", "/plain/c.png" }, .fish);
    defer gpa.free(t);
    try std.testing.expectEqualStrings("'/a b/c.png' '/it\\'s/x\\\\y.png' /plain/c.png", t);
}

test "Windows double quotes don't leave separators bare" {
    const gpa = std.testing.allocator;
    const t = try joinPaths(gpa, &.{ "C:\\a,b.png", "C:\\a=b.png", "C:\\plain\\c.png" }, .windows);
    defer gpa.free(t);
    try std.testing.expectEqualStrings("\"C:\\a,b.png\" \"C:\\a=b.png\" C:\\plain\\c.png", t);
}

test "styleFor picks the pane's shell, or the agent default" {
    try std.testing.expectEqual(QuoteStyle.powershell, styleFor(true, "powershell", false));
    try std.testing.expectEqual(QuoteStyle.powershell, styleFor(true, "PWSH.EXE", false));
    try std.testing.expectEqual(QuoteStyle.nu, styleFor(true, "nu", false));
    try std.testing.expectEqual(QuoteStyle.posix, styleFor(true, "bash", false));
    try std.testing.expectEqual(QuoteStyle.windows, styleFor(true, "cmd", false));
    try std.testing.expectEqual(QuoteStyle.windows, styleFor(true, "powershell", true));
    try std.testing.expectEqual(QuoteStyle.posix, styleFor(false, "zsh", true));
    try std.testing.expectEqual(QuoteStyle.nu, styleFor(false, "nu", false));
    try std.testing.expectEqual(QuoteStyle.fish, styleFor(false, "fish", false));
}

test "dibToRgba keeps an explicit alpha mask, even fully transparent" {
    const gpa = std.testing.allocator;
    // BITMAPV4HEADER (108 bytes), BI_BITFIELDS with an alpha mask, 1x1.
    var dib: [108 + 4]u8 = @splat(0);
    std.mem.writeInt(u32, dib[0..4], 108, .little);
    std.mem.writeInt(i32, dib[4..8], 1, .little);
    std.mem.writeInt(i32, dib[8..12], 1, .little);
    std.mem.writeInt(u16, dib[12..14], 1, .little);
    std.mem.writeInt(u16, dib[14..16], 32, .little);
    std.mem.writeInt(u32, dib[16..20], 3, .little); // BI_BITFIELDS
    std.mem.writeInt(u32, dib[40..44], 0x00ff0000, .little);
    std.mem.writeInt(u32, dib[44..48], 0x0000ff00, .little);
    std.mem.writeInt(u32, dib[48..52], 0x000000ff, .little);
    std.mem.writeInt(u32, dib[52..56], 0xff000000, .little);
    @memcpy(dib[108..112], &[_]u8{ 10, 20, 30, 0 }); // BGRA, alpha 0
    const img = try dibToRgba(gpa, &dib);
    defer gpa.free(img.rgba);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 30, 20, 10, 0 }, img.rgba);
}

test "dibToRgba reads RGB masks inside a 52-byte header" {
    const gpa = std.testing.allocator;
    // BITMAPV2INFOHEADER: masks at 40..52, pixels right after the header.
    var dib: [52 + 4]u8 = @splat(0);
    std.mem.writeInt(u32, dib[0..4], 52, .little);
    std.mem.writeInt(i32, dib[4..8], 1, .little);
    std.mem.writeInt(i32, dib[8..12], 1, .little);
    std.mem.writeInt(u16, dib[12..14], 1, .little);
    std.mem.writeInt(u16, dib[14..16], 32, .little);
    std.mem.writeInt(u32, dib[16..20], 3, .little); // BI_BITFIELDS
    std.mem.writeInt(u32, dib[40..44], 0x00ff0000, .little);
    std.mem.writeInt(u32, dib[44..48], 0x0000ff00, .little);
    std.mem.writeInt(u32, dib[48..52], 0x000000ff, .little);
    @memcpy(dib[52..56], &[_]u8{ 10, 20, 30, 0 }); // BGRx
    const img = try dibToRgba(gpa, &dib);
    defer gpa.free(img.rgba);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 30, 20, 10, 255 }, img.rgba);
}

test "dibToRgba reads a bottom-up 24-bit bitmap" {
    const gpa = std.testing.allocator;
    // 2x2, rows padded to 8 bytes, bottom row first: blue, white / red, green.
    var dib: [40 + 16]u8 = @splat(0);
    std.mem.writeInt(u32, dib[0..4], 40, .little);
    std.mem.writeInt(i32, dib[4..8], 2, .little);
    std.mem.writeInt(i32, dib[8..12], 2, .little);
    std.mem.writeInt(u16, dib[12..14], 1, .little);
    std.mem.writeInt(u16, dib[14..16], 24, .little);
    @memcpy(dib[40..46], &[_]u8{ 255, 0, 0, 255, 255, 255 }); // bottom: blue, white (BGR)
    @memcpy(dib[48..54], &[_]u8{ 0, 0, 255, 0, 255, 0 }); // top: red, green (BGR)
    const img = try dibToRgba(gpa, &dib);
    defer gpa.free(img.rgba);
    try std.testing.expectEqual(@as(u32, 2), img.width);
    try std.testing.expectEqual(@as(u32, 2), img.height);
    try std.testing.expectEqualSlices(u8, &[_]u8{
        255, 0, 0, 255, 0, 255, 0, 255, // top: red, green
        0, 0, 255, 255, 255, 255, 255, 255, // bottom: blue, white
    }, img.rgba);
}

test "dibToRgba treats a 32-bit bitmap with no alpha as opaque" {
    const gpa = std.testing.allocator;
    var dib: [40 + 4]u8 = @splat(0);
    std.mem.writeInt(u32, dib[0..4], 40, .little);
    std.mem.writeInt(i32, dib[4..8], 1, .little);
    std.mem.writeInt(i32, dib[8..12], -1, .little); // top-down
    std.mem.writeInt(u16, dib[12..14], 1, .little);
    std.mem.writeInt(u16, dib[14..16], 32, .little);
    @memcpy(dib[40..44], &[_]u8{ 10, 20, 30, 0 }); // BGRA
    const img = try dibToRgba(gpa, &dib);
    defer gpa.free(img.rgba);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 30, 20, 10, 255 }, img.rgba);
}

test "dibToRgba rejects truncated and unsupported bitmaps" {
    const gpa = std.testing.allocator;
    var dib: [40]u8 = @splat(0);
    std.mem.writeInt(u32, dib[0..4], 40, .little);
    std.mem.writeInt(i32, dib[4..8], 4, .little);
    std.mem.writeInt(i32, dib[8..12], 4, .little);
    std.mem.writeInt(u16, dib[14..16], 24, .little);
    try std.testing.expectError(error.BadBitmap, dibToRgba(gpa, &dib));
    std.mem.writeInt(u16, dib[14..16], 8, .little);
    try std.testing.expectError(error.UnsupportedBitmap, dibToRgba(gpa, &dib));
}

test "encodePng writes a PNG whose pixels decompress back" {
    const gpa = std.testing.allocator;
    const rgba = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24 };
    const png = try encodePng(gpa, 3, 2, &rgba);
    defer gpa.free(png);
    try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", png[0..8]);

    // Walk the chunks, checking each CRC, and collect IDAT.
    var at: usize = 8;
    var idat: []const u8 = "";
    var kinds: [3][4]u8 = undefined;
    var n: usize = 0;
    while (at < png.len) : (n += 1) {
        const len = std.mem.readInt(u32, png[at..][0..4], .big);
        const kind = png[at + 4 ..][0..4];
        const data = png[at + 8 ..][0..len];
        var crc = std.hash.Crc32.init();
        crc.update(kind);
        crc.update(data);
        try std.testing.expectEqual(crc.final(), std.mem.readInt(u32, png[at + 8 + len ..][0..4], .big));
        kinds[n] = kind.*;
        if (std.mem.eql(u8, kind, "IDAT")) idat = data;
        at += 12 + len;
    }
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqualStrings("IHDR", &kinds[0]);
    try std.testing.expectEqualStrings("IDAT", &kinds[1]);
    try std.testing.expectEqualStrings("IEND", &kinds[2]);

    var in: std.Io.Reader = .fixed(idat);
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    var d: std.compress.flate.Decompress = .init(&in, .zlib, window);
    const raw = try d.reader.allocRemaining(gpa, .unlimited);
    defer gpa.free(raw);
    const top: [12]u8 = rgba[0..12].*;
    const bottom: [12]u8 = rgba[12..24].*;
    try std.testing.expectEqualSlices(u8, &([_]u8{0} ++ top ++ [_]u8{0} ++ bottom), raw);
}

test "saving images in the same millisecond keeps each file" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const rgba = [_]u8{ 1, 2, 3, 255 };
    const png = try encodePng(gpa, 1, 1, &rgba);
    defer gpa.free(png);
    var names: [3][]u8 = undefined;
    // Pasted paths may be quoted (CI's TEMP has a ~ in it) and end with a
    // space: strip both to get the file name back.
    for (&names) |*n| n.* = (try win.saveImage(gpa, png, .windows)).?;
    defer for (names) |n| {
        const path = std.mem.trim(u8, n, "\" ");
        std.Io.Dir.cwd().deleteFile(pio.io, path) catch {};
        gpa.free(n);
    };
    try std.testing.expect(!std.mem.eql(u8, names[0], names[1]));
    try std.testing.expect(!std.mem.eql(u8, names[1], names[2]));
    try std.testing.expect(!std.mem.eql(u8, names[0], names[2]));
    for (names) |n| {
        const path = std.mem.trim(u8, n, "\" ");
        const data = try std.Io.Dir.cwd().readFileAlloc(pio.io, path, gpa, .limited(1 << 16));
        defer gpa.free(data);
        try std.testing.expectEqualSlices(u8, png, data);
    }
}
