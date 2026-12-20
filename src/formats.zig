//! Machine-readable reports (TAP, JUnit XML, JSON), built from a finished session's records: session.tsv,
//! trials.tsv and the cases directory. `run --format` prints one at the end of a session, and
//! `report --format` prints one for any recorded session.
const std = @import("std");
const Allocator = std.mem.Allocator;
const trace = @import("trace.zig");
const verdict = @import("verdict.zig");

pub const Format = enum {
    text,
    tap,
    junit,
    json,
};

pub const Trial = struct {
    number: usize,
    mode: []const u8,
    verdict: verdict.Verdict,
    what: []const u8,
    point: []const u8,
    location: []const u8,
    command: []const u8,
    /// "wrote /etc/x" lines.
    escapes: []const []const u8,
    /// cases/NNNN-..., when the trial did not pass.
    case_dir: ?[]const u8,
};

pub const Session = struct {
    arena: std.heap.ArenaAllocator,
    session_dir: []const u8,
    script: []const u8 = "",
    version: []const u8 = "",
    contain: []const u8 = "none",
    /// The RERUN line and its detail lines, when the rerun check found something.
    rerun: ?[]const u8 = null,
    rerun_detail: []const []const u8 = &.{},
    /// "wrote /etc/x" lines for what the reference run wrote outside its workspace.
    reference_escapes: []const []const u8 = &.{},
    findings: usize = 0,
    trials: []const Trial = &.{},

    pub fn deinit(self: *Session) void {
        self.arena.deinit();
    }
};

fn readIn(gpa: Allocator, io: std.Io, dir: []const u8, name: []const u8) ![]u8 {
    const path = try std.fs.path.join(gpa, &.{ dir, name });
    defer gpa.free(path);
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(256 * 1024 * 1024));
}

/// Reads a session directory's records.
pub fn load(gpa: Allocator, io: std.Io, session_dir: []const u8) !Session {
    var s: Session = .{ .arena = .init(gpa), .session_dir = undefined };
    errdefer s.arena.deinit();
    const a = s.arena.allocator();
    s.session_dir = try a.dupe(u8, session_dir);

    const lines = try readIn(a, io, session_dir, "session.tsv");
    const rows = readIn(a, io, session_dir, "trials.tsv") catch "";

    // Case directories by trial number.
    var cases = std.AutoHashMap(usize, []const u8).init(a);
    const cases_path = try std.fs.path.join(a, &.{ session_dir, "cases" });
    if (std.Io.Dir.cwd().openDir(io, cases_path, .{ .iterate = true })) |dir_const| {
        var dir = dir_const;
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |e| {
            if (e.kind != .directory or e.name.len < 5) continue;
            const n = std.fmt.parseInt(usize, e.name[0..4], 10) catch continue;
            try cases.put(n, try std.fmt.allocPrint(a, "cases/{s}", .{e.name}));
        }
    } else |_| {}

    var rerun_detail: std.ArrayList([]const u8) = .empty;
    var ref_escapes: std.ArrayList([]const u8) = .empty;
    const Section = enum { none, rerun, escapes };
    var section: Section = .none;
    var line_it = std.mem.splitScalar(u8, lines, '\n');
    while (line_it.next()) |raw| {
        if (raw.len == 0) continue;
        var fields = std.mem.splitScalar(u8, raw, '\t');
        const tag = fields.next() orelse continue;
        if (std.mem.eql(u8, tag, "meta")) {
            const key = fields.next() orelse continue;
            const value = try trace.unescapeCommand(a, fields.rest());
            if (std.mem.eql(u8, key, "script")) s.script = value;
            if (std.mem.eql(u8, key, "version")) s.version = value;
            if (std.mem.eql(u8, key, "contain")) s.contain = value;
            continue;
        }
        if (!std.mem.eql(u8, tag, "line")) {
            section = .none;
            continue;
        }
        const text = try trace.unescapeCommand(a, fields.rest());
        if (std.mem.startsWith(u8, text, "  ")) {
            switch (section) {
                .rerun => try rerun_detail.append(a, text[2..]),
                .escapes => try ref_escapes.append(a, text[2..]),
                .none => {},
            }
            continue;
        }
        section = .none;
        if (std.mem.startsWith(u8, text, "RERUN: ")) {
            s.rerun = text["RERUN: ".len..];
            section = .rerun;
        } else if (std.mem.startsWith(u8, text, "ESCAPED: the reference run")) {
            section = .escapes;
        } else if (std.mem.startsWith(u8, text, "findings: ")) {
            const num = text["findings: ".len..];
            const end = std.mem.indexOfScalar(u8, num, ' ') orelse num.len;
            s.findings = std.fmt.parseInt(usize, num[0..end], 10) catch 0;
        }
    }
    s.rerun_detail = try rerun_detail.toOwnedSlice(a);
    s.reference_escapes = try ref_escapes.toOwnedSlice(a);

    var trials: std.ArrayList(Trial) = .empty;
    var row_it = std.mem.splitScalar(u8, rows, '\n');
    while (row_it.next()) |raw| {
        if (raw.len == 0) continue;
        var f = std.mem.splitScalar(u8, raw, '\t');
        const number = std.fmt.parseInt(usize, f.next() orelse continue, 10) catch continue;
        const mode = f.next() orelse continue;
        const v = verdict.Verdict.parse(f.next() orelse continue) orelse continue;
        const what = try trace.unescapeCommand(a, f.next() orelse "");
        const point = try trace.unescapeCommand(a, f.next() orelse "");
        const location = try trace.unescapeCommand(a, f.next() orelse "");
        const command = try trace.unescapeCommand(a, f.next() orelse "");
        const esc_text = try trace.unescapeCommand(a, f.next() orelse "");
        var escapes: std.ArrayList([]const u8) = .empty;
        var esc_it = std.mem.tokenizeScalar(u8, esc_text, '\n');
        while (esc_it.next()) |e| try escapes.append(a, e);
        try trials.append(a, .{
            .number = number,
            .mode = mode,
            .verdict = v,
            .what = what,
            .point = point,
            .location = location,
            .command = command,
            .escapes = try escapes.toOwnedSlice(a),
            .case_dir = cases.get(number),
        });
    }
    s.trials = try trials.toOwnedSlice(a);
    return s;
}

fn inconclusive(v: verdict.Verdict) bool {
    return v == .DIVERGED or v == .TIMEOUT;
}

/// "crash KILL 4 install.sh:7 cp a b", the name of a trial in TAP and JUnit.
fn trialName(gpa: Allocator, t: Trial) ![]u8 {
    if (t.location.len == 0) return std.fmt.allocPrint(gpa, "{s} {s} {s}", .{ t.mode, t.what, t.point });
    return std.fmt.allocPrint(gpa, "{s} {s} {s} {s} {s}", .{ t.mode, t.what, t.point, t.location, t.command });
}

/// A YAML string in single quotes.
fn yamlString(gpa: Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    try out.append(gpa, '\'');
    for (text) |c| {
        switch (c) {
            '\'' => try out.appendSlice(gpa, "''"),
            '\n' => try out.appendSlice(gpa, " "),
            else => try out.append(gpa, c),
        }
    }
    try out.append(gpa, '\'');
}

/// A TAP description cannot hold a newline or start a directive with '#'.
fn tapText(gpa: Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |c| {
        switch (c) {
            '\n' => try out.append(gpa, ' '),
            '#' => try out.appendSlice(gpa, "\\#"),
            else => try out.append(gpa, c),
        }
    }
}

/// TAP version 13: the session's own checks first (rerun, writes outside the workspace), then one test per
/// trial. Inconclusive trials are skipped.
pub fn tap(gpa: Allocator, s: Session) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.print(gpa, "TAP version 13\n1..{d}\n", .{s.trials.len + 2});

    if (s.rerun) |r| {
        try out.appendSlice(gpa, "not ok 1 - rerun over a finished state\n  ---\n  verdict: RERUN\n  message: ");
        try yamlString(gpa, &out, r);
        try out.append(gpa, '\n');
        if (s.rerun_detail.len > 0) {
            try out.appendSlice(gpa, "  changes:\n");
            for (s.rerun_detail) |d| {
                try out.appendSlice(gpa, "    - ");
                try yamlString(gpa, &out, d);
                try out.append(gpa, '\n');
            }
        }
        try out.appendSlice(gpa, "  ...\n");
    } else try out.appendSlice(gpa, "ok 1 - rerun over a finished state\n");

    if (s.reference_escapes.len > 0) {
        try out.appendSlice(gpa, "not ok 2 - reference run stays in its workspace\n  ---\n  verdict: ESCAPED\n  paths:\n");
        for (s.reference_escapes) |e| {
            try out.appendSlice(gpa, "    - ");
            try yamlString(gpa, &out, e);
            try out.append(gpa, '\n');
        }
        try out.appendSlice(gpa, "  ...\n");
    } else try out.appendSlice(gpa, "ok 2 - reference run stays in its workspace\n");

    for (s.trials, 3..) |t, n| {
        const name = try trialName(gpa, t);
        defer gpa.free(name);
        const failed = t.verdict.isFinding();
        try out.print(gpa, "{s} {d} - ", .{ if (failed) "not ok" else "ok", n });
        try tapText(gpa, &out, name);
        if (inconclusive(t.verdict)) try out.print(gpa, " # SKIP inconclusive: {s}", .{@tagName(t.verdict)});
        try out.append(gpa, '\n');
        if (failed) {
            try out.print(gpa, "  ---\n  verdict: {s}\n  trial: {d}\n", .{ @tagName(t.verdict), t.number });
            if (t.case_dir) |c| {
                try out.appendSlice(gpa, "  case: ");
                try yamlString(gpa, &out, c);
                try out.append(gpa, '\n');
            }
            if (t.escapes.len > 0) {
                try out.appendSlice(gpa, "  paths:\n");
                for (t.escapes) |e| {
                    try out.appendSlice(gpa, "    - ");
                    try yamlString(gpa, &out, e);
                    try out.append(gpa, '\n');
                }
            }
            try out.appendSlice(gpa, "  ...\n");
        }
    }
    return out.toOwnedSlice(gpa);
}

fn xmlText(gpa: Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |c| {
        switch (c) {
            '&' => try out.appendSlice(gpa, "&amp;"),
            '<' => try out.appendSlice(gpa, "&lt;"),
            '>' => try out.appendSlice(gpa, "&gt;"),
            '"' => try out.appendSlice(gpa, "&quot;"),
            '\'' => try out.appendSlice(gpa, "&apos;"),
            // Control characters other than tab and newline are not allowed in XML 1.0.
            0...8, 11, 12, 14...31 => try out.append(gpa, '?'),
            else => try out.append(gpa, c),
        }
    }
}

/// JUnit XML as CI systems read it: one testsuite per session, one testcase per check and trial.
pub fn junit(gpa: Allocator, s: Session) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var failures: usize = @intFromBool(s.rerun != null) + @intFromBool(s.reference_escapes.len > 0);
    var skipped: usize = 0;
    for (s.trials) |t| {
        if (t.verdict.isFinding()) failures += 1;
        if (inconclusive(t.verdict)) skipped += 1;
    }
    const tests = s.trials.len + 2;
    try out.appendSlice(gpa, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n");
    try out.print(gpa, "<testsuites name=\"shellfault\" tests=\"{d}\" failures=\"{d}\" errors=\"0\" skipped=\"{d}\">\n", .{ tests, failures, skipped });
    try out.appendSlice(gpa, "  <testsuite name=\"");
    try xmlText(gpa, &out, s.script);
    try out.print(gpa, "\" tests=\"{d}\" failures=\"{d}\" errors=\"0\" skipped=\"{d}\">\n", .{ tests, failures, skipped });

    try out.appendSlice(gpa, "    <testcase classname=\"shellfault.baseline\" name=\"rerun over a finished state\"");
    if (s.rerun) |r| {
        try out.appendSlice(gpa, ">\n      <failure type=\"RERUN\" message=\"");
        try xmlText(gpa, &out, r);
        try out.appendSlice(gpa, "\">");
        for (s.rerun_detail) |d| {
            try xmlText(gpa, &out, d);
            try out.append(gpa, '\n');
        }
        try out.appendSlice(gpa, "</failure>\n    </testcase>\n");
    } else try out.appendSlice(gpa, "/>\n");

    try out.appendSlice(gpa, "    <testcase classname=\"shellfault.baseline\" name=\"reference run stays in its workspace\"");
    if (s.reference_escapes.len > 0) {
        try out.appendSlice(gpa, ">\n      <failure type=\"ESCAPED\" message=\"the reference run wrote outside the workspace\">");
        for (s.reference_escapes) |e| {
            try xmlText(gpa, &out, e);
            try out.append(gpa, '\n');
        }
        try out.appendSlice(gpa, "</failure>\n    </testcase>\n");
    } else try out.appendSlice(gpa, "/>\n");

    for (s.trials) |t| {
        const name = try trialName(gpa, t);
        defer gpa.free(name);
        try out.print(gpa, "    <testcase classname=\"shellfault.{s}\" name=\"", .{t.mode});
        try out.print(gpa, "{d:0>4} ", .{t.number});
        try xmlText(gpa, &out, name);
        try out.append(gpa, '"');
        if (t.verdict.isFinding()) {
            try out.print(gpa, ">\n      <failure type=\"{s}\" message=\"{s}\">", .{ @tagName(t.verdict), @tagName(t.verdict) });
            if (t.case_dir) |c| {
                try out.appendSlice(gpa, "case: ");
                try xmlText(gpa, &out, c);
                try out.append(gpa, '\n');
            }
            for (t.escapes) |e| {
                try xmlText(gpa, &out, e);
                try out.append(gpa, '\n');
            }
            try out.appendSlice(gpa, "</failure>\n    </testcase>\n");
        } else if (inconclusive(t.verdict)) {
            try out.print(gpa, ">\n      <skipped message=\"inconclusive: {s}\"/>\n    </testcase>\n", .{@tagName(t.verdict)});
        } else try out.appendSlice(gpa, "/>\n");
    }
    try out.appendSlice(gpa, "  </testsuite>\n</testsuites>\n");
    return out.toOwnedSlice(gpa);
}

/// The JSON report; docs/report.schema.json describes it.
pub fn json(gpa: Allocator, s: Session) ![]u8 {
    const JsonTrial = struct {
        number: usize,
        mode: []const u8,
        verdict: []const u8,
        finding: bool,
        what: []const u8,
        point: []const u8,
        location: ?[]const u8,
        command: ?[]const u8,
        escaped: []const []const u8,
        case: ?[]const u8,
    };
    const trials = try gpa.alloc(JsonTrial, s.trials.len);
    defer gpa.free(trials);
    for (s.trials, trials) |t, *j| j.* = .{
        .number = t.number,
        .mode = t.mode,
        .verdict = @tagName(t.verdict),
        .finding = t.verdict.isFinding(),
        .what = t.what,
        .point = t.point,
        .location = if (t.location.len > 0) t.location else null,
        .command = if (t.location.len > 0) t.command else null,
        .escaped = t.escapes,
        .case = t.case_dir,
    };
    const doc = .{
        .shellfault_version = s.version,
        .session = s.session_dir,
        .script = s.script,
        .contain = s.contain,
        .findings = s.findings,
        .rerun = .{ .finding = s.rerun != null, .message = s.rerun, .changes = s.rerun_detail },
        .reference_escaped = s.reference_escapes,
        .trials = trials,
    };
    var out = try std.json.Stringify.valueAlloc(gpa, doc, .{ .whitespace = .indent_2 });
    out = try gpa.realloc(out, out.len + 1);
    out[out.len - 1] = '\n';
    return out;
}

pub fn render(gpa: Allocator, format: Format, s: Session) ![]u8 {
    return switch (format) {
        .text => unreachable,
        .tap => tap(gpa, s),
        .junit => junit(gpa, s),
        .json => json(gpa, s),
    };
}

const testing = std.testing;

fn sample(gpa: Allocator) !Session {
    var s: Session = .{ .arena = .init(gpa), .session_dir = "/out/session-1" };
    const a = s.arena.allocator();
    s.script = "/w/install.sh";
    s.version = "0.2.0";
    s.contain = "unshare";
    s.findings = 2;
    const trials = try a.alloc(Trial, 3);
    trials[0] = .{ .number = 1, .mode = "crash", .verdict = .PASS, .what = "KILL", .point = "1", .location = "install.sh:2", .command = "mkdir -p a", .escapes = &.{}, .case_dir = null };
    trials[1] = .{ .number = 2, .mode = "crash", .verdict = .DRIFT, .what = "KILL", .point = "2", .location = "install.sh:3", .command = "echo \"x\" >> a/<conf>", .escapes = &.{}, .case_dir = "cases/0002-crash-KILL-2" };
    const esc = try a.alloc([]const u8, 1);
    esc[0] = "wrote /etc/x";
    trials[2] = .{ .number = 3, .mode = "fail", .verdict = .ESCAPED, .what = "cp#1", .point = "before", .location = "install.sh:4", .command = "cp a b", .escapes = esc, .case_dir = "cases/0003-fail-cp_1-before" };
    s.trials = trials;
    return s;
}

test "tap report" {
    const gpa = testing.allocator;
    var s = try sample(gpa);
    defer s.deinit();
    const text = try tap(gpa, s);
    defer gpa.free(text);
    try testing.expectEqualStrings(
        \\TAP version 13
        \\1..5
        \\ok 1 - rerun over a finished state
        \\ok 2 - reference run stays in its workspace
        \\ok 3 - crash KILL 1 install.sh:2 mkdir -p a
        \\not ok 4 - crash KILL 2 install.sh:3 echo "x" >> a/<conf>
        \\  ---
        \\  verdict: DRIFT
        \\  trial: 2
        \\  case: 'cases/0002-crash-KILL-2'
        \\  ...
        \\not ok 5 - fail cp\#1 before install.sh:4 cp a b
        \\  ---
        \\  verdict: ESCAPED
        \\  trial: 3
        \\  case: 'cases/0003-fail-cp_1-before'
        \\  paths:
        \\    - 'wrote /etc/x'
        \\  ...
        \\
    , text);
}

test "junit report escapes markup" {
    const gpa = testing.allocator;
    var s = try sample(gpa);
    defer s.deinit();
    const text = try junit(gpa, s);
    defer gpa.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "tests=\"5\" failures=\"2\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "echo &quot;x&quot; &gt;&gt; a/&lt;conf&gt;") != null);
    try testing.expect(std.mem.indexOf(u8, text, "<failure type=\"ESCAPED\"") != null);
}

test "json report has every field the schema requires" {
    const gpa = testing.allocator;
    const io = testing.io;
    var s = try sample(gpa);
    defer s.deinit();
    const text = try json(gpa, s);
    defer gpa.free(text);

    const schema_text = try std.Io.Dir.cwd().readFileAlloc(io, "docs/report.schema.json", gpa, .limited(1 << 20));
    defer gpa.free(schema_text);
    const schema = try std.json.parseFromSlice(std.json.Value, gpa, schema_text, .{});
    defer schema.deinit();
    const doc = try std.json.parseFromSlice(std.json.Value, gpa, text, .{});
    defer doc.deinit();

    try checkObject(schema.value, doc.value);
}

/// Checks `value` against the parts of JSON Schema the report schema uses: type, required, properties
/// with additionalProperties false, items and enum.
fn checkObject(schema: std.json.Value, value: std.json.Value) !void {
    const sch = schema.object;
    if (sch.get("type")) |t| {
        const ok = switch (t) {
            .string => |name| typeMatches(name, value),
            .array => |names| blk: {
                for (names.items) |n| {
                    if (typeMatches(n.string, value)) break :blk true;
                }
                break :blk false;
            },
            else => false,
        };
        try testing.expect(ok);
    }
    if (sch.get("enum")) |e| {
        var found = false;
        for (e.array.items) |item| {
            if (item == .string and value == .string and std.mem.eql(u8, item.string, value.string)) found = true;
        }
        try testing.expect(found);
    }
    if (value == .object) {
        if (sch.get("required")) |req| {
            for (req.array.items) |name| {
                if (value.object.get(name.string) == null) {
                    std.debug.print("missing field {s}\n", .{name.string});
                    return error.TestUnexpectedResult;
                }
            }
        }
        if (sch.get("properties")) |props| {
            var it = value.object.iterator();
            while (it.next()) |kv| {
                const sub = props.object.get(kv.key_ptr.*) orelse {
                    std.debug.print("field {s} is not in the schema\n", .{kv.key_ptr.*});
                    return error.TestUnexpectedResult;
                };
                try checkObject(sub, kv.value_ptr.*);
            }
        }
    }
    if (value == .array) {
        if (sch.get("items")) |items| {
            for (value.array.items) |item| try checkObject(items, item);
        }
    }
}

fn typeMatches(name: []const u8, value: std.json.Value) bool {
    if (std.mem.eql(u8, name, "object")) return value == .object;
    if (std.mem.eql(u8, name, "array")) return value == .array;
    if (std.mem.eql(u8, name, "string")) return value == .string;
    if (std.mem.eql(u8, name, "integer")) return value == .integer;
    if (std.mem.eql(u8, name, "boolean")) return value == .bool;
    if (std.mem.eql(u8, name, "null")) return value == .null;
    return false;
}
