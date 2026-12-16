//! Exercises reading, the index, and the checksums on explicit imzML pairs.
//!
//! Each argument is a document; its binary file is the next argument when that ends in `.ibd`,
//! and otherwise the document's path with its extension replaced by `.ibd`. For each pair it
//! compares the two UUIDs, reads every record with its arrays, builds the index and compares the
//! first, middle, and last spectrum read through it (by ordinal, by pixel, and its record) with
//! the forward read, verifies every checksum the document declares, and prints the totals.
//!
//! What a reader can get past is counted, not refused: a pair whose UUIDs differ is still read,
//! a checksum that differs is reported, and the second line counts spectra without a position or
//! outside the declared pixel counts, positions more than one spectrum has, arrays kept in the
//! document, arrays without the external data term, uncompressed arrays whose encoded length is
//! not their count times their size, arrays that overlap without being the same array, and the
//! bytes of the binary file after its UUID that no array covers.
//!
//! A pair fails its own checks when its UUIDs are not equal byte for byte, which includes a
//! document without one, or when a checksum it declares does not match. Such a pair is still
//! printed in full, a line on standard error names what failed, the next pair is checked, and
//! the process exits with status 1 at the end. Anything the library refuses stops at that pair,
//! prints the pair, its error, and the saved diagnostic, and exits with status 1.

const std = @import("std");
const zmz = @import("zmz");
const imzml = zmz.imzml;
const mzml = zmz.mzml;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2 or isBinary(args[1])) {
        try std.Io.File.stderr().writeStreamingAll(init.io, "usage: zig build check-imzml -- FILE.imzML [FILE.ibd] [FILE.imzML [FILE.ibd] ...]\n");
        std.process.exit(1);
    }
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    var failed = false;
    var next: usize = 1;
    while (next < args.len) {
        const document = args[next];
        next += 1;
        var derived: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const binary: []const u8 = if (next < args.len and isBinary(args[next])) explicit: {
            next += 1;
            break :explicit args[next - 1];
        } else std.fmt.bufPrint(&derived, "{s}.ibd", .{document[0 .. document.len - std.fs.path.extension(document).len]}) catch {
            try std.Io.File.stderr().writeStreamingAll(init.io, "path too long\n");
            std.process.exit(1);
        };
        var report: ?imzml.Diagnostic = null;
        const totals = checkPair(init.gpa, init.io, document, binary, &report) catch |err| {
            var error_buffer: [4096]u8 = undefined;
            var diagnostic = std.Io.File.stderr().writerStreaming(init.io, &error_buffer);
            try diagnostic.interface.print("{s}: {s}\n", .{ document, @errorName(err) });
            if (report) |found| try diagnostic.interface.print("{f}\n", .{found});
            try diagnostic.interface.flush();
            std.process.exit(1);
        };
        try output.interface.print("{s}: spectra={d} chromatograms={d} arrays={d} values={d} lookups={d} uuid={t} mode={t} mz_places={d}", .{
            document,    totals.spectra, totals.chromatograms, totals.arrays, totals.values, totals.lookups,
            totals.uuid, totals.mode,    totals.mz_places,
        });
        inline for (.{ "md5", "sha1", "sha256" }) |kind| {
            if (@field(totals.checksums, kind)) |state| try output.interface.print(" {s}={t}", .{ kind, state });
        }
        try output.interface.print(
            "\noddities: no_position={d} outside_declared_counts={d} repeated_positions={d} inline_arrays={d}" ++
                " no_external_data={d} encoded_length_differs={d} overlapping_arrays={d} unused_bytes={d}\n",
            .{
                totals.no_position,      totals.outside_declared_counts, totals.repeated_positions, totals.inline_arrays,
                totals.no_external_data, totals.encoded_length_differs,  totals.overlapping_arrays, totals.unused_bytes,
            },
        );
        try output.interface.flush();
        if (totals.holds()) continue;
        failed = true;
        var error_buffer: [4096]u8 = undefined;
        var diagnostic = std.Io.File.stderr().writerStreaming(init.io, &error_buffer);
        try diagnostic.interface.print("{s}: the pair fails its own checks:", .{document});
        if (totals.uuid != .matches) try diagnostic.interface.print(" uuid={t}", .{totals.uuid});
        inline for (.{ "md5", "sha1", "sha256" }) |kind| {
            if (@field(totals.checksums, kind)) |state| if (state != .matches) try diagnostic.interface.print(" {s}={t}", .{ kind, state });
        }
        try diagnostic.interface.writeAll("\n");
        try diagnostic.interface.flush();
    }
    if (failed) std.process.exit(1);
}

fn isBinary(path: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".ibd");
}

const Totals = struct {
    spectra: usize = 0,
    chromatograms: usize = 0,
    arrays: usize = 0,
    values: u64 = 0,
    lookups: usize = 0,
    uuid: enum { matches, differs, guid_order, absent } = .matches,
    /// The storage mode the document declares; `both` when it declares the two.
    mode: enum { none, continuous, processed, both } = .none,
    /// Distinct places of m/z arrays: one in a continuous pair.
    mz_places: usize = 0,
    checksums: struct { md5: ?Verified = null, sha1: ?Verified = null, sha256: ?Verified = null } = .{},
    no_position: usize = 0,
    outside_declared_counts: usize = 0,
    repeated_positions: usize = 0,
    inline_arrays: usize = 0,
    no_external_data: usize = 0,
    encoded_length_differs: usize = 0,
    overlapping_arrays: usize = 0,
    unused_bytes: u64 = 0,

    /// Whether the UUIDs are equal and every declared checksum matches.
    fn holds(self: Totals) bool {
        if (self.uuid != .matches) return false;
        inline for (.{ "md5", "sha1", "sha256" }) |kind| {
            if (@field(self.checksums, kind)) |state| if (state != .matches) return false;
        }
        return true;
    }
};

const Verified = enum { matches, differs, unreadable };

/// The bytes an array takes in the binary file, and whether it is an m/z array.
const Span = struct { start: u64, end: u64, mz: bool };

// What a spectrum's m/z and intensity arrays in the binary file read as, for comparing two reads
// of it. `external` says, for each array of the record, whether it lies there; null takes all.
fn fingerprint(decoded: *const mzml.DecodedArrays, external: ?[]const bool) u64 {
    var hash = std.hash.Wyhash.init(0);
    for ([_]mzml.model.ArrayRole{ .mz, .intensity }) |role| {
        for (0..decoded.len()) |position| {
            const array = decoded.get(position).?;
            if (array.role != role) continue;
            if (external) |placed| if (!placed[array.source_position]) continue;
            switch (array.values) {
                inline else => |values, primitive| {
                    hash.update(@tagName(primitive));
                    hash.update(std.mem.sliceAsBytes(values));
                },
            }
        }
    }
    return hash.final();
}

fn checkPair(allocator: std.mem.Allocator, io: std.Io, document_path: []const u8, binary_path: []const u8, report: *?imzml.Diagnostic) !Totals {
    const document = try std.Io.Dir.cwd().openFile(io, document_path, .{});
    defer document.close(io);
    const binary = try std.Io.Dir.cwd().openFile(io, binary_path, .{});
    defer binary.close(io);
    const binary_source: imzml.Ibd.Source = .{ .file = .{ .handle = binary, .io = io } };

    var totals: Totals = .{};
    var buffer: [64 * 1024]u8 = undefined;
    var input = document.reader(io, &buffer);
    // The UUIDs are compared here, so that a pair that fails the comparison is still read.
    var reader = try imzml.Reader.init(allocator, &input.interface, binary_source, .{ .uuid = .ignore });
    defer reader.deinit();
    errdefer if (report.* == null) {
        report.* = reader.diagnostic();
    };
    const header = try reader.readHeader();
    const ibd = reader.ibd().?;
    totals.uuid = if (try imzml.uuid(header)) |declared|
        (if (declared.eql(ibd.uuid())) .matches else if (declared.guidOrder().eql(ibd.uuid())) .guid_order else .differs)
    else
        .absent;
    totals.mode = mode: {
        const declared = imzml.mode(header) catch |err| switch (err) {
            error.ConflictingParameter => break :mode .both,
            else => return err,
        };
        break :mode switch (declared orelse break :mode .none) {
            .continuous => .continuous,
            .processed => .processed,
        };
    };
    const image: imzml.Image = (try imzml.image(header)) orelse .{};

    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(allocator);
    var prints: std.ArrayList(u64) = .empty;
    defer prints.deinit(allocator);
    var placed: std.ArrayList(bool) = .empty;
    defer placed.deinit(allocator);
    var decoded = mzml.DecodedArrays.init(allocator, .{});
    defer decoded.deinit();
    while (try reader.next(&decoded)) |record| {
        placed.clearRetainingCapacity();
        if (record.node.kind != .spectrum) {
            totals.chromatograms += 1;
        } else {
            totals.spectra += 1;
            if (try imzml.position(record, header.groups)) |position| {
                const outside = position.x == 0 or position.y == 0 or
                    (image.pixels_x != null and position.x > image.pixels_x.?) or (image.pixels_y != null and position.y > image.pixels_y.?);
                totals.outside_declared_counts += @intFromBool(outside);
            } else totals.no_position += 1;
        }
        for (record.binaryArrays()) |node| {
            totals.arrays += 1;
            const place = try imzml.External.read(node, header.groups) orelse {
                totals.inline_arrays += 1;
                try placed.append(allocator, false);
                continue;
            };
            try placed.append(allocator, true);
            const external = try node.parameter(header.groups, imzml.Terms.EXTERNAL_DATA);
            const stated = if (external) |param| mzml.cv.parseBoolean(param.value) catch false else false;
            totals.no_external_data += @intFromBool(!stated);
            const stored = try place.byteLength();
            if (place.compression == .none) if (place.encoded_length) |encoded| {
                totals.encoded_length_differs += @intFromBool(encoded != stored);
            };
            if (place.count != 0) try spans.append(allocator, .{ .start = place.offset, .end = place.offset + stored, .mz = place.role == .mz });
        }
        if (record.node.kind == .spectrum) try prints.append(allocator, fingerprint(&decoded, placed.items));
        for (0..decoded.len()) |position| totals.values += switch (decoded.get(position).?.values) {
            inline else => |values| values.len,
        };
    }
    layout(&totals, spans.items, ibd.size);

    var index = try imzml.IndexedReader.buildWithDiagnostic(
        allocator,
        .{ .file = .{ .handle = document, .io = io } },
        binary_source,
        .{ .uuid = .ignore },
        report,
    );
    defer index.deinit();
    errdefer if (report.* == null) {
        report.* = index.diagnostic();
    };
    if (index.len() != totals.spectra) return error.IndexMismatch;
    for (0..index.len()) |at| {
        const position = index.position(at) orelse continue;
        // Counted once for each position that more than one spectrum has: at its first spectrum.
        totals.repeated_positions += @intFromBool(index.count(position) > 1 and index.find(position).? == at);
    }
    if (index.len() != 0) for ([_]usize{ 0, index.len() / 2, index.len() - 1 }) |at| {
        try index.read(at, &decoded);
        if (fingerprint(&decoded, null) != prints.items[at]) return error.IndexMismatch;
        if (index.position(at)) |position| {
            // The pixel leads back to a spectrum at the same position.
            const found = index.find(position) orelse return error.IndexMismatch;
            if (!std.meta.eql(index.position(found), @as(?imzml.Position, position))) return error.IndexMismatch;
        }
        var record = (try index.record(allocator, at)) orelse return error.IndexMismatch;
        defer record.deinit();
        if (!std.meta.eql(try imzml.position(record.value, index.header().groups), index.position(at))) return error.IndexMismatch;
        totals.lookups += 1;
    };

    const sums = try imzml.checksums(header);
    inline for (.{ "md5", "sha1", "sha256" }, .{ imzml.Ibd.ChecksumKind.md5, .sha1, .sha256 }) |name, kind| {
        if (@field(sums, name)) |text| @field(totals.checksums, name) = if (ibd.verify(allocator, kind, text)) |_| .matches else |err| switch (err) {
            error.ChecksumMismatch => .differs,
            error.InvalidValue => .unreadable,
            else => return err,
        };
    }
    return totals;
}

// Counts the distinct m/z places, the arrays that share bytes with another without being the
// same array, and the bytes after the UUID that no array covers.
fn layout(totals: *Totals, spans: []Span, size: u64) void {
    std.mem.sortUnstable(Span, spans, {}, struct {
        fn less(_: void, a: Span, b: Span) bool {
            return if (a.start != b.start) a.start < b.start else a.end < b.end;
        }
    }.less);
    var covered: u64 = imzml.Ibd.HEADER_BYTES;
    var previous: ?Span = null;
    for (spans) |span| {
        const same = if (previous) |last| last.start == span.start and last.end == span.end else false;
        if (!same) {
            totals.mz_places += @intFromBool(span.mz);
            totals.overlapping_arrays += @intFromBool(span.start < covered);
            if (span.start > covered) totals.unused_bytes += span.start - covered;
        }
        covered = @max(covered, span.end);
        previous = span;
    }
    if (size > covered) totals.unused_bytes += size - covered;
}
