//! `shellfault report DIR`: prints a finished session's results again, from its session.tsv and
//! trials.tsv.
const std = @import("std");
const Allocator = std.mem.Allocator;
const trace = @import("trace.zig");
const engine = @import("engine.zig");
const formats = @import("formats.zig");
const cli = @import("cli.zig");

pub var err_detail: []const u8 = "";
var err_buf: [512]u8 = undefined;

fn failWith(comptime fmt: []const u8, args: anytype) error{ReportFailed} {
    err_detail = std.fmt.bufPrint(&err_buf, fmt, args) catch "";
    return error.ReportFailed;
}

fn readIn(gpa: Allocator, io: std.Io, dir: []const u8, name: []const u8) ![]u8 {
    const path = try std.Io.Dir.path.join(gpa, &.{ dir, name });
    defer gpa.free(path);
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(256 * 1024 * 1024));
}

/// A session directory, or the newest session in an output directory.
pub fn findSession(gpa: Allocator, io: std.Io, dir: []const u8) ![]u8 {
    const direct = try std.Io.Dir.path.join(gpa, &.{ dir, "session.tsv" });
    defer gpa.free(direct);
    if (std.Io.Dir.cwd().access(io, direct, .{})) |_| {
        return gpa.dupe(u8, dir);
    } else |_| {}

    var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return failWith("cannot open {s}", .{dir});
    defer d.close(io);
    var newest: ?[]u8 = null;
    errdefer if (newest) |n| gpa.free(n);
    var it = d.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory or !std.mem.startsWith(u8, entry.name, "session-")) continue;
        const has = try std.fmt.allocPrint(gpa, "{s}/{s}/session.tsv", .{ dir, entry.name });
        defer gpa.free(has);
        std.Io.Dir.cwd().access(io, has, .{}) catch continue;
        if (newest == null or std.mem.order(u8, entry.name, newest.?) == .gt) {
            if (newest) |n| gpa.free(n);
            newest = try gpa.dupe(u8, entry.name);
        }
    }
    const name = newest orelse return failWith("no session found in {s}", .{dir});
    defer gpa.free(name);
    return std.Io.Dir.path.join(gpa, &.{ dir, name });
}

/// Prints the report and returns the exit status the run had: 1 with findings, 0 without.
pub fn run(gpa: Allocator, io: std.Io, dir: []const u8, format: cli.Format) !u8 {
    const session_dir = try findSession(gpa, io, dir);
    defer gpa.free(session_dir);
    if (format != .text) return printFormatted(gpa, io, session_dir, format);
    const lines = readIn(gpa, io, session_dir, "session.tsv") catch return failWith("cannot read session.tsv in {s}", .{session_dir});
    defer gpa.free(lines);
    const rows = readIn(gpa, io, session_dir, "trials.tsv") catch try gpa.dupe(u8, "");
    defer gpa.free(rows);

    var findings: usize = 0;
    var line_it = std.mem.splitScalar(u8, lines, '\n');
    while (line_it.next()) |raw| {
        if (raw.len == 0) continue;
        var fields = std.mem.splitScalar(u8, raw, '\t');
        const tag = fields.next() orelse continue;
        const rest = fields.rest();
        if (std.mem.eql(u8, tag, "line")) {
            const text = trace.unescapeCommand(gpa, rest) catch return failWith("bad line in session.tsv", .{});
            defer gpa.free(text);
            std.Io.File.stdout().writeStreamingAll(io, text) catch {};
            std.Io.File.stdout().writeStreamingAll(io, "\n") catch {};
            if (std.mem.startsWith(u8, text, "findings: ")) {
                const num = text["findings: ".len..];
                const end = std.mem.indexOfScalar(u8, num, ' ') orelse num.len;
                findings = std.fmt.parseInt(usize, num[0..end], 10) catch findings;
            }
        } else if (std.mem.eql(u8, tag, "rows")) {
            try printRows(gpa, io, rows, rest);
        }
    }
    return if (findings > 0) 1 else 0;
}

/// Prints a session as TAP, JUnit or JSON and returns its exit status.
pub fn printFormatted(gpa: Allocator, io: std.Io, session_dir: []const u8, format: cli.Format) !u8 {
    var s = formats.load(gpa, io, session_dir) catch return failWith("cannot read the session in {s}", .{session_dir});
    defer s.deinit();
    const f: formats.Format = switch (format) {
        .text => .text,
        .tap => .tap,
        .junit => .junit,
        .json => .json,
    };
    const text = try formats.render(gpa, f, s);
    defer gpa.free(text);
    std.Io.File.stdout().writeStreamingAll(io, text) catch {};
    return if (s.findings > 0) 1 else 0;
}

fn printRows(gpa: Allocator, io: std.Io, rows: []const u8, mode: []const u8) !void {
    var it = std.mem.splitScalar(u8, rows, '\n');
    while (it.next()) |raw| {
        if (raw.len == 0) continue;
        var f = std.mem.splitScalar(u8, raw, '\t');
        const number_s = f.next() orelse continue;
        const row_mode = f.next() orelse continue;
        if (!std.mem.eql(u8, row_mode, mode)) continue;
        const v = f.next() orelse continue;
        const what = try trace.unescapeCommand(gpa, f.next() orelse "");
        defer gpa.free(what);
        const point = try trace.unescapeCommand(gpa, f.next() orelse "");
        defer gpa.free(point);
        const location = try trace.unescapeCommand(gpa, f.next() orelse "");
        defer gpa.free(location);
        const command = try trace.unescapeCommand(gpa, f.next() orelse "");
        defer gpa.free(command);
        const escapes = try trace.unescapeCommand(gpa, f.next() orelse "");
        defer gpa.free(escapes);
        const text = try engine.formatRow(gpa, .{
            .number = std.fmt.parseInt(usize, number_s, 10) catch 0,
            .mode = row_mode,
            .verdict = v,
            .what = what,
            .point = point,
            .location = location,
            .command = command,
        });
        defer gpa.free(text);
        std.Io.File.stdout().writeStreamingAll(io, text) catch {};
        engine.printEscapeLines(gpa, io, escapes);
    }
}
