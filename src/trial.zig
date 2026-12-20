//! Runs one trial: a fresh copy of the fixture, the faulted run, then a recovery run with no fault on
//! the same workspace, and the captured end states.
const std = @import("std");
const Allocator = std.mem.Allocator;
const session = @import("session.zig");
const state = @import("state.zig");
const scenario = @import("scenario.zig");
const stubs = @import("stubs.zig");
const contain = @import("contain.zig");
const workspace = @import("workspace.zig");
const supervise = @import("supervise.zig");
const manifest = @import("manifest.zig");
const trace = @import("trace.zig");
const diverge = @import("diverge.zig");
const verdict = @import("verdict.zig");

pub const Signal = enum {
    KILL,
    TERM,
    INT,
    HUP,

    pub fn parse(text: []const u8) ?Signal {
        return std.meta.stringToEnum(Signal, text);
    }
};

pub const FailKind = enum {
    before,
    after,

    pub fn parse(text: []const u8) ?FailKind {
        return std.meta.stringToEnum(FailKind, text);
    }
};

pub const Fault = union(verdict.Mode) {
    crash: struct {
        /// Boundary ID, or "end" for after the last command.
        point: []const u8,
        signal: Signal,
    },
    fail: struct {
        /// Command name as the script calls it, without a directory.
        name: []const u8,
        /// Which call of that command fails, counting from 1.
        call: u32,
        kind: FailKind,
        status: u8,
        /// Absolute paths the script also used for the command; they get the same wrapper.
        paths: []const []const u8,
        /// Boundary the reference was at when it made that call; the faulted run must fail there.
        expected_id: []const u8,
    },

    /// The `SF_FAULT` value the preload reads.
    pub fn envValue(self: Fault, gpa: Allocator) ![]u8 {
        return switch (self) {
            .crash => |c| std.fmt.allocPrint(gpa, "crash:{s}:{s}", .{ c.point, @tagName(c.signal) }),
            .fail => |f| blk: {
                var paths: std.ArrayList(u8) = .empty;
                defer paths.deinit(gpa);
                for (f.paths, 0..) |p, i| {
                    if (i > 0) try paths.append(gpa, ',');
                    try paths.appendSlice(gpa, p);
                }
                break :blk std.fmt.allocPrint(gpa, "fail:{s}:{d}:{s}:{d}:{s}", .{ f.name, f.call, @tagName(f.kind), f.status, paths.items });
            },
        };
    }
};

/// Called with the workspace between the faulted run and the recovery run.
pub const Hook = struct {
    ptr: *anyopaque,
    call: *const fn (ptr: *anyopaque, ws: []const u8) void,
};

pub const Options = struct {
    grace_ms: u32 = 2000,
    seed: u64 = 1,
    after_faulted: ?Hook = null,
    /// The fault point as a scenario's check() hook sees it.
    point: ?scenario.PointInfo = null,
};

pub const Outcome = struct {
    /// session/runs/<name>: ws, ctl (faulted run) and ctl-recovery.
    root: []const u8,
    ws: []const u8,
    faulted_ctl: []const u8,
    recovery_ctl: []const u8,
    faulted: supervise.Result,
    /// Null when the faulted run timed out, because there is nothing sound to recover from.
    recovery: ?supervise.Result,
    fired: bool,
    divergence: diverge.Result,
    /// Where the fault fired, as the preload reported it.
    fired_id: ?[]const u8,
    faulted_changes: ?[]manifest.Change,
    recovered_changes: []manifest.Change,
    recovered: manifest.Manifest,
    /// Paths written or removed outside the workspace that the reference run did not touch.
    escaped: []contain.Escape,
    verdict: verdict.Verdict,

    pub fn deinit(self: *Outcome, gpa: Allocator) void {
        gpa.free(self.root);
        gpa.free(self.ws);
        gpa.free(self.faulted_ctl);
        gpa.free(self.recovery_ctl);
        if (self.fired_id) |id| gpa.free(id);
        if (self.faulted_changes) |c| manifest.freeChanges(gpa, c);
        manifest.freeChanges(gpa, self.recovered_changes);
        self.recovered.deinit(gpa);
        contain.freeEscapes(gpa, self.escaped);
    }
};

/// What a trial compares against: the reference state and trace from the baseline.
pub const Reference = struct {
    ctx: *const session.Context,
    manifest: manifest.Manifest,
    boundaries: []const trace.Boundary,
    main_end: ?usize,
    stable: []const trace.Boundary,
};

fn phaseEnv(gpa: Allocator, io: std.Io, ref: Reference, ws: []const u8, ctl: []const u8, mode: []const u8, fault_env: ?[]const u8, opts: Options) !std.process.Environ.Map {
    const phase_run = workspace.Run{ .root = "", .ws = ws, .ctl = ctl };
    var env = try workspace.env(gpa, io, phase_run, &ref.ctx.base_env, opts.seed);
    errdefer env.deinit();
    try env.put("BASH_ENV", ref.ctx.preload_path);
    try env.put("SF_MODE", mode);
    try env.put("SF_MARK_END", "1");
    if (fault_env) |f| try env.put("SF_FAULT", f);
    return env;
}

fn runPhase(
    gpa: Allocator,
    io: std.Io,
    ref: Reference,
    root: []const u8,
    ws: []const u8,
    ctl: []const u8,
    run_id: []const u8,
    mode: []const u8,
    fault_env: ?[]const u8,
    opts: Options,
    escapes_out: *std.ArrayList(contain.Escape),
) !supervise.Result {
    var env = try phaseEnv(gpa, io, ref, ws, ctl, mode, fault_env, opts);
    defer env.deinit();
    const argv = try ref.ctx.runArgv(gpa, env.get("HOME") orelse "");
    defer session.Context.freeRunArgv(gpa, argv);

    const stdout_path = try std.Io.Dir.path.join(gpa, &.{ ctl, "stdout.log" });
    defer gpa.free(stdout_path);
    const stderr_path = try std.Io.Dir.path.join(gpa, &.{ ctl, "stderr.log" });
    defer gpa.free(stderr_path);
    const marker = try std.Io.Dir.path.join(gpa, &.{ ctl, "fault" });
    defer gpa.free(marker);

    return session.superviseContained(gpa, io, ref.ctx, root, ws, .{
        .argv = argv,
        .env = &env,
        .cwd = ws,
        .stdout_path = stdout_path,
        .stderr_path = stderr_path,
        .timeout_ms = ref.ctx.timeout_s * 1000,
        .run_id = run_id,
        .fault_marker = if (fault_env != null) marker else null,
        .grace_ms = opts.grace_ms,
    }, escapes_out);
}

/// The end state of the trial workspace, captured the way the reference runs were. Probes run with the
/// environment of a run whose control directory is `ctl`.
fn buildManifest(gpa: Allocator, io: std.Io, ref: Reference, ws: []const u8, ctl: []const u8, opts: Options) !manifest.Manifest {
    var env = try phaseEnv(gpa, io, ref, ws, ctl, "recovery", null, opts);
    defer env.deinit();
    return state.capture(gpa, io, ref.ctx.state, ws, &.{}, &env, ctl);
}

/// The arguments of the failed call, the last field of a failure's fault record.
fn failedArgs(detail: []const u8) []const u8 {
    // name, call, kind, status, then the arguments.
    var it = std.mem.splitScalar(u8, detail, '\t');
    var i: usize = 0;
    while (it.next()) |field| : (i += 1) {
        if (i == 4) return field;
    }
    return "";
}

/// Whether an effect the scenario marks `once` was recorded more than once across both runs of a trial.
fn onceRepeated(gpa: Allocator, io: std.Io, sc: *scenario.Scenario, faulted_ctl: []const u8, recovery_ctl: []const u8) !bool {
    if (sc.once.len == 0) return false;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for ([_][]const u8{ faulted_ctl, recovery_ctl }) |ctl| {
        const path = try std.Io.Dir.path.join(gpa, &.{ ctl, "effects.log" });
        defer gpa.free(path);
        const part = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 * 1024 * 1024)) catch continue;
        defer gpa.free(part);
        try text.appendSlice(gpa, part);
        if (part.len > 0 and part[part.len - 1] != '\n') try text.append(gpa, '\n');
    }
    const effects = try stubs.parseJournal(gpa, text.items);
    defer gpa.free(effects);
    for (sc.once) |entry| {
        var n: usize = 0;
        for (effects) |e| {
            if (!std.mem.eql(u8, e.cmd, entry.cmd)) continue;
            if (try sc.findPattern(e.args, entry.match)) n += 1;
        }
        if (n > 1) return true;
    }
    return false;
}

/// Runs the trial named `name` (its directory under session/runs) with `fault` armed.
pub fn run(gpa: Allocator, io: std.Io, ref: Reference, name: []const u8, fault: Fault, opts: Options) !Outcome {
    const created = try workspace.create(gpa, io, ref.ctx.session_dir, name, ref.ctx.abs_fixture);
    errdefer created.deinit(gpa);
    const recovery_ctl = try std.Io.Dir.path.join(gpa, &.{ created.root, "ctl-recovery" });
    errdefer gpa.free(recovery_ctl);
    try std.Io.Dir.cwd().createDirPath(io, recovery_ctl);

    const fault_env = try fault.envValue(gpa);
    defer gpa.free(fault_env);

    const faulted_run_id = try std.fmt.allocPrint(gpa, "{s}-{s}", .{ std.fs.path.basename(ref.ctx.session_dir), name });
    defer gpa.free(faulted_run_id);
    const recovery_run_id = try std.fmt.allocPrint(gpa, "{s}-r", .{faulted_run_id});
    defer gpa.free(recovery_run_id);

    var container_escapes: std.ArrayList(contain.Escape) = .empty;
    defer {
        for (container_escapes.items) |e| gpa.free(e.path);
        container_escapes.deinit(gpa);
    }
    const faulted = try runPhase(gpa, io, ref, created.root, created.ws, created.ctl, faulted_run_id, "fault", fault_env, opts, &container_escapes);

    const trace_path = try std.Io.Dir.path.join(gpa, &.{ created.ctl, "trace.log" });
    defer gpa.free(trace_path);
    const trace_text = try session.readTraceText(gpa, io, trace_path);
    defer gpa.free(trace_text);
    const faulted_trace = try trace.parse(gpa, trace_text);
    defer faulted_trace.deinit(gpa);

    const fired_id: ?[]const u8 = if (faulted_trace.fault) |f| try gpa.dupe(u8, f.id) else null;
    errdefer if (fired_id) |id| gpa.free(id);

    // Only the boundaries written before the fault record count; the trace keeps them in order, and the
    // fault record follows the boundary it fired at.
    var before: []const trace.Boundary = faulted_trace.boundaries;
    if (faulted_trace.fault) |f| {
        if (!std.mem.eql(u8, f.id, "end")) {
            for (faulted_trace.boundaries, 0..) |b, i| {
                if (std.mem.eql(u8, b.id, f.id)) {
                    before = faulted_trace.boundaries[0 .. i + 1];
                    break;
                }
            }
        }
    }

    var divergence = try diverge.check(gpa, ref.boundaries, ref.main_end, ref.stable, before, fired_id);
    if (divergence == .consistent) {
        switch (fault) {
            .crash => |c| {
                if (!std.mem.eql(u8, c.point, fired_id.?)) divergence = .diverged;
            },
            .fail => |f| {
                if (!std.mem.eql(u8, f.expected_id, fired_id.?)) divergence = .diverged;
            },
        }
    }

    var faulted_changes: ?[]manifest.Change = null;
    errdefer if (faulted_changes) |c| manifest.freeChanges(gpa, c);
    if (fault == .fail and !faulted.timed_out) {
        const fm = try buildManifest(gpa, io, ref, created.ws, created.ctl, opts);
        defer fm.deinit(gpa);
        faulted_changes = try manifest.diff(gpa, ref.manifest, fm);
    }

    if (opts.after_faulted) |h| h.call(h.ptr, created.ws);

    var recovery: ?supervise.Result = null;
    if (!faulted.timed_out) {
        recovery = try runPhase(gpa, io, ref, created.root, created.ws, recovery_ctl, recovery_run_id, "recovery", null, opts, &container_escapes);
    }

    const recovered = try buildManifest(gpa, io, ref, created.ws, recovery_ctl, opts);
    errdefer recovered.deinit(gpa);
    const recovered_changes = try manifest.diff(gpa, ref.manifest, recovered);
    errdefer manifest.freeChanges(gpa, recovered_changes);

    const sc = ref.ctx.scenario;
    var optional = false;
    if (sc) |x| if (fault == .fail and x.optional.len > 0) {
        if (faulted_trace.fault) |f| {
            optional = try x.matchesEffect(x.optional, fault.fail.name, failedArgs(f.detail));
        }
    };
    const doubled = if (sc) |x| try onceRepeated(gpa, io, x, created.ctl, recovery_ctl) else false;

    const all_escapes = try session.collectEscapes(gpa, io, ref.ctx, created.root, &container_escapes);
    defer contain.freeEscapes(gpa, all_escapes);
    const escaped = try contain.newEscapes(gpa, all_escapes, ref.ctx.ref_escapes);
    errdefer contain.freeEscapes(gpa, escaped);

    var v = verdict.classify(.{
        .mode = fault,
        .faulted_exit = faulted.exit,
        .faulted_timed_out = faulted.timed_out,
        .fired = fired_id != null,
        .diverged = divergence == .diverged,
        .recovery_exit = if (recovery) |r| r.exit else .{ .code = 0 },
        .recovery_timed_out = if (recovery) |r| r.timed_out else false,
        .recovered_changes = recovered_changes.len,
        .faulted_changes = if (faulted_changes) |c| c.len else 0,
        .optional = optional,
        .doubled = doubled,
        .escaped = escaped.len > 0,
    });
    if (sc) |x| if (x.check_ref != null) {
        const infos = try gpa.alloc(scenario.ChangeInfo, recovered_changes.len);
        defer gpa.free(infos);
        for (recovered_changes, infos) |ch, *info| info.* = .{ .path = ch.path, .what = @tagName(ch.what) };
        if (try x.check(.{
            .verdict = @tagName(v),
            .mode = @tagName(@as(verdict.Mode, fault)),
            .boundary = opts.point,
            .command = if (fault == .fail) fault.fail.name else null,
            .changes = infos,
        })) |vname| v = verdict.Verdict.parse(vname).?;
    };

    return Outcome{
        .root = created.root,
        .ws = created.ws,
        .faulted_ctl = created.ctl,
        .recovery_ctl = recovery_ctl,
        .faulted = faulted,
        .recovery = recovery,
        .fired = fired_id != null,
        .divergence = divergence,
        .fired_id = fired_id,
        .faulted_changes = faulted_changes,
        .recovered_changes = recovered_changes,
        .recovered = recovered,
        .escaped = escaped,
        .verdict = v,
    };
}

test "fault env values" {
    const gpa = std.testing.allocator;
    const crash: Fault = .{ .crash = .{ .point = "14/3", .signal = .TERM } };
    const c = try crash.envValue(gpa);
    defer gpa.free(c);
    try std.testing.expectEqualStrings("crash:14/3:TERM", c);

    const paths = [_][]const u8{ "/bin/cp", "/usr/bin/cp" };
    const fail: Fault = .{ .fail = .{ .name = "cp", .call = 2, .kind = .after, .status = 1, .paths = &paths, .expected_id = "7" } };
    const f = try fail.envValue(gpa);
    defer gpa.free(f);
    try std.testing.expectEqualStrings("fail:cp:2:after:1:/bin/cp,/usr/bin/cp", f);
}

fn writeScript(io: std.Io, dir: std.Io.Dir, name: []const u8, body: []const u8) !void {
    var file = try dir.createFile(io, name, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, body);
}

test "crash trial on a three-line script" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const dir_path = dir_buf[0..dir_len];

    const script_path = try std.Io.Dir.path.join(gpa, &.{ dir_path, "three.sh" });
    defer gpa.free(script_path);
    try writeScript(io, tmp.dir, "three.sh", "#!/usr/bin/env bash\necho a >> log\necho b >> log\necho c >> log\n");
    const out_dir = try std.Io.Dir.path.join(gpa, &.{ dir_path, "out" });
    defer gpa.free(out_dir);

    var b = try session.baseline(gpa, io, .{ .script = script_path, .out = out_dir }, null);
    defer b.deinit(gpa);
    defer session.deinitErrors(gpa);

    // log grows by one line per command, so crashing before the second command leaves "a" and the
    // recovery run appends all three again: the recovered state differs from the reference.
    const ref: Reference = .{
        .ctx = &b.ctx,
        .manifest = b.reference,
        .boundaries = b.trace.boundaries,
        .main_end = b.trace.main_end,
        .stable = b.stable,
    };
    var out = try run(gpa, io, ref, "trial-0001", .{ .crash = .{ .point = "2", .signal = .KILL } }, .{});
    defer out.deinit(gpa);

    try std.testing.expectEqualDeep(supervise.Exit{ .signal = 9 }, out.faulted.exit);
    try std.testing.expect(out.fired);
    try std.testing.expectEqual(diverge.Result.consistent, out.divergence);
    try std.testing.expectEqualDeep(supervise.Exit{ .code = 0 }, out.recovery.?.exit);
    try std.testing.expectEqual(@as(usize, 1), out.recovered_changes.len);
    try std.testing.expectEqualStrings("log", out.recovered_changes[0].path);
    try std.testing.expectEqual(verdict.Verdict.DRIFT, out.verdict);
}
