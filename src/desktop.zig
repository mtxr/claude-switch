//! desktop.zig — Claude Desktop: quit, launch, swap, session read via SQLite C FFI

const std = @import("std");
const crypto = @import("crypto.zig");
const display = @import("display.zig");
const keychain = @import("keychain.zig");
const paths = @import("paths.zig");
const platform = @import("platform.zig");

const sqlite = if (platform.supports_desktop) @import("sqlite.zig") else struct {};

const KEYCHAIN_DESKTOP = "Claude Safe Storage";
const OWNER_FILE = ".csw-profile";

pub fn isRunning(gpa: std.mem.Allocator, io: std.Io) bool {
    if (comptime !platform.supports_desktop) return false;
    const result = std.process.run(gpa, io, .{
        .argv = &.{ "pgrep", "-x", "Claude" },
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(1024),
    }) catch return false;
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    return switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
}

const QuitStep = enum { ask, terminate, kill };

const POLL_INTERVAL_MS = 250;
const QUIT_STEPS = [_]struct { step: QuitStep, wait_ms: u64 }{
    .{ .step = .ask, .wait_ms = 5000 },
    .{ .step = .terminate, .wait_ms = 2000 },
    .{ .step = .kill, .wait_ms = 2000 },
};

const SystemProcess = struct {
    gpa: std.mem.Allocator,
    io: std.Io,

    fn running(self: SystemProcess) bool {
        return isRunning(self.gpa, self.io);
    }

    fn send(self: SystemProcess, step: QuitStep) void {
        const argv: []const []const u8 = switch (step) {
            .ask => &.{ "osascript", "-e", "tell application \"Claude\" to quit" },
            .terminate => &.{ "pkill", "-TERM", "-x", "Claude" },
            .kill => &.{ "pkill", "-9", "-x", "Claude" },
        };
        const result = std.process.run(self.gpa, self.io, .{
            .argv = argv,
            .stdout_limit = .limited(1024),
            .stderr_limit = .limited(1024),
        }) catch return;
        self.gpa.free(result.stdout);
        self.gpa.free(result.stderr);
    }

    fn pause(self: SystemProcess, ms: u64) void {
        std.Io.sleep(self.io, .{ .nanoseconds = ms * std.time.ns_per_ms }, .real) catch {};
    }
};

fn quitWith(process: anytype) error{StillRunning}!void {
    for (QUIT_STEPS) |entry| {
        process.send(entry.step);
        var waited: u64 = 0;
        while (waited < entry.wait_ms) : (waited += POLL_INTERVAL_MS) {
            if (!process.running()) return;
            process.pause(POLL_INTERVAL_MS);
        }
    }
    if (process.running()) return error.StillRunning;
}

pub fn quit(gpa: std.mem.Allocator, io: std.Io) void {
    if (comptime !platform.supports_desktop) return;
    if (!isRunning(gpa, io)) return;
    display.info("Quitting Claude Desktop...");
    quitWith(SystemProcess{ .gpa = gpa, .io = io }) catch
        display.warnErr("Claude Desktop is still running; close it manually before continuing");
}

/// Quits Claude Desktop before its data directory is moved. Unlike `quit`,
/// fails instead of carrying on while Desktop still has the directory open.
pub fn quitForSwap(gpa: std.mem.Allocator, io: std.Io) error{DesktopStillRunning}!void {
    quit(gpa, io);
    if (isRunning(gpa, io)) {
        display.err("Claude Desktop is still running; nothing was moved. Quit it and try again.");
        return error.DesktopStillRunning;
    }
}

pub fn launch(gpa: std.mem.Allocator, io: std.Io) void {
    if (comptime !platform.supports_desktop) return;
    display.info("Reopening Claude Desktop...");
    const result = std.process.run(gpa, io, .{
        .argv = &.{ "open", "-a", "Claude" },
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(1024),
    }) catch return;
    gpa.free(result.stdout);
    gpa.free(result.stderr);
}

const USER_DATA_DIR_FLAG = "--user-data-dir=";

pub fn userDataDirArg(gpa: std.mem.Allocator, dir: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{s}{s}", .{ USER_DATA_DIR_FLAG, dir });
}

/// Regex matching a full command line that ends in `--user-data-dir=<dir>` or
/// continues with another argument, so `Claude.work` never matches `Claude.work2`.
pub fn userDataDirPattern(gpa: std.mem.Allocator, dir: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, USER_DATA_DIR_FLAG);
    for (dir) |ch| {
        if (std.mem.indexOfScalar(u8, "\\.^$*+?()[]{}|", ch) != null) try out.append(gpa, '\\');
        try out.append(gpa, ch);
    }
    try out.appendSlice(gpa, "( |$)");
    return out.toOwnedSlice(gpa);
}

/// Data dir for an isolated Desktop of `name`, created when missing. The
/// profile that owns the main Desktop is refused: its data is the main dir.
/// Caller frees.
pub fn prepareIsolatedIn(gpa: std.mem.Allocator, base: []const u8, name: []const u8) ![]const u8 {
    if (try ownerIn(gpa, base)) |owner| {
        defer gpa.free(owner);
        if (std.mem.eql(u8, owner, name)) return error.ProfileOwnsMainDesktop;
    }
    const dir = try paths.desktopProfileDirIn(gpa, base, name);
    errdefer gpa.free(dir);
    try mkdirAllC(gpa, dir);
    return dir;
}

pub fn isolatedRunning(gpa: std.mem.Allocator, io: std.Io, dir: []const u8) bool {
    if (comptime !platform.supports_desktop) return false;
    const pattern = userDataDirPattern(gpa, dir) catch return false;
    defer gpa.free(pattern);
    const result = std.process.run(gpa, io, .{
        .argv = &.{ "pgrep", "-f", "--", pattern },
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(1024),
    }) catch return false;
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    return switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
}

pub fn launchIsolated(gpa: std.mem.Allocator, io: std.Io, dir: []const u8) !void {
    if (comptime !platform.supports_desktop) return error.UnsupportedPlatform;
    const arg = try userDataDirArg(gpa, dir);
    defer gpa.free(arg);
    const result = std.process.run(gpa, io, .{
        .argv = &.{ "open", "-n", "-a", "Claude", "--args", arg },
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(1024),
    }) catch return error.LaunchFailed;
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) return error.LaunchFailed,
        else => return error.LaunchFailed,
    }
}

/// Profile that owns the main Desktop data dir. The marker lives inside the
/// dir, so it travels with it when the dir is renamed. Caller frees.
pub fn ownerIn(gpa: std.mem.Allocator, base: []const u8) !?[]const u8 {
    const marker = try ownerFileIn(gpa, base);
    defer gpa.free(marker);
    const marker_z = try gpa.dupeSentinel(u8, marker, 0);
    defer gpa.free(marker_z);

    const fd = std.c.open(marker_z, .{ .ACCMODE = .RDONLY });
    if (fd < 0) return null;
    defer _ = std.c.close(fd);
    var buf: [256]u8 = undefined;
    const n = std.c.read(fd, &buf, buf.len);
    if (n <= 0) return null;
    const name = std.mem.trim(u8, buf[0..@intCast(n)], " \t\r\n");
    if (name.len == 0) return null;
    return @as(?[]const u8, try gpa.dupe(u8, name));
}

pub fn writeOwnerIn(gpa: std.mem.Allocator, base: []const u8, name: []const u8) void {
    const marker = ownerFileIn(gpa, base) catch return;
    defer gpa.free(marker);
    const marker_z = gpa.dupeSentinel(u8, marker, 0) catch return;
    defer gpa.free(marker_z);
    const fd = std.c.open(marker_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    if (fd < 0) return;
    defer _ = std.c.close(fd);
    _ = std.c.write(fd, name.ptr, name.len);
}

pub fn clearOwnerIn(gpa: std.mem.Allocator, base: []const u8) void {
    const marker = ownerFileIn(gpa, base) catch return;
    defer gpa.free(marker);
    deletePathC(gpa, marker);
}

/// Records `name` as owner of an existing, unclaimed Desktop data dir. Returns
/// true when the marker was written. Never quits or moves anything.
pub fn adoptOwnerIn(gpa: std.mem.Allocator, base: []const u8, name: []const u8) !bool {
    const dd = try paths.desktopDirIn(gpa, base);
    defer gpa.free(dd);
    if (isSymlink(gpa, dd) or !pathExists(gpa, dd)) return false;
    const owner = try ownerIn(gpa, base);
    defer if (owner) |o| gpa.free(o);
    if (owner != null) return false;
    writeOwnerIn(gpa, base, name);
    return true;
}

fn ownerFileIn(gpa: std.mem.Allocator, base: []const u8) ![]const u8 {
    const dd = try paths.desktopDirIn(gpa, base);
    defer gpa.free(dd);
    return std.fs.path.join(gpa, &.{ dd, OWNER_FILE });
}

pub fn hasData(gpa: std.mem.Allocator, name: []const u8) bool {
    if (comptime !platform.supports_desktop) return false;
    const h = paths.home(gpa) catch return false;
    defer gpa.free(h);
    return hasDataIn(gpa, h, name);
}

pub fn swap(gpa: std.mem.Allocator, current_name: ?[]const u8, to_name: []const u8) !void {
    if (comptime !platform.supports_desktop) return;
    const h = try paths.home(gpa);
    defer gpa.free(h);
    return swapIn(gpa, h, current_name, to_name);
}

pub fn getSessionKey(gpa: std.mem.Allocator, io: std.Io) ![]const u8 {
    if (comptime !platform.supports_desktop) {
        platform.notSupported("Claude Desktop session access");
        return error.UnsupportedPlatform;
    }
    const raw_key = keychain.get(gpa, io, KEYCHAIN_DESKTOP) catch {
        display.err("Claude Safe Storage not found in Keychain. Is Claude Desktop installed?");
        return error.KeychainNotFound;
    };
    defer gpa.free(raw_key);
    const h = try paths.home(gpa);
    defer gpa.free(h);
    return getSessionKeyWithKeyIn(gpa, h, raw_key);
}

pub fn hasDataIn(gpa: std.mem.Allocator, base: []const u8, name: []const u8) bool {
    const d = paths.desktopProfileDirIn(gpa, base, name) catch return false;
    defer gpa.free(d);
    const d_z = gpa.dupeSentinel(u8, d, 0) catch return false;
    defer gpa.free(d_z);
    const dir_handle = std.c.opendir(d_z) orelse return false;
    defer _ = std.c.closedir(dir_handle);
    var found = false;
    while (std.c.readdir(dir_handle)) |entry| {
        const full = entry.*.name;
        const end = std.mem.indexOfScalar(u8, &full, 0) orelse full.len;
        const n = full[0..end];
        const ignored = std.mem.eql(u8, n, ".") or std.mem.eql(u8, n, "..") or std.mem.eql(u8, n, OWNER_FILE);
        if (!ignored) {
            found = true;
            break;
        }
    }
    return found;
}

pub fn migrateIn(gpa: std.mem.Allocator, base: []const u8) !void {
    const dd = try paths.desktopDirIn(gpa, base);
    defer gpa.free(dd);
    if (!isSymlink(gpa, dd)) return;

    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real_len = readLinkC(gpa, dd, &link_buf) catch return;
    const real = link_buf[0..real_len];

    deletePathC(gpa, dd);

    const real_exists = pathExists(gpa, real);
    const dd_exists = pathExists(gpa, dd);
    if (real_exists and !dd_exists) try renameC(gpa, real, dd);
}

pub fn swapIn(gpa: std.mem.Allocator, base: []const u8, current_name: ?[]const u8, to_name: []const u8) !void {
    const owner = try ownerIn(gpa, base);
    defer if (owner) |o| gpa.free(o);
    if (owner) |o| {
        if (std.mem.eql(u8, o, to_name)) return;
    }
    const from_name = owner orelse current_name;

    const dd = try paths.desktopDirIn(gpa, base);
    defer gpa.free(dd);
    const d_to = try paths.desktopProfileDirIn(gpa, base, to_name);
    defer gpa.free(d_to);

    if (isSymlink(gpa, dd)) {
        deletePathC(gpa, dd);
    } else if (pathExists(gpa, dd)) {
        if (from_name) |cur| {
            const d_from = try paths.desktopProfileDirIn(gpa, base, cur);
            defer gpa.free(d_from);
            if (pathExists(gpa, d_from)) deleteDirC(gpa, d_from);
            try renameC(gpa, dd, d_from);
        }
    }

    if (pathExists(gpa, d_to)) {
        try renameC(gpa, d_to, dd);
    } else {
        try mkdirAllC(gpa, dd);
    }
    writeOwnerIn(gpa, base, to_name);
}

pub fn getSessionKeyWithKeyIn(gpa: std.mem.Allocator, base: []const u8, raw_key: []const u8) ![]const u8 {
    if (comptime !platform.supports_desktop) return error.UnsupportedPlatform;
    const desktop_dir = try paths.desktopDirIn(gpa, base);
    defer gpa.free(desktop_dir);
    const cookies_path = try std.fs.path.join(gpa, &.{ desktop_dir, "Cookies" });
    defer gpa.free(cookies_path);

    if (!pathExists(gpa, cookies_path)) {
        display.err("Cookies DB not found");
        return error.CookiesDbNotFound;
    }

    const key = crypto.deriveKey(raw_key);

    const db_path_z = try gpa.dupeSentinel(u8, cookies_path, 0);
    defer gpa.free(db_path_z);

    var db: ?*sqlite.sqlite3 = null;
    if (sqlite.sqlite3_open_v2(db_path_z, &db, sqlite.SQLITE_OPEN_READONLY | sqlite.SQLITE_OPEN_NOMUTEX, null) != sqlite.SQLITE_OK) {
        return error.SqliteOpenFailed;
    }
    defer _ = sqlite.sqlite3_close(db);

    var stmt: ?*sqlite.sqlite3_stmt = null;
    const query = "SELECT encrypted_value FROM cookies WHERE name='sessionKey'";
    if (sqlite.sqlite3_prepare_v2(db, query, -1, &stmt, null) != sqlite.SQLITE_OK) return error.SqlitePrepFailed;
    defer _ = sqlite.sqlite3_finalize(stmt);

    if (sqlite.sqlite3_step(stmt) != sqlite.SQLITE_ROW) {
        display.err("Claude Desktop: sessionKey cookie not found");
        return error.SessionKeyNotFound;
    }

    const blob_ptr = sqlite.sqlite3_column_blob(stmt, 0);
    const blob_len: usize = @intCast(sqlite.sqlite3_column_bytes(stmt, 0));
    const encrypted = @as([*]const u8, @ptrCast(blob_ptr))[0..blob_len];

    const decrypted = try crypto.decryptV10(gpa, encrypted, key);
    defer gpa.free(decrypted);

    const idx = std.mem.indexOf(u8, decrypted, "sk-ant") orelse {
        display.err("Claude Desktop: token not found in cookie");
        return error.TokenNotFound;
    };
    return gpa.dupe(u8, decrypted[idx..]);
}

pub fn pathExists(gpa: std.mem.Allocator, path: []const u8) bool {
    const path_z = gpa.dupeSentinel(u8, path, 0) catch return false;
    defer gpa.free(path_z);
    return std.c.access(path_z, 0) == 0;
}

pub fn isSymlink(gpa: std.mem.Allocator, path: []const u8) bool {
    const path_z = gpa.dupeSentinel(u8, path, 0) catch return false;
    defer gpa.free(path_z);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    return std.c.readlink(path_z, &buf, buf.len) >= 0;
}

pub fn readLinkC(gpa: std.mem.Allocator, path: []const u8, buf: []u8) !usize {
    const path_z = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(path_z);
    const n = std.c.readlink(path_z, buf.ptr, buf.len);
    if (n < 0) return error.NotASymlink;
    return @intCast(n);
}

pub fn deletePathC(gpa: std.mem.Allocator, path: []const u8) void {
    const path_z = gpa.dupeSentinel(u8, path, 0) catch return;
    defer gpa.free(path_z);
    _ = std.c.unlink(path_z);
}

pub fn deleteDirC(gpa: std.mem.Allocator, path: []const u8) void {
    const path_z = gpa.dupeSentinel(u8, path, 0) catch return;
    defer gpa.free(path_z);
    _ = std.c.rmdir(path_z);
}

pub fn renameC(gpa: std.mem.Allocator, old: []const u8, new: []const u8) !void {
    const old_z = try gpa.dupeSentinel(u8, old, 0);
    defer gpa.free(old_z);
    const new_z = try gpa.dupeSentinel(u8, new, 0);
    defer gpa.free(new_z);
    if (std.c.rename(old_z, new_z) != 0) return error.RenameFailed;
}

pub fn mkdirAllC(gpa: std.mem.Allocator, abs_path: []const u8) !void {
    var i: usize = 1;
    while (i <= abs_path.len) : (i += 1) {
        if (i < abs_path.len and abs_path[i] != '/') continue;
        const segment = abs_path[0..i];
        const seg_z = try gpa.dupeSentinel(u8, segment, 0);
        defer gpa.free(seg_z);
        _ = std.c.mkdir(seg_z, 0o755);
    }
}

pub fn hasSessionKeyCookie(gpa: std.mem.Allocator, base: []const u8) bool {
    if (comptime !platform.supports_desktop) return false;
    const desktop_dir = paths.desktopDirIn(gpa, base) catch return false;
    defer gpa.free(desktop_dir);
    const cookies_path = std.fs.path.join(gpa, &.{ desktop_dir, "Cookies" }) catch return false;
    defer gpa.free(cookies_path);

    if (!pathExists(gpa, cookies_path)) return false;

    const db_path_z = gpa.dupeSentinel(u8, cookies_path, 0) catch return false;
    defer gpa.free(db_path_z);

    var db: ?*sqlite.sqlite3 = null;
    if (sqlite.sqlite3_open_v2(db_path_z, &db, sqlite.SQLITE_OPEN_READONLY | sqlite.SQLITE_OPEN_NOMUTEX, null) != sqlite.SQLITE_OK) return false;
    defer _ = sqlite.sqlite3_close(db);

    var stmt: ?*sqlite.sqlite3_stmt = null;
    if (sqlite.sqlite3_prepare_v2(db, "SELECT 1 FROM cookies WHERE name='sessionKey' LIMIT 1", -1, &stmt, null) != sqlite.SQLITE_OK) return false;
    defer _ = sqlite.sqlite3_finalize(stmt);

    return sqlite.sqlite3_step(stmt) == sqlite.SQLITE_ROW;
}

test "hasData is false when dir does not exist" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var base_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.Options.debug_io, &base_buf);
    const base = try alloc.dupe(u8, base_buf[0..base_len]);
    defer alloc.free(base);
    try std.testing.expect(!hasDataIn(alloc, base, "work"));
}

test "hasData is true when dir has files" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var base_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.Options.debug_io, &base_buf);
    const base = try alloc.dupe(u8, base_buf[0..base_len]);
    defer alloc.free(base);

    const dir_path = try paths.desktopProfileDirIn(alloc, base, "work");
    defer alloc.free(dir_path);
    try mkdirAllC(alloc, dir_path);

    const file_path = try std.fs.path.join(alloc, &.{ dir_path, "somefile" });
    defer alloc.free(file_path);
    const fp_z = try alloc.dupeSentinel(u8, file_path, 0);
    defer alloc.free(fp_z);
    const fd = std.c.open(fp_z, .{ .ACCMODE = .WRONLY, .CREAT = true }, @as(std.c.mode_t, 0o644));
    if (fd >= 0) _ = std.c.close(fd);

    try std.testing.expect(hasDataIn(alloc, base, "work"));
}

test "swap moves dirs correctly" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var base_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.Options.debug_io, &base_buf);
    const base = try alloc.dupe(u8, base_buf[0..base_len]);
    defer alloc.free(base);

    const dd = try paths.desktopDirIn(alloc, base);
    defer alloc.free(dd);
    const d_personal = try paths.desktopProfileDirIn(alloc, base, "personal");
    defer alloc.free(d_personal);
    const d_work = try paths.desktopProfileDirIn(alloc, base, "work");
    defer alloc.free(d_work);

    try mkdirAllC(alloc, dd);
    const marker_path = try std.fs.path.join(alloc, &.{ dd, "marker" });
    defer alloc.free(marker_path);
    const mp_z = try alloc.dupeSentinel(u8, marker_path, 0);
    defer alloc.free(mp_z);
    const fd = std.c.open(mp_z, .{ .ACCMODE = .WRONLY, .CREAT = true }, @as(std.c.mode_t, 0o644));
    if (fd >= 0) _ = std.c.close(fd);

    try mkdirAllC(alloc, d_personal);
    const pfile_path = try std.fs.path.join(alloc, &.{ d_personal, "pfile" });
    defer alloc.free(pfile_path);
    const pp_z = try alloc.dupeSentinel(u8, pfile_path, 0);
    defer alloc.free(pp_z);
    const fd2 = std.c.open(pp_z, .{ .ACCMODE = .WRONLY, .CREAT = true }, @as(std.c.mode_t, 0o644));
    if (fd2 >= 0) _ = std.c.close(fd2);

    try swapIn(alloc, base, "work", "personal");

    const dd_pfile = try std.fs.path.join(alloc, &.{ dd, "pfile" });
    defer alloc.free(dd_pfile);
    try std.testing.expect(pathExists(alloc, dd_pfile));

    const work_marker = try std.fs.path.join(alloc, &.{ d_work, "marker" });
    defer alloc.free(work_marker);
    try std.testing.expect(pathExists(alloc, work_marker));
}

fn tmpBase(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]const u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.Options.debug_io, &buf);
    return alloc.dupe(u8, buf[0..len]);
}

test "swap records the owner and moves the right dir back" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmpBase(alloc, &tmp);
    defer alloc.free(base);

    try std.testing.expect((try ownerIn(alloc, base)) == null);

    try swapIn(alloc, base, null, "personal");
    const first = (try ownerIn(alloc, base)).?;
    defer alloc.free(first);
    try std.testing.expectEqualStrings("personal", first);

    try swapIn(alloc, base, "ignored", "work");
    const second = (try ownerIn(alloc, base)).?;
    defer alloc.free(second);
    try std.testing.expectEqualStrings("work", second);

    try std.testing.expect(!hasDataIn(alloc, base, "personal"));
    const d_personal = try paths.desktopProfileDirIn(alloc, base, "personal");
    defer alloc.free(d_personal);
    const stored_marker = try std.fs.path.join(alloc, &.{ d_personal, OWNER_FILE });
    defer alloc.free(stored_marker);
    try std.testing.expect(pathExists(alloc, stored_marker));

    try swapIn(alloc, base, "work", "work");
    const unchanged = (try ownerIn(alloc, base)).?;
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings("work", unchanged);
}

test "adoptOwnerIn claims only an existing unclaimed dir" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmpBase(alloc, &tmp);
    defer alloc.free(base);

    try std.testing.expect(!try adoptOwnerIn(alloc, base, "work"));

    const dd = try paths.desktopDirIn(alloc, base);
    defer alloc.free(dd);
    try mkdirAllC(alloc, dd);
    try std.testing.expect(try adoptOwnerIn(alloc, base, "work"));
    try std.testing.expect(!try adoptOwnerIn(alloc, base, "other"));

    const owner = (try ownerIn(alloc, base)).?;
    defer alloc.free(owner);
    try std.testing.expectEqualStrings("work", owner);

    clearOwnerIn(alloc, base);
    try std.testing.expect((try ownerIn(alloc, base)) == null);
}

test "getSessionKey decrypts cookie" {
    if (comptime !platform.supports_desktop) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var base_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.Options.debug_io, &base_buf);
    const base = try alloc.dupe(u8, base_buf[0..base_len]);
    defer alloc.free(base);

    const raw_key = "test_storage_key";
    const token = "sk-ant-sid01-test-token-abc123";
    try makeCookiesDb(alloc, base, raw_key, token);

    const result = try getSessionKeyWithKeyIn(alloc, base, raw_key);
    defer alloc.free(result);
    try std.testing.expectEqualStrings(token, result);
}

test "getSessionKey finds sk-ant amid noise" {
    if (comptime !platform.supports_desktop) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var base_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.Options.debug_io, &base_buf);
    const base = try alloc.dupe(u8, base_buf[0..base_len]);
    defer alloc.free(base);

    try makeCookiesDb(alloc, base, "key", "\x00\x01noise\x00sk-ant-sid01-real-token");
    const result = try getSessionKeyWithKeyIn(alloc, base, "key");
    defer alloc.free(result);
    try std.testing.expectEqualStrings("sk-ant-sid01-real-token", result);
}

test "getSessionKey fails when DB does not exist" {
    if (comptime !platform.supports_desktop) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var base_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.Options.debug_io, &base_buf);
    const base = try alloc.dupe(u8, base_buf[0..base_len]);
    defer alloc.free(base);
    try std.testing.expectError(error.CookiesDbNotFound, getSessionKeyWithKeyIn(alloc, base, "key"));
}

const FakeProcess = struct {
    exits_after: ?QuitStep,
    sent: [3]?QuitStep = .{ null, null, null },
    sent_count: usize = 0,
    pauses: u64 = 0,
    gone: bool = false,

    fn running(self: *FakeProcess) bool {
        return !self.gone;
    }

    fn send(self: *FakeProcess, step: QuitStep) void {
        self.sent[self.sent_count] = step;
        self.sent_count += 1;
        if (self.exits_after) |exit_step| {
            if (exit_step == step) self.gone = true;
        }
    }

    fn pause(self: *FakeProcess, ms: u64) void {
        self.pauses += ms;
    }
};

test "quitWith stops after a polite ask when the app exits" {
    var fake = FakeProcess{ .exits_after = .ask };
    try quitWith(&fake);
    try std.testing.expectEqual(@as(usize, 1), fake.sent_count);
    try std.testing.expectEqual(QuitStep.ask, fake.sent[0].?);
}

test "quitWith escalates to terminate then kill" {
    var terminated = FakeProcess{ .exits_after = .terminate };
    try quitWith(&terminated);
    try std.testing.expectEqual(@as(usize, 2), terminated.sent_count);
    try std.testing.expectEqual(QuitStep.terminate, terminated.sent[1].?);
    try std.testing.expectEqual(@as(u64, 5000), terminated.pauses);

    var killed = FakeProcess{ .exits_after = .kill };
    try quitWith(&killed);
    try std.testing.expectEqual(@as(usize, 3), killed.sent_count);
    try std.testing.expectEqual(QuitStep.kill, killed.sent[2].?);
    try std.testing.expectEqual(@as(u64, 7000), killed.pauses);
}

test "quitWith fails when the app never exits" {
    var fake = FakeProcess{ .exits_after = null };
    try std.testing.expectError(error.StillRunning, quitWith(&fake));
    try std.testing.expectEqual(@as(usize, 3), fake.sent_count);
    try std.testing.expectEqual(@as(u64, 9000), fake.pauses);
}

test "userDataDirArg joins the flag and the dir" {
    const alloc = std.testing.allocator;
    const arg = try userDataDirArg(alloc, "/Users/ada/Library/Application Support/Claude.work");
    defer alloc.free(arg);
    try std.testing.expectEqualStrings("--user-data-dir=/Users/ada/Library/Application Support/Claude.work", arg);
}

test "userDataDirPattern escapes regex characters and anchors the dir" {
    const alloc = std.testing.allocator;
    const pattern = try userDataDirPattern(alloc, "/a/Claude.work+1");
    defer alloc.free(pattern);
    try std.testing.expectEqualStrings("--user-data-dir=/a/Claude\\.work\\+1( |$)", pattern);
}

test "prepareIsolatedIn creates the profile dir and refuses the main owner" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmpBase(alloc, &tmp);
    defer alloc.free(base);

    const dir = try prepareIsolatedIn(alloc, base, "work");
    defer alloc.free(dir);
    try std.testing.expect(pathExists(alloc, dir));
    try std.testing.expect(std.mem.endsWith(u8, dir, "Claude.work"));

    const main_dir = try paths.desktopDirIn(alloc, base);
    defer alloc.free(main_dir);
    try mkdirAllC(alloc, main_dir);
    writeOwnerIn(alloc, base, "personal");
    try std.testing.expectError(error.ProfileOwnsMainDesktop, prepareIsolatedIn(alloc, base, "personal"));
    const other = try prepareIsolatedIn(alloc, base, "oss");
    defer alloc.free(other);
    try std.testing.expect(pathExists(alloc, other));
}

test "Desktop operations are inert without support" {
    if (platform.supports_desktop) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tio = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer tio.deinit();
    const io = tio.io();
    try std.testing.expect(!isRunning(alloc, io));
    quit(alloc, io);
    launch(alloc, io);
    try std.testing.expect(!isolatedRunning(alloc, io, "/nonexistent"));
    try std.testing.expectError(error.UnsupportedPlatform, launchIsolated(alloc, io, "/nonexistent"));
    try std.testing.expect(!hasData(alloc, "work"));
    try swap(alloc, null, "work");
    try std.testing.expect(!hasSessionKeyCookie(alloc, "/nonexistent"));
    try std.testing.expectError(error.UnsupportedPlatform, getSessionKey(alloc, io));
    try std.testing.expectError(error.UnsupportedPlatform, getSessionKeyWithKeyIn(alloc, "/nonexistent", "k"));
}

fn makeCookiesDb(alloc: std.mem.Allocator, base: []const u8, raw_key: []const u8, token: []const u8) !void {
    const claude_dir = try paths.desktopDirIn(alloc, base);
    defer alloc.free(claude_dir);
    try mkdirAllC(alloc, claude_dir);

    const db_path = try std.fs.path.join(alloc, &.{ claude_dir, "Cookies" });
    defer alloc.free(db_path);

    const key = crypto.deriveKey(raw_key);
    const encrypted = try crypto.encryptV10(alloc, token, key);
    defer alloc.free(encrypted);

    const db_path_z = try alloc.dupeSentinel(u8, db_path, 0);
    defer alloc.free(db_path_z);

    var db: ?*sqlite.sqlite3 = null;
    if (sqlite.sqlite3_open(db_path_z, &db) != sqlite.SQLITE_OK) return error.SqliteOpenFailed;
    defer _ = sqlite.sqlite3_close(db);

    if (sqlite.sqlite3_exec(db, "CREATE TABLE cookies (name TEXT, encrypted_value BLOB)", null, null, null) != sqlite.SQLITE_OK)
        return error.SqliteExecFailed;

    var stmt: ?*sqlite.sqlite3_stmt = null;
    if (sqlite.sqlite3_prepare_v2(db, "INSERT INTO cookies (name, encrypted_value) VALUES ('sessionKey', ?)", -1, &stmt, null) != sqlite.SQLITE_OK)
        return error.SqlitePrepFailed;
    defer _ = sqlite.sqlite3_finalize(stmt);

    if (sqlite.sqlite3_bind_blob(stmt, 1, encrypted.ptr, @intCast(encrypted.len), sqlite.SQLITE_STATIC) != sqlite.SQLITE_OK)
        return error.SqliteBindFailed;
    if (sqlite.sqlite3_step(stmt) != sqlite.SQLITE_DONE) return error.SqliteStepFailed;
}
