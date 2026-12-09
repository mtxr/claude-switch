//! vars.zig — environment variables saved per profile (`~/.claude.<name>/csw.env`)
//!
//! Every way csw starts or exports a profile applies them: `csw run`, `csw login`,
//! `csw env` and the shell hook. The hook also takes back what it exported when
//! the shell leaves the profile, the way direnv does.

const std = @import("std");
const bind = @import("bind.zig");
const desktop = @import("desktop.zig");
const display = @import("display.zig");
const paths = @import("paths.zig");
const run = @import("run.zig");
const testutil = @import("testutil.zig");

const c = @import("c");

pub const VARS_FILE = "csw.env";
/// Names of the variables the hook exported, joined by ':'.
pub const OWNED_VAR = "__CSW_VARS";
pub const MAX_KEY_LEN = 128;
const MAX_FILE_BYTES = 64 * 1024;
const FILE_HEADER = "# Environment variables csw applies to every session of this profile. Edit with: csw var\n";

pub const Entry = struct {
    key: []const u8,
    value: []const u8,
};

/// The parsed variables of one profile. Entries point into `content`.
pub const Vars = struct {
    content: []u8,
    entries: []Entry,

    pub const empty: Vars = .{ .content = &.{}, .entries = &.{} };

    pub fn deinit(self: Vars, gpa: std.mem.Allocator) void {
        gpa.free(self.entries);
        gpa.free(self.content);
    }

    pub fn get(self: Vars, key: []const u8) ?[]const u8 {
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry.key, key)) return entry.value;
        }
        return null;
    }
};

pub const Action = enum { set, unset, list };

pub fn parseAction(word: []const u8) ?Action {
    return std.meta.stringToEnum(Action, word);
}

// ── Validation ───────────────────────────────────────────────────────────────

/// A portable shell variable name: `[A-Za-z_][A-Za-z0-9_]*`.
pub fn isValidKey(key: []const u8) bool {
    if (key.len == 0 or key.len > MAX_KEY_LEN) return false;
    if (std.ascii.isDigit(key[0])) return false;
    for (key) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '_')) return false;
    }
    return true;
}

/// Variables csw manages itself and a profile cannot override.
pub fn isReserved(key: []const u8) bool {
    return std.mem.eql(u8, key, "CLAUDE_CONFIG_DIR") or std.mem.startsWith(u8, key, "__CSW_");
}

/// Values live on one line of the file and must survive `setenv`.
pub fn isValidValue(value: []const u8) bool {
    return std.mem.indexOfAny(u8, value, "\n\r\x00") == null;
}

pub const AssignError = error{ InvalidAssignment, InvalidKey, ReservedKey, InvalidValue };

/// Splits `KEY=VALUE` (the value may be empty and may contain '=').
pub fn parseAssignment(text: []const u8) AssignError!Entry {
    const eq = std.mem.indexOfScalar(u8, text, '=') orelse return error.InvalidAssignment;
    const entry: Entry = .{ .key = text[0..eq], .value = text[eq + 1 ..] };
    try checkEntry(entry.key, entry.value);
    return entry;
}

fn checkEntry(key: []const u8, value: []const u8) AssignError!void {
    if (!isValidKey(key)) return error.InvalidKey;
    if (isReserved(key)) return error.ReservedKey;
    if (!isValidValue(value)) return error.InvalidValue;
}

// ── File format ──────────────────────────────────────────────────────────────

/// One `KEY=VALUE` per line; blank lines and `#` comments are skipped, and so is
/// any line csw would refuse to write, so a hand-edited file cannot inject shell.
pub fn parse(gpa: std.mem.Allocator, content: []const u8) ![]Entry {
    var entries: std.ArrayList(Entry) = .empty;
    errdefer entries.deinit(gpa);
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        const entry = parseAssignment(trimmed) catch continue;
        try upsert(gpa, &entries, entry);
    }
    return entries.toOwnedSlice(gpa);
}

fn upsert(gpa: std.mem.Allocator, entries: *std.ArrayList(Entry), entry: Entry) !void {
    for (entries.items) |*existing| {
        if (std.mem.eql(u8, existing.key, entry.key)) {
            existing.value = entry.value;
            return;
        }
    }
    try entries.append(gpa, entry);
}

pub fn serialize(gpa: std.mem.Allocator, entries: []const Entry) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, FILE_HEADER);
    for (entries) |entry| {
        try out.appendSlice(gpa, entry.key);
        try out.append(gpa, '=');
        try out.appendSlice(gpa, entry.value);
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

pub fn fileInDir(gpa: std.mem.Allocator, dir: []const u8) ![]u8 {
    return std.fs.path.join(gpa, &.{ dir, VARS_FILE });
}

/// The variables saved in a profile directory; empty when it has none.
pub fn loadDir(gpa: std.mem.Allocator, dir: []const u8) !Vars {
    const file = try fileInDir(gpa, dir);
    defer gpa.free(file);
    const content = (try readFile(gpa, file)) orelse return Vars.empty;
    errdefer gpa.free(content);
    const entries = try parse(gpa, content);
    return .{ .content = content, .entries = entries };
}

/// Applies `KEY=VALUE` assignments to a profile directory, keeping the order of
/// the variables already there. All assignments are checked before writing.
pub fn setInDir(gpa: std.mem.Allocator, dir: []const u8, assignments: []const []const u8) !void {
    var parsed: std.ArrayList(Entry) = .empty;
    defer parsed.deinit(gpa);
    for (assignments) |text| try parsed.append(gpa, try parseAssignment(text));

    const current = try loadDir(gpa, dir);
    defer current.deinit(gpa);
    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(gpa);
    try entries.appendSlice(gpa, current.entries);
    for (parsed.items) |entry| try upsert(gpa, &entries, entry);
    try writeDir(gpa, dir, entries.items);
}

/// Removes `keys` from a profile directory. Returns the keys that were not there.
pub fn unsetInDir(gpa: std.mem.Allocator, dir: []const u8, keys: []const []const u8) ![]const []const u8 {
    for (keys) |key| {
        if (!isValidKey(key)) return error.InvalidKey;
    }
    const current = try loadDir(gpa, dir);
    defer current.deinit(gpa);

    var kept: std.ArrayList(Entry) = .empty;
    defer kept.deinit(gpa);
    for (current.entries) |entry| {
        if (!containsKey(keys, entry.key)) try kept.append(gpa, entry);
    }
    var missing: std.ArrayList([]const u8) = .empty;
    errdefer missing.deinit(gpa);
    for (keys) |key| {
        if (current.get(key) == null) try missing.append(gpa, key);
    }
    if (kept.items.len != current.entries.len) try writeDir(gpa, dir, kept.items);
    return missing.toOwnedSlice(gpa);
}

fn containsKey(keys: []const []const u8, key: []const u8) bool {
    for (keys) |k| {
        if (std.mem.eql(u8, k, key)) return true;
    }
    return false;
}

/// Writes the file with mode 0600 (values are often tokens) through a temporary
/// file and a rename, so a reader never sees half of it. No variables, no file.
fn writeDir(gpa: std.mem.Allocator, dir: []const u8, entries: []const Entry) !void {
    const file = try fileInDir(gpa, dir);
    defer gpa.free(file);
    if (entries.len == 0) {
        desktop.deletePathC(gpa, file);
        return;
    }
    const content = try serialize(gpa, entries);
    defer gpa.free(content);
    const tmp = try std.fmt.allocPrint(gpa, "{s}.tmp", .{file});
    defer gpa.free(tmp);
    const tmp_z = try gpa.dupeSentinel(u8, tmp, 0);
    defer gpa.free(tmp_z);
    _ = std.c.unlink(tmp_z);
    const fd = std.c.open(tmp_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return error.WriteFailed;
    const n = std.c.write(fd, content.ptr, content.len);
    _ = std.c.close(fd);
    if (n != content.len) {
        _ = std.c.unlink(tmp_z);
        return error.WriteFailed;
    }
    desktop.renameC(gpa, tmp, file) catch |e| {
        _ = std.c.unlink(tmp_z);
        return e;
    };
}

fn readFile(gpa: std.mem.Allocator, path: []const u8) !?[]u8 {
    const path_z = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(path_z);
    const fd = std.c.open(path_z, .{ .ACCMODE = .RDONLY });
    if (fd < 0) return null;
    defer _ = std.c.close(fd);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = std.c.read(fd, &buf, buf.len);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try out.appendSlice(gpa, buf[0..@intCast(n)]);
        if (out.items.len > MAX_FILE_BYTES) return error.FileTooBig;
    }
    return try out.toOwnedSlice(gpa);
}

// ── Applying them ────────────────────────────────────────────────────────────

/// Sets every variable in this process, before csw execs claude.
pub fn applyToProcess(gpa: std.mem.Allocator, vars: Vars) !void {
    for (vars.entries) |entry| {
        const key_z = try gpa.dupeSentinel(u8, entry.key, 0);
        defer gpa.free(key_z);
        const value_z = try gpa.dupeSentinel(u8, entry.value, 0);
        defer gpa.free(value_z);
        if (c.setenv(key_z, value_z, 1) != 0) return error.SetEnvFailed;
    }
}

fn quoteFor(gpa: std.mem.Allocator, syntax: bind.Syntax, value: []const u8) ![]u8 {
    return switch (syntax) {
        .posix => bind.shellQuote(gpa, value),
        .fish => bind.fishQuote(gpa, value),
    };
}

fn putExport(gpa: std.mem.Allocator, out: *std.ArrayList(u8), syntax: bind.Syntax, key: []const u8, value: []const u8) !void {
    const quoted = try quoteFor(gpa, syntax, value);
    defer gpa.free(quoted);
    const line = switch (syntax) {
        .posix => try std.fmt.allocPrint(gpa, "export {s}={s}\n", .{ key, quoted }),
        .fish => try std.fmt.allocPrint(gpa, "set -gx {s} {s}\n", .{ key, quoted }),
    };
    defer gpa.free(line);
    try out.appendSlice(gpa, line);
}

fn putUnset(gpa: std.mem.Allocator, out: *std.ArrayList(u8), syntax: bind.Syntax, key: []const u8) !void {
    const line = switch (syntax) {
        .posix => try std.fmt.allocPrint(gpa, "unset {s}\n", .{key}),
        .fish => try std.fmt.allocPrint(gpa, "set -e {s}\n", .{key}),
    };
    defer gpa.free(line);
    try out.appendSlice(gpa, line);
}

/// `export KEY='value'` lines for `csw env <name>`.
pub fn renderExports(gpa: std.mem.Allocator, syntax: bind.Syntax, vars: Vars) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (vars.entries) |entry| try putExport(gpa, &out, syntax, entry.key, entry.value);
    return out.toOwnedSlice(gpa);
}

pub const Lookup = *const fn ([]const u8) ?[]const u8;

/// The current value of an environment variable.
pub fn envLookup(key: []const u8) ?[]const u8 {
    if (key.len > MAX_KEY_LEN) return null;
    var buf: [MAX_KEY_LEN + 1]u8 = undefined;
    @memcpy(buf[0..key.len], key);
    buf[key.len] = 0;
    const val = std.c.getenv(@ptrCast(&buf)) orelse return null;
    return std.mem.sliceTo(val, 0);
}

fn ownedContains(owned: ?[]const u8, key: []const u8) bool {
    var names = std.mem.splitScalar(u8, owned orelse return false, ':');
    while (names.next()) |name| {
        if (std.mem.eql(u8, name, key)) return true;
    }
    return false;
}

/// What the hook prints for the profile variables on each prompt. `desired`
/// are the variables of the profile the shell should use now (empty when none),
/// `owned` the names the hook exported before (OWNED_VAR) and `lookup` reads
/// the shell's current values.
///
/// - A variable already set in the shell that the hook did not export is the
///   user's own and is never overwritten or removed.
/// - A variable the hook exported that the profile no longer has is unset.
/// - Nothing is printed when nothing changes.
pub fn renderHookVars(gpa: std.mem.Allocator, syntax: bind.Syntax, desired: []const Entry, owned: ?[]const u8, lookup: Lookup) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var now_owned: std.ArrayList(u8) = .empty;
    defer now_owned.deinit(gpa);

    for (desired) |entry| {
        const current = lookup(entry.key);
        if (current != null and !ownedContains(owned, entry.key)) continue;
        if (current == null or !std.mem.eql(u8, current.?, entry.value)) {
            try putExport(gpa, &out, syntax, entry.key, entry.value);
        }
        if (now_owned.items.len > 0) try now_owned.append(gpa, ':');
        try now_owned.appendSlice(gpa, entry.key);
    }

    if (owned) |list| {
        var names = std.mem.splitScalar(u8, list, ':');
        while (names.next()) |name| {
            if (!isValidKey(name) or isReserved(name)) continue;
            if (ownedContains(now_owned.items, name)) continue;
            if (lookup(name) != null) try putUnset(gpa, &out, syntax, name);
        }
    }

    const before = owned orelse "";
    if (!std.mem.eql(u8, before, now_owned.items)) {
        if (now_owned.items.len == 0) {
            try putUnset(gpa, &out, syntax, OWNED_VAR);
        } else {
            try putExport(gpa, &out, syntax, OWNED_VAR, now_owned.items);
        }
    }
    return out.toOwnedSlice(gpa);
}

// ── Command ──────────────────────────────────────────────────────────────────

/// `csw var set <name> KEY=VALUE...`, `csw var unset <name> KEY...` and `csw var list <name>`.
pub fn cmdVar(gpa: std.mem.Allocator, action: Action, name: []const u8, items: []const []const u8) !void {
    const h = try paths.home(gpa);
    defer gpa.free(h);
    const dir = run.prepareIn(gpa, h, name) catch |e| {
        switch (e) {
            error.InvalidProfileName => display.print("❌  Invalid profile name '{s}'\n", .{name}),
            error.ProfileNotFound => display.print("❌  Profile '{s}' not found. Use: csw save {s}\n", .{ name, name }),
            else => display.print("❌  Could not prepare profile '{s}': {s}\n", .{ name, @errorName(e) }),
        }
        return e;
    };
    defer gpa.free(dir);

    switch (action) {
        .list => return listVars(gpa, dir, name),
        .set => {
            if (items.len == 0) return usage(action);
            for (items) |text| {
                _ = parseAssignment(text) catch |e| {
                    reportAssignError(text, e);
                    return e;
                };
            }
            setInDir(gpa, dir, items) catch |e| {
                display.print("❌  Could not save the variables of '{s}': {s}\n", .{ name, @errorName(e) });
                return e;
            };
            const msg = try std.fmt.allocPrint(gpa, "Saved {d} variable(s) for '{s}'. New sessions of this profile get them", .{ items.len, name });
            defer gpa.free(msg);
            display.ok(msg);
        },
        .unset => {
            if (items.len == 0) return usage(action);
            for (items) |key| {
                if (!isValidKey(key)) {
                    display.print("❌  Invalid variable name '{s}'. Use only A-Z a-z 0-9 _ and do not start with a digit\n", .{key});
                    return error.InvalidKey;
                }
            }
            const missing = unsetInDir(gpa, dir, items) catch |e| {
                display.print("❌  Could not save the variables of '{s}': {s}\n", .{ name, @errorName(e) });
                return e;
            };
            defer gpa.free(missing);
            for (missing) |key| display.print("ℹ️  '{s}' has no variable {s}\n", .{ name, key });
            const removed = items.len - missing.len;
            if (removed > 0) {
                const msg = try std.fmt.allocPrint(gpa, "Removed {d} variable(s) from '{s}'", .{ removed, name });
                defer gpa.free(msg);
                display.ok(msg);
            }
        },
    }
}

fn listVars(gpa: std.mem.Allocator, dir: []const u8, name: []const u8) !void {
    const vars = try loadDir(gpa, dir);
    defer vars.deinit(gpa);
    if (vars.entries.len == 0) {
        display.print("No variables saved for '{s}'. Add one with: csw var set {s} KEY=VALUE\n", .{ name, name });
        return;
    }
    for (vars.entries) |entry| display.print("{s}={s}\n", .{ entry.key, entry.value });
}

fn reportAssignError(text: []const u8, e: AssignError) void {
    switch (e) {
        error.InvalidAssignment => display.print("❌  '{s}' is not KEY=VALUE\n", .{text}),
        error.InvalidKey => display.print("❌  Invalid variable name in '{s}'. Use only A-Z a-z 0-9 _ and do not start with a digit\n", .{text}),
        error.ReservedKey => display.print("❌  '{s}' sets a variable csw manages itself (CLAUDE_CONFIG_DIR, __CSW_*)\n", .{text}),
        error.InvalidValue => display.print("❌  The value in '{s}' cannot contain a newline\n", .{text}),
    }
}

pub fn usage(action: ?Action) error{MissingArg} {
    const line = if (action) |a| switch (a) {
        .set => "csw var set <name> KEY=VALUE...",
        .unset => "csw var unset <name> KEY...",
        .list => "csw var list [name]",
    } else "csw var set|unset|list <name> ...";
    display.print("❌  Usage: {s}\n", .{line});
    return error.MissingArg;
}

// ── Tests ────────────────────────────────────────────────────────────────────

fn tmpBase(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.Options.debug_io, &buf);
    return alloc.dupe(u8, buf[0..len]);
}

test "isValidKey accepts shell names only" {
    try std.testing.expect(isValidKey("ANTHROPIC_API_KEY"));
    try std.testing.expect(isValidKey("_x1"));
    try std.testing.expect(!isValidKey(""));
    try std.testing.expect(!isValidKey("1ABC"));
    try std.testing.expect(!isValidKey("A-B"));
    try std.testing.expect(!isValidKey("A B"));
    try std.testing.expect(!isValidKey("A;rm"));
    const long: [MAX_KEY_LEN + 1]u8 = @splat('A');
    try std.testing.expect(!isValidKey(&long));
}

test "parseAssignment splits on the first = and rejects what csw manages" {
    const e = try parseAssignment("TOKEN=a=b c");
    try std.testing.expectEqualStrings("TOKEN", e.key);
    try std.testing.expectEqualStrings("a=b c", e.value);
    const empty = try parseAssignment("EMPTY=");
    try std.testing.expectEqualStrings("", empty.value);
    try std.testing.expectError(error.InvalidAssignment, parseAssignment("NOEQUALS"));
    try std.testing.expectError(error.InvalidKey, parseAssignment("=x"));
    try std.testing.expectError(error.InvalidKey, parseAssignment("$(x)=1"));
    try std.testing.expectError(error.ReservedKey, parseAssignment("CLAUDE_CONFIG_DIR=/tmp"));
    try std.testing.expectError(error.ReservedKey, parseAssignment("__CSW_VARS=x"));
    try std.testing.expectError(error.InvalidValue, parseAssignment("A=1\nB=2"));
}

test "parse skips comments, blanks and invalid lines and keeps the last value" {
    const alloc = std.testing.allocator;
    const entries = try parse(alloc, "# header\n\nA=1\r\n  B=two words\nbad line\n$(rm)=x\nCLAUDE_CONFIG_DIR=/x\nA=3\n");
    defer alloc.free(entries);
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("A", entries[0].key);
    try std.testing.expectEqualStrings("3", entries[0].value);
    try std.testing.expectEqualStrings("B", entries[1].key);
    try std.testing.expectEqualStrings("two words", entries[1].value);
}

test "serialize and parse round-trip" {
    const alloc = std.testing.allocator;
    const entries = [_]Entry{ .{ .key = "A", .value = "x'y" }, .{ .key = "B", .value = "" } };
    const text = try serialize(alloc, &entries);
    defer alloc.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "# "));
    const back = try parse(alloc, text);
    defer alloc.free(back);
    try std.testing.expectEqual(@as(usize, 2), back.len);
    try std.testing.expectEqualStrings("x'y", back[0].value);
    try std.testing.expectEqualStrings("", back[1].value);
}

test "setInDir, unsetInDir and loadDir keep order, replace values and use mode 0600" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmpBase(alloc, &tmp);
    defer alloc.free(base);

    const none = try loadDir(alloc, base);
    defer none.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), none.entries.len);

    try setInDir(alloc, base, &.{ "A=1", "B=2" });
    try setInDir(alloc, base, &.{ "A=one", "C=3" });
    {
        const vars = try loadDir(alloc, base);
        defer vars.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 3), vars.entries.len);
        try std.testing.expectEqualStrings("A", vars.entries[0].key);
        try std.testing.expectEqualStrings("one", vars.entries[0].value);
        try std.testing.expectEqualStrings("C", vars.entries[2].key);
    }

    const file = try fileInDir(alloc, base);
    defer alloc.free(file);
    const st = try tmp.dir.statFile(std.Options.debug_io, VARS_FILE, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);

    try std.testing.expectError(error.ReservedKey, setInDir(alloc, base, &.{ "D=4", "CLAUDE_CONFIG_DIR=x" }));
    {
        const vars = try loadDir(alloc, base);
        defer vars.deinit(alloc);
        try std.testing.expect(vars.get("D") == null);
    }

    const missing = try unsetInDir(alloc, base, &.{ "B", "NOPE" });
    defer alloc.free(missing);
    try std.testing.expectEqual(@as(usize, 1), missing.len);
    try std.testing.expectEqualStrings("NOPE", missing[0]);

    const gone = try unsetInDir(alloc, base, &.{ "A", "C" });
    defer alloc.free(gone);
    try std.testing.expect(!desktop.pathExists(alloc, file));
}

test "renderExports quotes values for each shell" {
    const alloc = std.testing.allocator;
    var entries = [_]Entry{.{ .key = "T", .value = "it's $HOME" }};
    const vars: Vars = .{ .content = &.{}, .entries = &entries };
    const posix = try renderExports(alloc, .posix, vars);
    defer alloc.free(posix);
    try std.testing.expectEqualStrings("export T='it'\\''s $HOME'\n", posix);
    const fish = try renderExports(alloc, .fish, vars);
    defer alloc.free(fish);
    try std.testing.expectEqualStrings("set -gx T 'it\\'s $HOME'\n", fish);
}

const FakeEnv = struct {
    var a: ?[]const u8 = null;
    var b: ?[]const u8 = null;
    var mine: ?[]const u8 = null;

    fn reset() void {
        a = null;
        b = null;
        mine = null;
    }

    fn lookup(key: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, key, "A")) return a;
        if (std.mem.eql(u8, key, "B")) return b;
        if (std.mem.eql(u8, key, "MINE")) return mine;
        return null;
    }
};

test "renderHookVars exports a profile's variables and records them" {
    const alloc = std.testing.allocator;
    FakeEnv.reset();
    const desired = [_]Entry{ .{ .key = "A", .value = "1" }, .{ .key = "B", .value = "2" } };
    const out = try renderHookVars(alloc, .posix, &desired, null, FakeEnv.lookup);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("export A='1'\nexport B='2'\nexport __CSW_VARS='A:B'\n", out);
}

test "renderHookVars prints nothing when the shell is up to date" {
    const alloc = std.testing.allocator;
    FakeEnv.reset();
    FakeEnv.a = "1";
    const desired = [_]Entry{.{ .key = "A", .value = "1" }};
    const out = try renderHookVars(alloc, .posix, &desired, "A", FakeEnv.lookup);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("", out);
}

test "renderHookVars updates a changed value and unsets what the profile dropped" {
    const alloc = std.testing.allocator;
    FakeEnv.reset();
    FakeEnv.a = "old";
    FakeEnv.b = "2";
    const desired = [_]Entry{.{ .key = "A", .value = "new" }};
    const out = try renderHookVars(alloc, .posix, &desired, "A:B", FakeEnv.lookup);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("export A='new'\nunset B\nexport __CSW_VARS='A'\n", out);
}

test "renderHookVars unsets everything it exported when leaving the profile" {
    const alloc = std.testing.allocator;
    FakeEnv.reset();
    FakeEnv.a = "1";
    FakeEnv.b = "2";
    const out = try renderHookVars(alloc, .fish, &.{}, "A:B", FakeEnv.lookup);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("set -e A\nset -e B\nset -e __CSW_VARS\n", out);
}

test "renderHookVars never touches a variable the user set" {
    const alloc = std.testing.allocator;
    FakeEnv.reset();
    FakeEnv.mine = "user";
    const desired = [_]Entry{ .{ .key = "MINE", .value = "profile" }, .{ .key = "A", .value = "1" } };
    const out = try renderHookVars(alloc, .posix, &desired, null, FakeEnv.lookup);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("export A='1'\nexport __CSW_VARS='A'\n", out);

    const leave = try renderHookVars(alloc, .posix, &.{}, "A", FakeEnv.lookup);
    defer alloc.free(leave);
    try std.testing.expect(std.mem.indexOf(u8, leave, "MINE") == null);
}

test "renderHookVars ignores unsafe names in the recorded list" {
    const alloc = std.testing.allocator;
    FakeEnv.reset();
    const out = try renderHookVars(alloc, .posix, &.{}, "$(rm -rf ~):CLAUDE_CONFIG_DIR", FakeEnv.lookup);
    defer alloc.free(out);
    try std.testing.expectEqualStrings("unset __CSW_VARS\n", out);
}

test "envLookup reads the process environment" {
    try std.testing.expect(envLookup("HOME") != null);
    try std.testing.expect(envLookup("CSW_SURELY_NOT_SET_42") == null);
}

test "a profile directory keeps its variables next to its config" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmpBase(alloc, &tmp);
    defer alloc.free(base);
    try testutil.addProfile(alloc, base, "work", "{}");
    const dir = try run.prepareIn(alloc, base, "work");
    defer alloc.free(dir);
    try setInDir(alloc, dir, &.{"ANTHROPIC_BASE_URL=https://example.test"});
    const vars = try loadDir(alloc, dir);
    defer vars.deinit(alloc);
    try std.testing.expectEqualStrings("https://example.test", vars.get("ANTHROPIC_BASE_URL").?);
}
