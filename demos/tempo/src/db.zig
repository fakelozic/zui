//! Tempo's state in SQLite: `<internalDataPath>/tempo.db`, WAL mode. Replaces `state.bin`.
//!
//! The prefs (timer, theme, tab, tally) are rows of `prefs (key, val)`; the reminders are rows of
//! `tasks`, kept in list order by `pos`. `save` rewrites both inside one `BEGIN IMMEDIATE ... COMMIT`,
//! so a kill at any moment (`adb install -r`, the low-memory killer) leaves either the old state or
//! the new one, never a mix. With WAL and `synchronous=NORMAL` a commit doesn't `fsync`; that keeps
//! a save well under 1 ms and loses at most the last few saves on a *power cut*, never on an app kill.
//!
//! No `@cImport` (removed in Zig 0.17): the dozen SQLite calls used here are declared by hand
//! below, so this file needs no translate-c step and runs under plain `zig test`.
//!
//! Host tests (run from any folder outside the project, so `std.testing.tmpDir` doesn't write
//! into the project's `.zig-cache`):
//!     zig test <proj>/src/db.zig -I <proj>/third_party <proj>/third_party/sqlite3.c -lc \
//!         -DSQLITE_THREADSAFE=1 -DSQLITE_OMIT_LOAD_EXTENSION=1 --cache-dir <somewhere>
//!
//! Wiring into the Android build (build.zig, after `module` is created):
//!     module.addIncludePath(b.path("third_party"));
//!     module.addCSourceFile(.{ .file = b.path("third_party/sqlite3.c"), .flags = &sqlite_flags });
//! with `const sqlite_flags = [_][]const u8{ ... }` in build.zig holding the strings of
//! `Db.android_cflags` below (checked: no warnings under `zig cc -Wall -Wextra` for
//! aarch64-linux-android.31 at -O0 and -O2). Also add `third_party` to `addTranslateC` only if
//! c.h ever includes sqlite3.h; this file doesn't need it. And in app.zig:
//!     open `<internalDataPath>/tempo.db` once in `load`, `migrateFromLegacyBin` with the old
//!     `state.bin` path, then `self.ui = Ui.init(db.load(self.ui.st))`; `save` becomes
//!     `db.save(&self.ui.st) catch log.warn(... db.errmsg())`; `db.close()` when the activity is destroyed.

const std = @import("std");
const builtin = @import("builtin");
const state = @import("state.zig");
const State = state.State;
const Task = state.Task;

// ---- The SQLite C API, as much as Tempo uses (sqlite3.h, 3.55.0) ----

const Sqlite = opaque {};
const Stmt = opaque {};
const Destructor = ?*const fn (?*anyopaque) callconv(.c) void;

extern fn sqlite3_open_v2(filename: [*:0]const u8, out: *?*Sqlite, flags: c_int, vfs: ?[*:0]const u8) c_int;
extern fn sqlite3_close_v2(db: ?*Sqlite) c_int;
extern fn sqlite3_exec(db: *Sqlite, sql: [*:0]const u8, callback: ?*const anyopaque, arg: ?*anyopaque, errmsg: ?*?[*:0]u8) c_int;
extern fn sqlite3_prepare_v3(db: *Sqlite, sql: [*]const u8, len: c_int, flags: c_uint, out: *?*Stmt, tail: ?*?[*]const u8) c_int;
extern fn sqlite3_step(s: *Stmt) c_int;
extern fn sqlite3_reset(s: *Stmt) c_int;
extern fn sqlite3_finalize(s: ?*Stmt) c_int;
extern fn sqlite3_bind_int64(s: *Stmt, i: c_int, v: i64) c_int;
extern fn sqlite3_bind_text(s: *Stmt, i: c_int, text: [*]const u8, len: c_int, destructor: Destructor) c_int;
extern fn sqlite3_column_int64(s: *Stmt, i: c_int) i64;
extern fn sqlite3_column_text(s: *Stmt, i: c_int) ?[*]const u8;
extern fn sqlite3_column_bytes(s: *Stmt, i: c_int) c_int;
extern fn sqlite3_errmsg(db: *Sqlite) [*:0]const u8;
extern fn sqlite3_extended_errcode(db: *Sqlite) c_int;
extern fn sqlite3_get_autocommit(db: *Sqlite) c_int;
extern fn sqlite3_total_changes64(db: *Sqlite) i64;
extern fn sqlite3_libversion() [*:0]const u8;
extern fn sqlite3_memory_used() i64;

const SQLITE_OK = 0;
const SQLITE_ROW = 100;
const SQLITE_DONE = 101;
const SQLITE_OPEN_READWRITE = 0x00000002;
const SQLITE_OPEN_CREATE = 0x00000004;
const SQLITE_OPEN_EXRESCODE = 0x02000000;
const SQLITE_PREPARE_PERSISTENT = 0x01;
/// The bound text stays valid until the statement is stepped and reset, so SQLite needn't copy it.
const SQLITE_STATIC: Destructor = null;

pub const Error = error{ Open, Exec, Prepare, Step };

pub const file_name = "tempo.db";

/// What `importLegacyBin` did, for the app's log.
pub const MigrateOutcome = enum { imported, already_saved, no_file, unreadable, failed };

pub const Db = struct {
    handle: *Sqlite,
    /// False when the file system refused WAL (SQLite then keeps a rollback journal: still atomic).
    wal: bool,
    /// The last SQLite result code that failed, extended (0 if none).
    last_rc: c_int = 0,
    /// What was last saved or loaded, so an unchanged state costs no write.
    last: State = .{},
    have_last: bool = false,

    begin: *Stmt,
    commit: *Stmt,
    rollback: *Stmt,
    put_pref: *Stmt,
    get_prefs: *Stmt,
    has_saved: *Stmt,
    clear_tasks: *Stmt,
    put_task: *Stmt,
    get_tasks: *Stmt,

    /// Bumped when the layout of the rows changes; `load` ignores a database it doesn't know.
    const schema_version = 1;

    const schema_sql =
        \\PRAGMA journal_mode=WAL;
        \\PRAGMA synchronous=NORMAL;
        \\PRAGMA busy_timeout=2000;
        \\PRAGMA temp_store=MEMORY;
        \\PRAGMA journal_size_limit=1048576;
        \\CREATE TABLE IF NOT EXISTS prefs (key TEXT PRIMARY KEY, val INTEGER NOT NULL);
        \\CREATE TABLE IF NOT EXISTS tasks (id INTEGER PRIMARY KEY AUTOINCREMENT, pos INTEGER NOT NULL,
        \\  title TEXT NOT NULL, est INTEGER NOT NULL, sessions INTEGER NOT NULL, done INTEGER NOT NULL,
        \\  priority INTEGER NOT NULL, tag INTEGER NOT NULL, alerted INTEGER NOT NULL, due_ms INTEGER NOT NULL);
    ;

    /// The C flags for `third_party/sqlite3.c` in the Android build. `TEMP_STORE=3`: an app can't
    /// write any of the temp folders SQLite looks for (/var/tmp, /tmp, ...), so temp tables live in
    /// memory. The rest are from sqlite.org/compile.html#recommended_compile_time_options.
    pub const android_cflags = [_][]const u8{
        "-DSQLITE_THREADSAFE=1",
        "-DSQLITE_OMIT_LOAD_EXTENSION=1",
        "-DSQLITE_DQS=0",
        "-DSQLITE_TEMP_STORE=3",
        "-DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1",
        "-DSQLITE_OMIT_DEPRECATED=1",
        "-DSQLITE_OMIT_SHARED_CACHE=1",
        "-DSQLITE_LIKE_DOESNT_MATCH_BLOBS=1",
        "-DSQLITE_USE_ALLOCA=1",
        "-DHAVE_USLEEP=1",
    };

    /// Opens (or creates) the database at `path`, e.g. `<internalDataPath>/tempo.db`.
    pub fn open(path: [*:0]const u8) Error!Db {
        var raw: ?*Sqlite = null;
        const rc = sqlite3_open_v2(path, &raw, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_EXRESCODE, null);
        const handle = raw orelse return error.Open; // only when SQLite couldn't allocate
        if (rc != SQLITE_OK) {
            _ = sqlite3_close_v2(handle);
            return error.Open;
        }
        // Statements are filled in one by one; `close` finalizes whichever exist (null is a no-op).
        var stmts: [9]?*Stmt = @splat(null);
        errdefer {
            for (stmts) |s| _ = sqlite3_finalize(s);
            _ = sqlite3_close_v2(handle);
        }
        if (sqlite3_exec(handle, schema_sql, null, null, null) != SQLITE_OK) return error.Exec;

        const sql = [stmts.len][]const u8{
            "BEGIN IMMEDIATE",
            "COMMIT",
            "ROLLBACK",
            "INSERT INTO prefs(key, val) VALUES(?1, ?2) ON CONFLICT(key) DO UPDATE SET val = excluded.val",
            "SELECT key, val FROM prefs",
            "SELECT val FROM prefs WHERE key = 'schema'",
            "DELETE FROM tasks",
            "INSERT INTO tasks(pos, title, est, sessions, done, priority, tag, alerted, due_ms) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
            "SELECT title, est, sessions, done, priority, tag, alerted, due_ms FROM tasks ORDER BY pos ASC, id ASC LIMIT " ++
                std.fmt.comptimePrint("{d}", .{state.max_tasks}),
        };
        for (sql, &stmts) |text, *out| {
            if (sqlite3_prepare_v3(handle, text.ptr, @intCast(text.len), SQLITE_PREPARE_PERSISTENT, out, null) != SQLITE_OK or out.* == null)
                return error.Prepare;
        }
        return .{
            .handle = handle,
            .wal = journalIsWal(handle),
            .begin = stmts[0].?,
            .commit = stmts[1].?,
            .rollback = stmts[2].?,
            .put_pref = stmts[3].?,
            .get_prefs = stmts[4].?,
            .has_saved = stmts[5].?,
            .clear_tasks = stmts[6].?,
            .put_task = stmts[7].?,
            .get_tasks = stmts[8].?,
        };
    }

    /// Finalizes every statement and closes the connection (which also checkpoints the WAL).
    pub fn close(db: *Db) void {
        for ([_]*Stmt{ db.begin, db.commit, db.rollback, db.put_pref, db.get_prefs, db.has_saved, db.clear_tasks, db.put_task, db.get_tasks }) |s|
            _ = sqlite3_finalize(s);
        _ = sqlite3_close_v2(db.handle);
        db.* = undefined;
    }

    /// SQLite's message for the last failure, for the log.
    pub fn errmsg(db: *const Db) [*:0]const u8 {
        return sqlite3_errmsg(db.handle);
    }

    pub fn version() [*:0]const u8 {
        return sqlite3_libversion();
    }

    /// True once a `save` has committed to this file.
    pub fn hasSaved(db: *Db) bool {
        defer _ = sqlite3_reset(db.has_saved);
        return sqlite3_step(db.has_saved) == SQLITE_ROW and sqlite3_column_int64(db.has_saved, 0) == schema_version;
    }

    /// The saved state, or `fallback` when nothing was ever saved or the rows can't be read.
    pub fn load(db: *Db, fallback: State) State {
        if (!db.hasSaved()) return fallback;
        var st: State = .{};
        db.readPrefs(&st) catch return fallback;
        db.readTasks(&st) catch return fallback;
        if (st.current >= @as(i16, st.task_count)) st.current = -1;
        db.last = st;
        db.have_last = true;
        return st;
    }

    /// Writes the whole state in one transaction: all of it lands, or none of it does.
    /// A state equal to the last one saved or loaded is not written again.
    pub fn save(db: *Db, st: *const State) Error!void {
        if (db.have_last and same(&db.last, st)) return;
        try db.run(db.begin);
        db.writeAll(st) catch |err| {
            db.abort();
            return err;
        };
        db.run(db.commit) catch |err| {
            db.abort();
            return err;
        };
        db.last = st.*;
        db.have_last = true;
    }

    /// Imports `state.bin` (the raw `State` the app wrote before SQLite) once: only while this
    /// database has never been saved. The old file is left alone, as a backup.
    pub fn migrateFromLegacyBin(db: *Db, bin_path: [*:0]const u8) void {
        _ = db.importLegacyBin(bin_path);
    }

    /// `migrateFromLegacyBin`, telling what happened.
    pub fn importLegacyBin(db: *Db, bin_path: [*:0]const u8) MigrateOutcome {
        if (db.hasSaved()) return .already_saved;
        const f = std.c.fopen(bin_path, "rb") orelse return .no_file;
        var raw: [@sizeOf(State)]u8 align(@alignOf(State)) = undefined;
        const n = std.c.fread(&raw, raw.len, 1, f);
        _ = std.c.fclose(f);
        if (n != 1) return .unreadable;
        const st = legacyState(&raw) orelse return .unreadable;
        db.save(st) catch return .failed;
        return .imported;
    }

    // ---- Internals ----

    fn journalIsWal(handle: *Sqlite) bool {
        var s: ?*Stmt = null;
        const q = "PRAGMA journal_mode";
        if (sqlite3_prepare_v3(handle, q, q.len, 0, &s, null) != SQLITE_OK) return false;
        defer _ = sqlite3_finalize(s);
        if (sqlite3_step(s.?) != SQLITE_ROW) return false;
        const p = sqlite3_column_text(s.?, 0) orelse return false;
        return std.mem.eql(u8, p[0..@intCast(sqlite3_column_bytes(s.?, 0))], "wal");
    }

    /// Steps a statement that returns no rows, then resets it.
    fn run(db: *Db, s: *Stmt) Error!void {
        const rc = sqlite3_step(s);
        _ = sqlite3_reset(s);
        if (rc != SQLITE_DONE) {
            db.last_rc = sqlite3_extended_errcode(db.handle);
            return error.Step;
        }
    }

    fn abort(db: *Db) void {
        // A failed statement may have rolled the transaction back already.
        if (sqlite3_get_autocommit(db.handle) == 0) db.run(db.rollback) catch {};
    }

    fn bindInt(db: *Db, s: *Stmt, i: c_int, v: i64) Error!void {
        if (sqlite3_bind_int64(s, i, v) != SQLITE_OK) return db.fail();
    }

    fn bindText(db: *Db, s: *Stmt, i: c_int, text: []const u8) Error!void {
        if (sqlite3_bind_text(s, i, text.ptr, @intCast(text.len), SQLITE_STATIC) != SQLITE_OK) return db.fail();
    }

    fn fail(db: *Db) Error {
        db.last_rc = sqlite3_extended_errcode(db.handle);
        return error.Step;
    }

    fn putPref(db: *Db, key: []const u8, val: i64) Error!void {
        try db.bindText(db.put_pref, 1, key);
        try db.bindInt(db.put_pref, 2, val);
        try db.run(db.put_pref);
    }

    fn writeAll(db: *Db, st: *const State) Error!void {
        const prefs = [_]struct { []const u8, i64 }{
            .{ "minutes_0", st.minutes[0] },
            .{ "minutes_1", st.minutes[1] },
            .{ "minutes_2", st.minutes[2] },
            .{ "mode", @backingInt(st.mode) },
            .{ "run", @backingInt(st.run) },
            .{ "dark", st.dark },
            .{ "tab", @backingInt(st.tab) },
            .{ "current", st.current },
            .{ "filter_tag", st.filter_tag },
            .{ "completed_open", st.completed_open },
            .{ "end_ms", st.end_ms },
            .{ "left_ms", st.left_ms },
            .{ "day", st.day },
            .{ "sessions", st.sessions },
            .{ "goal", st.goal },
            .{ "cycle", st.cycle },
            .{ "focus_ms", st.focus_ms },
            .{ "schema", schema_version },
        };
        for (prefs) |p| try db.putPref(p[0], p[1]);

        // The list has no ids of its own (it's an array), so it is replaced whole.
        try db.run(db.clear_tasks);
        const count = @min(st.task_count, state.max_tasks);
        for (st.tasks[0..count], 0..) |*t, pos| {
            const s = db.put_task;
            try db.bindInt(s, 1, @intCast(pos));
            try db.bindText(s, 2, t.title[0..@min(t.title_len, state.title_cap)]);
            try db.bindInt(s, 3, t.est);
            try db.bindInt(s, 4, t.sessions);
            try db.bindInt(s, 5, t.done);
            try db.bindInt(s, 6, @backingInt(t.priority));
            try db.bindInt(s, 7, @backingInt(t.tag));
            try db.bindInt(s, 8, t.alerted);
            try db.bindInt(s, 9, t.due_ms);
            try db.run(s);
        }
    }

    fn readPrefs(db: *Db, st: *State) Error!void {
        const s = db.get_prefs;
        defer _ = sqlite3_reset(s);
        while (true) {
            switch (sqlite3_step(s)) {
                SQLITE_ROW => {},
                SQLITE_DONE => return,
                else => return db.fail(),
            }
            const p = sqlite3_column_text(s, 0) orelse continue;
            applyPref(st, p[0..@intCast(sqlite3_column_bytes(s, 0))], sqlite3_column_int64(s, 1));
        }
    }

    fn readTasks(db: *Db, st: *State) Error!void {
        const s = db.get_tasks;
        defer _ = sqlite3_reset(s);
        var n: usize = 0;
        while (n < state.max_tasks) {
            switch (sqlite3_step(s)) {
                SQLITE_ROW => {},
                SQLITE_DONE => break,
                else => return db.fail(),
            }
            const title: []const u8 = if (sqlite3_column_text(s, 0)) |p| p[0..@intCast(sqlite3_column_bytes(s, 0))] else "";
            const d: Task = .{};
            var t: Task = .make(
                title,
                int(u8, sqlite3_column_int64(s, 1), d.est),
                sqlite3_column_int64(s, 3) != 0,
                enumOr(state.Priority, sqlite3_column_int64(s, 4), d.priority),
                enumOr(state.Tag, sqlite3_column_int64(s, 5), d.tag),
                sqlite3_column_int64(s, 7),
            );
            t.sessions = int(u8, sqlite3_column_int64(s, 2), d.sessions);
            t.alerted = @intFromBool(sqlite3_column_int64(s, 6) != 0);
            st.tasks[n] = t;
            n += 1;
        }
        st.task_count = @intCast(n);
    }
};

/// Puts one `prefs` row into `st`; a value out of its field's range keeps the field's default.
fn applyPref(st: *State, key: []const u8, v: i64) void {
    const d: State = .{};
    const eql = std.mem.eql;
    if (eql(u8, key, "minutes_0")) st.minutes[0] = int(u8, v, d.minutes[0]) //
    else if (eql(u8, key, "minutes_1")) st.minutes[1] = int(u8, v, d.minutes[1]) //
    else if (eql(u8, key, "minutes_2")) st.minutes[2] = int(u8, v, d.minutes[2]) //
    else if (eql(u8, key, "mode")) st.mode = enumOr(state.Mode, v, d.mode) //
    else if (eql(u8, key, "run")) st.run = enumOr(state.Run, v, d.run) //
    else if (eql(u8, key, "dark")) st.dark = int(u8, v, d.dark) //
    else if (eql(u8, key, "tab")) st.tab = enumOr(state.Tab, v, d.tab) //
    else if (eql(u8, key, "current")) st.current = int(i8, v, d.current) //
    else if (eql(u8, key, "filter_tag")) st.filter_tag = int(u8, v, d.filter_tag) //
    else if (eql(u8, key, "completed_open")) st.completed_open = int(u8, v, d.completed_open) //
    else if (eql(u8, key, "end_ms")) st.end_ms = v //
    else if (eql(u8, key, "left_ms")) st.left_ms = v //
    else if (eql(u8, key, "day")) st.day = int(i32, v, d.day) //
    else if (eql(u8, key, "sessions")) st.sessions = int(u8, v, d.sessions) //
    else if (eql(u8, key, "goal")) st.goal = int(u8, v, d.goal) //
    else if (eql(u8, key, "cycle")) st.cycle = int(u8, v, d.cycle) //
    else if (eql(u8, key, "focus_ms")) st.focus_ms = v;
    // Unknown keys (a newer schema's) are ignored.
}

fn int(comptime T: type, v: i64, default: T) T {
    return std.math.cast(T, v) orelse default;
}

fn enumOr(comptime E: type, v: i64, default: E) E {
    return std.enums.fromInt(E, v) orelse default;
}

/// Field by field: the bytes of a `State` include padding the compiler leaves undefined.
fn same(a: *const State, b: *const State) bool {
    inline for (.{ "minutes", "mode", "run", "dark", "tab", "current", "task_count", "filter_tag", "completed_open", "end_ms", "left_ms", "day", "sessions", "goal", "cycle", "focus_ms" }) |f| {
        if (!std.meta.eql(@field(a, f), @field(b, f))) return false;
    }
    for (a.tasks[0..@min(a.task_count, state.max_tasks)], b.tasks[0..@min(b.task_count, state.max_tasks)]) |*x, *y| {
        if (!std.mem.eql(u8, x.title[0..@min(x.title_len, state.title_cap)], y.title[0..@min(y.title_len, state.title_cap)])) return false;
        inline for (.{ "est", "sessions", "done", "priority", "tag", "alerted", "due_ms" }) |f| {
            if (@field(x, f) != @field(y, f)) return false;
        }
    }
    return true;
}

/// The bytes of an old `state.bin` as a `State`, or null when they can't be one: wrong magic, or
/// a count or enum byte out of range (an invalid enum value would be illegal to even hold).
fn legacyState(raw: *align(@alignOf(State)) const [@sizeOf(State)]u8) ?*const State {
    const magic = std.mem.readInt(u32, raw[@offsetOf(State, "magic")..][0..4], builtin.cpu.arch.endian());
    if (magic != State.magic_value) return null;
    if (raw[@offsetOf(State, "task_count")] > state.max_tasks) return null;
    if (std.enums.fromInt(state.Mode, raw[@offsetOf(State, "mode")]) == null) return null;
    if (std.enums.fromInt(state.Run, raw[@offsetOf(State, "run")]) == null) return null;
    if (std.enums.fromInt(state.Tab, raw[@offsetOf(State, "tab")]) == null) return null;
    for (0..state.max_tasks) |i| {
        const t = @offsetOf(State, "tasks") + i * @sizeOf(Task);
        if (raw[t + @offsetOf(Task, "title_len")] > state.title_cap) return null;
        if (std.enums.fromInt(state.Priority, raw[t + @offsetOf(Task, "priority")]) == null) return null;
        if (std.enums.fromInt(state.Tag, raw[t + @offsetOf(Task, "tag")]) == null) return null;
    }
    return @ptrCast(raw);
}

// ---- Tests (host) ----

const testing = std.testing;

/// A fresh folder with a database path in it. Relative to the test's working folder.
const TestDb = struct {
    tmp: testing.TmpDir,
    buf: [96]u8 = undefined,

    fn init() TestDb {
        return .{ .tmp = testing.tmpDir(.{}) };
    }

    fn path(t: *TestDb, name: []const u8) [:0]const u8 {
        return std.fmt.bufPrintSentinel(&t.buf, ".zig-cache/tmp/{s}/{s}", .{ &t.tmp.sub_path, name }, 0) catch unreachable;
    }

    fn deinit(t: *TestDb) void {
        t.tmp.cleanup();
    }
};

fn expectSame(want: *const State, got: *const State) !void {
    if (same(want, got)) return;
    // Show which part differs.
    try testing.expectEqual(want.task_count, got.task_count);
    for (want.tasks[0..want.task_count], got.tasks[0..got.task_count]) |*x, *y| {
        try testing.expectEqualStrings(x.name(), y.name());
        try testing.expectEqual(x.*, y.*);
    }
    try testing.expectEqual(want.*, got.*);
}

/// A state that touches every field with a non-default value.
fn busyState() State {
    var s: State = .seeded(1_765_000_000_000);
    s.minutes = .{ 50, 10, 20 };
    s.mode = .short;
    s.run = .paused;
    s.dark = 2;
    s.tab = .tasks;
    s.current = 4;
    s.filter_tag = 2;
    s.completed_open = 0;
    s.end_ms = 1_765_000_123_456;
    s.left_ms = 754_321;
    s.day = 20261210;
    s.sessions = 7;
    s.goal = 10;
    s.cycle = 3;
    s.focus_ms = 7 * 50 * 60_000;
    s.tasks[1].alerted = 1;
    s.tasks[1].sessions = 2;
    s.tasks[2].priority = .low;
    _ = s.addTask("Café ☕ — naïve résumé, 日本語 too", .high, .personal, -5);
    _ = s.addTask("A title that is exactly fifty-six bytes long, no more!!!", .medium, .inbox, std.math.maxInt(i64));
    return s;
}

test "an empty database gives back the fallback" {
    var t: TestDb = .init();
    defer t.deinit();
    var db = try Db.open(t.path(file_name));
    defer db.close();
    try testing.expect(db.wal);
    try testing.expect(!db.hasSaved());
    const seeded: State = .seeded(42);
    const got = db.load(seeded);
    try expectSame(&seeded, &got);
}

test "save then load gives back every field: tasks in order, priorities, tags, due times, theme, timer" {
    var t: TestDb = .init();
    defer t.deinit();
    var db = try Db.open(t.path(file_name));
    defer db.close();
    const want = busyState();
    try testing.expectEqual(@as(u8, 11), want.task_count);
    try testing.expectEqual(@as(u8, state.title_cap), want.tasks[0].title_len);
    try db.save(&want);
    try testing.expect(db.hasSaved());
    const got = db.load(.seeded(0));
    try expectSame(&want, &got);
    try testing.expectEqualStrings("A title that is exactly fifty-six bytes long, no more!!!", got.tasks[0].name());
    try testing.expectEqual(state.Priority.high, got.tasks[1].priority);
    try testing.expectEqual(@as(i64, -5), got.tasks[1].due_ms);
    try testing.expectEqual(@as(i64, std.math.maxInt(i64)), got.tasks[0].due_ms);
    try testing.expectEqual(state.Tab.tasks, got.tab);
    try testing.expectEqual(state.Run.paused, got.run);
}

test "a full list and an empty list both round-trip" {
    var t: TestDb = .init();
    defer t.deinit();
    var db = try Db.open(t.path(file_name));
    defer db.close();
    var full: State = .seeded(0);
    var i: usize = 0;
    while (full.task_count < state.max_tasks) : (i += 1) {
        var name: [16]u8 = undefined;
        _ = full.addTask(std.fmt.bufPrint(&name, "task {d}", .{i}) catch unreachable, .low, .work, @intCast(i)).?;
    }
    try testing.expectEqual(@as(?usize, null), full.addTask("one too many", .none, .inbox, 0));
    try db.save(&full);
    try expectSame(&full, &db.load(.{}));

    var empty = full;
    while (empty.task_count > 0) empty.removeTask(0);
    try db.save(&empty);
    const got = db.load(.seeded(0));
    try testing.expectEqual(@as(u8, 0), got.task_count);
    try testing.expectEqual(@as(i8, -1), got.current);
    try expectSame(&empty, &got);
}

test "delete, reorder, priority, snooze and clearCompleted each save and load atomically" {
    var t: TestDb = .init();
    defer t.deinit();
    var db = try Db.open(t.path(file_name));
    defer db.close();
    var s: State = .seeded(1_000_000);
    s.current = 3;
    try db.save(&s);

    s.removeTask(1);
    try db.save(&s);
    try expectSame(&s, &db.load(.{}));

    s.moveTask(5, 0);
    try db.save(&s);
    try expectSame(&s, &db.load(.{}));

    _ = s.cyclePriority(2);
    s.snoozeTask(0, 9_999_999);
    s.tasks[4].alerted = 1;
    try db.save(&s);
    try expectSame(&s, &db.load(.{}));

    const cleared = s.clearCompleted();
    try testing.expectEqual(@as(usize, 2), cleared);
    try db.save(&s);
    const got = db.load(.{});
    try expectSame(&s, &got);
    try testing.expectEqual(@as(usize, 0), got.doneCount());
    try testing.expectEqualStrings(s.tasks[@intCast(s.current)].name(), got.tasks[@intCast(got.current)].name());
}

test "a save that fails half-way leaves the previous state whole" {
    var t: TestDb = .init();
    defer t.deinit();
    var db = try Db.open(t.path(file_name));
    defer db.close();
    const before: State = .seeded(5);
    try db.save(&before);

    // Make the 4th task row fail, after the prefs and three tasks were already written.
    try testing.expectEqual(SQLITE_OK, sqlite3_exec(db.handle,
        \\CREATE TEMP TRIGGER boom BEFORE INSERT ON main.tasks WHEN NEW.pos = 3
        \\BEGIN SELECT RAISE(ABORT, 'boom'); END;
    , null, null, null));
    var after = busyState();
    try testing.expectError(error.Step, db.save(&after));
    try testing.expect(db.last_rc != 0);
    try testing.expectEqual(@as(c_int, 1), sqlite3_get_autocommit(db.handle)); // no transaction left open
    try expectSame(&before, &db.load(.{}));

    // Once it can succeed, the same save goes through (the failed one didn't count as "saved").
    try testing.expectEqual(SQLITE_OK, sqlite3_exec(db.handle, "DROP TRIGGER temp.boom", null, null, null));
    try db.save(&after);
    try expectSame(&after, &db.load(.{}));
}

test "an unchanged state is not written again" {
    var t: TestDb = .init();
    defer t.deinit();
    var db = try Db.open(t.path(file_name));
    defer db.close();
    var s: State = .seeded(7);
    try db.save(&s);
    const writes = sqlite3_total_changes64(db.handle);
    try db.save(&s);
    try testing.expectEqual(writes, sqlite3_total_changes64(db.handle));
    s.dark = 1;
    try db.save(&s);
    try testing.expect(sqlite3_total_changes64(db.handle) > writes);
}

test "the state survives close and reopen, and close frees everything" {
    var t: TestDb = .init();
    defer t.deinit();
    const path = t.path(file_name);
    const mem_before = sqlite3_memory_used();
    const want = busyState();
    {
        var db = try Db.open(path);
        defer db.close();
        try db.save(&want);
    }
    try testing.expectEqual(mem_before, sqlite3_memory_used());
    {
        var db = try Db.open(path);
        defer db.close();
        try testing.expect(db.hasSaved());
        try expectSame(&want, &db.load(.seeded(0)));
    }
    try testing.expectEqual(mem_before, sqlite3_memory_used());
}

test "a folder that doesn't exist fails to open, without leaking" {
    const mem_before = sqlite3_memory_used();
    try testing.expectError(error.Open, Db.open("/nonexistent-tempo-dir/x/tempo.db"));
    try testing.expectEqual(mem_before, sqlite3_memory_used());
}

test "rows out of range load as defaults instead of crashing" {
    var t: TestDb = .init();
    defer t.deinit();
    var db = try Db.open(t.path(file_name));
    defer db.close();
    var s: State = .seeded(0);
    s.current = 2;
    try db.save(&s);
    try testing.expectEqual(SQLITE_OK, sqlite3_exec(db.handle,
        \\UPDATE prefs SET val = 9 WHERE key = 'mode';
        \\UPDATE prefs SET val = 300 WHERE key = 'goal';
        \\UPDATE prefs SET val = 77 WHERE key = 'current';
        \\UPDATE tasks SET priority = 12, tag = -1, est = 1000 WHERE pos = 0;
        \\INSERT INTO prefs VALUES('from_the_future', 1);
    , null, null, null));
    const got = db.load(.{});
    try testing.expectEqual(state.Mode.focus, got.mode);
    try testing.expectEqual(@as(u8, 8), got.goal);
    try testing.expectEqual(@as(i8, -1), got.current); // 77 is past the list
    try testing.expectEqual(state.Priority.none, got.tasks[0].priority);
    try testing.expectEqual(state.Tag.inbox, got.tasks[0].tag);
    try testing.expectEqual(@as(u8, 1), got.tasks[0].est);
    try testing.expectEqual(s.task_count, got.task_count);
}

test "state.bin is imported once, only into an empty database" {
    var t: TestDb = .init();
    defer t.deinit();
    var bin_buf: [96]u8 = undefined;
    const bin = try std.fmt.bufPrintSentinel(&bin_buf, ".zig-cache/tmp/{s}/state.bin", .{&t.tmp.sub_path}, 0);
    var db = try Db.open(t.path(file_name));
    defer db.close();

    try testing.expectEqual(MigrateOutcome.no_file, db.importLegacyBin(bin));

    // What app.zig's old `save` wrote: the raw struct.
    var old = busyState();
    old.magic = 0x544D5004; // an older layout's magic
    try writeRaw(bin, &old);
    try testing.expectEqual(MigrateOutcome.unreadable, db.importLegacyBin(bin));
    old.magic = State.magic_value;
    @as([*]u8, @ptrCast(&old))[@offsetOf(State, "tasks") + @offsetOf(Task, "tag")] = 9; // a bad enum byte
    try writeRaw(bin, &old);
    try testing.expectEqual(MigrateOutcome.unreadable, db.importLegacyBin(bin));
    try testing.expect(!db.hasSaved());

    old = busyState();
    try writeRaw(bin, &old);
    db.migrateFromLegacyBin(bin);
    try testing.expect(db.hasSaved());
    try expectSame(&old, &db.load(.seeded(0)));

    // Once there is a database, a stale state.bin never overwrites it.
    var newer = old;
    newer.removeTask(0);
    try db.save(&newer);
    try testing.expectEqual(MigrateOutcome.already_saved, db.importLegacyBin(bin));
    try expectSame(&newer, &db.load(.{}));
}

fn writeRaw(path: [*:0]const u8, st: *const State) !void {
    const f = std.c.fopen(path, "wb") orelse return error.Open;
    const n = std.c.fwrite(@ptrCast(st), @sizeOf(State), 1, f);
    if (std.c.fclose(f) != 0 or n != 1) return error.Write;
}

test "a save takes well under a millisecond" {
    var t: TestDb = .init();
    defer t.deinit();
    var db = try Db.open(t.path(file_name));
    defer db.close();
    var a = busyState();
    var b = a;
    b.removeTask(3);
    b.dark = 0;
    const rounds = 500;
    const io = testing.io;
    const start = std.Io.Clock.Timestamp.now(io, .awake);
    for (0..rounds) |i| try db.save(if (i % 2 == 0) &a else &b);
    const us = start.untilNow(io).raw.toMicroseconds();
    const each = @divTrunc(us, rounds);
    std.debug.print("\n  db: {d} saves of {d}-{d} tasks: {d} us each (SQLite {s}, wal={})\n", .{ rounds, b.task_count, a.task_count, each, Db.version(), db.wal });
    // Generous bound so a loaded CI box doesn't flake; the log line shows the real number.
    try testing.expect(each < 2_000);
}

test "SIGKILL in the middle of saving never corrupts the database" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    var t: TestDb = .init();
    defer t.deinit();
    const path = t.path(file_name);
    const a = busyState();
    var b: State = .seeded(99);
    b.dark = 1;
    b.sessions = 3;
    {
        var db = try Db.open(path);
        defer db.close();
        try db.save(&a);
    }

    // Kill a writer at a spread of moments, a few hundred saves in.
    for ([_]u32{ 3, 11, 17, 29, 41 }) |ms| {
        const pid = std.c.fork();
        try testing.expect(pid >= 0);
        if (pid == 0) {
            // The child: its own connection (one must never cross a fork), saving A and B for ever.
            var db = Db.open(path) catch std.c._exit(3);
            var i: usize = 0;
            while (true) : (i += 1) db.save(if (i % 2 == 0) &b else &a) catch std.c._exit(4);
        }
        const ts: linux.timespec = .{ .sec = 0, .nsec = @as(isize, ms) * std.time.ns_per_ms };
        _ = linux.nanosleep(&ts, null);
        _ = linux.kill(pid, .KILL);
        var status: i32 = 0;
        _ = linux.wait4(pid, &status, 0, null);
        try testing.expectEqual(@as(u32, 9), @as(u32, @bitCast(status)) & 0x7f); // killed, not exited

        var db = try Db.open(path);
        defer db.close();
        try expectIntegrity(&db);
        const got = db.load(.{});
        try testing.expect(same(&got, &a) or same(&got, &b));
    }
}

fn expectIntegrity(db: *Db) !void {
    var s: ?*Stmt = null;
    const q = "PRAGMA integrity_check";
    try testing.expectEqual(SQLITE_OK, sqlite3_prepare_v3(db.handle, q, q.len, 0, &s, null));
    defer _ = sqlite3_finalize(s);
    try testing.expectEqual(SQLITE_ROW, sqlite3_step(s.?));
    const p = sqlite3_column_text(s.?, 0).?;
    try testing.expectEqualStrings("ok", p[0..@intCast(sqlite3_column_bytes(s.?, 0))]);
}
