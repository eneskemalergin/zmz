//! Checks explicit MGF files: reads every block and every value, copies every part and compares the
//! copy with the file, looks up the first, middle, and last block, and prints the totals.
//!
//! A value that does not parse is counted, the first one named with its line and field, and the
//! rest of the file is still checked. A third column that is no charge may be an annotation, so its
//! block is counted apart. A gzip file has no lookups, since no offset leads into it. Any other
//! failure stops at that file and exits with status 1.

const std = @import("std");
const mgf = @import("zmz").mgf;
const gzip = @import("zmz").zlib.gzip;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) {
        try std.Io.File.stderr().writeStreamingAll(init.io, "usage: zig build check-mgf -- FILE.mgf [FILE.mgf ...]\n");
        std.process.exit(1);
    }
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    for (args[1..]) |path| {
        var report: ?mgf.Diagnostic = null;
        const totals = checkFile(init.gpa, init.io, path, &report) catch |err| {
            var error_buffer: [4096]u8 = undefined;
            var diagnostic = std.Io.File.stderr().writerStreaming(init.io, &error_buffer);
            try diagnostic.interface.print("{s}: {s}\n", .{ path, @errorName(err) });
            if (report) |found| try diagnostic.interface.print("{f}\n", .{found});
            try diagnostic.interface.flush();
            std.process.exit(1);
        };
        try output.interface.print("{s}: blocks={d} peaks={d} lookups={d} copy=exact\n", .{ path, totals.blocks, totals.peaks, totals.lookups });
        try output.interface.print(
            "values: titles={d} precursors={d} charges={d} retention_times={d} scans={d} invalid_values={d}" ++
                " fragment_charges={d} unread_third_columns={d}\n",
            .{
                totals.titles,         totals.precursors,       totals.charges,              totals.retention_times, totals.scans,
                totals.invalid_values, totals.fragment_charges, totals.unread_third_columns,
            },
        );
        if (totals.first_invalid) |first| try output.interface.print("first invalid value: {f}\n", .{first});
        try output.interface.flush();
    }
}

const Totals = struct {
    blocks: usize = 0,
    peaks: usize = 0,
    lookups: usize = 0,
    titles: usize = 0,
    precursors: usize = 0,
    charges: usize = 0,
    retention_times: usize = 0,
    scans: usize = 0,
    invalid_values: usize = 0,
    fragment_charges: usize = 0,
    unread_third_columns: usize = 0,
    first_invalid: ?mgf.Diagnostic = null,

    fn invalid(self: *Totals, report: ?mgf.Diagnostic) void {
        self.invalid_values += 1;
        const found = report orelse return;
        if (self.first_invalid) |first| {
            const earlier = found.line != null and first.line != null and found.line.? < first.line.?;
            if (!earlier) return;
        }
        self.first_invalid = found;
    }
};

fn checkFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8, report: *?mgf.Diagnostic) !Totals {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var input = file.reader(io, &buffer);
    var decompressor: ?gzip.Decompressor =
        if (std.mem.eql(u8, input.interface.peek(2) catch "", "\x1f\x8b")) try .init(allocator) else null;
    defer if (decompressor) |*gz| gz.deinit();
    var built: ?mgf.IndexedReader = if (decompressor != null)
        null
    else
        try mgf.IndexedReader.buildWithDiagnostic(allocator, .{ .file = .{ .handle = file, .io = io } }, .{}, report);
    defer if (built) |*index| index.deinit();

    const source = if (decompressor) |*gz| gz.startReader(&input.interface, .{}) else &input.interface;
    var reader = try mgf.Reader.init(allocator, source, .{ .gzip = if (decompressor) |*gz| gz else null });
    defer reader.deinit();
    errdefer if (report.* == null) {
        report.* = reader.diagnostic() orelse if (built) |*index| index.diagnostic() else null;
    };
    errdefer if (decompressor) |*gz| if (gz.failure() == null) {
        gz.finish() catch |cause| std.debug.print("the gzip file is damaged: {s}\n", .{@errorName(cause)});
    };
    var copy_buffer: [64 * 1024]u8 = undefined;
    var copy: std.Io.Writer.Hashing(std.crypto.hash.sha2.Sha256) = .initHasher(.init(.{}), &copy_buffer);
    var writer = mgf.Writer.init(&copy.writer);
    try writer.copy(try reader.header());

    const count = if (built) |*index| index.entryCount() else 0;
    const probes = [_]usize{ 0, count / 2, count -| 1 };
    var totals: Totals = .{};
    var mz: std.ArrayList(f64) = .empty;
    defer mz.deinit(allocator);
    var intensity: std.ArrayList(f64) = .empty;
    defer intensity.deinit(allocator);
    var charge: std.ArrayList(i32) = .empty;
    defer charge.deinit(allocator);
    var charges: std.ArrayList(i32) = .empty;
    defer charges.deinit(allocator);
    while (try reader.next()) |block| : (totals.blocks += 1) {
        try writer.copy(block);
        try readValues(allocator, block, &totals, &mz, &intensity, &charge, &charges);
        if (built) |*index| if (std.mem.indexOfScalar(usize, &probes, totals.blocks) != null) {
            var found = (try index.at(allocator, totals.blocks)) orelse return error.IndexMismatch;
            defer found.deinit();
            if (!std.mem.eql(u8, found.block.bytes, block.bytes) or found.block.first_line != block.first_line or
                found.block.peakCount() != block.peakCount()) return error.IndexMismatch;
            totals.lookups += 1;
        };
    }
    if (built != null and totals.blocks != count) return error.IndexMismatch;
    try writer.copy(reader.trailer());
    try writer.finish();

    var file_hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    var read_buffer: [64 * 1024]u8 = undefined;
    var again = file.reader(io, &read_buffer);
    const bytes = if (decompressor) |*gz| gz.startReader(&again.interface, .{}) else &again.interface;
    while (true) {
        const chunk = bytes.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return again.err orelse err,
        };
        file_hash.update(chunk);
        bytes.toss(chunk.len);
    }
    if (!std.mem.eql(u8, &file_hash.finalResult(), &copy.hasher.finalResult())) return error.CopyMismatch;
    return totals;
}

fn readValues(
    allocator: std.mem.Allocator,
    block: *const mgf.Block,
    totals: *Totals,
    mz: *std.ArrayList(f64),
    intensity: *std.ArrayList(f64),
    charge: *std.ArrayList(i32),
    charges: *std.ArrayList(i32),
) !void {
    if (block.title() != null) totals.titles += 1;
    {
        var copy = block.*;
        var precursors = copy.precursors();
        while (true) {
            _ = precursors.next() catch {
                totals.invalid(copy.diagnostic());
                break;
            } orelse break;
            totals.precursors += 1;
        }
    }
    try charges.resize(allocator, @max(charges.items.len, 64));
    while (true) {
        var copy = block.*;
        if (copy.charges(charges.items)) |found| {
            if (found) |values| totals.charges += values.len;
            break;
        } else |err| switch (err) {
            error.OutputTooSmall => try charges.resize(allocator, charges.items.len * 2),
            error.InvalidValue, error.Overflow => {
                totals.invalid(copy.diagnostic());
                break;
            },
        }
    }
    {
        var copy = block.*;
        if (copy.retentionTimes()) |found| {
            var times = found;
            while (true) {
                _ = (times.next() catch {
                    totals.invalid(copy.diagnostic());
                    break;
                }) orelse break;
                totals.retention_times += 1;
            }
        }
    }
    {
        var copy = block.*;
        if (copy.scans()) |found| {
            var scans = found;
            while (true) {
                _ = (scans.next() catch {
                    totals.invalid(copy.diagnostic());
                    break;
                }) orelse break;
                totals.scans += 1;
            }
        }
    }
    const count = block.peakCount();
    try mz.resize(allocator, count);
    try intensity.resize(allocator, count);
    try charge.resize(allocator, count);
    {
        var copy = block.*;
        const read = copy.readPeaks(.{ .mz = mz.items, .intensity = intensity.items }) catch {
            totals.invalid(copy.diagnostic());
            return;
        };
        totals.peaks += read;
    }
    var copy = block.*;
    if (copy.readPeaks(.{ .mz = mz.items, .intensity = intensity.items, .charge = charge.items })) |_| {
        for (charge.items) |value| totals.fragment_charges += @intFromBool(value != 0);
    } else |_| totals.unread_third_columns += 1;
}
