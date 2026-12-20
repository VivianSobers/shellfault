//! `shellfault run`: the baseline, then the trials, then the summary.
const std = @import("std");
const Allocator = std.mem.Allocator;
const cli = @import("cli.zig");
const session = @import("session.zig");
const trial = @import("trial.zig");
const trace = @import("trace.zig");
const points = @import("points.zig");
const verdict = @import("verdict.zig");
const supervise = @import("supervise.zig");
const case = @import("case.zig");
const manifest = @import("manifest.zig");
const workspace = @import("workspace.zig");
const scenario = @import("scenario.zig");
const contain = @import("contain.zig");
const build_options = @import("build_options");

pub const Out = struct {
    gpa: Allocator,
    io: std.Io,

    pub fn print(self: Out, comptime fmt: []const u8, args: anytype) void {
        const line = std.fmt.allocPrint(self.gpa, fmt, args) catch return;
        defer self.gpa.free(line);
        std.Io.File.stdout().writeStreamingAll(self.io, line) catch {};
    }
};

/// One planned trial.
pub const Planned = struct {
    fault: trial.Fault,
    /// Where it fires, for display: the boundary, or the call's boundary in the reference.
    boundary: ?trace.Boundary,
};

/// One finished trial, as the summary and the session record need it.
pub const Record = struct {
    number: usize,
    mode: verdict.Mode,
    verdict: verdict.Verdict,
    /// Signal for crash trials, "<name>#<call>:<kind>" for failure trials.
    what: []const u8,
    point: []const u8,
    location: []const u8,
    command: []const u8,
};

/// The source path shown to users: relative to the script's directory when it is inside it.
pub fn displaySource(script: []const u8, source: []const u8) []const u8 {
    const dir = std.fs.path.dirname(script) orelse return source;
    if (source.len > dir.len + 1 and std.mem.startsWith(u8, source, dir) and source[dir.len] == '/') {
        return source[dir.len + 1 ..];
    }
    return source;
}

/// First line of a command, cut to `max` bytes, for one-line output.
pub fn shortCommand(cmd: []const u8, max: usize) []const u8 {
    const nl = std.mem.indexOfScalar(u8, cmd, '\n') orelse cmd.len;
    return cmd[0..@min(nl, max)];
}

fn toTrialSignal(s: cli.Signal) trial.Signal {
    return switch (s) {
        .KILL => .KILL,
        .TERM => .TERM,
        .INT => .INT,
        .HUP => .HUP,
    };
}

/// Crash points to try, with how many stable boundaries the selection left out.
pub const Selection = struct {
    boundaries: []const trace.Boundary,
    skipped: usize,
};

pub fn selectCrashPoints(gpa: Allocator, b: *const session.Baseline, opts: cli.RunOptions, chosen_by: scenario.Selected) !Selection {
    if (chosen_by.points != null) {
        var list: std.ArrayList(trace.Boundary) = .empty;
        errdefer list.deinit(gpa);
        for (b.stable) |bd| {
            if (chosen_by.hasPoint(bd.id)) try list.append(gpa, bd);
        }
        const owned = try list.toOwnedSlice(gpa);
        return .{ .boundaries = owned, .skipped = b.stable.len - owned.len };
    }
    const chosen = switch (opts.selection) {
        .default => try points.firstAndLastPerLine(gpa, b.stable),
        .exhaustive => try gpa.dupe(trace.Boundary, b.stable),
        .sample => try points.sample(gpa, b.stable, opts.sample_n, opts.seed.?),
    };
    return .{ .boundaries = chosen, .skipped = b.stable.len - chosen.len };
}

fn plural(n: usize, one: []const u8, many: []const u8) []const u8 {
    return if (n == 1) one else many;
}

fn skippedCallReason(sel: cli.Selection) []const u8 {
    return switch (sel) {
        .default => "not first or last of their command on their line",
        .exhaustive => "",
        .sample => "not in the sample",
    };
}

fn skippedReason(sel: cli.Selection) []const u8 {
    return switch (sel) {
        .default => "not first or last on their line",
        .exhaustive => "",
        .sample => "not in the sample",
    };
}

pub fn planCrash(gpa: Allocator, b: *const session.Baseline, sel: Selection, signal: cli.Signal, chosen_by: scenario.Selected) ![]Planned {
    var plan: std.ArrayList(Planned) = .empty;
    errdefer plan.deinit(gpa);
    for (sel.boundaries) |bd| {
        try plan.append(gpa, .{
            .fault = .{ .crash = .{ .point = bd.id, .signal = toTrialSignal(signal) } },
            .boundary = bd,
        });
    }
    if (b.trace.main_end != null and chosen_by.hasPoint("end")) {
        try plan.append(gpa, .{
            .fault = .{ .crash = .{ .point = "end", .signal = toTrialSignal(signal) } },
            .boundary = null,
        });
    }
    return plan.toOwnedSlice(gpa);
}

/// Failure trials to try, one per selected call, with the groups the plan's slices point into.
pub const FailPlan = struct {
    planned: []Planned,
    groups: []points.CallGroup,
    skipped: usize,
    ambiguous: usize,

    pub fn deinit(self: FailPlan, gpa: Allocator) void {
        gpa.free(self.planned);
        points.freeGroups(gpa, self.groups);
    }
};

const Candidate = struct {
    group: usize,
    call: u32,
    boundary: trace.Boundary,
    /// Position of the call in the reference trace, so trials run in the order the calls ran.
    order: usize,
};

fn callOrder(calls: []const trace.Call, c: trace.Call) usize {
    for (calls, 0..) |x, i| {
        if (x.id.ptr == c.id.ptr and x.name.ptr == c.name.ptr) return i;
    }
    return calls.len;
}

/// What the engine keeps of a finished trial: its verdict and what it wrote outside the workspace.
pub const TrialResult = struct {
    verdict: verdict.Verdict,
    escapes: []contain.Escape,

    pub fn deinit(self: TrialResult, gpa: Allocator) void {
        contain.freeEscapes(gpa, self.escapes);
    }
};

/// Prints each finished trial's row, in plan order, and counts its verdict.
const RowSink = struct {
    rec: *Recorder,
    b: *const session.Baseline,
    mode: verdict.Mode,
    signal: []const u8,
    summary: *Summary,
    mode_summary: Summary = .{},

    fn done(self: *RowSink, number: usize, p: Planned, r: TrialResult) void {
        var what_buf: [256]u8 = undefined;
        const what = switch (p.fault) {
            .crash => self.signal,
            .fail => |f| std.fmt.bufPrint(&what_buf, "{s}#{d}", .{ f.name, f.call }) catch f.name,
        };
        var loc_buf: [std.Io.Dir.max_path_bytes + 16]u8 = undefined;
        self.rec.row(rowFor(self.b.ctx.abs_script, number, self.mode, r.verdict, what, p, &loc_buf), r.escapes);
        self.mode_summary.add(r.verdict);
        self.summary.add(r.verdict);
    }
};

/// Runs planned trials one at a time, or with `-j N` in up to N worker processes. Workers write their
/// case directories themselves; the rows come out in plan order either way, with the same numbers.
const Runner = struct {
    gpa: Allocator,
    io: std.Io,
    opts: cli.RunOptions,
    b: *const session.Baseline,
    cc: *const CaseContext,
    ref: trial.Reference,
    trial_opts: trial.Options,

    /// Runs trial `number` for `p`: writes its case if it did not pass and removes its run directory.
    fn one(self: *const Runner, number: usize, p: Planned) !TrialResult {
        const gpa = self.gpa;
        const name = try std.fmt.allocPrint(gpa, "trial-{d:0>4}", .{number});
        defer gpa.free(name);
        var t_opts = self.trial_opts;
        if (p.boundary) |bd| t_opts.point = pointInfo(bd);
        var outcome = try trial.run(gpa, self.io, self.ref, name, p.fault, t_opts);
        defer outcome.deinit(gpa);
        if (outcome.verdict != .PASS) {
            const case_dir = try writeCase(gpa, self.io, self.opts, self.b, self.cc, number, p, &outcome, self.trial_opts.grace_ms);
            gpa.free(case_dir);
        }
        std.Io.Dir.cwd().deleteTree(self.io, outcome.root) catch {};
        const escapes = try gpa.alloc(contain.Escape, outcome.escaped.len);
        for (outcome.escaped, escapes) |e, *o| o.* = .{ .path = try gpa.dupe(u8, e.path), .removed = e.removed };
        return .{ .verdict = outcome.verdict, .escapes = escapes };
    }

    fn resultPath(self: *const Runner, number: usize) ![]u8 {
        const name = try std.fmt.allocPrint(self.gpa, "trial-{d:0>4}.result", .{number});
        defer self.gpa.free(name);
        return std.fs.path.join(self.gpa, &.{ self.b.ctx.session_dir, "runs", name });
    }

    /// Runs `plan`, numbering its trials from first_number + 1, and hands each result to `sink` in order.
    fn runAll(self: *const Runner, plan: []const Planned, first_number: usize, sink: *RowSink) !void {
        const gpa = self.gpa;
        if (self.opts.jobs <= 1 or plan.len <= 1) {
            for (plan, 0..) |p, i| {
                const r = try self.one(first_number + i + 1, p);
                defer r.deinit(gpa);
                sink.done(first_number + i + 1, p, r);
            }
            return;
        }

        const results = try gpa.alloc(?TrialResult, plan.len);
        defer {
            for (results) |r| if (r) |x| x.deinit(gpa);
            gpa.free(results);
        }
        @memset(results, null);
        const Worker = struct { pid: std.c.pid_t, index: usize };
        var running: std.ArrayList(Worker) = .empty;
        defer running.deinit(gpa);
        var next_start: usize = 0;
        var next_print: usize = 0;
        var failed = false;
        while (next_print < plan.len) {
            while (!failed and running.items.len < self.opts.jobs and next_start < plan.len) : (next_start += 1) {
                const number = first_number + next_start + 1;
                const pid = std.c.fork();
                if (pid < 0) return error.ForkFailed;
                if (pid == 0) {
                    const r = self.one(number, plan[next_start]) catch std.c._exit(3);
                    const text = escapesText(gpa, r.escapes) catch std.c._exit(3);
                    const body = std.fmt.allocPrint(gpa, "{s}\n{s}", .{ @tagName(r.verdict), text }) catch std.c._exit(3);
                    const path = self.resultPath(number) catch std.c._exit(3);
                    std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = body }) catch std.c._exit(3);
                    std.c._exit(0);
                }
                try running.append(gpa, .{ .pid = pid, .index = next_start });
            }
            if (running.items.len == 0) break;

            var status: c_int = 0;
            const pid = std.c.waitpid(-1, &status, 0);
            if (pid < 0) return error.WaitpidFailed;
            for (running.items, 0..) |w, k| {
                if (w.pid != pid) continue;
                _ = running.swapRemove(k);
                const number = first_number + w.index + 1;
                const path = try self.resultPath(number);
                defer gpa.free(path);
                const ustatus: u32 = @bitCast(status);
                const ok = std.posix.W.IFEXITED(ustatus) and std.posix.W.EXITSTATUS(ustatus) == 0;
                const text = if (ok) std.Io.Dir.cwd().readFileAlloc(self.io, path, gpa, .limited(16 * 1024 * 1024)) catch null else null;
                if (text) |t| {
                    defer gpa.free(t);
                    std.Io.Dir.cwd().deleteFile(self.io, path) catch {};
                    const nl = std.mem.indexOfScalar(u8, t, '\n') orelse t.len;
                    const v = verdict.Verdict.parse(t[0..nl]) orelse {
                        failed = true;
                        break;
                    };
                    results[w.index] = .{ .verdict = v, .escapes = try parseEscapes(gpa, t[@min(nl + 1, t.len)..]) };
                } else failed = true;
                break;
            }
            while (next_print < plan.len) : (next_print += 1) {
                const r = results[next_print] orelse break;
                sink.done(first_number + next_print + 1, plan[next_print], r);
            }
            if (failed and running.items.len == 0) return error.TrialFailed;
        }
    }
};

/// One line per path: "wrote /etc/x" or "removed /etc/y".
pub fn escapesText(gpa: Allocator, list: []const contain.Escape) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (list) |e| try out.print(gpa, "{s} {s}\n", .{ if (e.removed) "removed" else "wrote", e.path });
    return out.toOwnedSlice(gpa);
}

/// Parses escapesText output.
pub fn parseEscapes(gpa: Allocator, text: []const u8) ![]contain.Escape {
    var out: std.ArrayList(contain.Escape) = .empty;
    errdefer {
        for (out.items) |e| gpa.free(e.path);
        out.deinit(gpa);
    }
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "wrote ")) {
            try out.append(gpa, .{ .path = try gpa.dupe(u8, line["wrote ".len..]), .removed = false });
        } else if (std.mem.startsWith(u8, line, "removed ")) {
            try out.append(gpa, .{ .path = try gpa.dupe(u8, line["removed ".len..]), .removed = true });
        }
    }
    return out.toOwnedSlice(gpa);
}

/// Prints escapesText output indented under a row.
pub fn printEscapeLines(gpa: Allocator, io: std.Io, text: []const u8) void {
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |l| {
        const out = std.fmt.allocPrint(gpa, "  {s}\n", .{l}) catch return;
        defer gpa.free(out);
        std.Io.File.stdout().writeStreamingAll(io, out) catch {};
    }
}

pub fn pointInfo(bd: trace.Boundary) scenario.PointInfo {
    return .{ .id = bd.id, .file = bd.source, .line = bd.line, .funcs = bd.funcs, .command = bd.command };
}

/// Runs the scenario's select() hook over the stable points and the calls that failure trials can fail.
fn scenarioSelect(gpa: Allocator, b: *const session.Baseline) !scenario.Selected {
    const sc = b.ctx.scenario orelse return .{};
    if (sc.select_ref == null) return .{};
    // The stable points, then the end of the script as a point with id "end" when the script has one.
    const n_end: usize = @intFromBool(b.trace.main_end != null);
    const pts = try gpa.alloc(scenario.PointInfo, b.stable.len + n_end);
    defer gpa.free(pts);
    for (b.stable, pts[0..b.stable.len]) |bd, *p| p.* = pointInfo(bd);
    if (n_end == 1) pts[b.stable.len] = .{ .id = "end", .file = "", .line = 0, .funcs = "", .command = "" };

    var stable_map = std.StringHashMap(trace.Boundary).init(gpa);
    defer stable_map.deinit();
    for (b.stable) |bd| try stable_map.put(bd.id, bd);
    var computed: usize = 0;
    const groups = try points.groupCalls(gpa, b.trace.calls, &computed);
    defer points.freeGroups(gpa, groups);
    var calls: std.ArrayList(scenario.CallInfo) = .empty;
    defer calls.deinit(gpa);
    for (groups) |g| {
        for (g.calls, 1..) |c, k| {
            const bd = stable_map.get(c.id) orelse continue;
            try calls.append(gpa, .{ .command = g.name, .call = @intCast(k), .id = c.id, .file = bd.source, .line = bd.line });
        }
    }
    return sc.select(gpa, pts, calls.items);
}

pub fn planFail(gpa: Allocator, b: *const session.Baseline, opts: cli.RunOptions, chosen_by: scenario.Selected) !FailPlan {
    var computed: usize = 0;
    const groups = try points.groupCalls(gpa, b.trace.calls, &computed);
    errdefer points.freeGroups(gpa, groups);

    var stable_map = std.StringHashMap(trace.Boundary).init(gpa);
    defer stable_map.deinit();
    for (b.stable) |bd| try stable_map.put(bd.id, bd);

    // A call can only be judged when its boundary is stable in both reference runs.
    var cands: std.ArrayList(Candidate) = .empty;
    defer cands.deinit(gpa);
    var ambiguous: usize = 0;
    for (groups, 0..) |g, gi| {
        for (g.calls, 0..) |c, k| {
            const bd = stable_map.get(c.id) orelse {
                ambiguous += 1;
                continue;
            };
            try cands.append(gpa, .{ .group = gi, .call = @intCast(k + 1), .boundary = bd, .order = callOrder(b.trace.calls, c) });
        }
    }

    var chosen: std.ArrayList(Candidate) = .empty;
    defer chosen.deinit(gpa);
    if (chosen_by.calls != null) {
        for (cands.items) |cnd| {
            if (chosen_by.hasCall(groups[cnd.group].name, cnd.call)) try chosen.append(gpa, cnd);
        }
    } else switch (opts.selection) {
        .exhaustive => try chosen.appendSlice(gpa, cands.items),
        .default => {
            // First and last call of each command on each source line.
            for (cands.items, 0..) |cnd, i| {
                var first = true;
                var last = true;
                for (cands.items, 0..) |other, j| {
                    if (other.group != cnd.group or other.boundary.line != cnd.boundary.line or
                        !std.mem.eql(u8, other.boundary.source, cnd.boundary.source)) continue;
                    if (j < i) first = false;
                    if (j > i) last = false;
                }
                if (first or last) try chosen.append(gpa, cnd);
            }
        },
        .sample => {
            const n = @min(opts.sample_n, cands.items.len);
            const idx = try gpa.alloc(usize, cands.items.len);
            defer gpa.free(idx);
            for (idx, 0..) |*p, i| p.* = i;
            var rng = points.SplitMix64{ .state = opts.seed.? };
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const j = i + @as(usize, @intCast(rng.below(cands.items.len - i)));
                std.mem.swap(usize, &idx[i], &idx[j]);
            }
            std.sort.pdq(usize, idx[0..n], {}, std.sort.asc(usize));
            for (idx[0..n]) |k| try chosen.append(gpa, cands.items[k]);
        },
    }

    std.sort.pdq(Candidate, chosen.items, {}, struct {
        fn lt(_: void, a: Candidate, c: Candidate) bool {
            return a.order < c.order;
        }
    }.lt);

    var planned: std.ArrayList(Planned) = .empty;
    errdefer planned.deinit(gpa);
    for (chosen.items) |cnd| {
        const g = groups[cnd.group];
        try planned.append(gpa, .{
            .fault = .{ .fail = .{
                .name = g.name,
                .call = cnd.call,
                .kind = switch (opts.fail_kind) {
                    .before => .before,
                    .after => .after,
                },
                .status = 1,
                .paths = g.paths,
                .expected_id = cnd.boundary.id,
            } },
            .boundary = cnd.boundary,
        });
    }
    return .{
        .planned = try planned.toOwnedSlice(gpa),
        .groups = groups,
        .skipped = cands.items.len - chosen.items.len,
        .ambiguous = ambiguous + computed,
    };
}

pub fn exitFinding(e: supervise.Exit, buf: []u8) []const u8 {
    return switch (e) {
        .code => |c| std.fmt.bufPrint(buf, "exit {d}", .{c}) catch "exit ?",
        .signal => |s| std.fmt.bufPrint(buf, "signal {d}", .{s}) catch "signal ?",
    };
}

const all_verdicts = std.enums.values(verdict.Verdict);

pub const Summary = struct {
    counts: [all_verdicts.len]usize = @splat(0),
    trials: usize = 0,
    findings: usize = 0,

    pub fn add(self: *Summary, v: verdict.Verdict) void {
        self.counts[@intFromEnum(v)] += 1;
        self.trials += 1;
        if (v.isFinding()) self.findings += 1;
    }
};

/// "4 trials: 3 PASS, 1 DRIFT", in the order of the verdict table.
pub fn formatCounts(gpa: Allocator, s: Summary) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    const head = try std.fmt.allocPrint(gpa, "{d} trial{s}", .{ s.trials, if (s.trials == 1) "" else "s" });
    defer gpa.free(head);
    try buf.appendSlice(gpa, head);
    var first = true;
    for (all_verdicts) |v| {
        const i = @intFromEnum(v);
        if (s.counts[i] > 0) {
            try buf.appendSlice(gpa, if (first) ": " else ", ");
            first = false;
            const part = try std.fmt.allocPrint(gpa, "{d} {s}", .{ s.counts[i], @tagName(v) });
            defer gpa.free(part);
            try buf.appendSlice(gpa, part);
        }
    }
    return buf.toOwnedSlice(gpa);
}

/// One trial as it is printed and recorded in trials.tsv.
pub const Row = struct {
    number: usize,
    mode: []const u8,
    verdict: []const u8,
    /// Signal for crash trials, "<command>#<call>" for failure trials.
    what: []const u8,
    /// Boundary ID, "end", or the failure kind.
    point: []const u8,
    /// "file:line" of the boundary, or empty.
    location: []const u8,
    command: []const u8,
};

pub fn formatRow(gpa: Allocator, r: Row) ![]u8 {
    if (r.location.len > 0) {
        return std.fmt.allocPrint(gpa, "{s: <8} {s: <5} {s: <8} {s: <6} {s}  {s}\n", .{ r.verdict, r.mode, r.what, r.point, r.location, shortCommand(r.command, 72) });
    }
    return std.fmt.allocPrint(gpa, "{s: <8} {s: <5} {s: <8} {s}\n", .{ r.verdict, r.mode, r.what, r.point });
}

fn appendEscaped(gpa: Allocator, buf: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |c| {
        switch (c) {
            '\\' => try buf.appendSlice(gpa, "\\\\"),
            '\t' => try buf.appendSlice(gpa, "\\t"),
            '\n' => try buf.appendSlice(gpa, "\\n"),
            '\r' => try buf.appendSlice(gpa, "\\r"),
            else => try buf.append(gpa, c),
        }
    }
}

/// What `run` printed, kept in the session directory so `report` can print it again: session.tsv holds
/// the lines in order, with a `rows<TAB>mode` marker where that mode's trial lines go, and trials.tsv
/// holds one row per trial.
pub const Recorder = struct {
    gpa: Allocator,
    io: std.Io,
    out: Out,
    lines: std.ArrayList(u8) = .empty,
    rows: std.ArrayList(u8) = .empty,
    session_dir: []const u8,
    /// Record without printing, for --format other than text.
    quiet: bool = false,

    pub fn deinit(self: *Recorder) void {
        self.lines.deinit(self.gpa);
        self.rows.deinit(self.gpa);
    }

    pub fn line(self: *Recorder, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.allocPrint(self.gpa, fmt, args) catch return;
        defer self.gpa.free(text);
        if (!self.quiet) std.Io.File.stdout().writeStreamingAll(self.io, text) catch {};
        self.lines.appendSlice(self.gpa, "line\t") catch return;
        appendEscaped(self.gpa, &self.lines, std.mem.trimEnd(u8, text, "\n")) catch return;
        self.lines.append(self.gpa, '\n') catch return;
        self.flush();
    }

    /// A fact about the session for machine-readable reports, not printed.
    pub fn meta(self: *Recorder, key: []const u8, value: []const u8) void {
        self.lines.print(self.gpa, "meta\t{s}\t", .{key}) catch return;
        appendEscaped(self.gpa, &self.lines, value) catch return;
        self.lines.append(self.gpa, '\n') catch return;
        self.flush();
    }

    pub fn rowsHere(self: *Recorder, mode: []const u8) void {
        self.lines.print(self.gpa, "rows\t{s}\n", .{mode}) catch return;
        self.flush();
    }

    pub fn row(self: *Recorder, r: Row, escapes: []const contain.Escape) void {
        const text = formatRow(self.gpa, r) catch return;
        defer self.gpa.free(text);
        const esc = escapesText(self.gpa, escapes) catch return;
        defer self.gpa.free(esc);
        if (!self.quiet) {
            std.Io.File.stdout().writeStreamingAll(self.io, text) catch {};
            printEscapeLines(self.gpa, self.io, esc);
        }
        self.rows.print(self.gpa, "{d}\t{s}\t{s}\t", .{ r.number, r.mode, r.verdict }) catch return;
        appendEscaped(self.gpa, &self.rows, r.what) catch return;
        self.rows.append(self.gpa, '\t') catch return;
        appendEscaped(self.gpa, &self.rows, r.point) catch return;
        self.rows.append(self.gpa, '\t') catch return;
        appendEscaped(self.gpa, &self.rows, r.location) catch return;
        self.rows.append(self.gpa, '\t') catch return;
        appendEscaped(self.gpa, &self.rows, r.command) catch return;
        self.rows.append(self.gpa, '\t') catch return;
        appendEscaped(self.gpa, &self.rows, esc) catch return;
        self.rows.append(self.gpa, '\n') catch return;
        self.flush();
    }

    /// Rewrites both files, so an interrupted session still has a readable record.
    fn flush(self: *Recorder) void {
        var dir = std.Io.Dir.cwd().openDir(self.io, self.session_dir, .{}) catch return;
        defer dir.close(self.io);
        dir.writeFile(self.io, .{ .sub_path = "session.tsv", .data = self.lines.items }) catch {};
        dir.writeFile(self.io, .{ .sub_path = "trials.tsv", .data = self.rows.items }) catch {};
    }
};

pub fn rowFor(script: []const u8, number: usize, mode: verdict.Mode, v: verdict.Verdict, what: []const u8, p: Planned, loc_buf: []u8) Row {
    var r: Row = .{
        .number = number,
        .mode = @tagName(mode),
        .verdict = @tagName(v),
        .what = what,
        .point = "end",
        .location = "",
        .command = "",
    };
    if (p.boundary) |bd| {
        r.point = bd.id;
        r.location = std.fmt.bufPrint(loc_buf, "{s}:{d}", .{ displaySource(script, bd.source), bd.line }) catch "";
        r.command = bd.command;
    }
    return r;
}

/// Facts about the session that every case records.
pub const CaseContext = struct {
    fixture_sha: [64]u8,
    bash_info: []const u8,
    bash_version: []const u8,
    bash_path: []const u8,
    uname: case.Uname,
    env: []case.EnvVar,
    ref_tokens_buf: [2][]const u8 = undefined,
    ref_real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined,
    ref_tokens: []const []const u8 = &.{},
    ref_manifest_text: []u8,
    ref_trace_text: []const u8,
    /// IDs of the boundaries both reference runs agreed on, one per line.
    ref_stable_text: []u8,

    pub fn deinit(self: *CaseContext, gpa: Allocator) void {
        gpa.free(self.bash_info);
        gpa.free(self.env);
        gpa.free(self.ref_manifest_text);
        gpa.free(self.ref_stable_text);
    }
};

/// `$BASH_VERSION` and `$BASH` (its full path) of the Bash that runs the target, one per line, or
/// "unknown".
pub fn bashVersion(gpa: Allocator, io: std.Io, ctx: *const session.Context) []const u8 {
    const out_path = std.Io.Dir.path.join(gpa, &.{ ctx.session_dir, "bash-version.out" }) catch return gpa.dupe(u8, "unknown") catch "";
    defer gpa.free(out_path);
    const err_path = std.Io.Dir.path.join(gpa, &.{ ctx.session_dir, "bash-version.err" }) catch return gpa.dupe(u8, "unknown") catch "";
    defer gpa.free(err_path);
    const res = supervise.run(gpa, .{
        .argv = &.{ ctx.bash_exe, "-c", "printf '%s\\n%s' \"$BASH_VERSION\" \"$BASH\"" },
        .env = &ctx.base_env,
        .cwd = ctx.session_dir,
        .stdout_path = out_path,
        .stderr_path = err_path,
        .timeout_ms = 10_000,
        .run_id = "bash-version",
    }) catch return gpa.dupe(u8, "unknown") catch "";
    _ = res;
    const text = std.Io.Dir.cwd().readFileAlloc(io, out_path, gpa, .limited(256)) catch return gpa.dupe(u8, "unknown") catch "";
    std.Io.Dir.cwd().deleteFile(io, out_path) catch {};
    std.Io.Dir.cwd().deleteFile(io, err_path) catch {};
    if (text.len == 0) {
        gpa.free(text);
        return gpa.dupe(u8, "unknown") catch "";
    }
    return text;
}

pub fn initCaseContext(gpa: Allocator, io: std.Io, b: *const session.Baseline, cc: *CaseContext) !void {
    cc.fixture_sha = try case.fixtureHash(gpa, io, b.ctx.abs_fixture);
    cc.bash_info = bashVersion(gpa, io, &b.ctx);
    const nl = std.mem.indexOfScalar(u8, cc.bash_info, '\n');
    cc.bash_version = if (nl) |i| cc.bash_info[0..i] else cc.bash_info;
    cc.bash_path = if (nl) |i| cc.bash_info[i + 1 ..] else b.ctx.bash_exe;
    if (cc.bash_path.len == 0) cc.bash_path = b.ctx.bash_exe;
    cc.uname = .{};
    cc.uname.get();
    cc.env = try case.snapshotEnv(gpa, &b.ctx.base_env);
    cc.ref_tokens = try session.getWsTokens(io, b.ctx.ref_ws, &cc.ref_real_buf, &cc.ref_tokens_buf);
    cc.ref_manifest_text = try case.manifestText(gpa, b.reference);
    cc.ref_trace_text = b.trace_text;
    var ids: std.ArrayList(u8) = .empty;
    errdefer ids.deinit(gpa);
    for (b.stable) |bd| {
        try ids.appendSlice(gpa, bd.id);
        try ids.append(gpa, '\n');
    }
    cc.ref_stable_text = try ids.toOwnedSlice(gpa);
}

/// Writes the case directory for a finished trial and returns its path.
pub fn writeCase(
    gpa: Allocator,
    io: std.Io,
    opts: cli.RunOptions,
    b: *const session.Baseline,
    cc: *const CaseContext,
    number: usize,
    p: Planned,
    outcome: *const trial.Outcome,
    grace_ms: u32,
) ![]u8 {
    const mode_name = @tagName(@as(verdict.Mode, p.fault));
    var what_buf: [128]u8 = undefined;
    var point_buf: [64]u8 = undefined;
    const what: []const u8, const point: []const u8 = switch (p.fault) {
        .crash => |c| .{ @tagName(c.signal), c.point },
        .fail => |f| .{
            std.fmt.bufPrint(&what_buf, "{s}#{d}", .{ f.name, f.call }) catch f.name,
            std.fmt.bufPrint(&point_buf, "{s}", .{@tagName(f.kind)}) catch "",
        },
    };
    const name = try case.dirName(gpa, number, mode_name, what, point);
    defer gpa.free(name);
    const dir_path = try std.Io.Dir.path.join(gpa, &.{ b.ctx.session_dir, "cases", name });
    errdefer gpa.free(dir_path);
    try std.Io.Dir.cwd().createDirPath(io, dir_path);
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);

    const sha_line = try std.fmt.allocPrint(gpa, "{s}\n", .{cc.fixture_sha});
    defer gpa.free(sha_line);
    try case.writeFile(io, dir, "fixture.sha256", sha_line);

    const trace_path = try std.Io.Dir.path.join(gpa, &.{ outcome.faulted_ctl, "trace.log" });
    defer gpa.free(trace_path);
    const trace_text = std.Io.Dir.cwd().readFileAlloc(io, trace_path, gpa, .limited(256 * 1024 * 1024)) catch try gpa.dupe(u8, "");
    defer gpa.free(trace_text);
    try case.writeFile(io, dir, "trace.log", case.traceUpToFault(trace_text));

    const faulted_out = try case.combinedOutput(gpa, io, outcome.faulted_ctl);
    defer gpa.free(faulted_out);
    try case.writeFile(io, dir, "faulted.out", faulted_out);
    const recovery_out = try case.combinedOutput(gpa, io, outcome.recovery_ctl);
    defer gpa.free(recovery_out);
    try case.writeFile(io, dir, "recovery.out", recovery_out);

    // The effects journal of both runs, when stubs were called.
    var effects: std.ArrayList(u8) = .empty;
    defer effects.deinit(gpa);
    for ([_][2][]const u8{ .{ "faulted", outcome.faulted_ctl }, .{ "recovery", outcome.recovery_ctl } }) |part| {
        const path = try std.Io.Dir.path.join(gpa, &.{ part[1], "effects.log" });
        defer gpa.free(path);
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 * 1024 * 1024)) catch continue;
        defer gpa.free(text);
        try effects.print(gpa, "# {s} run\n", .{part[0]});
        try effects.appendSlice(gpa, text);
    }
    if (effects.items.len > 0) try case.writeFile(io, dir, "effects.log", effects.items);

    const state_text = try case.manifestText(gpa, outcome.recovered);
    defer gpa.free(state_text);
    try case.writeFile(io, dir, "state.manifest", state_text);

    var got_real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var got_tokens_buf: [2][]const u8 = undefined;
    const got_tokens = try session.getWsTokens(io, outcome.ws, &got_real_buf, &got_tokens_buf);
    const diff_text = try case.stateDiff(gpa, io, outcome.recovered_changes, b.ctx.ref_ws, cc.ref_tokens, outcome.ws, got_tokens);
    defer gpa.free(diff_text);
    try case.writeFile(io, dir, "state.diff", diff_text);

    try case.writeFile(io, dir, "reference.manifest", cc.ref_manifest_text);
    try case.writeFile(io, dir, "reference.trace", cc.ref_trace_text);
    try case.writeFile(io, dir, "reference.stable", cc.ref_stable_text);
    if (outcome.escaped.len > 0) {
        const text = try escapesText(gpa, outcome.escaped);
        defer gpa.free(text);
        try case.writeFile(io, dir, "escaped.txt", text);
    }
    if (b.ctx.ref_escapes.len > 0) {
        const text = try escapesText(gpa, b.ctx.ref_escapes);
        defer gpa.free(text);
        try case.writeFile(io, dir, "reference.escaped", text);
    }

    if (opts.keep) {
        const ws_copy = try std.Io.Dir.path.join(gpa, &.{ dir_path, "workspace" });
        defer gpa.free(ws_copy);
        _ = try workspace.cloneTree(outcome.ws, ws_copy);
    }

    const changes = try case.changeRecords(gpa, outcome.recovered_changes);
    defer gpa.free(changes);
    const faulted_exit = try case.exitText(gpa, outcome.faulted.exit);
    defer gpa.free(faulted_exit);
    const recovery_exit: ?[]u8 = if (outcome.recovery) |r| try case.exitText(gpa, r.exit) else null;
    defer if (recovery_exit) |t| gpa.free(t);

    var rec: case.Record = .{
        .shellfault_version = case.version,
        .git_commit = case.commit,
        .bash_path = cc.bash_path,
        .bash_version = cc.bash_version,
        .os = cc.uname.os(),
        .kernel = cc.uname.kernel(),
        .machine = cc.uname.machine(),
        .number = number,
        .mode = mode_name,
        .verdict = @tagName(outcome.verdict),
        .boundary_id = if (p.boundary) |bd| bd.id else "end",
        .faulted_exit = faulted_exit,
        .recovery_exit = recovery_exit,
        .script = b.ctx.abs_script,
        .args = b.ctx.argv[2..],
        .fixture = b.ctx.abs_fixture,
        .scenario = if (b.ctx.scenario) |sc| sc.path else null,
        .scenario_sha256 = if (b.ctx.scenario) |sc| &sc.sha256 else null,
        .allow = opts.allow,
        .contain = @tagName(b.ctx.contain.backend),
        .image = if (b.ctx.contain.backend == .container) b.ctx.contain.image else null,
        .seed = 1,
        .sample_seed = if (opts.selection == .sample) opts.seed else null,
        .timeout_s = b.ctx.timeout_s,
        .grace_ms = grace_ms,
        .changes = changes,
        .environment = cc.env,
    };
    if (p.boundary) |bd| {
        rec.file = bd.source;
        rec.line = bd.line;
        rec.functions = bd.funcs;
        rec.command = bd.command;
    }
    switch (p.fault) {
        .crash => |c| rec.signal = @tagName(c.signal),
        .fail => |f| rec.failure = .{
            .command = f.name,
            .call = f.call,
            .kind = @tagName(f.kind),
            .status = f.status,
            .paths = f.paths,
            .expected_id = f.expected_id,
        },
    }
    try case.writeJson(gpa, io, dir, rec);
    return dir_path;
}

/// Runs a whole session and returns the exit status.
pub fn run(gpa: Allocator, io: std.Io, opts: cli.RunOptions, b: *session.Baseline) !u8 {
    var rec = Recorder{ .gpa = gpa, .io = io, .out = .{ .gpa = gpa, .io = io }, .session_dir = b.ctx.session_dir, .quiet = opts.format != .text };
    defer rec.deinit();
    rec.meta("script", b.ctx.abs_script);
    rec.meta("version", build_options.version);
    rec.meta("contain", @tagName(b.ctx.contain.backend));
    var summary = Summary{};

    var rerun_finding = false;
    if (b.rerun) |finding| {
        rerun_finding = true;
        switch (finding) {
            .failed => |exit| {
                var buf: [32]u8 = undefined;
                rec.line("RERUN: second run failed ({s})\n", .{exitFinding(exit, &buf)});
            },
            .changed => |changes| {
                rec.line("RERUN: second run changed the workspace\n", .{});
                for (changes) |c| rec.line("  {s} {s}\n", .{ @tagName(c.what), c.path });
            },
        }
    }

    var externals = std.StringHashMap(usize).init(gpa);
    defer externals.deinit();
    for (b.trace.calls) |call| {
        const gop = try externals.getOrPut(call.name);
        gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
    }
    if (b.ctx.contain_warning) |w| rec.line("{s}", .{w});
    if (try b.ctx.contain.describe(gpa)) |text| {
        defer gpa.free(text);
        rec.line("{s}", .{text});
    }
    // A reference run that writes outside its workspace is a finding by itself; trials then only report
    // other paths.
    const ref_escaped = b.ctx.ref_escapes.len > 0;
    if (ref_escaped) {
        rec.line("ESCAPED: the reference run wrote outside the workspace\n", .{});
        for (b.ctx.ref_escapes) |e| rec.line("  {s} {s}\n", .{ if (e.removed) "removed" else "wrote", e.path });
    }
    rec.line("baseline ok: {d} crash points, {d} external commands\n", .{ b.crash_points.len, externals.count() });

    const ref: trial.Reference = .{
        .ctx = &b.ctx,
        .manifest = b.reference,
        .boundaries = b.trace.boundaries,
        .main_end = b.trace.main_end,
        .stable = b.stable,
    };

    var cc: CaseContext = undefined;
    try initCaseContext(gpa, io, b, &cc);
    defer cc.deinit(gpa);
    const trial_opts: trial.Options = .{};
    const chosen_by = try scenarioSelect(gpa, b);
    defer chosen_by.deinit(gpa);

    var runner: Runner = .{
        .gpa = gpa,
        .io = io,
        .opts = opts,
        .b = b,
        .cc = &cc,
        .ref = ref,
        .trial_opts = trial_opts,
    };
    var number: usize = 0;
    if (opts.mode == .crash or opts.mode == .both) {
        const sel = try selectCrashPoints(gpa, b, opts, chosen_by);
        defer gpa.free(sel.boundaries);
        const plan = try planCrash(gpa, b, sel, opts.signal, chosen_by);
        defer gpa.free(plan);

        rec.rowsHere("crash");
        var sink: RowSink = .{ .rec = &rec, .b = b, .mode = .crash, .signal = @tagName(opts.signal), .summary = &summary };
        try runner.runAll(plan, number, &sink);
        number += plan.len;
        const counts = try formatCounts(gpa, sink.mode_summary);
        defer gpa.free(counts);
        rec.line("crash: {s}\n", .{counts});
        if (sel.skipped > 0 or opts.selection != .exhaustive or chosen_by.points != null) {
            rec.line("skipped: {d} {s} {s}, {d} ambiguous\n", .{ sel.skipped, plural(sel.skipped, "boundary", "boundaries"), if (chosen_by.points != null) "not chosen by the scenario" else skippedReason(opts.selection), b.ambiguous });
        } else {
            rec.line("skipped: {d} ambiguous\n", .{b.ambiguous});
        }
    }

    if (opts.mode == .fail or opts.mode == .both) {
        const fp = try planFail(gpa, b, opts, chosen_by);
        defer fp.deinit(gpa);

        rec.rowsHere("fail");
        var sink: RowSink = .{ .rec = &rec, .b = b, .mode = .fail, .signal = "", .summary = &summary };
        try runner.runAll(fp.planned, number, &sink);
        number += fp.planned.len;
        const counts = try formatCounts(gpa, sink.mode_summary);
        defer gpa.free(counts);
        rec.line("fail ({s}): {s}\n", .{ @tagName(opts.fail_kind), counts });
        if (fp.skipped > 0 or opts.selection != .exhaustive or chosen_by.calls != null) {
            rec.line("skipped: {d} {s} {s}, {d} ambiguous\n", .{ fp.skipped, plural(fp.skipped, "call", "calls"), if (chosen_by.calls != null) "not chosen by the scenario" else skippedCallReason(opts.selection), fp.ambiguous });
        } else {
            rec.line("skipped: {d} ambiguous calls\n", .{fp.ambiguous});
        }
        const unwrappable = try session.unwrappableLines(gpa, b.trace);
        defer session.freeLines(gpa, unwrappable);
        for (unwrappable) |l| rec.line("{s}", .{l});
    }

    const findings = summary.findings + @intFromBool(rerun_finding) + @intFromBool(ref_escaped);
    if (summary.trials - summary.counts[@intFromEnum(verdict.Verdict.PASS)] > 0) {
        rec.line("findings: {d} (cases in {s}/cases)\n", .{ findings, b.ctx.session_dir });
    } else {
        rec.line("findings: {d}\n", .{findings});
    }
    if (opts.format != .text) {
        _ = try @import("report.zig").printFormatted(gpa, io, b.ctx.session_dir, opts.format);
    }
    return if (findings > 0) 1 else 0;
}

test "display source strips the script directory" {
    try std.testing.expectEqualStrings("lib/x.sh", displaySource("/a/b/run.sh", "/a/b/lib/x.sh"));
    try std.testing.expectEqualStrings("/other/x.sh", displaySource("/a/b/run.sh", "/other/x.sh"));
}

test "counts are listed in verdict order" {
    var s = Summary{};
    s.add(.DRIFT);
    s.add(.PASS);
    s.add(.PASS);
    const text = try formatCounts(std.testing.allocator, s);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("3 trials: 2 PASS, 1 DRIFT", text);
    try std.testing.expectEqual(@as(usize, 1), s.findings);
}
