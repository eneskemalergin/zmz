//! Exercises metadata access, array decoding, and indexed lookups on explicit mzML files.
//!
//! For each file it rebuilds the index (policy `rebuild`); when the file has an embedded index, it
//! also opens that one as readers do by default (policy `open_embedded`), compares every entry with
//! the rebuilt index, and compares the first, middle, and last records looked up through both. It
//! then streams every record, resolving its metadata and decoding its arrays, compares the first,
//! middle, and last record with their indexed lookups, and prints the totals. Selected-ion and
//! isolation-window fields are read one at a time, so a malformed field (a bad value, or a group
//! reference that does not resolve) is counted in `invalid_fields` and the rest of the file is
//! still checked. A gzip file is read forward to its last checksum, but no offset leads into it, so
//! it is neither indexed nor looked up. Any other failure stops at that file, prints the record it
//! stopped in (kind, position within the kind, and ID) when it was in one, then the file and its
//! error, and exits with status 1.

const std = @import("std");
const mzml = @import("zmz").mzml;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) {
        try std.Io.File.stderr().writeStreamingAll(init.io, "usage: zig build check-mzml -- FILE.mzML [FILE.mzML ...]\n");
        std.process.exit(1);
    }
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    for (args[1..]) |path| {
        const totals = checkFile(init.gpa, init.io, path) catch |err| {
            var error_buffer: [4096]u8 = undefined;
            var diagnostic = std.Io.File.stderr().writerStreaming(init.io, &error_buffer);
            try diagnostic.interface.print("{s}: {s}\n", .{ path, @errorName(err) });
            try diagnostic.interface.flush();
            std.process.exit(1);
        };
        try output.interface.print("{s}: records={d} arrays={d} values={d} lookups={d} embedded_index={s}\n", .{
            path,                            totals.records, totals.arrays, totals.values, totals.lookups,
            @tagName(totals.embedded_index),
        });
        try output.interface.print(
            "metadata: scans={d} precursors={d} selected_ions={d} products={d} quantities={d} unresolved_units={d}" ++
                " disallowed_units={d} invalid_fields={d}\n",
            .{
                totals.scans,      totals.precursors,       totals.selected_ions,    totals.products,
                totals.quantities, totals.unresolved_units, totals.disallowed_units, totals.invalid_fields,
            },
        );
        try output.interface.flush();
    }
}

const Totals = struct {
    records: usize = 0,
    arrays: usize = 0,
    values: usize = 0,
    lookups: usize = 0,
    scans: usize = 0,
    precursors: usize = 0,
    selected_ions: usize = 0,
    products: usize = 0,
    quantities: usize = 0,
    unresolved_units: usize = 0,
    disallowed_units: usize = 0,
    invalid_fields: usize = 0,
    embedded_index: Embedded = .none,
};

fn checkFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !Totals {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var input = file.reader(io, &buffer);
    var decompressor: ?mzml.zlib.gzip.Decompressor =
        if (std.mem.eql(u8, input.interface.peek(2) catch "", "\x1f\x8b")) try .init(allocator) else null;
    defer if (decompressor) |*gz| gz.deinit();
    const gzip = if (decompressor) |*gz| gz else null;
    var failure: ?mzml.Diagnostic = null;
    var rebuilt: ?mzml.IndexedReader = if (gzip != null)
        null
    else
        mzml.IndexedReader.buildWithDiagnostic(allocator, .{ .file = .{ .handle = file, .io = io } }, .{ .policy = .rebuild }, &failure) catch |err| {
            if (failure) |report| std.debug.print("index diagnostic: {f}\n", .{report});
            return err;
        };
    defer if (rebuilt) |*index| index.deinit();
    errdefer if (rebuilt) |*index| if (index.diagnostic()) |report| std.debug.print("index diagnostic: {f}\n", .{report});
    var totals: Totals = .{};
    totals.embedded_index = if (rebuilt) |*index| try checkEmbedded(allocator, io, file, index) else .skipped;
    const source = if (gzip) |gz| gz.startReader(&input.interface, .{}) else &input.interface;
    var reader = try mzml.StreamReader.init(allocator, source, .{ .gzip = gzip });
    defer reader.deinit();
    // Damage can break the document before the reader meets the checksum that proves it.
    errdefer if (gzip) |gz| if (gz.failure() == null) {
        gz.finish() catch |cause| std.debug.print("the gzip file is damaged: {s}\n", .{@errorName(cause)});
    };
    const header = reader.readHeader() catch |err| {
        reportReaderFailure(&reader, err);
        return err;
    };
    const declarations = try header.cvDeclarations(allocator);
    defer allocator.free(declarations);
    const resolver = mzml.cv.Resolver.init(declarations);
    const count = if (rebuilt) |*index| index.entryCount() else 0;
    var decoded = mzml.DecodedArrays.init(allocator, .{});
    defer decoded.deinit();
    var ordinals = [_]usize{ 0, 0 };
    while (true) {
        const next = reader.nextRecord() catch |err| {
            reportReaderFailure(&reader, err);
            return err;
        };
        const record = next orelse break;
        const k: usize = if (record.node.kind == .spectrum) 0 else 1;
        const ordinal = ordinals[k];
        ordinals[k] += 1;
        errdefer std.debug.print("record: {t} {d} '{s}'\n", .{ record.node.kind, ordinal, record.id });
        if (rebuilt) |*index| if (totals.records == 0 or totals.records == count / 2 or totals.records == count -| 1) {
            var found = (try index.at(allocator, record.node.kind, ordinal)) orelse return error.MissingIndexedRecord;
            defer found.deinit();
            if (!same(record.node, found.value.node)) return error.IndexedRecordMismatch;
            totals.lookups += 1;
        };
        totals.records += 1;
        try checkMetadata(record, header.groups, resolver, &totals);
        decoded.decodeRecord(record, header.groups) catch |err| {
            if (decoded.diagnostic()) |report| std.debug.print("array diagnostic: {f}\n", .{report});
            return err;
        };
        for (0..decoded.len()) |position| {
            const values = switch (decoded.get(position).?.values) {
                inline else => |numbers| numbers.len,
            };
            totals.values = std.math.add(usize, totals.values, values) catch return error.LimitExceeded;
        }
        totals.arrays = std.math.add(usize, totals.arrays, decoded.len()) catch return error.LimitExceeded;
    }
    if (rebuilt != null and totals.records != count) {
        std.debug.print("records read: {d}, rebuilt index: {d}\n", .{ totals.records, count });
        return error.RecordCountMismatch;
    }
    return totals;
}

// Opens the file's embedded index, if it has one, and checks it against the rebuilt index: the
// same entries in the same order, and the same records at the first, middle, and last position.
// Writers may store an offset a few bytes before the opening tag, in its indentation; an offset
// that only XML whitespace separates from the tag reads the same record, so it counts as equal.
// An embedded index the library refuses (a file changed after it was indexed, say) is reported,
// not a failure: readers then rebuild, as this check already did. An index the library accepts
// but that disagrees with the records stops the file.
// The embedded index is released before streaming, so the two are held together only here.
fn checkEmbedded(allocator: std.mem.Allocator, io: std.Io, file: std.Io.File, rebuilt: *mzml.IndexedReader) !Embedded {
    var failure: ?mzml.Diagnostic = null;
    var embedded = mzml.IndexedReader.buildWithDiagnostic(allocator, .{ .file = .{ .handle = file, .io = io } }, .{}, &failure) catch |err| switch (err) {
        error.MissingIndex => return .none,
        error.OutOfMemory, error.Canceled => return err,
        else => {
            if (failure) |report| std.debug.print("embedded index refused: {f}\n", .{report});
            return .refused;
        },
    };
    defer embedded.deinit();
    errdefer if (embedded.diagnostic()) |report| std.debug.print("embedded index diagnostic: {f}\n", .{report});
    const count = rebuilt.entryCount();
    if (embedded.entryCount() != count) {
        std.debug.print("embedded index: {d} entries, rebuilt index: {d}\n", .{ embedded.entryCount(), count });
        return error.EmbeddedIndexMismatch;
    }
    for (0..count) |position| {
        // entryAt's ID lasts until the reader's next entryAt, so each is compared before the next.
        const want = rebuilt.entryAt(position).?;
        const got = embedded.entryAt(position).?;
        const start_matches = got.start == want.start or try onlyWhitespace(io, file, got.start, want.start);
        if (got.kind != want.kind or got.ordinal != want.ordinal or !start_matches or !std.mem.eql(u8, got.id, want.id)) {
            std.debug.print("entry {d}: embedded {t} {d} '{s}' at {d}, rebuilt {t} {d} '{s}' at {d}\n", .{
                position, got.kind, got.ordinal, got.id, got.start, want.kind, want.ordinal, want.id, want.start,
            });
            return error.EmbeddedIndexMismatch;
        }
    }
    if (count == 0) return .matches;
    for ([_]usize{ 0, count / 2, count - 1 }) |position| {
        const entry = rebuilt.entryAt(position).?;
        var want = (try rebuilt.at(allocator, entry.kind, entry.ordinal)).?;
        defer want.deinit();
        var got = (try embedded.at(allocator, entry.kind, entry.ordinal)) orelse return error.EmbeddedIndexMismatch;
        defer got.deinit();
        if (!same(want.value.node, got.value.node)) {
            std.debug.print("entry {d}: the record looked up through each index differs\n", .{position});
            return error.EmbeddedIndexMismatch;
        }
    }
    return .matches;
}

const Embedded = enum { none, matches, refused, skipped };

// Whether the bytes from `start` up to `end` are all XML whitespace (a short gap at most).
fn onlyWhitespace(io: std.Io, file: std.Io.File, start: u64, end: u64) !bool {
    if (start > end or end - start > 4096) return false;
    var gap: [4096]u8 = undefined;
    const bytes = gap[0..@intCast(end - start)];
    if (try file.readPositionalAll(io, bytes, start) != bytes.len) return false;
    for (bytes) |byte| if (byte != ' ' and byte != '\t' and byte != '\r' and byte != '\n') return false;
    return true;
}

// Field-by-field equality through slices, optionals, pointers, and unions: a forward-read node and
// its indexed lookup must agree on everything, offsets included.
fn same(a: anytype, b: @TypeOf(a)) bool {
    const T = @TypeOf(a);
    switch (@typeInfo(T)) {
        .pointer => |pointer| switch (pointer.size) {
            .slice => {
                if (pointer.child == u8) return std.mem.eql(u8, a, b);
                if (a.len != b.len) return false;
                for (a, b) |x, y| if (!same(x, y)) return false;
                return true;
            },
            .one => return same(a.*, b.*),
            else => @compileError("no comparison for " ++ @typeName(T)),
        },
        .optional => {
            const x = a orelse return b == null;
            const y = b orelse return false;
            return same(x, y);
        },
        .@"struct" => |info| {
            inline for (info.fields) |field| if (!same(@field(a, field.name), @field(b, field.name))) return false;
            return true;
        },
        .@"union" => {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            return switch (a) {
                inline else => |value, tag| same(value, @field(b, @tagName(tag))),
            };
        },
        .array => {
            for (a, b) |x, y| if (!same(x, y)) return false;
            return true;
        },
        else => return a == b,
    }
}

fn reportReaderFailure(reader: *mzml.StreamReader, err: anyerror) void {
    if (reader.diagnostic()) |diagnostic| {
        std.debug.print("diagnostic: {f}\n", .{diagnostic});
    } else {
        std.debug.print("diagnostic: {s} without reader location\n", .{@errorName(err)});
    }
}

fn checkMetadata(record: mzml.model.Record, groups: []const mzml.cv.Group, resolver: mzml.cv.Resolver, totals: *Totals) !void {
    _ = try record.polarity(groups);
    if (record.node.kind == .spectrum) {
        _ = try record.msLevel(groups);
        _ = try record.representation(groups);
    }
    for (record.scans()) |scan| {
        totals.scans += 1;
        try checkQuantity(try scan.scanStartTime(groups), resolver, totals);
    }
    for (record.precursors()) |precursor| {
        totals.precursors += 1;
        for (try precursor.selectedIons()) |node| {
            totals.selected_ions += 1;
            const ion = try node.selectedIonFields(groups);
            try checkField(ion.mz, resolver, totals);
            if (ion.charge) |_| {} else |_| totals.invalid_fields += 1;
            try checkField(ion.intensity, resolver, totals);
        }
        try checkWindow(precursor.child(.isolation_window), groups, resolver, totals);
    }
    for (record.products()) |product| {
        totals.products += 1;
        try checkWindow(product.child(.isolation_window), groups, resolver, totals);
    }
}

fn checkWindow(node: ?mzml.model.Node, groups: []const mzml.cv.Group, resolver: mzml.cv.Resolver, totals: *Totals) !void {
    const window = try (node orelse return).isolationWindowFields(groups);
    try checkField(window.target, resolver, totals);
    try checkField(window.lower_offset, resolver, totals);
    try checkField(window.upper_offset, resolver, totals);
}

fn checkField(field: mzml.model.FieldError!?mzml.model.Number, resolver: mzml.cv.Resolver, totals: *Totals) !void {
    const number = field catch {
        totals.invalid_fields += 1;
        return;
    };
    try checkQuantity(number, resolver, totals);
}

fn checkQuantity(number: ?mzml.model.Number, resolver: mzml.cv.Resolver, totals: *Totals) !void {
    const source = number orelse return;
    const quantity = try resolver.quantity(f64, source.parameter);
    totals.quantities += 1;
    if (quantity.parameter.unit_allowed == .unresolved) totals.unresolved_units += 1;
    if (quantity.parameter.unit_allowed == .disallowed) totals.disallowed_units += 1;
}
