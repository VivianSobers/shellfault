//! Case directories: everything needed to understand a finding and replay it.
const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const build_options = @import("build_options");
const manifest = @import("manifest.zig");
const textdiff = @import("textdiff.zig");
const workspace = @import("workspace.zig");
const supervise = @import("supervise.zig");

pub const EnvVar = struct {
    name: []const u8,
    value: []const u8,
};

pub const Failure = struct {
    command: []const u8,
    call: u32,
    kind: []const u8,
    status: u8,
    paths: []const []const u8,
    expected_id: []const u8,
};

pub const ChangeRec = struct {
    what: []const u8,
    path: []const u8,
};

/// The fields of case.json. Replay reads the same struct back.
pub const Record = struct {
    shellfault_version: []const u8,
    git_commit: []const u8,
    bash_path: []const u8,
    bash_version: []const u8,
    os: []const u8,
    kernel: []const u8,
    machine: []const u8,
    scenario_sha256: ?[]const u8 = null,
    /// The scenario file the session loaded, so a replay loads the same one.
    scenario: ?[]const u8 = null,
    /// Commands from the stub list that ran for real (--allow).
    allow: []const []const u8 = &.{},
    /// The containment backend the trial ran under, and the container image.
    contain: []const u8 = "none",
    image: ?[]const u8 = null,
    number: usize,
    mode: []const u8,
    verdict: []const u8,
    signal: ?[]const u8 = null,
    failure: ?Failure = null,
    boundary_id: []const u8,
    file: ?[]const u8 = null,
    line: ?u32 = null,
    functions: ?[]const u8 = null,
    command: ?[]const u8 = null,
    faulted_exit: []const u8,
    recovery_exit: ?[]const u8 = null,
    script: []const u8,
    args: []const []const u8,
    fixture: ?[]const u8 = null,
    seed: u64,
    sample_seed: ?u64 = null,
    timeout_s: u32,
    grace_ms: u32,
    changes: []const ChangeRec,
    environment: []const EnvVar,
};

/// Values of variables whose names look like credentials never go into a case.
pub fn isSecretName(name: []const u8) bool {
    const words = [_][]const u8{ "TOKEN", "SECRET", "PASSWORD", "KEY" };
    for (words) |w| {
        if (name.len < w.len) continue;
        var i: usize = 0;
        while (i + w.len <= name.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(name[i .. i + w.len], w)) return true;
        }
    }
    return false;
}

pub const redacted = "[redacted]";

/// The environment as name/value pairs sorted by name, with secrets redacted. Slices point into `env`.
pub fn snapshotEnv(gpa: Allocator, env: *const std.process.Environ.Map) ![]EnvVar {
    var list: std.ArrayList(EnvVar) = .empty;
    errdefer list.deinit(gpa);
    var it = env.iterator();
    while (it.next()) |e| {
        const name = e.key_ptr.*;
        try list.append(gpa, .{ .name = name, .value = if (isSecretName(name)) redacted else e.value_ptr.* });
    }
    std.sort.pdq(EnvVar, list.items, {}, struct {
        fn lt(_: void, a: EnvVar, b: EnvVar) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lt);
    return list.toOwnedSlice(gpa);
}

/// `0007-crash-KILL-14_3` for crash trials, `0012-fail-cp_2-before` for failure trials.
pub fn dirName(gpa: Allocator, number: usize, mode: []const u8, what: []const u8, point: []const u8) ![]u8 {
    const raw = try std.fmt.allocPrint(gpa, "{d:0>4}-{s}-{s}-{s}", .{ number, mode, what, point });
    for (raw) |*c| {
        switch (c.*) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '.' => {},
            else => c.* = '_',
        }
    }
    return raw;
}

/// The files of a case directory, besides workspace/ (kept with --keep).
pub const files = [_][]const u8{
    "case.json",
    "fixture.sha256",
    "trace.log",
    "faulted.out",
    "recovery.out",
    "state.manifest",
    "state.diff",
    "reference.manifest",
    "reference.trace",
    "reference.stable",
};

pub fn exitText(gpa: Allocator, e: supervise.Exit) ![]u8 {
    return switch (e) {
        .code => |c| std.fmt.allocPrint(gpa, "exit {d}", .{c}),
        .signal => |s| std.fmt.allocPrint(gpa, "signal {d}", .{s}),
    };
}

pub fn writeFile(io: std.Io, dir: std.Io.Dir, name: []const u8, data: []const u8) !void {
    try dir.writeFile(io, .{ .sub_path = name, .data = data });
}

fn readOr(gpa: Allocator, io: std.Io, path: []const u8) []u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 * 1024 * 1024)) catch gpa.dupe(u8, "") catch &.{};
}

/// stdout then stderr of one run, under headers.
pub fn combinedOutput(gpa: Allocator, io: std.Io, ctl: []const u8) ![]u8 {
    const out_path = try std.Io.Dir.path.join(gpa, &.{ ctl, "stdout.log" });
    defer gpa.free(out_path);
    const err_path = try std.Io.Dir.path.join(gpa, &.{ ctl, "stderr.log" });
    defer gpa.free(err_path);
    const out = readOr(gpa, io, out_path);
    defer gpa.free(out);
    const err = readOr(gpa, io, err_path);
    defer gpa.free(err);
    return std.fmt.allocPrint(gpa, "--- stdout\n{s}--- stderr\n{s}", .{ out, err });
}

/// The trace up to and including the fault record.
pub fn traceUpToFault(text: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, text, "\nF\t") orelse return text;
    const end = std.mem.indexOfScalarPos(u8, text, at + 1, '\n') orelse return text;
    return text[0 .. end + 1];
}

pub fn sha256Hex(data: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

pub fn manifestText(gpa: Allocator, m: manifest.Manifest) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try manifest.write(m, &aw.writer);
    return aw.toOwnedSlice();
}

/// Hash of the initial state: the manifest of the fixture, or of an empty directory.
pub fn fixtureHash(gpa: Allocator, io: std.Io, fixture: ?[]const u8) ![64]u8 {
    const dir = fixture orelse return sha256Hex("");
    const m = try manifest.build(gpa, io, dir, &.{}, &.{dir});
    defer m.deinit(gpa);
    const text = try manifestText(gpa, m);
    defer gpa.free(text);
    return sha256Hex(text);
}

fn readNormalized(gpa: Allocator, io: std.Io, root: []const u8, rel: []const u8, tokens: []const []const u8) !?[]u8 {
    const path = try std.Io.Dir.path.join(gpa, &.{ root, rel });
    defer gpa.free(path);
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(textdiff.max_bytes + 1)) catch return null;
    if (try manifest.replaceTokens(gpa, raw, tokens)) |replaced| {
        gpa.free(raw);
        return replaced;
    }
    return raw;
}

/// One line per changed path, each content change followed by a unified diff when both sides are small
/// text files. Workspace paths in both sides are replaced by the same token first.
pub fn stateDiff(
    gpa: Allocator,
    io: std.Io,
    changes: []const manifest.Change,
    ref_ws: []const u8,
    ref_tokens: []const []const u8,
    got_ws: []const u8,
    got_tokens: []const []const u8,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    for (changes) |c| {
        try w.print("{s} {s}\n", .{ @tagName(c.what), c.path });
        if (c.what != .content) continue;
        const a = (try readNormalized(gpa, io, ref_ws, c.path, ref_tokens)) orelse continue;
        defer gpa.free(a);
        const b = (try readNormalized(gpa, io, got_ws, c.path, got_tokens)) orelse continue;
        defer gpa.free(b);
        const a_name = try std.fmt.allocPrint(gpa, "reference/{s}", .{c.path});
        defer gpa.free(a_name);
        const b_name = try std.fmt.allocPrint(gpa, "recovered/{s}", .{c.path});
        defer gpa.free(b_name);
        _ = try textdiff.unified(gpa, w, a_name, b_name, a, b);
    }
    return aw.toOwnedSlice();
}

pub fn changeRecords(gpa: Allocator, changes: []const manifest.Change) ![]ChangeRec {
    const recs = try gpa.alloc(ChangeRec, changes.len);
    for (changes, recs) |c, *r| r.* = .{ .what = @tagName(c.what), .path = c.path };
    return recs;
}

pub fn writeJson(gpa: Allocator, io: std.Io, dir: std.Io.Dir, rec: Record) !void {
    const json = try std.json.Stringify.valueAlloc(gpa, rec, .{ .whitespace = .indent_2 });
    defer gpa.free(json);
    var file = try dir.createFile(io, "case.json", .{});
    defer file.close(io);
    try file.writeStreamingAll(io, json);
    try file.writeStreamingAll(io, "\n");
}

pub fn readRecord(gpa: Allocator, io: std.Io, case_dir: []const u8) !std.json.Parsed(Record) {
    const path = try std.Io.Dir.path.join(gpa, &.{ case_dir, "case.json" });
    defer gpa.free(path);
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(16 * 1024 * 1024));
    defer gpa.free(text);
    return std.json.parseFromSlice(Record, gpa, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

/// OS name, kernel release and machine, as uname reports them.
pub const Uname = struct {
    buf: std.c.utsname = undefined,

    pub fn get(self: *Uname) void {
        _ = std.c.uname(&self.buf);
    }
    pub fn os(self: *const Uname) []const u8 {
        return std.mem.sliceTo(&self.buf.sysname, 0);
    }
    pub fn kernel(self: *const Uname) []const u8 {
        return std.mem.sliceTo(&self.buf.release, 0);
    }
    pub fn machine(self: *const Uname) []const u8 {
        return std.mem.sliceTo(&self.buf.machine, 0);
    }
};

pub const version = build_options.version;
pub const commit = build_options.commit;

test "dir names" {
    const a = try dirName(testing.allocator, 7, "crash", "KILL", "14/3");
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("0007-crash-KILL-14_3", a);
    const b = try dirName(testing.allocator, 12, "fail", "cp#2", "before");
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("0012-fail-cp_2-before", b);
}

test "secret names are redacted" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/bin");
    try env.put("GITHUB_TOKEN", "ghp_x");
    try env.put("aws_secret_access_key", "abc");
    try env.put("DB_PASSWORD", "pw");
    try env.put("SSH_KEYFILE", "k");
    try env.put("HOME", "/h");
    const snap = try snapshotEnv(testing.allocator, &env);
    defer testing.allocator.free(snap);
    try testing.expectEqual(@as(usize, 6), snap.len);
    for (snap) |e| {
        const secret = isSecretName(e.name);
        if (secret) {
            try testing.expectEqualStrings(redacted, e.value);
        } else {
            try testing.expect(!std.mem.eql(u8, e.value, redacted));
        }
    }
    try testing.expect(!isSecretName("PATH"));
    try testing.expect(!isSecretName("HOME"));
    try testing.expectEqualStrings("DB_PASSWORD", snap[0].name);
}

test "case json round trips with the required keys" {
    const gpa = testing.allocator;
    const env = [_]EnvVar{.{ .name = "API_KEY", .value = redacted }};
    const changes = [_]ChangeRec{.{ .what = "content", .path = "list.txt" }};
    const args = [_][]const u8{"--x"};
    const rec: Record = .{
        .shellfault_version = version,
        .git_commit = commit,
        .bash_path = "/bin/bash",
        .bash_version = "5.3.0(1)-release",
        .os = "Linux",
        .kernel = "7.0.10",
        .machine = "x86_64",
        .number = 3,
        .mode = "crash",
        .verdict = "DRIFT",
        .signal = "KILL",
        .boundary_id = "2",
        .file = "s.sh",
        .line = 4,
        .functions = "",
        .command = "echo x >> list.txt",
        .faulted_exit = "signal 9",
        .recovery_exit = "exit 0",
        .script = "/w/s.sh",
        .args = &args,
        .seed = 1,
        .timeout_s = 60,
        .grace_ms = 2000,
        .changes = &changes,
        .environment = &env,
    };
    const json = try std.json.Stringify.valueAlloc(gpa, rec, .{});
    defer gpa.free(json);
    const required = [_][]const u8{
        "\"shellfault_version\"", "\"git_commit\"", "\"bash_path\"", "\"bash_version\"", "\"os\"",
        "\"kernel\"",             "\"scenario_sha256\":null", "\"mode\"", "\"signal\"", "\"boundary_id\"",
        "\"file\"",               "\"line\"",               "\"functions\"", "\"command\"", "\"seed\"",
        "\"timeout_s\"",          "\"environment\"",
    };
    for (required) |key| {
        if (std.mem.indexOf(u8, json, key) == null) {
            std.debug.print("missing {s} in {s}\n", .{ key, json });
            return error.TestUnexpectedResult;
        }
    }
    const parsed = try std.json.parseFromSlice(Record, gpa, json, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    try testing.expectEqualStrings("echo x >> list.txt", parsed.value.command.?);
    try testing.expectEqual(@as(u32, 4), parsed.value.line.?);
    try testing.expectEqualStrings(redacted, parsed.value.environment[0].value);
}

test "trace is cut after the fault record" {
    const t = "B\t1\ts\t1\t\ta\nB\t2\ts\t2\t\tb\nF\t2\tcrash\tTERM\nB\t3\ts\t1\t\tc\n";
    try testing.expectEqualStrings("B\t1\ts\t1\t\ta\nB\t2\ts\t2\t\tb\nF\t2\tcrash\tTERM\n", traceUpToFault(t));
}
