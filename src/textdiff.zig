//! Unified diffs of small text files, for the state.diff of a case.
const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

/// Files larger than this, or with more lines than `max_lines`, are reported as changed without a diff.
pub const max_bytes: usize = 64 * 1024;
pub const max_lines: usize = 2000;
const context: usize = 3;

pub fn isText(bytes: []const u8) bool {
    return std.mem.indexOfScalar(u8, bytes, 0) == null;
}

fn splitLines(gpa: Allocator, text: []const u8) ![][]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer lines.deinit(gpa);
    if (text.len == 0) return lines.toOwnedSlice(gpa);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| try lines.append(gpa, line);
    // A trailing newline ends the last line rather than starting an empty one.
    if (text[text.len - 1] == '\n') _ = lines.pop();
    return lines.toOwnedSlice(gpa);
}

const Op = enum { keep, del, add };

/// Writes a unified diff of `a` and `b` to `w`. Returns false, writing nothing, when either side is too
/// big or not text.
pub fn unified(gpa: Allocator, w: *std.Io.Writer, a_name: []const u8, b_name: []const u8, a: []const u8, b: []const u8) !bool {
    if (a.len > max_bytes or b.len > max_bytes or !isText(a) or !isText(b)) return false;
    const al = try splitLines(gpa, a);
    defer gpa.free(al);
    const bl = try splitLines(gpa, b);
    defer gpa.free(bl);
    if (al.len > max_lines or bl.len > max_lines) return false;

    // Longest common subsequence table, filled from the end.
    const n = al.len;
    const m = bl.len;
    const table = try gpa.alloc(u16, (n + 1) * (m + 1));
    defer gpa.free(table);
    @memset(table, 0);
    var i: usize = n;
    while (i > 0) {
        i -= 1;
        var j: usize = m;
        while (j > 0) {
            j -= 1;
            table[i * (m + 1) + j] = if (std.mem.eql(u8, al[i], bl[j]))
                table[(i + 1) * (m + 1) + j + 1] + 1
            else
                @max(table[(i + 1) * (m + 1) + j], table[i * (m + 1) + j + 1]);
        }
    }

    var ops: std.ArrayList(Op) = .empty;
    defer ops.deinit(gpa);
    i = 0;
    var j: usize = 0;
    while (i < n or j < m) {
        if (i < n and j < m and std.mem.eql(u8, al[i], bl[j])) {
            try ops.append(gpa, .keep);
            i += 1;
            j += 1;
        } else if (i < n and (j == m or table[(i + 1) * (m + 1) + j] >= table[i * (m + 1) + j + 1])) {
            // Deletions before additions, as diff(1) prints them.
            try ops.append(gpa, .del);
            i += 1;
        } else {
            try ops.append(gpa, .add);
            j += 1;
        }
    }

    try w.print("--- {s}\n+++ {s}\n", .{ a_name, b_name });

    // Group changes into hunks with `context` unchanged lines around them.
    var k: usize = 0;
    var ai: usize = 0;
    var bi: usize = 0;
    while (k < ops.items.len) {
        if (ops.items[k] == .keep) {
            k += 1;
            ai += 1;
            bi += 1;
            continue;
        }
        const lead = @min(context, ai);
        var start = k - lead;
        var end = k;
        // Extend the hunk while changes are within 2 * context of each other.
        while (end < ops.items.len) {
            if (ops.items[end] != .keep) {
                end += 1;
                continue;
            }
            var run: usize = 0;
            while (end + run < ops.items.len and ops.items[end + run] == .keep) run += 1;
            if (end + run == ops.items.len or run > 2 * context) {
                end += @min(run, context);
                break;
            }
            end += run;
        }
        const a_start = ai - lead;
        const b_start = bi - lead;
        var a_count: usize = 0;
        var b_count: usize = 0;
        for (ops.items[start..end]) |op| {
            if (op != .add) a_count += 1;
            if (op != .del) b_count += 1;
        }
        try w.print("@@ -{d},{d} +{d},{d} @@\n", .{ if (a_count == 0) a_start else a_start + 1, a_count, if (b_count == 0) b_start else b_start + 1, b_count });
        var x = a_start;
        var y = b_start;
        while (start < end) : (start += 1) {
            switch (ops.items[start]) {
                .keep => {
                    try w.print(" {s}\n", .{al[x]});
                    x += 1;
                    y += 1;
                },
                .del => {
                    try w.print("-{s}\n", .{al[x]});
                    x += 1;
                },
                .add => {
                    try w.print("+{s}\n", .{bl[y]});
                    y += 1;
                },
            }
        }
        ai = x;
        bi = y;
        k = end;
    }
    return true;
}

fn diffText(a: []const u8, b: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    _ = try unified(testing.allocator, &aw.writer, "a", "b", a, b);
    return aw.toOwnedSlice();
}

test "appended line" {
    const d = try diffText("line\n", "line\nline\n");
    defer testing.allocator.free(d);
    try testing.expectEqualStrings("--- a\n+++ b\n@@ -1,1 +1,2 @@\n line\n+line\n", d);
}

test "changed line in the middle keeps context" {
    const d = try diffText("1\n2\n3\n4\n5\n6\n7\n8\n9\n", "1\n2\n3\n4\nX\n6\n7\n8\n9\n");
    defer testing.allocator.free(d);
    try testing.expectEqualStrings("--- a\n+++ b\n@@ -2,7 +2,7 @@\n 2\n 3\n 4\n-5\n+X\n 6\n 7\n 8\n", d);
}

test "far apart changes make two hunks" {
    const d = try diffText("a\n1\n2\n3\n4\n5\n6\n7\n8\nb\n", "A\n1\n2\n3\n4\n5\n6\n7\n8\nB\n");
    defer testing.allocator.free(d);
    try testing.expectEqualStrings(
        "--- a\n+++ b\n@@ -1,4 +1,4 @@\n-a\n+A\n 1\n 2\n 3\n@@ -7,4 +7,4 @@\n 6\n 7\n 8\n-b\n+B\n",
        d,
    );
}

test "binary content gets no diff" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try testing.expect(!try unified(testing.allocator, &aw.writer, "a", "b", "x\x00y", "x"));
    try testing.expectEqual(@as(usize, 0), aw.written().len);
}

test "file created from nothing" {
    const d = try diffText("", "new\n");
    defer testing.allocator.free(d);
    try testing.expectEqualStrings("--- a\n+++ b\n@@ -0,0 +1,1 @@\n+new\n", d);
}
