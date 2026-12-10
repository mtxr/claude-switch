//! sqlite.zig — the slice of the SQLite C API that csw uses, declared by hand.
//!
//! Declaring these here instead of translating <sqlite3.h> means the macOS
//! binaries build without the macOS SDK, so Linux runners can cross-compile
//! them. build.zig links them against the system /usr/lib/libsqlite3.dylib
//! through the stub in lib/darwin/libsqlite3.tbd.

pub const sqlite3 = opaque {};
pub const sqlite3_stmt = opaque {};

pub const Destructor = ?*const fn (?*anyopaque) callconv(.c) void;
pub const ExecCallback = ?*const fn (?*anyopaque, c_int, [*c][*c]u8, [*c][*c]u8) callconv(.c) c_int;

pub const SQLITE_OK: c_int = 0;
pub const SQLITE_ROW: c_int = 100;
pub const SQLITE_DONE: c_int = 101;

pub const SQLITE_OPEN_READONLY: c_int = 0x00000001;
pub const SQLITE_OPEN_NOMUTEX: c_int = 0x00008000;

pub const SQLITE_STATIC: Destructor = null;

pub extern "sqlite3" fn sqlite3_open(filename: [*:0]const u8, db: *?*sqlite3) c_int;
pub extern "sqlite3" fn sqlite3_open_v2(filename: [*:0]const u8, db: *?*sqlite3, flags: c_int, vfs: ?[*:0]const u8) c_int;
pub extern "sqlite3" fn sqlite3_close(db: ?*sqlite3) c_int;
pub extern "sqlite3" fn sqlite3_exec(db: ?*sqlite3, sql: [*:0]const u8, callback: ExecCallback, arg: ?*anyopaque, errmsg: ?*?[*:0]u8) c_int;
pub extern "sqlite3" fn sqlite3_prepare_v2(db: ?*sqlite3, sql: [*:0]const u8, n_byte: c_int, stmt: *?*sqlite3_stmt, tail: ?*?[*:0]const u8) c_int;
pub extern "sqlite3" fn sqlite3_step(stmt: ?*sqlite3_stmt) c_int;
pub extern "sqlite3" fn sqlite3_finalize(stmt: ?*sqlite3_stmt) c_int;
pub extern "sqlite3" fn sqlite3_bind_blob(stmt: ?*sqlite3_stmt, index: c_int, value: ?*const anyopaque, n: c_int, destructor: Destructor) c_int;
pub extern "sqlite3" fn sqlite3_column_blob(stmt: ?*sqlite3_stmt, col: c_int) ?*const anyopaque;
pub extern "sqlite3" fn sqlite3_column_bytes(stmt: ?*sqlite3_stmt, col: c_int) c_int;
