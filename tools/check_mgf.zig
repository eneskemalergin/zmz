//! Exercises reading, value interpretation, byte-exact copying, and indexed lookups on explicit MGF
//! files.
//!
//! For each file it builds the index, streams every block and reads every value (precursors,
//! charges, retention times, scans, and peaks with their fragment charges), copies every part
//! through the writer and compares the copy's hash with the file's, compares the first, middle,
//! and last block with their indexed lookups, and prints the totals. A value that does not parse is
//! counted in `invalid_values`, the first one named with its line and field, and the rest of the
//! file is still checked. Any other failure stops at that file, prints the file, its error, and the
//! saved diagnostic, and exits with status 1.

const std = @import("std");
const mgf = @import("zmz").mgf;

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
        try output.interface.print("values: titles={d} precursors={d} charges={d} retention_times={d} scans={d} invalid_values={d}\n", .{
            totals.titles, totals.precursors, totals.charges, totals.retention_times, totals.scans, totals.invalid_values,
        });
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
    first_invalid: ?mgf.Diagnostic = null,

    // Counts a value that did not parse, keeping the first block's report.
    fn invalid(self: *Totals, block: *const mgf.Block) void {
        self.invalid_values += 1;
        if (self.first_invalid == null) self.first_invalid = block.diagnostic();
    }
};

fn checkFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8, report: *?mgf.Diagnostic) !Totals {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var index = try mgf.IndexedReader.buildWithDiagnostic(allocator, .{ .file = .{ .handle = file, .io = io } }, .{}, report);
    defer index.deinit();

    var buffer: [64 * 1024]u8 = undefined;
    var input = file.reader(io, &buffer);
    var reader = try mgf.Reader.init(allocator, &input.interface, .{});
    defer reader.deinit();
    errdefer if (report.* == null) {
        report.* = reader.diagnostic() orelse index.diagnostic();
    };
    var copy_buffer: [64 * 1024]u8 = undefined;
    var copy: std.Io.Writer.Hashing(std.crypto.hash.sha2.Sha256) = .initHasher(.init(.{}), &copy_buffer);
    var writer = mgf.Writer.init(&copy.writer);
    try writer.copy(try reader.header());

    const count = index.entryCount();
    const probes = [_]usize{ 0, count / 2, count -| 1 };
    var totals: Totals = .{};
    var mz: std.ArrayList(f64) = .empty;
    defer mz.deinit(allocator);
    var intensity: std.ArrayList(f64) = .empty;
    defer intensity.deinit(allocator);
    var charge: std.ArrayList(i32) = .empty;
    defer charge.deinit(allocator);
    while (try reader.next()) |block| : (totals.blocks += 1) {
        try writer.copy(block);
        try readValues(allocator, block, &totals, &mz, &intensity, &charge);
        if (count != 0 and std.mem.indexOfScalar(usize, &probes, totals.blocks) != null) {
            var found = (try index.at(allocator, totals.blocks)) orelse return error.IndexMismatch;
            defer found.deinit();
            if (!std.mem.eql(u8, found.block.bytes, block.bytes) or found.block.first_line != block.first_line or
                found.block.peakCount() != block.peakCount()) return error.IndexMismatch;
            totals.lookups += 1;
        }
    }
    if (totals.blocks != count) return error.IndexMismatch;
    try writer.copy(reader.trailer());
    try writer.finish();

    // The copy's bytes hash like the file's.
    var file_hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    var read_buffer: [64 * 1024]u8 = undefined;
    var again = file.reader(io, &read_buffer);
    while (true) {
        const chunk = again.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return again.err.?,
        };
        file_hash.update(chunk);
        again.interface.toss(chunk.len);
    }
    if (!std.mem.eql(u8, &file_hash.finalResult(), &copy.hasher.finalResult())) return error.CopyMismatch;
    return totals;
}

// Reads every value of one block, counting each that does not parse.
fn readValues(allocator: std.mem.Allocator, block: *mgf.Block, totals: *Totals, mz: *std.ArrayList(f64), intensity: *std.ArrayList(f64), charge: *std.ArrayList(i32)) !void {
    if (block.title() != null) totals.titles += 1;
    var precursors = block.precursors();
    while (true) {
        const found = precursors.next() catch {
            totals.invalid(block);
            break;
        } orelse break;
        _ = found;
        totals.precursors += 1;
    }
    var charge_buffer: [64]i32 = undefined;
    if (block.charges(&charge_buffer)) |found| {
        if (found) |values| totals.charges += values.len;
    } else |_| totals.invalid(block);
    if (block.retentionTimes()) |found| {
        var times = found;
        while (true) {
            _ = (times.next() catch {
                totals.invalid(block);
                break;
            }) orelse break;
            totals.retention_times += 1;
        }
    }
    if (block.scans()) |found| {
        var scans = found;
        while (true) {
            _ = (scans.next() catch {
                totals.invalid(block);
                break;
            }) orelse break;
            totals.scans += 1;
        }
    }
    const count = block.peakCount();
    try mz.resize(allocator, count);
    try intensity.resize(allocator, count);
    try charge.resize(allocator, count);
    // The peaks first, so a block's first report is a peak that does not parse; then their
    // fragment charges, where a third column that is not a charge (an annotation) is not counted.
    const read = block.readPeaks(.{ .mz = mz.items, .intensity = intensity.items }) catch {
        totals.invalid(block);
        return;
    };
    totals.peaks += read;
    _ = block.readPeaks(.{ .mz = mz.items, .intensity = intensity.items, .charge = charge.items }) catch {};
}
