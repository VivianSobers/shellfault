const std = @import("std");
const testing = std.testing;
const trace = @import("trace.zig");

pub const Boundary = trace.Boundary;
pub const Call = trace.Call;
pub const Warning = trace.Warning;
pub const Trace = trace.Trace;

/// Calls to one external command, under every name the script used for it.
pub const CallGroup = struct {
    /// The command's name without a directory, which is also the wrapper's name.
    name: []const u8,
    /// Names with a directory the script used, such as /bin/cp, in first-use order.
    paths: []const []const u8,
    /// The calls in trace order; call k is calls[k-1].
    calls: []const Call,

    pub fn deinit(self: CallGroup, gpa: std.mem.Allocator) void {
        gpa.free(self.paths);
        gpa.free(self.calls);
    }
};

pub fn freeGroups(gpa: std.mem.Allocator, groups: []CallGroup) void {
    for (groups) |g| g.deinit(gpa);
    gpa.free(groups);
}

/// A wrapper function can only be defined for a plain name or path.
pub fn wrappableName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '.', '/', '+', '-' => {},
            else => return false,
        }
    }
    return std.fs.path.basename(name).len > 0;
}

/// Groups the trace's external calls by command, sorted by name. Calls whose command name is computed
/// at run time ("?") or cannot be a function name are left out and counted in `skipped`.
pub fn groupCalls(gpa: std.mem.Allocator, calls: []const Call, skipped: *usize) ![]CallGroup {
    skipped.* = 0;
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(gpa);
    for (calls) |c| {
        if (!wrappableName(c.name)) {
            skipped.* += 1;
            continue;
        }
        const base = std.fs.path.basename(c.name);
        var found = false;
        for (names.items) |n| {
            if (std.mem.eql(u8, n, base)) found = true;
        }
        if (!found) try names.append(gpa, base);
    }
    std.sort.pdq([]const u8, names.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);

    var groups: std.ArrayList(CallGroup) = .empty;
    errdefer {
        for (groups.items) |g| g.deinit(gpa);
        groups.deinit(gpa);
    }
    for (names.items) |name| {
        var paths: std.ArrayList([]const u8) = .empty;
        errdefer paths.deinit(gpa);
        var members: std.ArrayList(Call) = .empty;
        errdefer members.deinit(gpa);
        for (calls) |c| {
            if (!wrappableName(c.name) or !std.mem.eql(u8, std.fs.path.basename(c.name), name)) continue;
            try members.append(gpa, c);
            if (std.mem.indexOfScalar(u8, c.name, '/') != null) {
                var dup = false;
                for (paths.items) |p| {
                    if (std.mem.eql(u8, p, c.name)) dup = true;
                }
                if (!dup) try paths.append(gpa, c.name);
            }
        }
        try groups.append(gpa, .{
            .name = name,
            .paths = try paths.toOwnedSlice(gpa),
            .calls = try members.toOwnedSlice(gpa),
        });
    }
    return groups.toOwnedSlice(gpa);
}
pub const stable = trace.stable;

const SourceLine = struct {
    source: []const u8,
    line: u32,
};

const SourceLineContext = struct {
    pub fn hash(self: @This(), sl: SourceLine) u64 {
        _ = self;
        var h = std.hash.Wyhash.init(0);
        h.update(sl.source);
        std.hash.autoHash(&h, sl.line);
        return h.final();
    }
    pub fn eql(self: @This(), a: SourceLine, b: SourceLine) bool {
        _ = self;
        return a.line == b.line and std.mem.eql(u8, a.source, b.source);
    }
};

const FirstLast = struct {
    first: usize,
    last: usize,
};

/// splitmix64: a small generator whose output never changes between Zig releases, so a seed picks the
/// same boundaries everywhere.
pub const SplitMix64 = struct {
    state: u64,

    pub fn next(self: *SplitMix64) u64 {
        self.state +%= 0x9e3779b97f4a7c15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    /// Uniform in [0, bound) without modulo bias.
    pub fn below(self: *SplitMix64, bound: u64) u64 {
        const threshold = (0 -% bound) % bound;
        while (true) {
            const r = self.next();
            if (r >= threshold) return r % bound;
        }
    }
};

/// A reproducible random subset of `n` boundaries, kept in trace order.
pub fn sample(gpa: std.mem.Allocator, bs: []const Boundary, n: usize, seed: u64) ![]const Boundary {
    if (n >= bs.len) return gpa.dupe(Boundary, bs);
    const idx = try gpa.alloc(usize, bs.len);
    defer gpa.free(idx);
    for (idx, 0..) |*p, i| p.* = i;
    var rng = SplitMix64{ .state = seed };
    // Partial Fisher-Yates: the first n slots end up holding a uniform sample.
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const j = i + @as(usize, @intCast(rng.below(bs.len - i)));
        std.mem.swap(usize, &idx[i], &idx[j]);
    }
    std.sort.pdq(usize, idx[0..n], {}, std.sort.asc(usize));
    const out = try gpa.alloc(Boundary, n);
    for (idx[0..n], 0..) |k, o| out[o] = bs[k];
    return out;
}

pub fn firstAndLastPerLine(gpa: std.mem.Allocator, bs: []const Boundary) ![]const Boundary {
    if (bs.len == 0) return try gpa.alloc(Boundary, 0);

    var map = std.HashMap(SourceLine, FirstLast, SourceLineContext, std.hash_map.default_max_load_percentage).init(gpa);
    defer map.deinit();

    for (bs, 0..) |b, i| {
        const key = SourceLine{ .source = b.source, .line = b.line };
        const gop = try map.getOrPut(key);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .first = i, .last = i };
        } else {
            gop.value_ptr.last = i;
        }
    }

    var result: std.ArrayList(Boundary) = .empty;
    errdefer result.deinit(gpa);

    for (bs, 0..) |b, i| {
        const key = SourceLine{ .source = b.source, .line = b.line };
        const entry = map.get(key).?;
        if (i == entry.first or i == entry.last) {
            try result.append(gpa, b);
        }
    }

    return try result.toOwnedSlice(gpa);
}

test "loop line keeps first and last" {
    const b1: Boundary = .{ .id = "1", .source = "loop.sh", .line = 3, .funcs = "", .command = "echo a" };
    const b2: Boundary = .{ .id = "2", .source = "loop.sh", .line = 3, .funcs = "", .command = "echo b" };
    const b3: Boundary = .{ .id = "3", .source = "loop.sh", .line = 3, .funcs = "", .command = "echo c" };
    const b4: Boundary = .{ .id = "4", .source = "loop.sh", .line = 3, .funcs = "", .command = "echo d" };
    const b5: Boundary = .{ .id = "5", .source = "loop.sh", .line = 3, .funcs = "", .command = "echo e" };
    const b6: Boundary = .{ .id = "6", .source = "loop.sh", .line = 4, .funcs = "", .command = "echo f" };

    const bs = [_]Boundary{ b1, b2, b3, b4, b5, b6 };
    const pts = try firstAndLastPerLine(testing.allocator, &bs);
    defer testing.allocator.free(pts);

    try testing.expectEqual(@as(usize, 3), pts.len);
    try testing.expectEqualStrings("1", pts[0].id);
    try testing.expectEqualStrings("5", pts[1].id);
    try testing.expectEqualStrings("6", pts[2].id);
}

test "duplicate id is not stable" {
    const b1: Boundary = .{ .id = "1", .source = "s.sh", .line = 1, .funcs = "", .command = "cmd1" };
    const b1_dup: Boundary = .{ .id = "1", .source = "s.sh", .line = 1, .funcs = "", .command = "cmd1" };
    const b2: Boundary = .{ .id = "2", .source = "s.sh", .line = 2, .funcs = "", .command = "cmd2" };

    const t1: Trace = .{
        .boundaries = @constCast(&[_]Boundary{ b1, b1_dup, b2 }),
        .calls = &.{},
        .warnings = &.{},
    };
    const t2: Trace = .{
        .boundaries = @constCast(&[_]Boundary{ b1, b2 }),
        .calls = &.{},
        .warnings = &.{},
    };
    const res = try stable(testing.allocator, t1, t2);
    defer testing.allocator.free(res);

    try testing.expectEqual(@as(usize, 1), res.len);
    try testing.expectEqualStrings("2", res[0].id);
}

test "id with a different command in the second trace is not stable" {
    const b1_a: Boundary = .{ .id = "1", .source = "s.sh", .line = 1, .funcs = "", .command = "cmdA" };
    const b1_b: Boundary = .{ .id = "1", .source = "s.sh", .line = 1, .funcs = "", .command = "cmdB" };
    const b2: Boundary = .{ .id = "2", .source = "s.sh", .line = 2, .funcs = "", .command = "cmd2" };

    const t1: Trace = .{
        .boundaries = @constCast(&[_]Boundary{ b1_a, b2 }),
        .calls = &.{},
        .warnings = &.{},
    };
    const t2: Trace = .{
        .boundaries = @constCast(&[_]Boundary{ b1_b, b2 }),
        .calls = &.{},
        .warnings = &.{},
    };
    const res = try stable(testing.allocator, t1, t2);
    defer testing.allocator.free(res);

    try testing.expectEqual(@as(usize, 1), res.len);
    try testing.expectEqualStrings("2", res[0].id);
}

test "identical traces are fully stable" {
    const b1: Boundary = .{ .id = "1", .source = "s.sh", .line = 1, .funcs = "", .command = "cmd1" };
    const b2: Boundary = .{ .id = "2", .source = "s.sh", .line = 2, .funcs = "", .command = "cmd2" };

    const t1: Trace = .{
        .boundaries = @constCast(&[_]Boundary{ b1, b2 }),
        .calls = &.{},
        .warnings = &.{},
    };
    const t2: Trace = .{
        .boundaries = @constCast(&[_]Boundary{ b1, b2 }),
        .calls = &.{},
        .warnings = &.{},
    };
    const res = try stable(testing.allocator, t1, t2);
    defer testing.allocator.free(res);

    try testing.expectEqual(@as(usize, 2), res.len);
    try testing.expectEqualStrings("1", res[0].id);
    try testing.expectEqualStrings("2", res[1].id);
}

test "multiple files on same line keep distinct first and last" {
    const b1: Boundary = .{ .id = "1", .source = "a.sh", .line = 10, .funcs = "", .command = "echo a1" };
    const b2: Boundary = .{ .id = "2", .source = "a.sh", .line = 10, .funcs = "", .command = "echo a2" };
    const b3: Boundary = .{ .id = "3", .source = "b.sh", .line = 10, .funcs = "", .command = "echo b1" };
    const b4: Boundary = .{ .id = "4", .source = "b.sh", .line = 10, .funcs = "", .command = "echo b2" };

    const bs = [_]Boundary{ b1, b2, b3, b4 };
    const pts = try firstAndLastPerLine(testing.allocator, &bs);
    defer testing.allocator.free(pts);

    try testing.expectEqual(@as(usize, 4), pts.len);
    try testing.expectEqualStrings("1", pts[0].id);
    try testing.expectEqualStrings("2", pts[1].id);
    try testing.expectEqualStrings("3", pts[2].id);
    try testing.expectEqualStrings("4", pts[3].id);
}

test "empty boundaries slice" {
    const bs = [_]Boundary{};
    const pts = try firstAndLastPerLine(testing.allocator, &bs);
    defer testing.allocator.free(pts);
    try testing.expectEqual(@as(usize, 0), pts.len);
}

test "same seed gives the same sample" {
    var bs: [20]Boundary = undefined;
    var ids: [20][3]u8 = undefined;
    for (&bs, 0..) |*b, i| {
        const id = std.fmt.bufPrint(&ids[i], "{d}", .{i + 1}) catch unreachable;
        b.* = .{ .id = id, .source = "s.sh", .line = @intCast(i + 1), .funcs = "", .command = "c" };
    }
    const a = try sample(testing.allocator, &bs, 5, 42);
    defer testing.allocator.free(a);
    const b2 = try sample(testing.allocator, &bs, 5, 42);
    defer testing.allocator.free(b2);
    const c = try sample(testing.allocator, &bs, 5, 43);
    defer testing.allocator.free(c);
    try testing.expectEqual(@as(usize, 5), a.len);
    var same_as_other_seed = true;
    for (a, b2, c) |x, y, z| {
        try testing.expectEqualStrings(x.id, y.id);
        if (!std.mem.eql(u8, x.id, z.id)) same_as_other_seed = false;
    }
    try testing.expect(!same_as_other_seed);
    // Kept in trace order.
    var prev: u32 = 0;
    for (a) |x| {
        try testing.expect(x.line > prev);
        prev = x.line;
    }
}

test "sample larger than the list returns all" {
    const bs = [_]Boundary{
        .{ .id = "1", .source = "s.sh", .line = 1, .funcs = "", .command = "a" },
        .{ .id = "2", .source = "s.sh", .line = 2, .funcs = "", .command = "b" },
    };
    const a = try sample(testing.allocator, &bs, 9, 1);
    defer testing.allocator.free(a);
    try testing.expectEqual(@as(usize, 2), a.len);
}

test "splitmix64 matches its reference output" {
    // First outputs for seed 1234567 from the reference implementation.
    var r = SplitMix64{ .state = 1234567 };
    try testing.expectEqual(@as(u64, 6457827717110365317), r.next());
    try testing.expectEqual(@as(u64, 3203168211198807973), r.next());
}

test "calls are grouped by command with the paths used" {
    const calls = [_]Call{
        .{ .id = "1", .name = "cp" },
        .{ .id = "2", .name = "/bin/cp" },
        .{ .id = "3", .name = "?" },
        .{ .id = "4", .name = "mkdir" },
        .{ .id = "5", .name = "cp" },
    };
    var skipped: usize = 0;
    const groups = try groupCalls(testing.allocator, &calls, &skipped);
    defer freeGroups(testing.allocator, groups);
    try testing.expectEqual(@as(usize, 1), skipped);
    try testing.expectEqual(@as(usize, 2), groups.len);
    try testing.expectEqualStrings("cp", groups[0].name);
    try testing.expectEqual(@as(usize, 3), groups[0].calls.len);
    try testing.expectEqualStrings("2", groups[0].calls[1].id);
    try testing.expectEqual(@as(usize, 1), groups[0].paths.len);
    try testing.expectEqualStrings("/bin/cp", groups[0].paths[0]);
    try testing.expectEqualStrings("mkdir", groups[1].name);
}

test "wrappable names" {
    try testing.expect(wrappableName("cp"));
    try testing.expect(wrappableName("./bin/fetch"));
    try testing.expect(wrappableName("python3.12"));
    try testing.expect(!wrappableName("?"));
    try testing.expect(!wrappableName("a b"));
    try testing.expect(!wrappableName("x:y"));
}
