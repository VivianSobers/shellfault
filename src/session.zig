const std = @import("std");
const Allocator = std.mem.Allocator;
const cli = @import("cli.zig");
const workspace = @import("workspace.zig");
const supervise = @import("supervise.zig");
const manifest = @import("manifest.zig");
const trace = @import("trace.zig");
const points = @import("points.zig");
const state = @import("state.zig");
const scenario_mod = @import("scenario.zig");
const stubs = @import("stubs.zig");
const contain = @import("contain.zig");

const preload_bash = @embedFile("preload.bash");

pub const RerunFinding = union(enum) {
    failed: supervise.Exit,
    changed: []manifest.Change,
};

/// Everything a later run of the same session needs to start the script the way the reference runs did.
pub const Context = struct {
    session_dir: []const u8,
    preload_path: []const u8,
    abs_script: []const u8,
    abs_fixture: ?[]const u8,
    bash_exe: []const u8,
    /// bash_exe, abs_script, then the script's arguments.
    argv: []const []const u8,
    base_env: std.process.Environ.Map,
    /// Workspace of the first reference run, kept for diffs against recovered files.
    ref_ws: []const u8,
    timeout_s: u32,
    /// How end states are captured: ignore rules, the scenario's normalizers and probes.
    state: state.Settings,
    scenario: ?*scenario_mod.Scenario = null,
    /// The containment backend every run of the session uses.
    contain: contain.Plan = .{},
    /// Why the requested containment backend fell back to none, printed with the session's output.
    contain_warning: ?[]u8 = null,
    /// What the first reference run wrote outside its workspace; trials report only other paths.
    ref_escapes: []contain.Escape = &.{},

    /// The command line for one run, with "$HOME" in arguments replaced by that run's home.
    pub fn runArgv(self: *const Context, gpa: Allocator, home: []const u8) ![][]const u8 {
        const out = try gpa.alloc([]const u8, self.argv.len);
        for (self.argv, out) |a, *o| {
            o.* = try std.mem.replaceOwned(u8, gpa, a, "$HOME", home);
        }
        return out;
    }

    pub fn freeRunArgv(gpa: Allocator, argv: [][]const u8) void {
        for (argv) |a| gpa.free(a);
        gpa.free(argv);
    }

    pub fn deinit(self: *Context, gpa: Allocator) void {
        self.contain.deinit(gpa);
        if (self.contain_warning) |w| gpa.free(w);
        contain.freeEscapes(gpa, self.ref_escapes);
        gpa.free(self.state.ignores);
        gpa.free(self.session_dir);
        gpa.free(self.preload_path);
        gpa.free(self.abs_script);
        if (self.abs_fixture) |f| gpa.free(f);
        gpa.free(self.bash_exe);
        gpa.free(self.argv);
        self.base_env.deinit();
        gpa.free(self.ref_ws);
    }
};

pub const Baseline = struct {
    reference: manifest.Manifest,
    trace: trace.Trace,
    rerun: ?RerunFinding,
    ambiguous: usize,
    /// Boundaries with the same ID, source, line and command in both reference traces, in trace order.
    stable: []const trace.Boundary,
    crash_points: []const trace.Boundary,
    trace_text: []const u8,
    ctx: Context,

    pub fn deinit(self: *Baseline, gpa: Allocator) void {
        self.reference.deinit(gpa);
        self.trace.deinit(gpa);
        if (self.rerun) |r| {
            switch (r) {
                .changed => |changes| manifest.freeChanges(gpa, changes),
                .failed => {},
            }
        }
        gpa.free(self.stable);
        gpa.free(self.crash_points);
        gpa.free(self.trace_text);
        self.ctx.deinit(gpa);
    }
};

pub var last_ref_exit: ?supervise.Exit = null;
pub var last_ref_stderr: []const u8 = "";
var last_ref_stderr_raw: ?[]u8 = null;
pub var nondeterministic_changes: ?[]manifest.Change = null;

pub fn deinitErrors(gpa: Allocator) void {
    if (last_ref_stderr_raw) |raw| {
        gpa.free(raw);
        last_ref_stderr_raw = null;
    }
    last_ref_stderr = "";
    last_ref_exit = null;
    if (nondeterministic_changes) |changes| {
        manifest.freeChanges(gpa, changes);
        nondeterministic_changes = null;
    }
}

pub fn printReferenceFailed(io: std.Io, opts: cli.RunOptions) void {
    if (last_ref_exit) |exit| {
        var line_buf: [4096]u8 = undefined;
        const fallback = "shellfault: reference run failed\n";
        const msg = switch (exit) {
            // 127 means the command itself could not be started, so name it.
            .code => |c| if (c == 127)
                std.fmt.bufPrint(&line_buf, "shellfault: reference run failed (exit 127): could not run {s} {s}\n", .{ opts.bash orelse "the shebang interpreter", opts.script }) catch fallback
            else
                std.fmt.bufPrint(&line_buf, "shellfault: reference run failed (exit {d})\n", .{c}) catch fallback,
            .signal => |s| std.fmt.bufPrint(&line_buf, "shellfault: reference run failed (signal {d})\n", .{s}) catch fallback,
        };
        std.Io.File.stderr().writeStreamingAll(io, msg) catch {};
    }
    if (last_ref_stderr.len > 0) {
        std.Io.File.stderr().writeStreamingAll(io, last_ref_stderr) catch {};
        if (last_ref_stderr[last_ref_stderr.len - 1] != '\n') {
            std.Io.File.stderr().writeStreamingAll(io, "\n") catch {};
        }
    }
}

pub fn printNondeterministic(io: std.Io) void {
    std.Io.File.stderr().writeStreamingAll(io, "two clean runs differ:\n") catch {};
    if (nondeterministic_changes) |changes| {
        for (changes) |c| {
            var line_buf: [4096]u8 = undefined;
            const msg = std.fmt.bufPrint(&line_buf, "  {s} {s}\n", .{ @tagName(c.what), c.path }) catch continue;
            std.Io.File.stderr().writeStreamingAll(io, msg) catch {};
        }
    }
}

pub fn printPoints(gpa: Allocator, io: std.Io, b: Baseline) !void {
    for (b.crash_points) |cp| {
        const line = try std.fmt.allocPrint(gpa, "{s}  {s}:{d}  {s}\n", .{ cp.id, cp.source, cp.line, cp.command });
        defer gpa.free(line);
        try std.Io.File.stdout().writeStreamingAll(io, line);
    }

    if (b.ambiguous > 0) {
        const line = try std.fmt.allocPrint(gpa, "skipped: {d} ambiguous boundaries\n", .{b.ambiguous});
        defer gpa.free(line);
        try std.Io.File.stdout().writeStreamingAll(io, line);
    }

    var computed: usize = 0;
    const groups = try points.groupCalls(gpa, b.trace.calls, &computed);
    defer points.freeGroups(gpa, groups);
    for (groups) |g| {
        const calls_word = if (g.calls.len == 1) "call" else "calls";
        if (g.paths.len == 0) {
            const line = try std.fmt.allocPrint(gpa, "external: {s} ({d} {s})\n", .{ g.name, g.calls.len, calls_word });
            defer gpa.free(line);
            try std.Io.File.stdout().writeStreamingAll(io, line);
        } else {
            const also = try std.mem.join(gpa, ", ", g.paths);
            defer gpa.free(also);
            const line = try std.fmt.allocPrint(gpa, "external: {s} ({d} {s}, also as {s})\n", .{ g.name, g.calls.len, calls_word, also });
            defer gpa.free(line);
            try std.Io.File.stdout().writeStreamingAll(io, line);
        }
    }
    if (computed > 0) {
        const line = try std.fmt.allocPrint(gpa, "external: {d} {s} with a command name computed at run time, not wrappable\n", .{ computed, if (computed == 1) "call" else "calls" });
        defer gpa.free(line);
        try std.Io.File.stdout().writeStreamingAll(io, line);
    }

    const unwrappable = try unwrappableLines(gpa, b.trace);
    defer freeLines(gpa, unwrappable);
    for (unwrappable) |line| {
        try std.Io.File.stdout().writeStreamingAll(io, line);
    }

    for (b.trace.warnings) |w| {
        const line = try std.fmt.allocPrint(gpa, "warning: {s}:{d}: DEBUG trap replaced; later points are not covered\n", .{ w.source, w.line });
        defer gpa.free(line);
        try std.Io.File.stdout().writeStreamingAll(io, line);
    }
}

pub fn freeLines(gpa: Allocator, lines: [][]u8) void {
    for (lines) |l| gpa.free(l);
    gpa.free(lines);
}

/// "not wrappable: rm via xargs (2 calls)" lines for the calls a failure wrapper cannot catch, in the
/// order they first ran.
pub fn unwrappableLines(gpa: Allocator, t: trace.Trace) ![][]u8 {
    var counts = std.StringHashMap(usize).init(gpa);
    defer counts.deinit();
    var order: std.ArrayList([]u8) = .empty;
    defer {
        for (order.items) |k| gpa.free(k);
        order.deinit(gpa);
    }
    for (t.unwrappable) |u| {
        const key = try std.fmt.allocPrint(gpa, "{s} via {s}", .{ u.name, u.via });
        const gop = try counts.getOrPut(key);
        if (gop.found_existing) {
            gpa.free(key);
            gop.value_ptr.* += 1;
        } else {
            gop.value_ptr.* = 1;
            try order.append(gpa, key);
        }
    }
    var lines: std.ArrayList([]u8) = .empty;
    errdefer {
        for (lines.items) |l| gpa.free(l);
        lines.deinit(gpa);
    }
    for (order.items) |key| {
        const n = counts.get(key).?;
        try lines.append(gpa, try std.fmt.allocPrint(gpa, "not wrappable: {s} ({d} {s})\n", .{ key, n, if (n == 1) "call" else "calls" }));
    }
    return lines.toOwnedSlice(gpa);
}

pub fn getLastLines(text: []const u8, max_lines: usize) []const u8 {
    if (text.len == 0 or max_lines == 0) return "";
    var lines: usize = 0;
    var i: usize = text.len;
    if (i > 0 and text[i - 1] == '\n') i -= 1;
    while (i > 0) {
        i -= 1;
        if (text[i] == '\n') {
            lines += 1;
            if (lines >= max_lines) {
                return text[i + 1 ..];
            }
        }
    }
    return text;
}

fn recordRefFailure(gpa: Allocator, io: std.Io, exit: supervise.Exit, stderr_path: []const u8) void {
    last_ref_exit = exit;
    if (last_ref_stderr_raw) |raw| {
        gpa.free(raw);
        last_ref_stderr_raw = null;
    }
    const raw = std.Io.Dir.cwd().readFileAlloc(io, stderr_path, gpa, .limited(1024 * 1024)) catch null;
    last_ref_stderr_raw = raw;
    if (raw) |bytes| {
        last_ref_stderr = getLastLines(bytes, 20);
    } else {
        last_ref_stderr = "";
    }
}

pub fn getSystemEnvMap(gpa: Allocator) !std.process.Environ.Map {
    var map = std.process.Environ.Map.init(gpa);
    errdefer map.deinit();

    var i: usize = 0;
    while (std.c.environ[i]) |entry_ptr| : (i += 1) {
        const entry = std.mem.span(entry_ptr);
        if (std.mem.indexOfScalar(u8, entry, '=')) |eq_pos| {
            const key = entry[0..eq_pos];
            const val = entry[eq_pos + 1 ..];
            try map.put(key, val);
        }
    }
    if (!map.contains("PATH")) {
        try map.put("PATH", "/usr/bin:/bin:/usr/sbin:/sbin");
    }
    return map;
}

fn resolveBash(gpa: Allocator, io: std.Io, opts: cli.RunOptions, script_path: []const u8) ![]const u8 {
    if (opts.bash) |b| {
        if (b.len > 0) return gpa.dupe(u8, b);
    }

    var buf: [512]u8 = undefined;
    const header = std.Io.Dir.cwd().readFile(io, script_path, &buf) catch "";

    if (std.mem.startsWith(u8, header, "#!")) {
        const line_end = std.mem.indexOfScalar(u8, header, '\n') orelse header.len;
        var line = header[2..line_end];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        line = std.mem.trim(u8, line, " \t");

        if (std.mem.startsWith(u8, line, "/usr/bin/env")) {
            var rest = std.mem.trim(u8, line["/usr/bin/env".len..], " \t");
            if (std.mem.startsWith(u8, rest, "-S")) {
                rest = std.mem.trim(u8, rest[2..], " \t");
            }
            var it = std.mem.tokenizeAny(u8, rest, " \t");
            if (it.next()) |cmd| {
                return gpa.dupe(u8, cmd);
            }
            return gpa.dupe(u8, "bash");
        } else {
            var it = std.mem.tokenizeAny(u8, line, " \t");
            if (it.next()) |cmd| {
                return gpa.dupe(u8, cmd);
            }
        }
    }

    return gpa.dupe(u8, "bash");
}

pub fn getWsTokens(
    io: std.Io,
    ws: []const u8,
    real_buf: *[std.Io.Dir.max_path_bytes]u8,
    tokens_buf: *[2][]const u8,
) ![]const []const u8 {
    var ws_dir = if (std.fs.path.isAbsolute(ws))
        try std.Io.Dir.openDirAbsolute(io, ws, .{})
    else
        try std.Io.Dir.cwd().openDir(io, ws, .{});
    defer ws_dir.close(io);

    const real_len = try ws_dir.realPath(io, real_buf);
    const real_ws = real_buf[0..real_len];

    if (std.mem.eql(u8, ws, real_ws)) {
        tokens_buf[0] = ws;
        return tokens_buf[0..1];
    } else {
        tokens_buf[0] = ws;
        tokens_buf[1] = real_ws;
        return tokens_buf[0..2];
    }
}

pub fn makeRunId(gpa: Allocator, session_dir: []const u8, run_name: []const u8) ![]const u8 {
    const session_name = std.fs.path.basename(session_dir);
    return std.fmt.allocPrint(gpa, "{s}-{s}", .{ session_name, run_name });
}

pub fn readTraceText(gpa: Allocator, io: std.Io, trace_path: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, trace_path, gpa, .limited(256 * 1024 * 1024)) catch error.TraceUnreadable;
}

fn trimSep(p: []const u8) []const u8 {
    var s = p;
    while (s.len > 1 and s[s.len - 1] == std.fs.path.sep) {
        s = s[0 .. s.len - 1];
    }
    return s;
}

pub fn isInsideOrEqual(child_path: []const u8, parent_path: []const u8) bool {
    const parent = trimSep(parent_path);
    const child = trimSep(child_path);
    if (std.mem.eql(u8, parent, "/")) return true;
    if (std.mem.eql(u8, child, parent)) return true;
    if (std.mem.startsWith(u8, child, parent)) {
        if (child.len > parent.len and child[parent.len] == std.fs.path.sep) {
            return true;
        }
    }
    return false;
}

/// Runs one reference-style run (no fault) in `run` and captures its state.
/// Runs one process of the session under its containment backend. `root` holds the run's files. Paths a
/// container run added or removed outside the session are appended to `escapes_out`.
pub fn superviseContained(
    gpa: Allocator,
    io: std.Io,
    ctx: *const Context,
    root: []const u8,
    ws: []const u8,
    spec: supervise.Spec,
    escapes_out: ?*std.ArrayList(contain.Escape),
) !supervise.Result {
    var s = spec;
    const argv = try contain.wrapArgv(gpa, io, ctx.contain, spec.argv, root, ctx.session_dir, ctx.abs_script, ws, spec.env, spec.run_id);
    defer contain.freeArgv(gpa, argv);
    s.argv = argv;
    var prepared: ?contain.Prepared = null;
    defer if (prepared) |*p| p.deinit(gpa);
    if (ctx.contain.backend == .unshare) {
        prepared = try contain.prepare(gpa, io, ctx.contain, ctx.contain.dirs, root);
        s.contain = &prepared.?;
    }
    const res = try supervise.run(gpa, s);
    switch (ctx.contain.backend) {
        .unshare => contain.unlockWorkDirs(gpa, io, root),
        .container => {
            var scratch: std.ArrayList(contain.Escape) = .empty;
            defer scratch.deinit(gpa);
            const out = escapes_out orelse &scratch;
            const mounts = [_][]const u8{ ctx.session_dir, std.fs.path.dirname(ctx.abs_script) orelse "/" };
            contain.finishContainer(gpa, io, ctx.contain, spec.run_id, &mounts, out);
            if (escapes_out == null) for (scratch.items) |e| gpa.free(e.path);
        },
        else => {},
    }
    return res;
}

/// Everything a run wrote or removed outside its workspace: the overlay upper layers under `root` plus
/// what a container backend reported.
pub fn collectEscapes(gpa: Allocator, io: std.Io, ctx: *const Context, root: []const u8, from_container: *std.ArrayList(contain.Escape)) ![]contain.Escape {
    const listed = try contain.escapes(gpa, io, ctx.contain, root);
    defer gpa.free(listed);
    try from_container.appendSlice(gpa, listed);
    return from_container.toOwnedSlice(gpa);
}

fn referenceRun(
    gpa: Allocator,
    io: std.Io,
    ctx: *const Context,
    run: workspace.Run,
    run_id: []const u8,
    extra_tokens: []const []const u8,
    out_manifest: *?manifest.Manifest,
    escapes_out: ?*std.ArrayList(contain.Escape),
) !supervise.Result {
    var env = try workspace.env(gpa, io, run, &ctx.base_env, 1);
    defer env.deinit();
    try env.put("BASH_ENV", ctx.preload_path);
    try env.put("SF_MODE", "reference");
    try env.put("SF_MARK_END", "1");

    const stdout_path = try std.Io.Dir.path.join(gpa, &.{ run.ctl, "stdout.log" });
    defer gpa.free(stdout_path);
    const stderr_path = try std.Io.Dir.path.join(gpa, &.{ run.ctl, "stderr.log" });
    defer gpa.free(stderr_path);

    const argv = try ctx.runArgv(gpa, env.get("HOME") orelse "");
    defer Context.freeRunArgv(gpa, argv);

    const res = try superviseContained(gpa, io, ctx, run.root, run.ws, .{
        .argv = argv,
        .env = &env,
        .cwd = run.ws,
        .stdout_path = stdout_path,
        .stderr_path = stderr_path,
        .timeout_ms = ctx.timeout_s * 1000,
        .run_id = run_id,
    }, escapes_out);
    if (!res.timed_out and res.exit == .code and res.exit.code == 0) {
        out_manifest.* = try state.capture(gpa, io, ctx.state, run.ws, extra_tokens, &env, run.ctl);
    }
    return res;
}

pub fn baseline(gpa: Allocator, io: std.Io, opts: cli.RunOptions, sc: ?*scenario_mod.Scenario) !Baseline {
    deinitErrors(gpa);

    var cwd_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd_len = try std.Io.Dir.cwd().realPath(io, &cwd_buf);
    const cwd = cwd_buf[0..cwd_len];

    const abs_out = if (std.fs.path.isAbsolute(opts.out))
        try gpa.dupe(u8, opts.out)
    else
        try std.Io.Dir.path.join(gpa, &.{ cwd, opts.out });
    defer gpa.free(abs_out);

    // The command line's --fixture wins over the scenario's fixture.
    var abs_fixture = if (opts.fixture) |fix|
        if (std.fs.path.isAbsolute(fix))
            try gpa.dupe(u8, fix)
        else
            try std.Io.Dir.path.join(gpa, &.{ cwd, fix })
    else if (sc) |s| switch (s.fixture) {
        .dir => |d| try gpa.dupe(u8, d),
        else => null,
    } else null;
    errdefer if (abs_fixture) |fix| gpa.free(fix);
    const fixture_func = opts.fixture == null and sc != null and sc.?.fixture == .func;

    if (abs_fixture) |fix| {
        var fix_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var fix_dir = if (std.fs.path.isAbsolute(fix))
            try std.Io.Dir.openDirAbsolute(io, fix, .{})
        else
            try std.Io.Dir.cwd().openDir(io, fix, .{});
        defer fix_dir.close(io);
        const fix_real_len = try fix_dir.realPath(io, &fix_buf);
        const fix_real = fix_buf[0..fix_real_len];

        try std.Io.Dir.cwd().createDirPath(io, abs_out);

        var out_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var out_dir = if (std.fs.path.isAbsolute(abs_out))
            try std.Io.Dir.openDirAbsolute(io, abs_out, .{})
        else
            try std.Io.Dir.cwd().openDir(io, abs_out, .{});
        defer out_dir.close(io);
        const out_real_len = try out_dir.realPath(io, &out_buf);
        const out_real = out_buf[0..out_real_len];

        if (isInsideOrEqual(out_real, fix_real)) {
            std.Io.Dir.cwd().deleteDir(io, abs_out) catch {};
            return error.OutputInsideFixture;
        }
    } else {
        try std.Io.Dir.cwd().createDirPath(io, abs_out);
    }

    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    const epoch_seconds: u64 = @intCast(ts.sec);
    const epoch_day = std.time.epoch.EpochDay{ .day = @intCast(epoch_seconds / std.time.epoch.secs_per_day) };
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_secs = std.time.epoch.DaySeconds{ .secs = @intCast(epoch_seconds % std.time.epoch.secs_per_day) };

    const year = year_day.year;
    const month = month_day.month.numeric();
    const day = month_day.day_index + 1;
    const hour = day_secs.getHoursIntoDay();
    const minute = day_secs.getMinutesIntoHour();
    const second = day_secs.getSecondsIntoMinute();

    var attempt: usize = 0;
    var session_dir: []const u8 = undefined;
    while (true) : (attempt += 1) {
        const name = if (attempt == 0)
            try std.fmt.allocPrint(gpa, "session-{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{
                year, month, day, hour, minute, second,
            })
        else
            try std.fmt.allocPrint(gpa, "session-{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z-{d}", .{
                year, month, day, hour, minute, second, attempt,
            });
        defer gpa.free(name);

        session_dir = try std.Io.Dir.path.join(gpa, &.{ abs_out, name });
        const status = try std.Io.Dir.cwd().createDirPathStatus(io, session_dir, .default_dir);
        if (status == .existed) {
            gpa.free(session_dir);
            continue;
        }
        break;
    }
    errdefer gpa.free(session_dir);

    // Write preload.bash into session directory
    const preload_path = try std.Io.Dir.path.join(gpa, &.{ session_dir, "preload.bash" });
    errdefer gpa.free(preload_path);
    {
        var file = try std.Io.Dir.cwd().createFile(io, preload_path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, preload_bash);
    }


    if (fixture_func) {
        const dir = try std.Io.Dir.path.join(gpa, &.{ session_dir, "fixture" });
        errdefer gpa.free(dir);
        try std.Io.Dir.cwd().createDirPath(io, dir);
        try sc.?.buildFixture(dir);
        abs_fixture = dir;
    }

    const abs_script = if (std.fs.path.isAbsolute(opts.script))
        try gpa.dupe(u8, opts.script)
    else
        try std.Io.Dir.path.join(gpa, &.{ cwd, opts.script });
    errdefer gpa.free(abs_script);

    const bash_exe = try resolveBash(gpa, io, opts, abs_script);
    errdefer gpa.free(bash_exe);

    var argv: std.ArrayList([]const u8) = .empty;
    errdefer argv.deinit(gpa);
    try argv.append(gpa, bash_exe);
    try argv.append(gpa, abs_script);
    const args = if (opts.args.len == 0 and sc != null and sc.?.args != null) sc.?.args.? else opts.args;
    for (args) |arg| {
        try argv.append(gpa, arg);
    }

    var base_env = try getSystemEnvMap(gpa);
    errdefer base_env.deinit();
    try stubs.setup(gpa, io, session_dir, sc, opts.allow, &base_env);

    const ignores = try state.ignoreList(gpa, sc);
    errdefer gpa.free(ignores);

    const cs = try contain.setup(gpa, io, session_dir, .{
        .backend = if (opts.contain) |c| switch (c) {
            .none => .none,
            .unshare => .unshare,
            .container => .container,
            .sandbox => .sandbox,
        } else null,
        .image = opts.image,
        .unsafe = opts.unsafe,
    });
    var plan = cs.plan;
    errdefer plan.deinit(gpa);
    var contain_warning: ?[]u8 = null;
    errdefer if (contain_warning) |w| gpa.free(w);
    if (cs.decision.fell_back) {
        const want = if (opts.contain) |c| @tagName(c) else @tagName(contain.defaultBackend(@import("builtin").os.tag));
        contain_warning = try std.fmt.allocPrint(gpa, "warning: containment {s} is not available ({s}); running without containment\n", .{ want, contain.warning });
    }
    if (cs.decision.refuse) return error.RootWithoutContainment;

    // The context the reference runs share with every later run of the session.
    var ctx: Context = .{
        .session_dir = session_dir,
        .preload_path = preload_path,
        .abs_script = abs_script,
        .abs_fixture = abs_fixture,
        .bash_exe = bash_exe,
        .argv = argv.items,
        .base_env = base_env,
        .ref_ws = "",
        .timeout_s = opts.timeout_s,
        .state = .{ .ignores = ignores, .scenario = sc, .bash_exe = bash_exe, .timeout_s = opts.timeout_s },
        .scenario = sc,
        .contain = plan,
        .contain_warning = contain_warning,
    };

    const ref1_run_id = try makeRunId(gpa, session_dir, "ref1");
    defer gpa.free(ref1_run_id);
    const ref2_run_id = try makeRunId(gpa, session_dir, "ref2");
    defer gpa.free(ref2_run_id);
    const rerun_run_id = try makeRunId(gpa, session_dir, "rerun");
    defer gpa.free(rerun_run_id);

    // Run 1: ref1
    const ref1 = try workspace.create(gpa, io, session_dir, "ref1", abs_fixture);
    defer ref1.deinit(gpa);
    var ref1_container_escapes: std.ArrayList(contain.Escape) = .empty;
    defer {
        for (ref1_container_escapes.items) |e| gpa.free(e.path);
        ref1_container_escapes.deinit(gpa);
    }

    var ref1_m: ?manifest.Manifest = null;
    const res1 = try referenceRun(gpa, io, &ctx, ref1, ref1_run_id, &.{}, &ref1_m, &ref1_container_escapes);
    if (res1.timed_out or res1.exit != .code or res1.exit.code != 0) {
        const ref1_stderr = try std.Io.Dir.path.join(gpa, &.{ ref1.ctl, "stderr.log" });
        defer gpa.free(ref1_stderr);
        recordRefFailure(gpa, io, res1.exit, ref1_stderr);
        return error.ReferenceFailed;
    }
    const ref1_manifest = ref1_m.?;
    errdefer ref1_manifest.deinit(gpa);

    const ref1_trace_path = try std.Io.Dir.path.join(gpa, &.{ ref1.ctl, "trace.log" });
    defer gpa.free(ref1_trace_path);
    const ref1_trace_text = try readTraceText(gpa, io, ref1_trace_path);
    errdefer gpa.free(ref1_trace_text);

    const ref1_trace = try trace.parse(gpa, ref1_trace_text);
    errdefer ref1_trace.deinit(gpa);

    ctx.ref_escapes = try collectEscapes(gpa, io, &ctx, ref1.root, &ref1_container_escapes);
    errdefer contain.freeEscapes(gpa, ctx.ref_escapes);

    var ref1_real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var ref1_tokens_buf: [2][]const u8 = undefined;
    const ref1_tokens = try getWsTokens(io, ref1.ws, &ref1_real_buf, &ref1_tokens_buf);

    // Run 2: ref2
    const ref2 = try workspace.create(gpa, io, session_dir, "ref2", abs_fixture);
    defer ref2.deinit(gpa);

    var ref2_m: ?manifest.Manifest = null;
    const res2 = try referenceRun(gpa, io, &ctx, ref2, ref2_run_id, &.{}, &ref2_m, null);
    if (res2.timed_out or res2.exit != .code or res2.exit.code != 0) {
        const ref2_stderr = try std.Io.Dir.path.join(gpa, &.{ ref2.ctl, "stderr.log" });
        defer gpa.free(ref2_stderr);
        recordRefFailure(gpa, io, res2.exit, ref2_stderr);
        return error.ReferenceFailed;
    }
    const ref2_manifest = ref2_m.?;
    defer ref2_manifest.deinit(gpa);

    const ref2_trace_path = try std.Io.Dir.path.join(gpa, &.{ ref2.ctl, "trace.log" });
    defer gpa.free(ref2_trace_path);
    const ref2_trace_text = try readTraceText(gpa, io, ref2_trace_path);
    defer gpa.free(ref2_trace_text);

    const ref2_trace = try trace.parse(gpa, ref2_trace_text);
    defer ref2_trace.deinit(gpa);

    const ref_diff = try manifest.diff(gpa, ref1_manifest, ref2_manifest);
    if (ref_diff.len > 0) {
        nondeterministic_changes = ref_diff;
        return error.Nondeterministic;
    }
    manifest.freeChanges(gpa, ref_diff);

    const stable_boundaries = try trace.stable(gpa, ref1_trace, ref2_trace);
    errdefer gpa.free(stable_boundaries);

    const crash_points = try points.firstAndLastPerLine(gpa, stable_boundaries);
    errdefer gpa.free(crash_points);

    const ambiguous = if (ref1_trace.boundaries.len >= stable_boundaries.len)
        ref1_trace.boundaries.len - stable_boundaries.len
    else
        0;

    // Run 3: rerun, on top of ref1's end state. Files it leaves alone still hold ref1's path.
    const rerun_run = try workspace.create(gpa, io, session_dir, "rerun", ref1.ws);
    defer rerun_run.deinit(gpa);

    var rerun_m: ?manifest.Manifest = null;
    const res_rerun = try referenceRun(gpa, io, &ctx, rerun_run, rerun_run_id, ref1_tokens, &rerun_m, null);

    var rerun_finding: ?RerunFinding = null;
    if (res_rerun.timed_out or res_rerun.exit != .code or res_rerun.exit.code != 0) {
        rerun_finding = .{ .failed = res_rerun.exit };
    } else {
        const rerun_manifest = rerun_m.?;
        defer rerun_manifest.deinit(gpa);

        const rerun_changes = try manifest.diff(gpa, ref1_manifest, rerun_manifest);
        if (rerun_changes.len > 0) {
            rerun_finding = .{ .changed = rerun_changes };
        } else {
            manifest.freeChanges(gpa, rerun_changes);
        }
    }

    const ref_ws = try gpa.dupe(u8, ref1.ws);
    errdefer gpa.free(ref_ws);
    const argv_owned = try argv.toOwnedSlice(gpa);
    ctx.argv = argv_owned;
    ctx.ref_ws = ref_ws;

    return Baseline{
        .reference = ref1_manifest,
        .trace = ref1_trace,
        .rerun = rerun_finding,
        .ambiguous = ambiguous,
        .stable = stable_boundaries,
        .crash_points = crash_points,
        .trace_text = ref1_trace_text,
        .ctx = ctx,
    };
}

test "getLastLines extracts tail lines" {
    const text = "line 1\nline 2\nline 3\nline 4\nline 5\n";
    const last3 = getLastLines(text, 3);
    try std.testing.expectEqualStrings("line 3\nline 4\nline 5\n", last3);

    const last10 = getLastLines(text, 10);
    try std.testing.expectEqualStrings(text, last10);

    const empty = getLastLines("", 5);
    try std.testing.expectEqualStrings("", empty);
}

test "resolveBash handles various shebangs" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const dir_path = dir_buf[0..dir_len];

    // Case 1: opts.bash explicit
    {
        const bash = try resolveBash(gpa, io, .{ .script = "foo.sh", .bash = "/custom/bash" }, "foo.sh");
        defer gpa.free(bash);
        try std.testing.expectEqualStrings("/custom/bash", bash);
    }

    // Case 2: #!/usr/bin/env bash
    {
        const script_path = try std.Io.Dir.path.join(gpa, &.{ dir_path, "env_bash.sh" });
        defer gpa.free(script_path);
        {
            var file = try tmp.dir.createFile(io, "env_bash.sh", .{});
            defer file.close(io);
            try file.writeStreamingAll(io, "#!/usr/bin/env bash\necho hi\n");
        }
        const bash = try resolveBash(gpa, io, .{ .script = script_path }, script_path);
        defer gpa.free(bash);
        try std.testing.expectEqualStrings("bash", bash);
    }

    // Case 3: #!/bin/bash
    {
        const script_path = try std.Io.Dir.path.join(gpa, &.{ dir_path, "bin_bash.sh" });
        defer gpa.free(script_path);
        {
            var file = try tmp.dir.createFile(io, "bin_bash.sh", .{});
            defer file.close(io);
            try file.writeStreamingAll(io, "#!/bin/bash\necho hi\n");
        }
        const bash = try resolveBash(gpa, io, .{ .script = script_path }, script_path);
        defer gpa.free(bash);
        try std.testing.expectEqualStrings("/bin/bash", bash);
    }

    // Case 4: No shebang -> defaults to bash
    {
        const script_path = try std.Io.Dir.path.join(gpa, &.{ dir_path, "noshebang.sh" });
        defer gpa.free(script_path);
        {
            var file = try tmp.dir.createFile(io, "noshebang.sh", .{});
            defer file.close(io);
            try file.writeStreamingAll(io, "echo hi\n");
        }
        const bash = try resolveBash(gpa, io, .{ .script = script_path }, script_path);
        defer gpa.free(bash);
        try std.testing.expectEqualStrings("bash", bash);
    }
}

test "baseline on clean idempotent script" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const dir_path = dir_buf[0..dir_len];

    const script_path = try std.Io.Dir.path.join(gpa, &.{ dir_path, "ok.sh" });
    defer gpa.free(script_path);
    {
        var file = try tmp.dir.createFile(io, "ok.sh", .{});
        defer file.close(io);
        try file.writeStreamingAll(io, "#!/usr/bin/env bash\necho ok\n");
    }

    const out_dir = try std.Io.Dir.path.join(gpa, &.{ dir_path, "sf-out" });
    defer gpa.free(out_dir);

    var b = try baseline(gpa, io, .{
        .script = script_path,
        .out = out_dir,
    }, null);
    defer b.deinit(gpa);
    defer deinitErrors(gpa);

    try std.testing.expect(b.rerun == null);
    try std.testing.expect(b.crash_points.len > 0);
}

test "baseline on failing script returns ReferenceFailed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const dir_path = dir_buf[0..dir_len];

    const script_path = try std.Io.Dir.path.join(gpa, &.{ dir_path, "fail.sh" });
    defer gpa.free(script_path);
    {
        var file = try tmp.dir.createFile(io, "fail.sh", .{});
        defer file.close(io);
        try file.writeStreamingAll(io, "#!/usr/bin/env bash\nexit 17\n");
    }

    const out_dir = try std.Io.Dir.path.join(gpa, &.{ dir_path, "sf-out" });
    defer gpa.free(out_dir);

    const res = baseline(gpa, io, .{
        .script = script_path,
        .out = out_dir,
    }, null);
    defer deinitErrors(gpa);

    try std.testing.expectError(error.ReferenceFailed, res);
    try std.testing.expect(last_ref_exit != null);
    try std.testing.expectEqual(@as(u8, 17), last_ref_exit.?.code);
}

test "isInsideOrEqual detects output inside fixture" {
    try std.testing.expect(isInsideOrEqual("/a/b/out", "/a/b"));
    try std.testing.expect(isInsideOrEqual("/a/b", "/a/b"));
    try std.testing.expect(isInsideOrEqual("/a/b/out/sub", "/a/b"));
    try std.testing.expect(isInsideOrEqual("/a/b/out", "/a/b/"));
    try std.testing.expect(!isInsideOrEqual("/a/bc", "/a/b"));
    try std.testing.expect(!isInsideOrEqual("/a/x", "/a/b"));
    try std.testing.expect(!isInsideOrEqual("/a", "/a/b"));
    try std.testing.expect(isInsideOrEqual("/a/b", "/"));
}
