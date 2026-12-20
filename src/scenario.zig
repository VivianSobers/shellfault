//! Lua scenarios: a `shellfault.lua` file that returns a table describing the fixture, what to ignore or
//! normalize when comparing states, probes, stubs, effects that must happen once, and hooks that choose
//! faults and override verdicts. The file runs in a sandboxed Lua state.
const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const c = @import("c");
const manifest = @import("manifest.zig");
const case = @import("case.zig");

pub const Stub = struct {
    cmd: []const u8,
    stdout: ?[]const u8 = null,
    status: ?u8 = null,
    /// Absolute path of a Bash file that defines the command as a function.
    bash: ?[]const u8 = null,
};

/// A `once` or `optional` entry: a command and a Lua pattern matched against its arguments.
pub const Effect = struct {
    cmd: []const u8,
    match: []const u8,
};

pub const Probe = struct {
    name: []const u8,
    command: []const u8,
};

pub const Normalizer = struct {
    glob: []const u8,
    ref: c_int,
};

pub const Fixture = union(enum) {
    none,
    /// Absolute path of a directory to copy.
    dir: []const u8,
    /// Registry reference of a function that receives the `sf` API.
    func: c_int,
};

pub const allowed_keys = [_][:0]const u8{
    "script", "args", "fixture", "ignore", "normalize", "probes", "stubs", "once", "optional", "select", "check",
};

pub var err_msg: []const u8 = "";
var err_buf: [1024]u8 = undefined;

fn fail(comptime fmt: []const u8, args: anytype) error{Scenario} {
    err_msg = std.fmt.bufPrint(&err_buf, fmt, args) catch "scenario error";
    return error.Scenario;
}

/// Copies the Lua error on top of the stack into `err_msg` and pops it.
fn failFromLua(l: *c.lua_State, what: []const u8) error{Scenario} {
    var len: usize = 0;
    const p = c.lua_tolstring(l, -1, &len);
    const msg: []const u8 = if (p != null) p[0..len] else "(no message)";
    const e = fail("{s}: {s}", .{ what, msg });
    c.lua_settop(l, -2);
    return e;
}

/// True for a path relative to a root that stays inside it.
pub fn isContainedPath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/') return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

fn upvalueString(l: *c.lua_State, i: c_int) []const u8 {
    var len: usize = 0;
    const p = c.lua_tolstring(l, c.lua_upvalueindex(i), &len);
    return p[0..len];
}

fn argString(l: *c.lua_State, i: c_int) ?[]const u8 {
    if (c.lua_type(l, i) != c.LUA_TSTRING) return null;
    var len: usize = 0;
    const p = c.lua_tolstring(l, i, &len);
    return p[0..len];
}

fn raise(l: *c.lua_State, comptime fmt: []const u8, args: anytype) c_int {
    var buf: [1024]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch "error";
    _ = c.lua_pushlstring(l, msg.ptr, msg.len);
    return c.lua_error(l);
}

fn joinZ(buf: []u8, root: []const u8, rel: []const u8) ?[:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/{s}", .{ root, rel }, 0) catch null;
}

fn readWhole(path_z: [:0]const u8, out: *std.ArrayList(u8), gpa: Allocator) !void {
    const fd = std.c.open(path_z.ptr, .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (fd < 0) return error.FileNotFound;
    defer _ = std.c.close(fd);
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = std.c.read(fd, &buf, buf.len);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try out.appendSlice(gpa, buf[0..@intCast(n)]);
    }
}

fn writeWhole(path_z: [:0]const u8, data: []const u8, mode: std.c.mode_t) !void {
    const fd = std.c.open(path_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, mode);
    if (fd < 0) return error.CannotOpenFile;
    defer _ = std.c.close(fd);
    var off: usize = 0;
    while (off < data.len) {
        const n = std.c.write(fd, data.ptr + off, data.len - off);
        if (n <= 0) return error.WriteFailed;
        off += @intCast(n);
    }
}

/// `read(path)` for the sandbox's dofile: a file inside the scenario directory (upvalue 1).
fn luaRead(lp: ?*c.lua_State) callconv(.c) c_int {
    const l = lp.?;
    const rel = argString(l, 1) orelse return raise(l, "expected a path", .{});
    if (!isContainedPath(rel)) return raise(l, "path outside the scenario directory: {s}", .{rel});
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_z = joinZ(&buf, upvalueString(l, 1), rel) orelse return raise(l, "path too long", .{});
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.heap.c_allocator);
    readWhole(path_z, &out, std.heap.c_allocator) catch return raise(l, "cannot read {s}", .{rel});
    _ = c.lua_pushlstring(l, out.items.ptr, out.items.len);
    return 1;
}

/// `glob(pattern, path)`: the same matcher shellfault uses for ignore rules.
fn luaGlob(lp: ?*c.lua_State) callconv(.c) c_int {
    const l = lp.?;
    const pattern = argString(l, 1) orelse return raise(l, "glob: expected a pattern", .{});
    const path = argString(l, 2) orelse return raise(l, "glob: expected a path", .{});
    c.lua_pushboolean(l, @intFromBool(manifest.matchGlob(pattern, path)));
    return 1;
}

/// Creates each directory of `rel` under `root`, like mkdir -p. False when a path is too long.
fn mkdirs(root: []const u8, rel: []const u8) bool {
    var i: usize = 0;
    while (i <= rel.len) : (i += 1) {
        if (i == rel.len or rel[i] == '/') {
            if (i == 0) continue;
            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const p = joinZ(&buf, root, rel[0..i]) orelse return false;
            _ = std.c.mkdir(p.ptr, 0o755);
        }
    }
    return true;
}

/// The directory part of a relative path, or "" for a bare name.
fn parentOf(rel: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, rel, '/') orelse return "";
    return rel[0..slash];
}

/// sf.mkdir(path): upvalue 1 is the fixture directory.
fn sfMkdir(lp: ?*c.lua_State) callconv(.c) c_int {
    const l = lp.?;
    const rel = argString(l, 1) orelse return raise(l, "sf.mkdir: expected a path", .{});
    if (!isContainedPath(rel)) return raise(l, "sf.mkdir: path outside the fixture: {s}", .{rel});
    if (!mkdirs(upvalueString(l, 1), rel)) return raise(l, "path too long", .{});
    return 0;
}

/// sf.write(path, text): upvalue 1 is the fixture directory.
fn sfWrite(lp: ?*c.lua_State) callconv(.c) c_int {
    const l = lp.?;
    const rel = argString(l, 1) orelse return raise(l, "sf.write: expected a path", .{});
    const text = argString(l, 2) orelse return raise(l, "sf.write: expected text", .{});
    if (!isContainedPath(rel)) return raise(l, "sf.write: path outside the fixture: {s}", .{rel});
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const p = joinZ(&buf, upvalueString(l, 1), rel) orelse return raise(l, "path too long", .{});
    if (!mkdirs(upvalueString(l, 1), parentOf(rel))) return raise(l, "path too long", .{});
    writeWhole(p, text, 0o644) catch return raise(l, "sf.write: cannot write {s}", .{rel});
    return 0;
}

/// sf.copy(src, dst): src inside the scenario directory (upvalue 2), dst inside the fixture (upvalue 1).
fn sfCopy(lp: ?*c.lua_State) callconv(.c) c_int {
    const l = lp.?;
    const src = argString(l, 1) orelse return raise(l, "sf.copy: expected a source path", .{});
    const dst = argString(l, 2) orelse return raise(l, "sf.copy: expected a destination path", .{});
    if (!isContainedPath(src)) return raise(l, "sf.copy: source outside the scenario directory: {s}", .{src});
    if (!isContainedPath(dst)) return raise(l, "sf.copy: destination outside the fixture: {s}", .{dst});
    var sbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const sp = joinZ(&sbuf, upvalueString(l, 2), src) orelse return raise(l, "path too long", .{});
    var dbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dp = joinZ(&dbuf, upvalueString(l, 1), dst) orelse return raise(l, "path too long", .{});
    if (!mkdirs(upvalueString(l, 1), parentOf(dst))) return raise(l, "path too long", .{});
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.heap.c_allocator);
    readWhole(sp, &out, std.heap.c_allocator) catch return raise(l, "sf.copy: cannot read {s}", .{src});
    // Keep the executable bit, the part of the mode a fixture usually needs.
    const mode: std.c.mode_t = if (std.c.access(sp.ptr, std.c.X_OK) == 0) 0o755 else 0o644;
    writeWhole(dp, out.items, mode) catch return raise(l, "sf.copy: cannot write {s}", .{dst});
    _ = std.c.chmod(dp.ptr, mode);
    return 0;
}

/// sf.chmod(path, mode): mode as a number such as 493 or a string such as "755".
fn sfChmod(lp: ?*c.lua_State) callconv(.c) c_int {
    const l = lp.?;
    const rel = argString(l, 1) orelse return raise(l, "sf.chmod: expected a path", .{});
    if (!isContainedPath(rel)) return raise(l, "sf.chmod: path outside the fixture: {s}", .{rel});
    var mode: std.c.mode_t = 0;
    if (c.lua_type(l, 2) == c.LUA_TSTRING) {
        const s = argString(l, 2).?;
        mode = std.fmt.parseInt(std.c.mode_t, s, 8) catch return raise(l, "sf.chmod: bad mode {s}", .{s});
    } else if (c.lua_isinteger(l, 2) != 0) {
        mode = @intCast(c.lua_tointegerx(l, 2, null));
    } else return raise(l, "sf.chmod: expected a mode", .{});
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const p = joinZ(&buf, upvalueString(l, 1), rel) orelse return raise(l, "path too long", .{});
    if (std.c.chmod(p.ptr, mode) != 0) return raise(l, "sf.chmod: cannot change {s}", .{rel});
    return 0;
}

/// Runs before the scenario: removes everything that reaches outside the scenario directory.
const sandbox_prelude =
    \\local read, glob = ...
    \\io = nil
    \\package = nil
    \\require = nil
    \\debug = nil
    \\loadfile = nil
    \\collectgarbage = nil
    \\local o = os
    \\os = { time = o.time, clock = o.clock, date = o.date, difftime = o.difftime, getenv = o.getenv }
    \\local raw_load = load
    \\load = function(chunk, name, mode, env)
    \\  return raw_load(chunk, name, "t", env)
    \\end
    \\dofile = function(path)
    \\  local text = read(path)
    \\  local fn, err = raw_load(text, "@" .. path, "t")
    \\  if not fn then error(err, 2) end
    \\  return fn()
    \\end
    \\sf_glob = glob
    \\
    \\-- Point and call lists for select(): arrays with methods.
    \\local Points = {}
    \\Points.__index = Points
    \\function Points:all()
    \\  local out = setmetatable({}, Points)
    \\  for i, p in ipairs(self) do out[i] = p end
    \\  return out
    \\end
    \\function Points:first_and_last_per_line()
    \\  local first, last = {}, {}
    \\  for i, p in ipairs(self) do
    \\    local k = p.file .. ":" .. p.line
    \\    if first[k] == nil then first[k] = i end
    \\    last[k] = i
    \\  end
    \\  local out = setmetatable({}, Points)
    \\  for i, p in ipairs(self) do
    \\    local k = p.file .. ":" .. p.line
    \\    if first[k] == i or last[k] == i then out[#out + 1] = p end
    \\  end
    \\  return out
    \\end
    \\function Points:in_file(f)
    \\  local out = setmetatable({}, Points)
    \\  for _, p in ipairs(self) do
    \\    if p.file == f or p.file:sub(-#f - 1) == "/" .. f then out[#out + 1] = p end
    \\  end
    \\  return out
    \\end
    \\local Calls = {}
    \\Calls.__index = Calls
    \\function Calls:all()
    \\  local out = setmetatable({}, Calls)
    \\  for i, c in ipairs(self) do out[i] = c end
    \\  return out
    \\end
    \\function Calls:named(cmd)
    \\  local out = setmetatable({}, Calls)
    \\  for _, c in ipairs(self) do
    \\    if c.command == cmd then out[#out + 1] = c end
    \\  end
    \\  return out
    \\end
    \\sf_points_mt, sf_calls_mt = Points, Calls
    \\
    \\-- The diff a check() hook sees.
    \\local Diff = {}
    \\Diff.__index = Diff
    \\function Diff:paths()
    \\  local out = {}
    \\  for i, ch in ipairs(self.changes) do out[i] = ch.path end
    \\  return out
    \\end
    \\function Diff:only(pattern)
    \\  for _, ch in ipairs(self.changes) do
    \\    if not glob(pattern, ch.path) then return false end
    \\  end
    \\  return true
    \\end
    \\sf_diff_mt = Diff
;

/// A crash point as select() and check() see it.
pub const PointInfo = struct {
    id: []const u8,
    file: []const u8,
    line: u32,
    funcs: []const u8,
    command: []const u8,
};

/// A call that a failure trial can fail, as select() sees it: the k-th call of `command`.
pub const CallInfo = struct {
    command: []const u8,
    call: u32,
    id: []const u8,
    file: []const u8,
    line: u32,
};

pub const CallKey = struct {
    command: []const u8,
    call: u32,
};

/// What select() chose; a null list keeps the default selection.
pub const Selected = struct {
    points: ?[]const []const u8 = null,
    calls: ?[]const CallKey = null,

    pub fn deinit(self: Selected, gpa: Allocator) void {
        if (self.points) |ps| {
            for (ps) |p| gpa.free(p);
            gpa.free(ps);
        }
        if (self.calls) |cs| {
            for (cs) |k| gpa.free(k.command);
            gpa.free(cs);
        }
    }

    pub fn hasPoint(self: Selected, id: []const u8) bool {
        for (self.points orelse return true) |p| {
            if (std.mem.eql(u8, p, id)) return true;
        }
        return false;
    }

    pub fn hasCall(self: Selected, command: []const u8, call: u32) bool {
        for (self.calls orelse return true) |k| {
            if (k.call == call and std.mem.eql(u8, k.command, command)) return true;
        }
        return false;
    }
};

pub const ChangeInfo = struct {
    path: []const u8,
    what: []const u8,
};

/// What check() sees of one trial.
pub const CheckInfo = struct {
    verdict: []const u8,
    mode: []const u8,
    boundary: ?PointInfo,
    /// The failed command, in failure trials.
    command: ?[]const u8 = null,
    changes: []const ChangeInfo,
};

/// Names a check() hook may return.
pub const verdict_names = [_][]const u8{ "PASS", "SILENT", "STUCK", "DRIFT", "DOUBLE", "ESCAPED", "DIVERGED", "TIMEOUT" };

fn setString(l: *c.lua_State, key: [:0]const u8, value: []const u8) void {
    _ = c.lua_pushlstring(l, value.ptr, value.len);
    c.lua_setfield(l, -2, key);
}

fn setInt(l: *c.lua_State, key: [:0]const u8, value: anytype) void {
    c.lua_pushinteger(l, @intCast(value));
    c.lua_setfield(l, -2, key);
}

fn pushPoint(l: *c.lua_State, p: PointInfo) void {
    c.lua_createtable(l, 0, 5);
    setString(l, "id", p.id);
    setString(l, "file", p.file);
    setInt(l, "line", p.line);
    setString(l, "funcs", p.funcs);
    setString(l, "command", p.command);
}

pub const Scenario = struct {
    arena: std.heap.ArenaAllocator,
    l: *c.lua_State,
    path: []const u8,
    dir: []const u8,
    sha256: [64]u8,
    script: ?[]const u8 = null,
    args: ?[]const []const u8 = null,
    fixture: Fixture = .none,
    ignore: []const []const u8 = &.{},
    normalize: []const Normalizer = &.{},
    probes: []const Probe = &.{},
    stubs: []const Stub = &.{},
    once: []const Effect = &.{},
    optional: []const Effect = &.{},
    select_ref: ?c_int = null,
    check_ref: ?c_int = null,

    pub fn deinit(self: *Scenario, gpa: Allocator) void {
        c.lua_close(self.l);
        self.arena.deinit();
        gpa.destroy(self);
    }

    fn str(self: *Scenario, idx: c_int) ![]const u8 {
        var len: usize = 0;
        const p = c.lua_tolstring(self.l, idx, &len);
        return self.arena.allocator().dupe(u8, p[0..len]);
    }

    /// The scenario directory joined with a relative path from the scenario.
    fn resolve(self: *Scenario, rel: []const u8) ![]const u8 {
        if (std.fs.path.isAbsolute(rel)) return self.arena.allocator().dupe(u8, rel);
        return std.fs.path.join(self.arena.allocator(), &.{ self.dir, rel });
    }

    /// Runs the fixture function into `dest`, a new empty directory.
    pub fn buildFixture(self: *Scenario, dest: []const u8) !void {
        const ref = switch (self.fixture) {
            .func => |r| r,
            else => return,
        };
        const l = self.l;
        _ = c.lua_rawgeti(l, c.LUA_REGISTRYINDEX, ref);
        c.lua_createtable(l, 0, 4);
        const fns = [_]struct { name: [*:0]const u8, f: c.lua_CFunction, ups: c_int }{
            .{ .name = "mkdir", .f = sfMkdir, .ups = 1 },
            .{ .name = "write", .f = sfWrite, .ups = 1 },
            .{ .name = "chmod", .f = sfChmod, .ups = 1 },
            .{ .name = "copy", .f = sfCopy, .ups = 2 },
        };
        for (fns) |f| {
            _ = c.lua_pushlstring(l, dest.ptr, dest.len);
            if (f.ups == 2) _ = c.lua_pushlstring(l, self.dir.ptr, self.dir.len);
            c.lua_pushcclosure(l, f.f, f.ups);
            c.lua_setfield(l, -2, f.name);
        }
        if (c.lua_pcallk(l, 1, 0, 0, 0, null) != c.LUA_OK) return failFromLua(l, "fixture");
    }

    /// The text after the normalizer for `rel`, or null when no normalizer applies.
    pub fn normalizeText(self: *Scenario, gpa: Allocator, rel: []const u8, text: []const u8) !?[]u8 {
        for (self.normalize) |n| {
            if (!manifest.matchGlob(n.glob, rel)) continue;
            const l = self.l;
            _ = c.lua_rawgeti(l, c.LUA_REGISTRYINDEX, n.ref);
            _ = c.lua_pushlstring(l, text.ptr, text.len);
            if (c.lua_pcallk(l, 1, 1, 0, 0, null) != c.LUA_OK) return failFromLua(l, "normalize");
            defer c.lua_settop(l, -2);
            if (c.lua_type(l, -1) != c.LUA_TSTRING) return fail("normalize[\"{s}\"] must return a string", .{n.glob});
            var len: usize = 0;
            const p = c.lua_tolstring(l, -1, &len);
            return try gpa.dupe(u8, p[0..len]);
        }
        return null;
    }

    /// string.find(text, pattern) with Lua patterns, as `once` and `optional` entries use them.
    pub fn findPattern(self: *Scenario, text: []const u8, pattern: []const u8) !bool {
        const l = self.l;
        _ = c.lua_getglobal(l, "string");
        _ = c.lua_getfield(l, -1, "find");
        _ = c.lua_pushlstring(l, text.ptr, text.len);
        _ = c.lua_pushlstring(l, pattern.ptr, pattern.len);
        if (c.lua_pcallk(l, 2, 1, 0, 0, null) != c.LUA_OK) {
            const e = failFromLua(l, "pattern");
            c.lua_settop(l, -2);
            return e;
        }
        const found = c.lua_type(l, -1) != c.LUA_TNIL;
        c.lua_settop(l, -3);
        return found;
    }

    /// Calls `select(points, calls)` and returns what it chose. A list left out (nil) keeps the command
    /// line's selection for that mode.
    pub fn select(self: *Scenario, gpa: Allocator, pts: []const PointInfo, calls: []const CallInfo) !Selected {
        const ref = self.select_ref orelse return .{};
        const l = self.l;
        const top = c.lua_gettop(l);
        defer c.lua_settop(l, top);
        _ = c.lua_rawgeti(l, c.LUA_REGISTRYINDEX, ref);
        c.lua_createtable(l, @intCast(pts.len), 0);
        for (pts, 1..) |p, i| {
            pushPoint(l, p);
            c.lua_rawseti(l, -2, @intCast(i));
        }
        _ = c.lua_getglobal(l, "sf_points_mt");
        _ = c.lua_setmetatable(l, -2);
        c.lua_createtable(l, @intCast(calls.len), 0);
        for (calls, 1..) |cl, i| {
            c.lua_createtable(l, 0, 5);
            setString(l, "command", cl.command);
            setInt(l, "call", cl.call);
            setString(l, "id", cl.id);
            setString(l, "file", cl.file);
            setInt(l, "line", cl.line);
            c.lua_rawseti(l, -2, @intCast(i));
        }
        _ = c.lua_getglobal(l, "sf_calls_mt");
        _ = c.lua_setmetatable(l, -2);
        if (c.lua_pcallk(l, 2, 2, 0, 0, null) != c.LUA_OK) return failFromLua(l, "select");

        var out: Selected = .{};
        errdefer out.deinit(gpa);
        // Results sit at -2 (points) and -1 (calls).
        if (c.lua_type(l, -2) != c.LUA_TNIL) {
            if (c.lua_type(l, -2) != c.LUA_TTABLE) return fail("select must return a list of points", .{});
            const n: usize = @intCast(c.lua_rawlen(l, -2));
            const ids = try gpa.alloc([]const u8, n);
            var filled: usize = 0;
            errdefer {
                for (ids[0..filled]) |id| gpa.free(id);
                gpa.free(ids);
            }
            for (ids, 1..) |*id, i| {
                _ = c.lua_rawgeti(l, -2, @intCast(i));
                defer c.lua_settop(l, -2);
                if (c.lua_type(l, -1) != c.LUA_TTABLE) return fail("select: entry {d} of the points list is not a point", .{i});
                _ = c.lua_getfield(l, -1, "id");
                defer c.lua_settop(l, -2);
                if (c.lua_type(l, -1) != c.LUA_TSTRING) return fail("select: entry {d} of the points list has no id", .{i});
                var len: usize = 0;
                const ptr = c.lua_tolstring(l, -1, &len);
                id.* = try gpa.dupe(u8, ptr[0..len]);
                filled += 1;
            }
            out.points = ids;
        }
        if (c.lua_type(l, -1) != c.LUA_TNIL) {
            if (c.lua_type(l, -1) != c.LUA_TTABLE) return fail("select must return a list of calls", .{});
            const n: usize = @intCast(c.lua_rawlen(l, -1));
            const keys = try gpa.alloc(CallKey, n);
            var filled: usize = 0;
            errdefer {
                for (keys[0..filled]) |k| gpa.free(k.command);
                gpa.free(keys);
            }
            for (keys, 1..) |*k, i| {
                _ = c.lua_rawgeti(l, -1, @intCast(i));
                defer c.lua_settop(l, -2);
                if (c.lua_type(l, -1) != c.LUA_TTABLE) return fail("select: entry {d} of the calls list is not a call", .{i});
                _ = c.lua_getfield(l, -1, "command");
                if (c.lua_type(l, -1) != c.LUA_TSTRING) {
                    c.lua_settop(l, -2);
                    return fail("select: entry {d} of the calls list has no command", .{i});
                }
                var len: usize = 0;
                const ptr = c.lua_tolstring(l, -1, &len);
                const cmd = try gpa.dupe(u8, ptr[0..len]);
                c.lua_settop(l, -2);
                _ = c.lua_getfield(l, -1, "call");
                var isnum: c_int = 0;
                const k_num = c.lua_tointegerx(l, -1, &isnum);
                c.lua_settop(l, -2);
                if (isnum == 0 or k_num < 1) {
                    gpa.free(cmd);
                    return fail("select: entry {d} of the calls list has no call number", .{i});
                }
                k.* = .{ .command = cmd, .call = @intCast(k_num) };
                filled += 1;
            }
            out.calls = keys;
        }
        return out;
    }

    /// Calls `check(trial)`. Returns the verdict it gave, or null when it returned nothing.
    pub fn check(self: *Scenario, info: CheckInfo) !?[]const u8 {
        const ref = self.check_ref orelse return null;
        const l = self.l;
        const top = c.lua_gettop(l);
        defer c.lua_settop(l, top);
        _ = c.lua_rawgeti(l, c.LUA_REGISTRYINDEX, ref);
        c.lua_createtable(l, 0, 4);
        setString(l, "verdict", info.verdict);
        setString(l, "mode", info.mode);
        if (info.boundary) |b| {
            pushPoint(l, b);
            c.lua_setfield(l, -2, "boundary");
        }
        if (info.command) |cmd| setString(l, "command", cmd);
        c.lua_createtable(l, 0, 1);
        c.lua_createtable(l, @intCast(info.changes.len), 0);
        for (info.changes, 1..) |ch, i| {
            c.lua_createtable(l, 0, 2);
            setString(l, "path", ch.path);
            setString(l, "what", ch.what);
            c.lua_rawseti(l, -2, @intCast(i));
        }
        c.lua_setfield(l, -2, "changes");
        _ = c.lua_getglobal(l, "sf_diff_mt");
        _ = c.lua_setmetatable(l, -2);
        c.lua_setfield(l, -2, "diff");
        if (c.lua_pcallk(l, 1, 1, 0, 0, null) != c.LUA_OK) return failFromLua(l, "check");
        switch (c.lua_type(l, -1)) {
            c.LUA_TNIL => return null,
            c.LUA_TSTRING => {
                var len: usize = 0;
                const ptr = c.lua_tolstring(l, -1, &len);
                const text = ptr[0..len];
                for (verdict_names) |name| {
                    if (std.mem.eql(u8, name, text)) return name;
                }
                return fail("check returned \"{s}\", which is not a verdict", .{text});
            },
            else => return fail("check must return a verdict name or nil", .{}),
        }
    }

    pub fn matchesEffect(self: *Scenario, entries: []const Effect, cmd: []const u8, args: []const u8) !bool {
        for (entries) |e| {
            if (!std.mem.eql(u8, e.cmd, cmd)) continue;
            if (try self.findPattern(args, e.match)) return true;
        }
        return false;
    }
};

fn checkType(l: *c.lua_State, key: []const u8, want: c_int, what: []const u8) !void {
    if (c.lua_type(l, -1) != want) return fail("scenario key \"{s}\" must be {s}", .{ key, what });
}

fn stringList(s: *Scenario, key: []const u8) ![]const []const u8 {
    const l = s.l;
    try checkType(l, key, c.LUA_TTABLE, "a list of strings");
    const n: usize = @intCast(c.lua_rawlen(l, -1));
    const out = try s.arena.allocator().alloc([]const u8, n);
    for (out, 1..) |*o, i| {
        _ = c.lua_rawgeti(l, -1, @intCast(i));
        if (c.lua_type(l, -1) != c.LUA_TSTRING) {
            c.lua_settop(l, -2);
            return fail("scenario key \"{s}\" must be a list of strings", .{key});
        }
        o.* = try s.str(-1);
        c.lua_settop(l, -2);
    }
    return out;
}

fn effectList(s: *Scenario, key: []const u8) ![]const Effect {
    const l = s.l;
    try checkType(l, key, c.LUA_TTABLE, "a list of { cmd = ..., match = ... } tables");
    const n: usize = @intCast(c.lua_rawlen(l, -1));
    const out = try s.arena.allocator().alloc(Effect, n);
    for (out, 1..) |*o, i| {
        _ = c.lua_rawgeti(l, -1, @intCast(i));
        defer c.lua_settop(l, -2);
        if (c.lua_type(l, -1) != c.LUA_TTABLE) return fail("entries of \"{s}\" must be tables", .{key});
        _ = c.lua_getfield(l, -1, "cmd");
        if (c.lua_type(l, -1) != c.LUA_TSTRING) {
            c.lua_settop(l, -2);
            return fail("entries of \"{s}\" need cmd", .{key});
        }
        o.cmd = try s.str(-1);
        c.lua_settop(l, -2);
        _ = c.lua_getfield(l, -1, "match");
        o.match = if (c.lua_type(l, -1) == c.LUA_TSTRING) try s.str(-1) else "";
        c.lua_settop(l, -2);
    }
    return out;
}

/// Loads and checks a scenario file. The returned scenario owns its Lua state.
pub fn load(gpa: Allocator, io: std.Io, path_in: []const u8) !*Scenario {
    err_msg = "";
    const self = try gpa.create(Scenario);
    errdefer gpa.destroy(self);
    self.* = .{
        .arena = std.heap.ArenaAllocator.init(gpa),
        .l = undefined,
        .path = "",
        .dir = "",
        .sha256 = undefined,
    };
    errdefer self.arena.deinit();
    const a = self.arena.allocator();

    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real_len = std.Io.Dir.cwd().realPathFile(io, path_in, &real_buf) catch return fail("cannot open scenario {s}", .{path_in});
    self.path = try a.dupe(u8, real_buf[0..real_len]);
    self.dir = std.fs.path.dirname(self.path) orelse "/";

    const text = std.Io.Dir.cwd().readFileAlloc(io, self.path, a, .limited(16 * 1024 * 1024)) catch return fail("cannot read scenario {s}", .{path_in});
    self.sha256 = case.sha256Hex(text);

    const l = c.luaL_newstate() orelse return error.OutOfMemory;
    self.l = l;
    errdefer c.lua_close(l);
    c.luaL_openlibs(l);

    if (c.luaL_loadbufferx(l, sandbox_prelude.ptr, sandbox_prelude.len, "=sandbox", "t") != c.LUA_OK) return failFromLua(l, "sandbox");
    _ = c.lua_pushlstring(l, self.dir.ptr, self.dir.len);
    c.lua_pushcclosure(l, luaRead, 1);
    c.lua_pushcclosure(l, luaGlob, 0);
    if (c.lua_pcallk(l, 2, 0, 0, 0, null) != c.LUA_OK) return failFromLua(l, "sandbox");

    const chunk_name = try std.fmt.allocPrintSentinel(a, "@{s}", .{std.fs.path.basename(self.path)}, 0);
    if (c.luaL_loadbufferx(l, text.ptr, text.len, chunk_name.ptr, "t") != c.LUA_OK) return failFromLua(l, "scenario");
    if (c.lua_pcallk(l, 0, 1, 0, 0, null) != c.LUA_OK) return failFromLua(l, "scenario");
    if (c.lua_type(l, -1) != c.LUA_TTABLE) return fail("the scenario must return a table", .{});

    // Unknown keys are mistakes, not extensions.
    c.lua_pushnil(l);
    while (c.lua_next(l, -2) != 0) {
        if (c.lua_type(l, -2) != c.LUA_TSTRING) return fail("scenario keys must be names", .{});
        var klen: usize = 0;
        const kp = c.lua_tolstring(l, -2, &klen);
        const key = kp[0..klen];
        var known = false;
        for (allowed_keys) |k| {
            if (std.mem.eql(u8, k, key)) known = true;
        }
        if (!known) return fail("unknown scenario key \"{s}\"", .{key});
        c.lua_settop(l, -2);
    }

    const tbl = c.lua_gettop(l);
    inline for (allowed_keys) |key| {
        _ = c.lua_getfield(l, tbl, key.ptr);
        if (c.lua_type(l, -1) != c.LUA_TNIL) try readKey(self, key);
        c.lua_settop(l, tbl);
    }
    c.lua_settop(l, tbl - 1);
    return self;
}

fn readKey(s: *Scenario, comptime key: []const u8) !void {
    const l = s.l;
    const a = s.arena.allocator();
    if (comptime std.mem.eql(u8, key, "script")) {
        try checkType(l, key, c.LUA_TSTRING, "a path");
        s.script = try s.resolve(try s.str(-1));
    } else if (comptime std.mem.eql(u8, key, "args")) {
        s.args = try stringList(s, key);
    } else if (comptime std.mem.eql(u8, key, "fixture")) {
        if (c.lua_type(l, -1) == c.LUA_TSTRING) {
            s.fixture = .{ .dir = try s.resolve(try s.str(-1)) };
        } else if (c.lua_type(l, -1) == c.LUA_TFUNCTION) {
            c.lua_pushvalue(l, -1);
            s.fixture = .{ .func = c.luaL_ref(l, c.LUA_REGISTRYINDEX) };
        } else return fail("scenario key \"fixture\" must be a directory or a function", .{});
    } else if (comptime std.mem.eql(u8, key, "ignore")) {
        s.ignore = try stringList(s, key);
    } else if (comptime std.mem.eql(u8, key, "normalize")) {
        try checkType(l, key, c.LUA_TTABLE, "a table of path = function");
        var list: std.ArrayList(Normalizer) = .empty;
        c.lua_pushnil(l);
        while (c.lua_next(l, -2) != 0) {
            if (c.lua_type(l, -2) != c.LUA_TSTRING or c.lua_type(l, -1) != c.LUA_TFUNCTION) {
                return fail("normalize entries must be path = function", .{});
            }
            const glob = try s.str(-2);
            const ref = c.luaL_ref(l, c.LUA_REGISTRYINDEX);
            try list.append(a, .{ .glob = glob, .ref = ref });
        }
        s.normalize = try list.toOwnedSlice(a);
    } else if (comptime std.mem.eql(u8, key, "probes")) {
        try checkType(l, key, c.LUA_TTABLE, "a table of name = command");
        var list: std.ArrayList(Probe) = .empty;
        c.lua_pushnil(l);
        while (c.lua_next(l, -2) != 0) {
            if (c.lua_type(l, -2) != c.LUA_TSTRING or c.lua_type(l, -1) != c.LUA_TSTRING) {
                return fail("probes entries must be name = \"command\"", .{});
            }
            try list.append(a, .{ .name = try s.str(-2), .command = try s.str(-1) });
            c.lua_settop(l, -2);
        }
        std.sort.pdq(Probe, list.items, {}, struct {
            fn lt(_: void, x: Probe, y: Probe) bool {
                return std.mem.lessThan(u8, x.name, y.name);
            }
        }.lt);
        s.probes = try list.toOwnedSlice(a);
    } else if (comptime std.mem.eql(u8, key, "stubs")) {
        try checkType(l, key, c.LUA_TTABLE, "a table of command = { ... }");
        var list: std.ArrayList(Stub) = .empty;
        c.lua_pushnil(l);
        while (c.lua_next(l, -2) != 0) {
            if (c.lua_type(l, -2) != c.LUA_TSTRING or c.lua_type(l, -1) != c.LUA_TTABLE) {
                return fail("stubs entries must be command = {{ stdout = ..., status = ..., bash = ... }}", .{});
            }
            var stub: Stub = .{ .cmd = try s.str(-2) };
            if (!validCommandName(stub.cmd)) return fail("stub name \"{s}\" is not a command name", .{stub.cmd});
            _ = c.lua_getfield(l, -1, "stdout");
            if (c.lua_type(l, -1) == c.LUA_TSTRING) stub.stdout = try s.str(-1);
            c.lua_settop(l, -2);
            _ = c.lua_getfield(l, -1, "status");
            if (c.lua_isinteger(l, -1) != 0) stub.status = @intCast(@min(255, @max(0, c.lua_tointegerx(l, -1, null))));
            c.lua_settop(l, -2);
            _ = c.lua_getfield(l, -1, "bash");
            if (c.lua_type(l, -1) == c.LUA_TSTRING) {
                const rel = try s.str(-1);
                if (!isContainedPath(rel)) return fail("stub file {s} is outside the scenario directory", .{rel});
                stub.bash = try s.resolve(rel);
            }
            c.lua_settop(l, -2);
            try list.append(a, stub);
            c.lua_settop(l, -2);
        }
        std.sort.pdq(Stub, list.items, {}, struct {
            fn lt(_: void, x: Stub, y: Stub) bool {
                return std.mem.lessThan(u8, x.cmd, y.cmd);
            }
        }.lt);
        s.stubs = try list.toOwnedSlice(a);
    } else if (comptime std.mem.eql(u8, key, "once")) {
        s.once = try effectList(s, key);
    } else if (comptime std.mem.eql(u8, key, "optional")) {
        s.optional = try effectList(s, key);
    } else if (comptime std.mem.eql(u8, key, "select")) {
        try checkType(l, key, c.LUA_TFUNCTION, "a function");
        c.lua_pushvalue(l, -1);
        s.select_ref = c.luaL_ref(l, c.LUA_REGISTRYINDEX);
    } else if (comptime std.mem.eql(u8, key, "check")) {
        try checkType(l, key, c.LUA_TFUNCTION, "a function");
        c.lua_pushvalue(l, -1);
        s.check_ref = c.luaL_ref(l, c.LUA_REGISTRYINDEX);
    }
}

pub fn validCommandName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |ch| {
        switch (ch) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '.', '+', '-' => {},
            else => return false,
        }
    }
    return true;
}

fn writeScenario(dir: std.Io.Dir, io: std.Io, name: []const u8, text: []const u8) !void {
    try dir.writeFile(io, .{ .sub_path = name, .data = text });
}

fn tmpPath(gpa: Allocator, io: std.Io, tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    return std.fs.path.join(gpa, &.{ buf[0..n], name });
}

fn expectLoadError(text: []const u8, want: []const u8) !void {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeScenario(tmp.dir, io, "s.lua", text);
    const p = try tmpPath(gpa, io, &tmp, "s.lua");
    defer gpa.free(p);
    try testing.expectError(error.Scenario, load(gpa, io, p));
    if (std.mem.indexOf(u8, err_msg, want) == null) {
        std.debug.print("error \"{s}\" does not mention \"{s}\"\n", .{ err_msg, want });
        return error.TestUnexpectedResult;
    }
}

test "scenario must return a table with known keys" {
    try expectLoadError("return 3", "must return a table");
    try expectLoadError("return { scirpt = 'x.sh' }", "unknown scenario key \"scirpt\"");
    try expectLoadError("return { ignore = 'x' }", "\"ignore\" must be a list of strings");
}

test "sandbox blocks commands, files, binary chunks and escapes" {
    try expectLoadError("os.execute('true') return {}", "field 'execute'");
    try expectLoadError("io.popen('true') return {}", "global 'io'");
    try expectLoadError("local f = load(string.dump(function() end)) f() return {}", "attempt to call");
    try expectLoadError("dofile('/etc/passwd') return {}", "outside the scenario directory");
    try expectLoadError("dofile('../x.lua') return {}", "outside the scenario directory");
    try expectLoadError("require('os') return {}", "global 'require'");
}

test "scenario values are read" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeScenario(tmp.dir, io, "lib.lua", "return { 'var/log/*' }");
    try writeScenario(tmp.dir, io, "s.lua",
        \\local extra = dofile("lib.lua")
        \\return {
        \\  script = "install.sh",
        \\  args = { "--prefix", "$HOME/.local" },
        \\  ignore = { "*.pid", extra[1] },
        \\  normalize = { ["etc/app.conf"] = function(t) return (t:gsub("generated=[^\n]*", "generated=X")) end },
        \\  probes = { db = "cat db.txt" },
        \\  stubs = { curl = { stdout = "ok\n" }, useradd = { bash = "stubs/useradd.bash" } },
        \\  once = { { cmd = "curl", match = "-X POST" } },
        \\  check = function(trial) return nil end,
        \\}
    );
    const p = try tmpPath(gpa, io, &tmp, "s.lua");
    defer gpa.free(p);
    const s = try load(gpa, io, p);
    defer s.deinit(gpa);
    try testing.expect(std.mem.endsWith(u8, s.script.?, "/install.sh"));
    try testing.expectEqual(@as(usize, 2), s.args.?.len);
    try testing.expectEqualStrings("var/log/*", s.ignore[1]);
    try testing.expectEqualStrings("db", s.probes[0].name);
    try testing.expectEqualStrings("curl", s.stubs[0].cmd);
    try testing.expectEqualStrings("ok\n", s.stubs[0].stdout.?);
    try testing.expect(std.mem.endsWith(u8, s.stubs[1].bash.?, "/stubs/useradd.bash"));
    try testing.expect(s.check_ref != null);
    const n = (try s.normalizeText(gpa, "etc/app.conf", "a\ngenerated=123\n")).?;
    defer gpa.free(n);
    try testing.expectEqualStrings("a\ngenerated=X\n", n);
    try testing.expect((try s.normalizeText(gpa, "other", "x")) == null);
    try testing.expect(try s.matchesEffect(s.once, "curl", "-X POST https://x"));
    try testing.expect(!try s.matchesEffect(s.once, "curl", "https://x"));
}

test "fixture paths cannot escape" {
    try testing.expect(isContainedPath("etc/app.conf"));
    try testing.expect(!isContainedPath("/etc/passwd"));
    try testing.expect(!isContainedPath("../x"));
    try testing.expect(!isContainedPath("a/../../x"));
    try testing.expect(!isContainedPath(""));

    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeScenario(tmp.dir, io, "app.conf", "x=1\n");
    try writeScenario(tmp.dir, io, "s.lua",
        \\return { fixture = function(sf)
        \\  sf.mkdir("etc/sub")
        \\  sf.copy("app.conf", "etc/app.conf")
        \\  sf.write("etc/sub/note", "hi")
        \\  sf.chmod("etc/sub/note", "600")
        \\end }
    );
    try writeScenario(tmp.dir, io, "bad.lua", "return { fixture = function(sf) sf.write('../out', 'x') end }");
    try tmp.dir.createDirPath(io, "fx");
    const p = try tmpPath(gpa, io, &tmp, "s.lua");
    defer gpa.free(p);
    const fx = try tmpPath(gpa, io, &tmp, "fx");
    defer gpa.free(fx);
    const s = try load(gpa, io, p);
    defer s.deinit(gpa);
    try s.buildFixture(fx);
    const got = try tmp.dir.readFileAlloc(io, "fx/etc/app.conf", gpa, .limited(100));
    defer gpa.free(got);
    try testing.expectEqualStrings("x=1\n", got);

    const bp = try tmpPath(gpa, io, &tmp, "bad.lua");
    defer gpa.free(bp);
    const bad = try load(gpa, io, bp);
    defer bad.deinit(gpa);
    try testing.expectError(error.Scenario, bad.buildFixture(fx));
    try testing.expect(std.mem.indexOf(u8, err_msg, "outside the fixture") != null);
}

test "select returns chosen points and calls" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeScenario(tmp.dir, io, "s.lua",
        \\return {
        \\  select = function(points, calls)
        \\    return points:first_and_last_per_line():in_file("run.sh"), calls:named("cp")
        \\  end,
        \\}
    );
    const path = try tmpPath(gpa, io, &tmp, "s.lua");
    defer gpa.free(path);
    const s = try load(gpa, io, path);
    defer s.deinit(gpa);
    const pts = [_]PointInfo{
        .{ .id = "1", .file = "/x/run.sh", .line = 1, .funcs = "", .command = "a" },
        .{ .id = "2", .file = "/x/run.sh", .line = 2, .funcs = "", .command = "b" },
        .{ .id = "3", .file = "/x/run.sh", .line = 2, .funcs = "", .command = "c" },
        .{ .id = "4", .file = "/x/run.sh", .line = 2, .funcs = "", .command = "d" },
        .{ .id = "5", .file = "/x/lib.sh", .line = 1, .funcs = "", .command = "e" },
    };
    const calls = [_]CallInfo{
        .{ .command = "cp", .call = 1, .id = "1", .file = "/x/run.sh", .line = 1 },
        .{ .command = "mv", .call = 1, .id = "2", .file = "/x/run.sh", .line = 2 },
    };
    const sel = try s.select(gpa, &pts, &calls);
    defer sel.deinit(gpa);
    try testing.expectEqual(@as(usize, 3), sel.points.?.len);
    try testing.expect(sel.hasPoint("1") and sel.hasPoint("2") and sel.hasPoint("4"));
    try testing.expect(!sel.hasPoint("3") and !sel.hasPoint("5"));
    try testing.expect(sel.hasCall("cp", 1));
    try testing.expect(!sel.hasCall("mv", 1));
}

test "check replaces the verdict and rejects unknown names" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeScenario(tmp.dir, io, "s.lua",
        \\return {
        \\  check = function(t)
        \\    if t.verdict == "DRIFT" and t.diff:only("cache/*") then return "PASS" end
        \\    if t.mode == "fail" then return "NOPE" end
        \\  end,
        \\}
    );
    const path = try tmpPath(gpa, io, &tmp, "s.lua");
    defer gpa.free(path);
    const s = try load(gpa, io, path);
    defer s.deinit(gpa);
    const cache = [_]ChangeInfo{.{ .path = "cache/a", .what = "content" }};
    const other = [_]ChangeInfo{ .{ .path = "cache/a", .what = "content" }, .{ .path = "conf", .what = "added" } };
    try testing.expectEqualStrings("PASS", (try s.check(.{ .verdict = "DRIFT", .mode = "crash", .boundary = null, .changes = &cache })).?);
    try testing.expect((try s.check(.{ .verdict = "DRIFT", .mode = "crash", .boundary = null, .changes = &other })) == null);
    try testing.expectError(error.Scenario, s.check(.{ .verdict = "STUCK", .mode = "fail", .boundary = null, .changes = &other }));
}
