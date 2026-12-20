//! Decides whether a faulted run followed the reference run up to its fault point. A trial whose run took
//! another path is inconclusive, never a finding, because replay could not tell the fault apart from the
//! different path.
const std = @import("std");
const testing = std.testing;
const trace = @import("trace.zig");
const Boundary = trace.Boundary;

pub const Result = enum {
    /// The faulted trace matches the reference up to the fault.
    consistent,
    /// The fault never fired.
    not_reached,
    /// The faulted run took a different path before the fault.
    diverged,
};

/// The process lineage a boundary ran in: its ID without the last segment ("" at the top level).
fn group(id: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, id, '/') orelse return "";
    return id[0..slash];
}

fn sameContent(a: Boundary, b: Boundary) bool {
    return a.line == b.line and std.mem.eql(u8, a.source, b.source) and std.mem.eql(u8, a.command, b.command);
}

/// True when `g` is the fault's own group or one of its ancestors, the processes that waited for it.
fn inLineage(g: []const u8, fault_id: []const u8) bool {
    var cur = group(fault_id);
    while (true) {
        if (std.mem.eql(u8, g, cur)) return true;
        if (cur.len == 0) return false;
        cur = group(cur);
    }
}

/// `reference` is the full reference trace and `main_end` the number of its boundaries before its EXIT
/// handlers, `stable` the boundaries that both reference runs agreed on, and `faulted` the boundaries the
/// faulted run wrote before its fault record. `fault_id` is the ID the fault fired at ("end" after the last
/// command), or null if it never fired.
pub fn check(
    gpa: std.mem.Allocator,
    reference: []const Boundary,
    main_end: ?usize,
    stable: []const Boundary,
    faulted: []const Boundary,
    fault_id: ?[]const u8,
) !Result {
    const fid = fault_id orelse return .not_reached;

    var stable_map = std.StringHashMap(Boundary).init(gpa);
    defer stable_map.deinit();
    for (stable) |b| try stable_map.put(b.id, b);

    var ref_ids = std.StringHashMap(void).init(gpa);
    defer ref_ids.deinit();
    for (reference) |b| try ref_ids.put(b.id, {});

    var seen = std.StringHashMap(void).init(gpa);
    defer seen.deinit();

    const is_end = std.mem.eql(u8, fid, "end");

    // Everything the faulted run did must be something the reference did at the same ID.
    for (faulted) |fb| {
        try seen.put(fb.id, {});
        if (stable_map.get(fb.id)) |rb| {
            if (!sameContent(rb, fb)) return .diverged;
        } else if (!ref_ids.contains(fb.id)) {
            // An ID the reference never had, in a process that runs in step with the fault: a new path.
            if (is_end) {
                if (group(fb.id).len == 0) return .diverged;
            } else if (inLineage(group(fb.id), fid)) {
                return .diverged;
            }
        }
    }

    if (is_end) {
        // At the end, the faulted run's top level must have run exactly the reference's top-level commands
        // before its EXIT handlers, no fewer: a run that exited early also reaches the EXIT hook.
        const end = main_end orelse return .diverged;
        var ref_top: std.ArrayList(Boundary) = .empty;
        defer ref_top.deinit(gpa);
        for (reference[0..@min(end, reference.len)]) |rb| {
            if (group(rb.id).len == 0) try ref_top.append(gpa, rb);
        }
        var i: usize = 0;
        for (faulted) |fb| {
            if (group(fb.id).len != 0) continue;
            if (i >= ref_top.items.len) return .diverged;
            const rb = ref_top.items[i];
            if (!std.mem.eql(u8, rb.id, fb.id) or !sameContent(rb, fb)) return .diverged;
            i += 1;
        }
        if (i != ref_top.items.len) return .diverged;
        return .consistent;
    }

    // The fault's own boundary must have been written with the reference's content.
    const fault_ref = stable_map.get(fid) orelse return .diverged;
    if (!seen.contains(fid)) return .diverged;

    // Every stable boundary the fault's processes ran before it must also have run in the faulted run.
    for (reference) |rb| {
        if (std.mem.eql(u8, rb.id, fault_ref.id)) break;
        if (!stable_map.contains(rb.id)) continue;
        if (!inLineage(group(rb.id), fid)) continue;
        if (!seen.contains(rb.id)) return .diverged;
    }
    return .consistent;
}

fn bd(id: []const u8, line: u32, cmd: []const u8) Boundary {
    return .{ .id = id, .source = "s.sh", .line = line, .funcs = "", .command = cmd };
}

test "same prefix is consistent" {
    const ref = [_]Boundary{ bd("1", 1, "a"), bd("2", 2, "b"), bd("3", 3, "c") };
    const faulted = [_]Boundary{ bd("1", 1, "a"), bd("2", 2, "b") };
    try testing.expectEqual(Result.consistent, try check(testing.allocator, &ref, ref.len, &ref, &faulted, "2"));
}

test "different command before the fault diverges" {
    const ref = [_]Boundary{ bd("1", 1, "a"), bd("2", 2, "b"), bd("3", 3, "c") };
    const faulted = [_]Boundary{ bd("1", 1, "x"), bd("2", 2, "b") };
    try testing.expectEqual(Result.diverged, try check(testing.allocator, &ref, ref.len, &ref, &faulted, "2"));
}

test "missing boundary before the fault diverges" {
    const ref = [_]Boundary{ bd("1", 1, "a"), bd("2", 2, "b"), bd("3", 3, "c") };
    const faulted = [_]Boundary{ bd("1", 1, "a"), bd("3", 3, "c") };
    try testing.expectEqual(Result.diverged, try check(testing.allocator, &ref, ref.len, &ref, &faulted, "3"));
}

test "fault boundary with other content diverges" {
    const ref = [_]Boundary{ bd("1", 1, "a"), bd("2", 2, "b") };
    const faulted = [_]Boundary{ bd("1", 1, "a"), bd("2", 9, "z") };
    try testing.expectEqual(Result.diverged, try check(testing.allocator, &ref, ref.len, &ref, &faulted, "2"));
}

test "unfired fault is not reached" {
    const ref = [_]Boundary{bd("1", 1, "a")};
    try testing.expectEqual(Result.not_reached, try check(testing.allocator, &ref, ref.len, &ref, &ref, null));
}

test "nested fault needs its parents" {
    const ref = [_]Boundary{ bd("1", 1, "x=$(f)"), bd("1/1", 1, "g"), bd("1/2", 1, "h"), bd("2", 2, "c") };
    const ok = [_]Boundary{ bd("1", 1, "x=$(f)"), bd("1/1", 1, "g"), bd("1/2", 1, "h") };
    try testing.expectEqual(Result.consistent, try check(testing.allocator, &ref, ref.len, &ref, &ok, "1/2"));
    const missing = [_]Boundary{ bd("1", 1, "x=$(f)"), bd("1/2", 1, "h") };
    try testing.expectEqual(Result.diverged, try check(testing.allocator, &ref, ref.len, &ref, &missing, "1/2"));
}

test "concurrent child outside the lineage may be missing" {
    // 2/1 ran concurrently in the reference; the crash at 3 may kill it before it starts.
    const ref = [_]Boundary{ bd("1", 1, "a"), bd("2", 2, "{ x; } &"), bd("2/1", 2, "x"), bd("3", 3, "c") };
    const faulted = [_]Boundary{ bd("1", 1, "a"), bd("2", 2, "{ x; } &"), bd("3", 3, "c") };
    try testing.expectEqual(Result.consistent, try check(testing.allocator, &ref, ref.len, &ref, &faulted, "3"));
}

test "end needs the whole top level before the EXIT handlers" {
    const ref = [_]Boundary{ bd("1", 1, "a"), bd("2", 2, "b"), bd("3", 9, "cleanup") };
    const ok = [_]Boundary{ bd("1", 1, "a"), bd("2", 2, "b") };
    try testing.expectEqual(Result.consistent, try check(testing.allocator, &ref, 2, &ref, &ok, "end"));
    const other = [_]Boundary{ bd("1", 1, "a"), bd("2", 5, "elsewhere") };
    try testing.expectEqual(Result.diverged, try check(testing.allocator, &ref, 2, &ref, &other, "end"));
    const early = [_]Boundary{bd("1", 1, "a")};
    try testing.expectEqual(Result.diverged, try check(testing.allocator, &ref, 2, &ref, &early, "end"));
    try testing.expectEqual(Result.diverged, try check(testing.allocator, &ref, null, &ref, &ok, "end"));
}
