//! Fuzzes reading imzML pairs: generated pairs against a model of what each array gives, then the
//! same pairs with bytes of the document changed.

const std = @import("std");
const zmz = @import("zmz");
const imzml = zmz.imzml;
const mzml = zmz.mzml;
const support = @import("support.zig");
const Draws = @import("../mzml/support.zig").Draws;
const fuzzSeeded = @import("../mzml/support.zig").fuzzSeeded;
const underSmith = @import("../mzml/support.zig").underSmith;

// The one thing wrong with a generated array, if anything. Each has one outcome whatever the
// rest of the pair holds, so the model knows the error to expect.
const Defect = enum {
    none,
    no_count,
    no_type,
    no_compression,
    bad_type,
    bad_compression,
    offset_in_uuid,
    past_end,
    both_sources,
    zlib_no_length,
    zlib_wrong_count,

    fn outcome(self: Defect) anyerror {
        return switch (self) {
            .none => unreachable,
            .no_count, .zlib_no_length => error.MissingValue,
            .no_type => error.MissingPrimitive,
            .no_compression => error.MissingCompression,
            .bad_type, .bad_compression => error.UnsupportedEncoding,
            .offset_in_uuid => error.InvalidValue,
            .past_end => error.TruncatedSource,
            .both_sources => error.InvalidStructure,
            .zlib_wrong_count => error.DecodedSizeMismatch,
        };
    }
};

// What the model says of one array: the bytes of the values a read returns, or its error, and
// where its bytes end in the binary file (zero for an array that is not read from it).
const Modeled = struct {
    defect: Defect = .none,
    primitive: mzml.model.Primitive = .float32,
    values: []const u8 = &.{},
    end: u64 = 0,
    // The role the index knows the array by; null for another role and for an array kept in
    // the document, neither of which the index holds.
    role: ?imzml.IndexedReader.Role = null,
    external: bool = true,
};

const Storage = imzml.External.Storage;
const TYPE_TERMS = [_][]const u8{ support.INT8, support.INT16, support.INT32, support.INT64, support.FLOAT32, support.FLOAT64 };
const STORAGES = [_]Storage{ .int8, .int16, .int32, .int64, .float32, .float64 };

const Generator = struct {
    arena: std.mem.Allocator,
    draws: Draws,
    compressor: *zmz.zlib.Compressor,
    pair: *support.Pair,

    fn bytes(self: Generator, len: usize) ![]u8 {
        const result = try self.arena.alloc(u8, len);
        for (result) |*byte| byte.* = self.draws.value(u8);
        return result;
    }

    // The values a read returns for stored bytes: the narrow integers widened, the rest as stored.
    fn decoded(self: Generator, storage: Storage, stored: []const u8) ![]const u8 {
        const size = storage.size();
        if (size >= 4) return stored;
        const wide = try self.arena.alloc(u8, stored.len / size * 4);
        for (0..stored.len / size) |i| {
            const value: i32 = if (size == 1) @as(i8, @bitCast(stored[i])) else std.mem.readInt(i16, stored[i * 2 ..][0..2], .little);
            std.mem.writeInt(i32, wide[i * 4 ..][0..4], value, .little);
        }
        return wide;
    }

    fn array(self: Generator) !struct { support.Array, Modeled } {
        const draws = self.draws;
        const defect: Defect = if (draws.chance(1, 5))
            @enumFromInt(draws.valueRangeAtMost(u8, 1, std.meta.fields(Defect).len - 1))
        else
            .none;
        const role_drawn = draws.index(3);
        const role: ?[]const u8 = switch (role_drawn) {
            0 => support.MZ,
            1 => support.INTENSITY,
            else => null,
        };
        // An array kept in the document, as mzML keeps it.
        if (defect == .none and draws.chance(1, 8)) {
            const raw = try self.bytes(8 * draws.index(5));
            const text = try self.arena.alloc(u8, try zmz.base64.encodedSize(raw.len));
            _ = try zmz.base64.encode(text, raw);
            return .{
                .{ .external = false, .text = text, .array_length = raw.len / 8, .type_term = support.FLOAT64, .role = role },
                .{ .primitive = .float64, .values = raw, .external = false },
            };
        }
        const kind = draws.index(STORAGES.len);
        const storage = STORAGES[kind];
        const needs_values = switch (defect) {
            .offset_in_uuid, .past_end, .zlib_no_length, .zlib_wrong_count => true,
            else => false,
        };
        const count: usize = draws.valueRangeAtMost(u32, @intFromBool(needs_values), 40);
        const raw = try self.bytes(count * storage.size());
        const zlib = defect == .zlib_no_length or defect == .zlib_wrong_count or (defect == .none and draws.chance(1, 4));
        var stored: []const u8 = raw;
        if (zlib) {
            const buffer = try self.arena.alloc(u8, zmz.zlib.compressBound(raw.len));
            stored = try self.compressor.compress(buffer, raw);
        }
        var spec: support.Array = .{
            .bytes = stored,
            .count = count,
            .type_term = TYPE_TERMS[kind],
            .compression = if (zlib) support.ZLIB else support.NO_COMPRESSION,
            .role = role,
            // The encoded length rules only a zlib array; for the others any value may be written.
            .encoded_length = if (zlib) stored.len else switch (draws.index(3)) {
                0 => null,
                1 => stored.len,
                else => draws.value(u16),
            },
        };
        switch (defect) {
            .none, .zlib_wrong_count => {},
            .no_count => spec.count = null,
            .no_type => spec.type_term = null,
            .no_compression => spec.compression = null,
            .bad_type => spec.type_term = "MS:1000520",
            .bad_compression => spec.compression = "MS:1002312",
            .offset_in_uuid => {
                spec.offset = draws.index(16);
                spec.stored = false;
            },
            .past_end => {
                spec.offset = (1 << 40) + @as(u64, draws.value(u16));
                spec.stored = false;
            },
            .both_sources => spec.text = "AAAA",
            .zlib_no_length => spec.encoded_length = null,
        }
        if (defect == .zlib_wrong_count) spec.count = if (count > 1 and draws.chance(1, 2)) count - 1 else count + 1;
        // An array of no values is not read, so where it claims to lie, and whether a zlib one
        // states its encoded length, change nothing.
        if (defect == .none and count == 0 and draws.chance(1, 2)) {
            spec.offset = if (draws.chance(1, 2)) draws.index(16) else (1 << 40) + @as(u64, draws.value(u16));
            spec.stored = false;
            if (draws.chance(1, 2)) spec.encoded_length = null;
        }
        // An array of no values is never read, so it has no end in the file to run past.
        const end: u64 = if (spec.stored and count != 0) self.pair.ibd.items.len + stored.len else 0;
        return .{ spec, .{
            .defect = defect,
            .primitive = storage.primitive(),
            .values = if (defect == .none) try self.decoded(storage, raw) else &.{},
            .end = end,
            .role = switch (role_drawn) {
                0 => .mz,
                1 => .intensity,
                else => null,
            },
        } };
    }
};

const Selecting = struct {
    fn odd(_: ?*anyopaque, view: mzml.StreamReader.Selection) mzml.model.MetadataError!mzml.StreamReader.Payload {
        return if (view.position % 2 == 1) .retain else .skip;
    }
};

const MAX_SPECTRA = 4;
const MAX_ARRAYS = 4;

const Context = struct { compressor: *zmz.zlib.Compressor };

// Generates a pair, reads it, and requires each array's values or the first failing array's
// error exactly; then changes bytes of the document and requires a clean outcome twice alike.
fn readGeneratedPair(context: Context, draws: Draws) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const uuid_case = draws.index(4);
    const other: [16]u8 = @splat(0x11);
    var pair = try support.Pair.init(std.testing.allocator, .{
        .uuid_text = switch (uuid_case) {
            0 => support.UUID_TEXT,
            1 => "{5233F9E609B94A00AB01AF5DF4BE3815}",
            2 => null,
            else => support.UUID_TEXT,
        },
        .uuid_bytes = if (uuid_case == 3) other else support.UUID.bytes,
    });
    defer pair.deinit();
    const generator: Generator = .{ .arena = arena, .draws = draws, .compressor = context.compressor, .pair = &pair };
    var model: [MAX_SPECTRA][MAX_ARRAYS]Modeled = undefined;
    var lengths: [MAX_SPECTRA]usize = undefined;
    const spectra = draws.index(MAX_SPECTRA + 1);
    for (0..spectra) |s| {
        var specs: [MAX_ARRAYS]support.Array = undefined;
        lengths[s] = draws.index(MAX_ARRAYS + 1);
        for (0..lengths[s]) |a| {
            // The offset an array gets is the file's length when it is written, so each array is
            // generated and written before the next.
            const made = try generator.array();
            specs[a] = made[0];
            model[s][a] = made[1];
            if (specs[a].external and specs[a].stored) {
                specs[a].offset = pair.ibd.items.len;
                try pair.ibd.appendSlice(std.testing.allocator, specs[a].bytes);
                specs[a].stored = false;
            }
        }
        try pair.spectrum(.{ .x = @intCast(s + 1), .y = 1 }, specs[0..lengths[s]]);
    }
    try pair.finish();

    // Sometimes the binary file is cut short, anywhere from nothing to its whole length.
    const size: usize = if (draws.chance(1, 4)) draws.index(pair.ibd.items.len + 1) else pair.ibd.items.len;
    const ibd = pair.ibd.items[0..size];
    const ignore = draws.chance(1, 3);
    const selecting = draws.chance(1, 4);
    const options: imzml.Reader.Options = .{
        .uuid = if (ignore) .ignore else .check,
        .reader = .{ .array_selector = if (selecting) .{ .select = Selecting.odd } else null },
    };

    var input = std.Io.Reader.fixed(pair.document.items);
    var reader = try imzml.Reader.init(std.testing.allocator, &input, .{ .bytes = ibd }, options);
    defer reader.deinit();
    // A changed document may declare any length; the limit keeps what it can claim small.
    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{ .array_bytes = 1 << 20 });
    defer decoded.deinit();

    const header_failure: ?anyerror = if (size < 16)
        error.TruncatedSource
    else if (!ignore and uuid_case >= 2) error.PairMismatch else null;
    if (header_failure) |expected| {
        try std.testing.expectError(expected, reader.readHeader());
        try std.testing.expectEqual(expected, reader.diagnostic().?.code);
        try std.testing.expectError(error.FailedState, reader.next(&decoded));
        return;
    }
    const header = try reader.readHeader();
    for (0..spectra) |s| {
        // The first array that cannot be read decides the record.
        const failure: ?struct { anyerror, usize } = for (model[s][0..lengths[s]], 0..) |array, a| {
            if (selecting and a % 2 == 0) continue;
            switch (array.defect) {
                .both_sources, .zlib_no_length, .offset_in_uuid => break .{ array.defect.outcome(), a },
                else => {},
            }
            if (array.defect == .none or array.defect == .zlib_wrong_count) {
                if (array.end > size) break .{ error.TruncatedSource, a };
                if (array.defect == .none) continue;
            }
            break .{ array.defect.outcome(), a };
        } else null;
        if (failure) |expected| {
            try std.testing.expectError(expected[0], reader.next(&decoded));
            const report = reader.diagnostic().?;
            try std.testing.expectEqual(expected[0], report.code);
            try std.testing.expectEqual(s, report.record.?.ordinal);
            try std.testing.expectEqual(expected[1], report.array_position.?);
            try std.testing.expectEqual(@as(usize, 0), decoded.len());
            try std.testing.expectError(error.FailedState, reader.next(&decoded));
            break;
        }
        const record = (try reader.next(&decoded)).?;
        try std.testing.expectEqual(imzml.Position{ .x = @intCast(s + 1), .y = 1 }, (try imzml.position(record, header.groups)).?);
        var position: usize = 0;
        for (model[s][0..lengths[s]], 0..) |array, a| {
            if (selecting and a % 2 == 0) continue;
            const got = decoded.get(position).?;
            position += 1;
            try std.testing.expectEqual(a, got.source_position);
            try std.testing.expectEqual(array.primitive, std.meta.activeTag(got.values));
            switch (got.values) {
                inline else => |values| try std.testing.expectEqualSlices(u8, array.values, std.mem.sliceAsBytes(values)),
            }
        }
        try std.testing.expectEqual(position, decoded.len());
    } else try std.testing.expectEqual(null, try reader.next(&decoded));

    try expectIndexed(&pair, ibd, ignore, model[0..spectra], lengths[0..spectra]);

    // The same pair with bytes of its document changed, or its end cut off: any outcome is a
    // record or an error with a report, and reading it again gives the same.
    const document = try arena.dupe(u8, pair.document.items);
    for (0..draws.valueRangeAtMost(u32, 1, 4)) |_| document[draws.index(document.len)] = draws.value(u8);
    const cut = if (draws.chance(1, 6)) document[0..draws.index(document.len + 1)] else document;
    var outcomes: [2]struct { records: usize, failure: ?anyerror } = undefined;
    for (&outcomes) |*outcome| {
        var changed_input = std.Io.Reader.fixed(cut);
        var changed = try imzml.Reader.init(std.testing.allocator, &changed_input, .{ .bytes = ibd }, options);
        defer changed.deinit();
        outcome.* = .{ .records = 0, .failure = null };
        while (changed.next(&decoded) catch |err| failed: {
            outcome.failure = err;
            try std.testing.expectEqual(err, changed.diagnostic().?.code);
            try std.testing.expectEqual(@as(usize, 0), decoded.len());
            break :failed null;
        }) |_| outcome.records += 1;
    }
    try std.testing.expectEqual(outcomes[0], outcomes[1]);
}

// Builds the index over a generated pair and requires what the model says: the first spectrum
// the build cannot place and its error, or every spectrum found by its pixel and its two arrays
// read alike.
fn expectIndexed(
    pair: *const support.Pair,
    ibd: []const u8,
    ignore: bool,
    model: []const [MAX_ARRAYS]Modeled,
    lengths: []const usize,
) !void {
    const refusal: ?struct { anyerror, usize, usize } = refused: for (model, lengths, 0..) |arrays, length, s| {
        var seen: [2]bool = .{ false, false };
        for (arrays[0..length], 0..) |array, a| {
            if (!array.external) continue;
            switch (array.defect) {
                .no_count, .no_type, .no_compression, .bad_type, .bad_compression, .both_sources => {
                    break :refused .{ array.defect.outcome(), s, a };
                },
                else => {},
            }
            const role = array.role orelse continue;
            if (seen[@intFromEnum(role)]) break :refused .{ error.RepeatedArray, s, a };
            seen[@intFromEnum(role)] = true;
        }
    } else null;
    var report: ?imzml.Diagnostic = null;
    var index = imzml.IndexedReader.buildWithDiagnostic(
        std.testing.allocator,
        .{ .bytes = pair.document.items },
        .{ .bytes = ibd },
        .{ .uuid = if (ignore) .ignore else .check },
        &report,
    ) catch |err| {
        const expected = refusal orelse return err;
        try std.testing.expectEqual(expected[0], err);
        try std.testing.expectEqual(expected[0], report.?.code);
        try std.testing.expectEqual(expected[1], report.?.record.?.ordinal);
        try std.testing.expectEqual(expected[2], report.?.array_position.?);
        return;
    };
    defer index.deinit();
    try std.testing.expectEqual(null, refusal);
    try std.testing.expectEqual(model.len, index.len());
    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();
    for (model, lengths, 0..) |arrays, length, s| {
        try std.testing.expectEqual(@as(?usize, s), index.find(.{ .x = @intCast(s + 1), .y = 1 }));
        // The m/z array first, then the intensity array, whatever order the document has them in.
        var held: [2]?Modeled = .{ null, null };
        for (arrays[0..length]) |array| {
            if (array.external) if (array.role) |role| {
                held[@intFromEnum(role)] = array;
            };
        }
        const failure: ?struct { anyerror, usize } = for (held, 0..) |entry, position| {
            const array = entry orelse continue;
            switch (array.defect) {
                .none => if (array.end > ibd.len) break .{ error.TruncatedSource, position },
                .zlib_wrong_count => break .{ if (array.end > ibd.len) error.TruncatedSource else error.DecodedSizeMismatch, position },
                else => break .{ array.defect.outcome(), position },
            }
        } else null;
        if (failure) |expected| {
            try std.testing.expectError(expected[0], index.read(s, &decoded));
            try std.testing.expectEqual(@as(usize, 0), decoded.len());
            const found = index.diagnostic().?;
            try std.testing.expectEqual(expected[0], found.code);
            try std.testing.expectEqual(s, found.record.?.ordinal);
            try std.testing.expectEqual(expected[1], found.array_position.?);
            continue;
        }
        try index.read(s, &decoded);
        var position: usize = 0;
        for (held, 0..) |entry, role| {
            const array = entry orelse continue;
            const got = decoded.get(position).?;
            position += 1;
            try std.testing.expectEqual(role, got.source_position);
            try std.testing.expectEqual(array.primitive, std.meta.activeTag(got.values));
            switch (got.values) {
                inline else => |values| try std.testing.expectEqualSlices(u8, array.values, std.mem.sliceAsBytes(values)),
            }
        }
        try std.testing.expectEqual(position, decoded.len());
    }
}

test "[fuzz] - [imzML reading]: generated pairs read as a model says, forward and by pixel, and changed ones fail with a report" {
    var compressor = try zmz.zlib.Compressor.init(std.testing.allocator, .fast);
    defer compressor.deinit();
    const context: Context = .{ .compressor = &compressor };
    try std.testing.fuzz(context, underSmith(Context, readGeneratedPair), .{});
    try fuzzSeeded(context, readGeneratedPair, &.{}, 400);
}
