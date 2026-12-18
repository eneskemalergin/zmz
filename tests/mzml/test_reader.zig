//! Tests streaming reads, payload handling, and malformed input.

const std = @import("std");
const zmz = @import("zmz");
const support = @import("support.zig");
const mzml = zmz.mzml;

const Selection = struct {
    mode: enum { second, named, group, all, none },
    calls: usize = 0,
    wrong_position: bool = false,

    fn select(user_data: ?*anyopaque, view: mzml.StreamReader.Selection) mzml.model.MetadataError!mzml.StreamReader.Payload {
        const self: *Selection = @ptrCast(@alignCast(user_data.?));
        self.wrong_position = self.wrong_position or view.position != self.calls % 2;
        self.calls += 1;
        const keep = switch (self.mode) {
            .second => view.position == 1,
            .named, .group => blk: {
                const accession = if (self.mode == .named) "X:unknown-role" else "MS:1000523";
                const parameter = try view.node.parameter(view.groups, .{ .raw = accession }) orelse break :blk false;
                break :blk self.mode == .group or (std.mem.eql(u8, parameter.name.?, "future array") and parameter.value == null);
            },
            .all => true,
            .none => false,
        };
        return if (keep) .retain else .skip;
    }
};

fn selectSecond(_: ?*anyopaque, view: mzml.StreamReader.Selection) mzml.model.MetadataError!mzml.StreamReader.Payload {
    return if (view.position == 1) .retain else .skip;
}

fn expectSelectedNode(expected: mzml.model.Node, actual: mzml.model.Node) !void {
    try std.testing.expectEqual(expected.kind, actual.kind);
    try std.testing.expectEqualDeep(expected.attributes, actual.attributes);
    try std.testing.expectEqualDeep(expected.params, actual.params);
    try std.testing.expectEqualDeep(expected.content, actual.content);
    try std.testing.expectEqual(expected.start_offset, actual.start_offset);
    try std.testing.expectEqual(expected.content_offset, actual.content_offset);
    try std.testing.expectEqual(expected.end_offset, actual.end_offset);
    if (expected.kind != .binary or actual.text != null)
        try std.testing.expectEqualDeep(expected.text, actual.text);
    try std.testing.expectEqual(expected.children.len, actual.children.len);
    for (expected.children, actual.children) |left, right| try expectSelectedNode(left, right);
}

fn readDecoded(allocator: std.mem.Allocator, source: []const u8, limits: mzml.DecodedArrays.Options) !void {
    var input = std.Io.Reader.fixed(source);
    var reader = try mzml.StreamReader.init(allocator, &input, .{});
    defer reader.deinit();
    var output = mzml.DecodedArrays.init(allocator, limits);
    defer output.deinit();
    while (try reader.nextDecodedRecord(&output)) |_| {}
    try std.testing.expectEqual(@as(usize, 0), output.len());
    try std.testing.expectEqual(null, output.get(0));
}

fn readDecodedRecord(allocator: std.mem.Allocator, source: []const u8, limits: mzml.DecodedArrays.Options) !void {
    var input = std.Io.Reader.fixed(source);
    var reader = try mzml.StreamReader.init(allocator, &input, .{});
    defer reader.deinit();
    var output = mzml.DecodedArrays.init(allocator, limits);
    defer output.deinit();
    errdefer std.debug.assert(output.len() == 0);
    const record = reader.nextDecodedRecord(&output) catch |err| {
        const report = reader.diagnostic().?;
        try std.testing.expectEqual(err, report.code);
        if (err == error.OutOfMemory) try std.testing.expectEqual(.out_of_memory, report.id);
        var bytes: [512]u8 = undefined;
        var sink = std.Io.Writer.fixed(&bytes);
        try report.format(&sink);
        return err;
    };
    try std.testing.expect(record != null);
    try std.testing.expectEqual(@as(usize, 2), output.len());
}

fn compareDecoded(source: []const u8, chunk: usize) !void {
    try compareDecodedWithSelection(source, chunk, false);
}

fn compareDecodedWithSelection(source: []const u8, chunk: usize, selected: bool) !void {
    var storage: [31]u8 = undefined;
    var a_input = std.Io.Reader.fixed(source);
    var b_input: std.testing.Reader = .init(storage[0..chunk], &.{.{ .buffer = source }});
    b_input.artificial_limit = .limited(chunk);
    var a = try mzml.StreamReader.init(std.testing.allocator, &a_input, .{});
    defer a.deinit();
    var b = try mzml.StreamReader.init(std.testing.allocator, &b_input.interface, .{
        .array_selector = if (selected) .{ .select = selectSecond } else null,
    });
    defer b.deinit();
    const header = try a.readHeader();
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer output.deinit();
    while (try a.nextRecord()) |record| {
        const other = (try b.nextDecodedRecord(&output)).?;
        try expectSelectedNode(record.node, other.node);
        try std.testing.expectEqual(if (selected) @intFromBool(record.binaryArrays().len > 1) else record.binaryArrays().len, output.len());
        var arrays = record.arrays(header.groups);
        var position: usize = 0;
        while (try arrays.next()) |array| : (position += 1) {
            if (selected and position != 1) continue;
            const actual = output.get(if (selected) 0 else position).?;
            try std.testing.expectEqual(position, actual.source_position);
            try std.testing.expectEqualDeep(array.encoding, actual.encoding);
            switch (actual.values) {
                inline else => |values| {
                    const T = @typeInfo(@TypeOf(values)).pointer.child;
                    try std.testing.expectEqual(array.length, values.len);
                    const expected = try std.testing.allocator.alloc(T, values.len);
                    defer std.testing.allocator.free(expected);
                    const wire_buffer = try std.testing.allocator.alloc(u8, array.node.child(.binary).?.text.?.len);
                    defer std.testing.allocator.free(wire_buffer);
                    const transformed = try std.testing.allocator.alloc(u8, try mzml.arrays.wireBound(T, values.len, array.encoding.pipeline));
                    defer std.testing.allocator.free(transformed);
                    _ = try array.decode(T, expected, .{ .wire = wire_buffer, .transformed = transformed });
                    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(expected), std.mem.sliceAsBytes(values));
                },
            }
        }
        for (other.binaryArrays()) |array| try std.testing.expectEqual(null, array.child(.binary).?.text);
    }
    try std.testing.expectEqual(null, try b.nextDecodedRecord(&output));
    try std.testing.expectEqual(@as(usize, 0), output.len());
}

fn decodedDocument(allocator: std.mem.Allocator, text: []const u8, encoded: usize, length: usize, codec: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, support.HEADER ++
        "<spectrumList count='1' defaultDataProcessingRef='dp'><spectrum id='x' index='0' defaultArrayLength='{d}'>" ++
        "<binaryDataArrayList count='2'><binaryDataArray encodedLength='{d}'>" ++
        "<cvParam cvRef='MS' accession='MS:1000523' name='64-bit float'/>" ++
        "<cvParam cvRef='MS' accession='{s}' name='codec'/><binary>{s}</binary>" ++
        "</binaryDataArray><binaryDataArray encodedLength='0' arrayLength='0'><referenceableParamGroupRef ref='encoding'/><binary/></binaryDataArray>" ++
        "</binaryDataArrayList></spectrum></spectrumList></run></mzML>", .{ length, encoded, codec, text });
}

// The first array's Base64 counts, read through the reader.
fn decodedTextCounts(source: []const u8) !mzml.base64.Counts {
    var input = std.Io.Reader.fixed(source);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer output.deinit();
    _ = (try reader.nextDecodedRecord(&output)).?;
    return output.get(0).?.text;
}

// The counts the text should give: its bytes as XML reads them (a CR LF line end is one byte),
// the bytes that are not XML whitespace, and the bytes they decode to.
fn expectedTextCounts(text: []const u8) mzml.base64.Counts {
    var counts: mzml.base64.Counts = .{};
    var padding: usize = 0;
    for (text, 0..) |byte, i| {
        if (byte == '\r' and i + 1 < text.len and text[i + 1] == '\n') continue;
        counts.text_bytes += 1;
        if (byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n') continue;
        counts.significant_bytes += 1;
        if (byte == '=') padding += 1;
    }
    counts.decoded_bytes = counts.significant_bytes / 4 * 3 - padding;
    return counts;
}

test "[unit] - [mzML decoded arrays]: reports equal text and significant bytes for unwrapped text" {
    const source = try decodedDocument(std.testing.allocator, "AAAAAAAA8D8=", 12, 1, "MS:1000576");
    defer std.testing.allocator.free(source);
    try std.testing.expectEqualDeep(mzml.base64.Counts{ .text_bytes = 12, .significant_bytes = 12, .decoded_bytes = 8 }, try decodedTextCounts(source));
}

test "[edge] - [mzML decoded arrays]: counts wrapped and padded whitespace in the text bytes" {
    const text = "\n  AAAA\nAAAA\t8D8=\n \n";
    const source = try decodedDocument(std.testing.allocator, text, text.len, 1, "MS:1000576");
    defer std.testing.allocator.free(source);
    const counts = try decodedTextCounts(source);
    try std.testing.expectEqualDeep(expectedTextCounts(text), counts);
    try std.testing.expectEqual(@as(usize, 8), counts.text_bytes - counts.significant_bytes);
}

test "[edge] - [mzML decoded arrays]: counts a CR LF line end as one byte" {
    const text = "AAAA\r\nAAAA8D8=\r\n";
    const source = try decodedDocument(std.testing.allocator, text, 14, 1, "MS:1000576");
    defer std.testing.allocator.free(source);
    try std.testing.expectEqualDeep(mzml.base64.Counts{ .text_bytes = 14, .significant_bytes = 12, .decoded_bytes = 8 }, try decodedTextCounts(source));
}

test "[integration] - [mzML decoded arrays]: gives the same counts on every decoding route" {
    var encoder = mzml.arrays.Encoder.init(std.testing.allocator, .fast);
    defer encoder.deinit();
    var values: [20_000]f64 = undefined;
    var random = std.Random.DefaultPrng.init(109);
    for (&values) |*value| value.* = random.random().float(f64) * 2000;
    // zlib small enough for the whole-window route and large enough for the streaming one;
    // Numpress with zlib, always streamed; Numpress alone, finished after Base64.
    const routes = .{
        .{ 16, mzml.arrays.Pipeline.zlib, "MS:1000574" },
        .{ values.len, mzml.arrays.Pipeline.zlib, "MS:1000574" },
        .{ values.len, mzml.arrays.Pipeline.linear_zlib, "MS:1002746" },
        .{ values.len, mzml.arrays.Pipeline.linear, "MS:1002312" },
    };
    inline for (routes) |route| {
        encoder.reset();
        const fixed_point = if (route[1].isNumpress()) try mzml.numpress.optimalLinearFixedPoint(values[0..route[0]]) else null;
        const wire = try encoder.encode(f64, values[0..route[0]], .{ .pipeline = route[1], .fixed_point = fixed_point });
        const encoded = try std.testing.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(wire.len));
        defer std.testing.allocator.free(encoded);
        _ = std.base64.standard.Encoder.encode(encoded, wire);
        // Wrapped at 76 columns with CR LF, as some writers do.
        var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer text.deinit();
        var position: usize = 0;
        while (position < encoded.len) : (position += 76) try text.writer.print("{s}\r\n", .{encoded[position..@min(position + 76, encoded.len)]});
        const source = try decodedDocument(std.testing.allocator, text.written(), text.written().len, route[0], route[2]);
        defer std.testing.allocator.free(source);
        try std.testing.expectEqualDeep(expectedTextCounts(text.written()), try decodedTextCounts(source));
    }
}

test "[integration] - [mzML decoded arrays]: gives the same counts for arrays decoded from events" {
    // Text runs as Events gives them: whitespace and Base64 split anywhere, line ends already one byte.
    const Runs = struct {
        parts: []const []const u8,
        pub fn next(self: *@This()) !?[]const u8 {
            if (self.parts.len == 0) return null;
            defer self.parts = self.parts[1..];
            return self.parts[0];
        }
    };
    const parts = [_][]const u8{ "\n  AA", "AA\nAAA", "A\t8D8", "=\n" };
    var source: Runs = .{ .parts = &parts };
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer output.deinit();
    _ = try output.decodeArrayText(.{ .primitive = .float64, .pipeline = .none }, 1, &source);
    try std.testing.expectEqualDeep(expectedTextCounts("\n  AAAA\nAAAA\t8D8=\n"), output.get(0).?.text);
}

fn readSelectedDecoded(allocator: std.mem.Allocator, source: []const u8) !void {
    var input = std.Io.Reader.fixed(source);
    var reader = try mzml.StreamReader.init(allocator, &input, .{ .array_selector = .{ .select = selectSecond } });
    defer reader.deinit();
    var output = mzml.DecodedArrays.init(allocator, .{});
    defer output.deinit();
    errdefer std.debug.assert(output.len() == 0);
    while (try reader.nextDecodedRecord(&output)) |_| {
        try std.testing.expectEqual(@as(usize, 1), output.len());
        try std.testing.expectEqual(@as(usize, 1), output.get(0).?.source_position);
    }
}

// Payload, encodedLength, defaultArrayLength, compression term, and the expected error.
// A PIC zlib stream of one value, then valid Base64 past the first decoded window, then an invalid
// character: the zlib stream ends first, and the rest of the text is still checked.
const LATE_INVALID = "eJwrBAAAcgBy" ++ "AAAA" ** 25_000 ++ "!AAA";

const DECODING_FAILURES = .{
    .{ "!AAAAAAA8D8=", 12, 1, "MS:1000576", error.InvalidCharacter },
    .{ "!AAAAAAA8D8=", 11, 1, "MS:1000576", error.InvalidCharacter },
    .{ "!AAAAAAA8D8=</broken>", 12, 1, "MS:1000576", error.InvalidCharacter },
    .{ "AAAAAAAA8D8=", 12, 0, "MS:1000576", error.DecodedSizeMismatch },
    .{ "AAAAAAAA8D8=!AAA", 16, 0, "MS:1000576", error.DecodedSizeMismatch },
    .{ "AAAAAAAA8D8", 11, 1, "MS:1000576", error.TruncatedInput },
    .{ "AB==", 4, 0, "MS:1000576", error.NonCanonicalTail },
    .{ "AA=A", 4, 0, "MS:1000576", error.InvalidPadding },
    .{ "AAAAAAAA8D8=", 12, 1, "X:unknown", error.MissingCompression },
    .{ LATE_INVALID, LATE_INVALID.len, 1, "MS:1002747", error.InvalidCharacter },
};

test "[failure] - [mzML diagnostics]: retains selected source positions and physical event offsets" {
    const source = try std.mem.replaceOwned(u8, std.testing.allocator, support.DOCUMENT, "<binary>AAAAAAAA8D8=</binary>", "<binary>&#33;AAAAAAA8D8=</binary>");
    defer std.testing.allocator.free(source);
    const payload = std.mem.indexOf(u8, source, "&#33;").?;
    const utf16 = try std.testing.allocator.alloc(u8, source.len * 2 + 2);
    defer std.testing.allocator.free(utf16);
    for ([_]?std.builtin.Endian{ null, .little, .big }) |endian| {
        const bytes = if (endian) |order| encoded: {
            support.utf16(utf16, source, order);
            break :encoded utf16;
        } else source;
        for ([_]usize{ 1, 7, 31 }) |chunk| {
            const report = blk: {
                var buffer: [31]u8 = undefined;
                var input: std.testing.Reader = .init(buffer[0..chunk], &.{.{ .buffer = bytes }});
                input.artificial_limit = .limited(chunk);
                var reader = try mzml.StreamReader.init(std.testing.allocator, &input.interface, .{ .array_selector = .{ .select = selectSecond } });
                defer reader.deinit();
                var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
                defer output.deinit();
                try std.testing.expectError(error.InvalidCharacter, reader.nextDecodedRecord(&output));
                try std.testing.expectEqual(@as(usize, 0), output.len());
                const saved = reader.diagnostic().?;
                try std.testing.expectError(error.FailedState, reader.readHeader());
                try std.testing.expectError(error.FailedState, reader.nextDecodedItem(&output));
                try std.testing.expectEqualDeep(saved, reader.diagnostic().?);
                break :blk saved;
            };
            try std.testing.expectEqual(.invalid_base64, report.id);
            try std.testing.expectEqual(error.InvalidCharacter, report.code);
            try std.testing.expectEqual(.base64, report.stage);
            try std.testing.expectEqual(.read_record, report.operation);
            try std.testing.expectEqual(.binary, report.element.?);
            try std.testing.expectEqual(@as(usize, 1), report.array_position.?);
            try std.testing.expectEqual(@as(usize, 0), report.record.?.ordinal);
            try std.testing.expectEqual(.spectrum, report.record.?.kind);
            try std.testing.expectEqual(@as(u64, if (endian == null) payload else payload * 2 + 2), report.location.?.input_event);
            var short = std.Io.Writer.fixed(&.{});
            try std.testing.expectError(error.WriteFailed, report.format(&short));
            var buffer: [512]u8 = undefined;
            var sink = std.Io.Writer.fixed(&buffer);
            try report.format(&sink);
            try std.testing.expect(std.mem.startsWith(u8, sink.buffered(), "[ZMZ0006] read_record:"));
            try std.testing.expect(std.mem.endsWith(u8, sink.buffered(), "; array_position=1"));
        }
    }
}

test "[failure] - [mzML diagnostics]: bounds the decoded bytes of a record's arrays together" {
    // The fixture's spectrum has two one-value f64 arrays: 16 decoded bytes in all.
    var fits_input = std.Io.Reader.fixed(support.DOCUMENT);
    var fits_reader = try mzml.StreamReader.init(std.testing.allocator, &fits_input, .{});
    defer fits_reader.deinit();
    var fits = mzml.DecodedArrays.init(std.testing.allocator, .{ .record_array_bytes = 16 });
    defer fits.deinit();
    _ = (try fits_reader.nextDecodedRecord(&fits)).?;
    try std.testing.expectEqual(@as(usize, 2), fits.len());

    var input = std.Io.Reader.fixed(support.DOCUMENT);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{ .record_array_bytes = 15 });
    defer output.deinit();
    try std.testing.expectError(error.LimitExceeded, reader.nextDecodedRecord(&output));
    const report = reader.diagnostic().?;
    try std.testing.expectEqual(.record_array_bytes, report.detail.limit.name);
    try std.testing.expectEqual(@as(u64, 15), report.detail.limit.maximum);
    try std.testing.expectEqual(@as(u64, 16), report.detail.limit.needed.?);
    try std.testing.expectEqual(@as(usize, 1), report.array_position.?);
}

test "[regression] - [mzML decoded arrays]: holds about one record's arrays when large arrays move between positions" {
    const allocator = std.testing.allocator;
    // Record k holds k empty arrays, then one 64 KiB array, so the large array sits at a new
    // position in every record while each record stays within the record limit.
    const values = 8192;
    const zeros = try allocator.alloc(u8, values * 8);
    defer allocator.free(zeros);
    @memset(zeros, 0);
    const text = try allocator.alloc(u8, try mzml.base64.encodedSize(zeros.len));
    defer allocator.free(text);
    _ = try mzml.base64.encode(text, zeros);
    const records = 16;
    var document: std.Io.Writer.Allocating = .init(allocator);
    defer document.deinit();
    const out = &document.writer;
    try out.writeAll(support.HEADER);
    try out.print("<spectrumList count='{d}' defaultDataProcessingRef='dp'>", .{records});
    for (0..records) |k| {
        try out.print("<spectrum id='s{d}' index='{d}' defaultArrayLength='0'><binaryDataArrayList count='{d}'>", .{ k, k, k + 1 });
        for (0..k) |_| try out.writeAll("<binaryDataArray encodedLength='0'><referenceableParamGroupRef ref='encoding'/><binary></binary></binaryDataArray>");
        try out.print("<binaryDataArray encodedLength='{d}' arrayLength='{d}'><referenceableParamGroupRef ref='encoding'/><binary>{s}</binary></binaryDataArray>", .{ text.len, values, text });
        try out.writeAll("</binaryDataArrayList></spectrum>");
    }
    try out.writeAll("</spectrumList></run></mzML>");
    const limit = 96 * 1024;
    var tracker: support.PeakAllocator = .{ .child = allocator };
    var input = std.Io.Reader.fixed(document.written());
    var reader = try mzml.StreamReader.init(allocator, &input, .{});
    defer reader.deinit();
    var output = mzml.DecodedArrays.init(tracker.allocator(), .{ .array_bytes = 64 * 1024, .record_array_bytes = limit });
    defer output.deinit();
    var read: usize = 0;
    while (try reader.nextDecodedRecord(&output)) |_| : (read += 1) try std.testing.expectEqual(read + 1, output.len());
    try std.testing.expectEqual(@as(usize, records), read);
    // Without a bound on reused capacity the 16 slots would hold 16 times 64 KiB.
    try std.testing.expect(tracker.held <= limit);
}

// A document whose record r holds one uncompressed f64 array of zeros for each count in
// records[r], each with its own arrayLength.
fn zeroArrays(allocator: std.mem.Allocator, records: []const []const usize) ![]u8 {
    var document: std.Io.Writer.Allocating = .init(allocator);
    errdefer document.deinit();
    const out = &document.writer;
    try out.writeAll(support.HEADER);
    try out.print("<spectrumList count='{d}' defaultDataProcessingRef='dp'>", .{records.len});
    for (records, 0..) |arrays, r| {
        try out.print("<spectrum id='s{d}' index='{d}' defaultArrayLength='0'><binaryDataArrayList count='{d}'>", .{ r, r, arrays.len });
        for (arrays) |values| {
            const bytes = values * 8;
            try out.print("<binaryDataArray encodedLength='{d}' arrayLength='{d}'><referenceableParamGroupRef ref='encoding'/><binary>", .{ try mzml.base64.encodedSize(bytes), values });
            // Base64 of zero bytes: AAAA per three bytes, then the padded tail.
            try out.splatByteAll('A', bytes / 3 * 4);
            try out.writeAll(switch (bytes % 3) {
                0 => "",
                1 => "AA==",
                else => "AAA=",
            });
            try out.writeAll("</binary></binaryDataArray>");
        }
        try out.writeAll("</binaryDataArrayList></spectrum>");
    }
    try out.writeAll("</spectrumList></run></mzML>");
    return document.toOwnedSlice();
}

// Arrays of almost 32 KiB against a 64 KiB record limit: one or two large arrays in every order
// across three slots, so slots shrink, grow, and change places. The slot list itself is the
// fixed state.
const SLOT_LIMIT = 64 * 1024;
const SLOT_FIXED = 1024;
const SLOT_RECORDS = [_][]const usize{
    &.{ 4080, 4080 },     &.{ 16, 4080, 16 },   &.{ 4080, 16, 4080 }, &.{ 16, 16, 4080 },
    &.{4080},             &.{ 16, 4080, 4080 }, &.{ 4080, 16 },       &.{16},
    &.{ 4080, 4080, 16 },
};

test "[regression] - [mzML decoded arrays]: keeps the sum of slot capacities within record_array_bytes when a slot shrinks and another grows" {
    const allocator = std.testing.allocator;
    const document = try zeroArrays(allocator, &SLOT_RECORDS);
    defer allocator.free(document);
    var tracker: support.PeakAllocator = .{ .child = allocator };
    var input = std.Io.Reader.fixed(document);
    var reader = try mzml.StreamReader.init(allocator, &input, .{});
    defer reader.deinit();
    var output = mzml.DecodedArrays.init(tracker.allocator(), .{ .record_array_bytes = SLOT_LIMIT });
    defer output.deinit();
    for (SLOT_RECORDS) |arrays| {
        _ = (try reader.nextDecodedRecord(&output)).?;
        try std.testing.expectEqual(arrays.len, output.len());
        try std.testing.expect(tracker.held <= SLOT_LIMIT + SLOT_FIXED);
    }
}

test "[regression] - [mzML decoded arrays]: keeps peak heap within record_array_bytes plus fixed state when the allocator cannot remap" {
    const allocator = std.testing.allocator;
    const document = try zeroArrays(allocator, &SLOT_RECORDS);
    defer allocator.free(document);
    // PeakAllocator never resizes or remaps, so every change of size allocates anew.
    var tracker: support.PeakAllocator = .{ .child = allocator };
    var input = std.Io.Reader.fixed(document);
    var reader = try mzml.StreamReader.init(allocator, &input, .{});
    defer reader.deinit();
    var output = mzml.DecodedArrays.init(tracker.allocator(), .{ .record_array_bytes = SLOT_LIMIT });
    defer output.deinit();
    while (try reader.nextDecodedRecord(&output)) |_| {}
    try std.testing.expect(tracker.peak <= SLOT_LIMIT + SLOT_FIXED);
}

test "[edge] - [mzML decoded arrays]: counts whole words against record_array_bytes" {
    const int32 = "<binaryDataArray encodedLength='8' arrayLength='1'><cvParam cvRef='MS' accession='MS:1000519' name='32-bit integer'/>" ++
        "<cvParam cvRef='MS' accession='MS:1000576' name='no compression'/><binary>AAAAAA==</binary></binaryDataArray>";
    // Two 4-byte arrays take two 8-byte words and fit 16 bytes; three take 24.
    const document = support.HEADER ++ "<spectrumList count='2' defaultDataProcessingRef='dp'>" ++
        "<spectrum id='s0' index='0' defaultArrayLength='1'><binaryDataArrayList count='2'>" ++ int32 ++ int32 ++ "</binaryDataArrayList></spectrum>" ++
        "<spectrum id='s1' index='1' defaultArrayLength='1'><binaryDataArrayList count='3'>" ++ int32 ++ int32 ++ int32 ++ "</binaryDataArrayList></spectrum>" ++
        "</spectrumList></run></mzML>";
    var input = std.Io.Reader.fixed(document);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{ .record_array_bytes = 16 });
    defer output.deinit();
    _ = (try reader.nextDecodedRecord(&output)).?;
    try std.testing.expectEqual(@as(usize, 2), output.len());
    try std.testing.expectError(error.LimitExceeded, reader.nextDecodedRecord(&output));
    const report = reader.diagnostic().?;
    try std.testing.expectEqual(.record_array_bytes, report.detail.limit.name);
    try std.testing.expectEqual(@as(u64, 16), report.detail.limit.maximum);
    try std.testing.expectEqual(@as(u64, 24), report.detail.limit.needed.?);
    try std.testing.expectEqual(@as(usize, 2), report.array_position.?);
    try std.testing.expectEqual(@as(usize, 0), output.len());
}

test "[failure] - [mzML decoded arrays]: publishes no values when an allocation fails after a slot is freed" {
    const allocator = std.testing.allocator;
    const document = try zeroArrays(allocator, &.{ &.{16}, &.{4080} });
    defer allocator.free(document);
    var failing: std.testing.FailingAllocator = .init(allocator, .{});
    var input = std.Io.Reader.fixed(document);
    var reader = try mzml.StreamReader.init(allocator, &input, .{});
    defer reader.deinit();
    var output = mzml.DecodedArrays.init(failing.allocator(), .{});
    defer output.deinit();
    _ = (try reader.nextDecodedRecord(&output)).?;
    // The second record's array is larger, so its slot is freed and allocated again: fail that.
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, reader.nextDecodedRecord(&output));
    try std.testing.expectEqual(@as(usize, 0), output.len());
    try std.testing.expectEqual(null, output.get(0));
}

test "[failure] - [mzML diagnostics]: names selected array attributes, limits, and encoding origins" {
    inline for (.{
        .{ "arrayLength='bad'", error.InvalidValue, mzml.Diagnostic.Id.invalid_value },
        .{ "arrayLength='1'", error.LimitExceeded, mzml.Diagnostic.Id.limit_exceeded },
    }) |case| {
        const source = try std.mem.replaceOwned(u8, std.testing.allocator, support.DOCUMENT, "arrayLength='1'", case[0]);
        defer std.testing.allocator.free(source);
        var input = std.Io.Reader.fixed(source);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{ .array_selector = .{ .select = selectSecond } });
        defer reader.deinit();
        var output = mzml.DecodedArrays.init(std.testing.allocator, .{ .array_bytes = 1 });
        defer output.deinit();
        try std.testing.expectError(case[1], reader.nextDecodedRecord(&output));
        const report = reader.diagnostic().?;
        try std.testing.expectEqual(case[2], report.id);
        try std.testing.expectEqual(.binary_data_array, report.element.?);
        try std.testing.expectEqual(@as(usize, 1), report.array_position.?);
        if (case[1] == error.InvalidValue) {
            try std.testing.expectEqual(.array_length, report.detail.attribute);
        } else {
            try std.testing.expectEqual(.array_bytes, report.detail.limit.name);
            try std.testing.expectEqual(@as(u64, 1), report.detail.limit.maximum);
            try std.testing.expectEqual(@as(u64, 8), report.detail.limit.needed.?);
        }
    }
    var xml_input = std.Io.Reader.fixed("<?xml version='1.0' encoding='UTF-32'?>" ++ support.DOCUMENT);
    var xml_reader = try mzml.StreamReader.init(std.testing.allocator, &xml_input, .{});
    defer xml_reader.deinit();
    try std.testing.expectError(error.UnsupportedEncoding, xml_reader.readHeader());
    try std.testing.expectEqual(.xml_encoding_unavailable, xml_reader.diagnostic().?.id);
    try std.testing.expectEqual(.xml, xml_reader.diagnostic().?.stage);
    try std.testing.expectEqual(.read_header, xml_reader.diagnostic().?.operation);
    const source = try decodedDocument(std.testing.allocator, "AAAA", 4, 1, "MS:1003089");
    defer std.testing.allocator.free(source);
    var array_input = std.Io.Reader.fixed(source);
    var array_reader = try mzml.StreamReader.init(std.testing.allocator, &array_input, .{});
    defer array_reader.deinit();
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer output.deinit();
    try std.testing.expectEqual(.list_start, std.meta.activeTag((try array_reader.nextDecodedItem(&output)).?));
    try std.testing.expectError(error.UnsupportedEncoding, array_reader.nextDecodedItem(&output));
    const report = array_reader.diagnostic().?;
    try std.testing.expectEqual(.array_encoding_unavailable, report.id);
    try std.testing.expectEqual(.array, report.stage);
    try std.testing.expectEqual(.read_item, report.operation);
}

test "[failure] - [mzML diagnostics]: identifies configured storage and XML limits" {
    // Byte budgets know how much the failed request needed; count limits do not.
    const Case = struct { limits: mzml.StreamReader.Limits, name: mzml.Diagnostic.Limit, maximum: u64, needed: bool, stage: mzml.Diagnostic.Stage = .metadata };
    for ([_]Case{
        .{ .limits = .{ .header_bytes = 0 }, .name = .header_bytes, .maximum = 0, .needed = true },
        .{ .limits = .{ .record_bytes = 0 }, .name = .record_bytes, .maximum = 0, .needed = true },
        .{ .limits = .{ .attributes = 1 }, .name = .attributes, .maximum = 1, .needed = false, .stage = .xml },
        .{ .limits = .{ .attribute_bytes = 1 }, .name = .attribute_bytes, .maximum = 1, .needed = true, .stage = .xml },
        .{ .limits = .{ .nodes = 1 }, .name = .nodes, .maximum = 1, .needed = false },
        .{ .limits = .{ .list_entries = 1 }, .name = .list_entries, .maximum = 1, .needed = false },
        .{ .limits = .{ .group_params = 1 }, .name = .group_params, .maximum = 1, .needed = false },
        .{ .limits = .{ .binary_text_bytes = 1 }, .name = .binary_text_bytes, .maximum = 1, .needed = true, .stage = .array },
    }) |case| {
        var input = std.Io.Reader.fixed(support.DOCUMENT);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{ .limits = case.limits });
        defer reader.deinit();
        try std.testing.expectError(error.LimitExceeded, reader.nextRecord());
        const report = reader.diagnostic().?;
        try std.testing.expectEqual(.limit_exceeded, report.id);
        try std.testing.expectEqual(case.name, report.detail.limit.name);
        try std.testing.expectEqual(case.stage, report.stage);
        try std.testing.expectEqual(case.maximum, report.detail.limit.maximum);
        try std.testing.expectEqual(case.needed, report.detail.limit.needed != null);
        if (report.detail.limit.needed) |needed| try std.testing.expect(needed > case.maximum);
    }
}

test "[failure] - [mzML diagnostics]: identifies a missing record ID and a failed input read" {
    var input = std.Io.Reader.fixed("<mzML xmlns='http://psi.hupo.org/ms/mzml'><run><spectrumList><spectrum/></spectrumList></run></mzML>");
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    try std.testing.expectError(error.MissingAttribute, reader.nextRecord());
    try std.testing.expectEqual(.id, reader.diagnostic().?.detail.attribute);
    var failing = std.Io.Reader.failing;
    var buffer: [8]u8 = undefined;
    failing.buffer = &buffer;
    var failed = try mzml.StreamReader.init(std.testing.allocator, &failing, .{});
    defer failed.deinit();
    try std.testing.expectError(error.ReadFailed, failed.readHeader());
    try std.testing.expectEqual(.io_failed, failed.diagnostic().?.id);
}

test "[failure] - [mzML diagnostics]: does not assign the next opening error to a completed array" {
    const source = support.HEADER ++ "<spectrumList><spectrum id='s'><binaryDataArrayList><binaryDataArray><binary/></binaryDataArray><binaryDataArray broken=";
    var input = std.Io.Reader.fixed(source);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    try std.testing.expectError(error.InvalidXml, reader.nextRecord());
    try std.testing.expectEqual(null, reader.diagnostic().?.array_position);
    try std.testing.expectEqual(.xml, reader.diagnostic().?.stage);
}

test "[unit] - [mzML diagnostics]: distinguishes unknown offsets and maps only source fragment bytes" {
    const locations = [_]?mzml.Diagnostic.Location{ null, .{ .input_event = 0 }, .{ .output_byte = 17 } };
    const suffixes = [_][]const u8{ "", "; input_event=0", "; output_byte=17" };
    for (locations, suffixes) |location, suffix| {
        var report = mzml.Diagnostic.init(error.OutOfMemory, .write_record, .metadata, .none);
        report.location = location;
        var bytes: [256]u8 = undefined;
        var sink = std.Io.Writer.fixed(&bytes);
        try report.format(&sink);
        const prefix = "[ZMZ0001] write_record: allocation failed (OutOfMemory); stage=metadata";
        try std.testing.expectEqualStrings(prefix, sink.buffered()[0..prefix.len]);
        try std.testing.expectEqualStrings(suffix, sink.buffered()[prefix.len..]);
    }
    for ([_]u64{ 9, 10, 29, 30 }) |offset| {
        var report = mzml.Diagnostic.init(error.InvalidXml, .lookup_record, .xml, .none);
        report.location = .{ .input_event = offset };
        report.translate(100, 20, 10);
        if (offset == 9 or offset == 30) {
            try std.testing.expectEqual(null, report.location);
        } else try std.testing.expectEqual(100 + offset - 10, report.location.?.input_event);
    }
}

test "[failure] - [mzML diagnostics]: reports a known decoded size without guessing the compressed codec" {
    for ([_][]const u8{ "MS:1000576", "MS:1000574" }) |codec| {
        const source = try decodedDocument(std.testing.allocator, "AA==", 4, 1, codec);
        defer std.testing.allocator.free(source);
        var input = std.Io.Reader.fixed(source);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
        defer output.deinit();
        const uncompressed = std.mem.eql(u8, codec, "MS:1000576");
        try std.testing.expectError(if (uncompressed) error.DecodedSizeMismatch else error.TruncatedInput, reader.nextDecodedRecord(&output));
        const report = reader.diagnostic().?;
        try std.testing.expectEqual(.array, report.stage);
        if (uncompressed) {
            try std.testing.expectEqual(.decoded_size_mismatch, report.id);
            try std.testing.expectEqual(@as(u64, 8), report.detail.size.expected);
            try std.testing.expectEqual(@as(u64, 1), report.detail.size.actual);
            try std.testing.expectEqual(.bytes, report.detail.size.unit);
        } else try std.testing.expectEqual(.array_decode_failed, report.id);
    }
}

test "[failure] - [mzML diagnostics]: reports a zlib array longer than declared as a size mismatch" {
    // Python's zlib.compress of two doubles, declared as one.
    const source = try decodedDocument(std.testing.allocator, "eJxjYACBD/YMEOAAAAvnAXA=", 24, 1, "MS:1000574");
    defer std.testing.allocator.free(source);
    var input = std.Io.Reader.fixed(source);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer output.deinit();
    try std.testing.expectError(error.DecodedSizeMismatch, reader.nextDecodedRecord(&output));
    const report = reader.diagnostic().?;
    try std.testing.expectEqual(.array, report.stage);
    try std.testing.expectEqual(.decoded_size_mismatch, report.id);
}

test "[failure] - [mzML decoded arrays]: retained decoding reports what decoded reading reports" {
    inline for (DECODING_FAILURES) |case| {
        const source = try decodedDocument(std.testing.allocator, case[0], case[1], case[2], case[3]);
        defer std.testing.allocator.free(source);
        var decoded_input = std.Io.Reader.fixed(source);
        var decoded_reader = try mzml.StreamReader.init(std.testing.allocator, &decoded_input, .{});
        defer decoded_reader.deinit();
        var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
        defer output.deinit();
        try std.testing.expectError(case[4], decoded_reader.nextDecodedRecord(&output));
        const expected = decoded_reader.diagnostic().?;
        try std.testing.expectEqual(null, output.diagnostic());

        var input = std.Io.Reader.fixed(source);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        const header = try reader.readHeader();
        // Broken XML after the payload fails the plain read itself; only the decoding is compared.
        if (reader.nextRecord()) |found| {
            const record = found.?;
            try std.testing.expectError(case[4], output.decodeRecord(record, header.groups));
            const report = output.diagnostic().?;
            try std.testing.expectEqual(.decode_array, report.operation);
            try std.testing.expectEqual(expected.id, report.id);
            try std.testing.expectEqual(expected.code, report.code);
            try std.testing.expectEqual(expected.stage, report.stage);
            try std.testing.expectEqual(expected.array_position, report.array_position);
            try std.testing.expectEqualDeep(expected.detail, report.detail);
            try std.testing.expectError(case[4], output.decodeArray(record.binaryArrays()[0], record.default_array_length, header.groups));
            try std.testing.expectEqualDeep(expected.detail, output.diagnostic().?.detail);
        } else |err| {
            try std.testing.expectEqual(error.InvalidXml, err);
            try std.testing.expect(std.mem.endsWith(u8, case[0], "</broken>"));
        }
    }
}

test "[failure] - [mzML decoded arrays]: reports a text source's own error as an I/O failure until a success clears it" {
    const Failing = struct {
        pub fn next(_: *@This()) error{ReadFailed}!?[]const u8 {
            return error.ReadFailed;
        }
    };
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer output.deinit();
    var failing: Failing = .{};
    const encoding: mzml.model.Encoding = .{ .primitive = .float64, .pipeline = .none };
    try std.testing.expectError(error.ReadFailed, output.decodeArrayText(encoding, 1, &failing));
    try std.testing.expectEqual(.io_failed, output.diagnostic().?.id);
    var text = std.mem.splitScalar(u8, "AAAAAAAA8D8=", 0);
    const Runs = struct {
        parts: *std.mem.SplitIterator(u8, .scalar),
        pub fn next(self: *@This()) error{}!?[]const u8 {
            return self.parts.next();
        }
    };
    var runs: Runs = .{ .parts = &text };
    _ = try output.decodeArrayText(encoding, 1, &runs);
    try std.testing.expectEqual(null, output.diagnostic());
}

test "[regression] - [parameter namespaces]: parameters share their scope's declarations instead of copying them" {
    const allocator = std.testing.allocator;
    var source: std.Io.Writer.Allocating = .init(allocator);
    defer source.deinit();
    // 60 prefixes with 16,000-byte URIs on the root: about 1 MB of declarations in scope.
    try source.writer.writeAll("<mzML xmlns='http://psi.hupo.org/ms/mzml'");
    for (0..60) |k| {
        try source.writer.print(" xmlns:p{d}='urn:", .{k});
        try source.writer.splatByteAll('a' + @as(u8, @intCast(k % 26)), 16_000);
        try source.writer.writeAll("'");
    }
    try source.writer.writeAll(support.HEADER["<mzML xmlns='http://psi.hupo.org/ms/mzml'".len..]);
    try source.writer.writeAll("<spectrumList count='1' defaultDataProcessingRef='dp'><spectrum id='s' index='0' defaultArrayLength='0'>");
    for (0..1_000) |_| try source.writer.writeAll("<cvParam cvRef='MS' accession='MS:1000511' name='ms level' value='1'/>");
    try source.writer.writeAll("</spectrum></spectrumList></run></mzML>");

    var input = std.Io.Reader.fixed(source.written());
    var reader = try mzml.StreamReader.init(allocator, &input, .{});
    defer reader.deinit();
    _ = try reader.readHeader();
    const record = (try reader.nextRecord()).?;
    try std.testing.expectEqual(@as(usize, 1_000), record.node.params.len);
    const first = record.node.params[0].cv.xml.?.attributes;
    try std.testing.expectEqual(@as(usize, 60 + 1), first.len);
    for (record.node.params) |param| try std.testing.expectEqual(first.ptr, param.cv.xml.?.attributes.ptr);
    // An owned copy keeps them shared, so it stays within the default copy limit.
    var copy = try mzml.owned.Record.init(allocator, record, .{});
    defer copy.deinit();
    const copied = copy.value.node.params[0].cv.xml.?.attributes;
    for (copy.value.node.params) |param| try std.testing.expectEqual(copied.ptr, param.cv.xml.?.attributes.ptr);
}

test "[regression] - [mzML parameters]: group references resolve without searching every group" {
    const allocator = std.testing.allocator;
    const groups = 2_000;
    var source: std.Io.Writer.Allocating = .init(allocator);
    defer source.deinit();
    const list_start = std.mem.indexOf(u8, support.HEADER, "<referenceableParamGroup id='encoding'>").?;
    try source.writer.writeAll(support.HEADER[0..list_start]);
    for (0..groups) |n| try source.writer.print("<referenceableParamGroup id='g{d}'><cvParam accession='X:{d}'/></referenceableParamGroup>", .{ n, n });
    try source.writer.writeAll(support.HEADER[list_start..]);
    try source.writer.writeAll("<spectrumList count='1' defaultDataProcessingRef='dp'><spectrum id='s' index='0' defaultArrayLength='1'>" ++
        "<binaryDataArrayList count='1'><binaryDataArray encodedLength='12'><referenceableParamGroupRef ref='encoding'/>");
    // 500 references to the last group: without the cached group positions, R * (G + 3)
    // comparisons would exceed the expansion budget.
    comptime std.debug.assert(500 * (groups + 3) > mzml.cv.EXPANSION_WORK);
    for (0..500) |_| try source.writer.writeAll("<referenceableParamGroupRef ref=' g1999 '/>");
    try source.writer.writeAll("<binary>AAAAAAAA8D8=</binary></binaryDataArray></binaryDataArrayList></spectrum></spectrumList></run></mzML>");
    const document = try std.mem.replaceOwned(u8, allocator, source.written(), "referenceableParamGroupList count='1'", "referenceableParamGroupList count='2001'");
    defer allocator.free(document);

    var input = std.Io.Reader.fixed(document);
    var reader = try mzml.StreamReader.init(allocator, &input, .{});
    defer reader.deinit();
    _ = try reader.readHeader();
    var output = mzml.DecodedArrays.init(allocator, .{});
    defer output.deinit();
    const record = (try reader.nextDecodedRecord(&output)).?;
    try std.testing.expectEqualSlices(f64, &.{1}, output.get(0).?.values.float64);
    try std.testing.expectEqual(@as(?usize, groups - 1), record.binaryArrays()[0].params[1].group_ref.position);

    // A repeated ID gets no position, so referencing it still reports the duplicate.
    const repeated = try std.mem.replaceOwned(u8, allocator, document, "id='g1998'", "id='g1999'");
    defer allocator.free(repeated);
    var repeated_input = std.Io.Reader.fixed(repeated);
    var repeated_reader = try mzml.StreamReader.init(allocator, &repeated_input, .{});
    defer repeated_reader.deinit();
    try std.testing.expectError(error.DuplicateGroup, repeated_reader.nextDecodedRecord(&output));
}

fn expectSameValues(expected: mzml.DecodedArrays.Values, actual: mzml.DecodedArrays.Values) !void {
    try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
    switch (expected) {
        inline else => |values, tag| try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(values), std.mem.sliceAsBytes(@field(actual, @tagName(tag)))),
    }
}

test "[integration] - [mzML decoded arrays]: decodes retained records exactly like streamed decoding" {
    const source = @embedFile("data/writer_indexed.mzML");
    var retained_input = std.Io.Reader.fixed(source);
    var retained = try mzml.StreamReader.init(std.testing.allocator, &retained_input, .{});
    defer retained.deinit();
    var streamed_input = std.Io.Reader.fixed(source);
    var streamed = try mzml.StreamReader.init(std.testing.allocator, &streamed_input, .{});
    defer streamed.deinit();
    const header = try retained.readHeader();
    _ = try streamed.readHeader();
    var from_text = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer from_text.deinit();
    var from_stream = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer from_stream.deinit();
    var records: usize = 0;
    while (try retained.nextRecord()) |record| {
        _ = (try streamed.nextDecodedRecord(&from_stream)).?;
        try from_text.decodeRecord(record, header.groups);
        try std.testing.expectEqual(from_stream.len(), from_text.len());
        for (0..from_text.len()) |i| {
            const expected = from_stream.get(i).?;
            const actual = from_text.get(i).?;
            try std.testing.expectEqual(expected.source_position, actual.source_position);
            try std.testing.expectEqual(expected.encoding, actual.encoding);
            try expectSameValues(expected.values, actual.values);
        }
        const single = try from_text.decodeArray(record.binaryArrays()[1], record.default_array_length, header.groups);
        try std.testing.expectEqual(@as(usize, 1), from_text.len());
        try expectSameValues(from_stream.get(1).?.values, single);
        records += 1;
    }
    try std.testing.expectEqual(@as(usize, 16), records);
}

test "[failure] - [mzML decoded arrays]: rejects missing or invalid retained text and clears results" {
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer output.deinit();
    const good = try decodedDocument(std.testing.allocator, "AAAAAAAA8D8=", 12, 1, "MS:1000576");
    defer std.testing.allocator.free(good);
    var input = std.Io.Reader.fixed(good);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    const header = try reader.readHeader();
    const record = (try reader.nextRecord()).?;
    try output.decodeRecord(record, header.groups);
    try std.testing.expectEqual(@as(usize, 2), output.len());
    var broken = record.binaryArrays()[0];
    var binary = broken.children[0];
    binary.text = "!AAAAAAA8D8=";
    broken.children = &.{binary};
    try std.testing.expectError(error.InvalidCharacter, output.decodeArray(broken, 1, header.groups));
    try std.testing.expectEqual(@as(usize, 0), output.len());

    var skipped_input = std.Io.Reader.fixed(good);
    var skipped = try mzml.StreamReader.init(std.testing.allocator, &skipped_input, .{ .payload = .skip });
    defer skipped.deinit();
    const skipped_header = try skipped.readHeader();
    const skipped_record = (try skipped.nextRecord()).?;
    try std.testing.expectError(error.PayloadNotRetained, output.decodeRecord(skipped_record, skipped_header.groups));
    try std.testing.expectEqual(@as(usize, 0), output.len());
}

test "[integration] - [mzML decoded arrays]: reports roles and narrows Numpress to its declared precision" {
    var buffer: [16384]u8 = undefined;
    var sink = std.Io.Writer.fixed(&buffer);
    {
        var input = std.Io.Reader.fixed(support.DOCUMENT);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        var builder = mzml.Builder.init(std.testing.allocator, .{});
        defer builder.deinit();
        var encoder = mzml.arrays.Encoder.init(std.testing.allocator, .fast);
        defer encoder.deinit();
        var writer = try mzml.Writer.init(std.testing.allocator, &sink, .{});
        defer writer.deinit();
        try writer.writeHeader(try builder.header((try reader.readHeader()).*));
        try writer.beginList(.spectrum_list, 1, "dp");
        const mz = [_]f32{ 100.123456, 200.654321, 300.5 };
        const intensity = [_]f32{ 1234.5678, 0.25, 98765.43 };
        // Written as f64, then declared a 32-bit integer below; the writer refuses integer
        // Numpress.
        const charge = [_]f64{ 1, 2, 3 };
        const Role = struct { accession: []const u8, name: []const u8 };
        const roles = [_]Role{ .{ .accession = "MS:1000514", .name = "m/z array" }, .{ .accession = "MS:1000515", .name = "intensity array" }, .{ .accession = "X:charge", .name = "charge" } };
        const pipelines = [_]mzml.arrays.EncodeOptions{ .{ .pipeline = .linear, .fixed_point = 100000 }, .{ .pipeline = .slof_zlib, .fixed_point = 5000 }, .{ .pipeline = .pic } };
        var nodes: [3]mzml.Builder.Array = undefined;
        var payloads: [3]mzml.Writer.ArrayPayload = undefined;
        inline for (.{ &mz, &intensity, &charge }, 0..) |values, i| {
            const prepared = try builder.prepareArray(@TypeOf(values[0]), values, .{
                .cv_ref = "MS",
                .role = .{ .cv_ref = "MS", .accession = .{ .raw = roles[i].accession }, .name = roles[i].name },
                .encoding = pipelines[i],
            }, &encoder);
            nodes[i] = prepared.array;
            payloads[i] = prepared.payload;
        }
        const record = try builder.record(.spectrum, "scan=1", 0, 3, &.{}, &.{}, &nodes);
        try writer.writeRecordWithArrays(record.node, &payloads);
        try writer.endList();
        try writer.finish();
    }
    // The last 64-bit float declaration is the third array's.
    const written = sink.buffered();
    const at = std.mem.lastIndexOf(u8, written, "MS:1000523\" name=\"64-bit float").?;
    const source = try std.mem.concat(std.testing.allocator, u8, &.{ written[0..at], "MS:1000519\" name=\"32-bit integer", written[at + 30 ..] });
    defer std.testing.allocator.free(source);
    var wide: [3][3]f64 = undefined;
    inline for (.{ .decoded, .declared }) |precision| {
        var input = std.Io.Reader.fixed(source);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        _ = try reader.readHeader();
        var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{ .numpress_precision = precision });
        defer decoded.deinit();
        _ = (try reader.nextDecodedRecord(&decoded)).?;
        try std.testing.expectEqual(@as(usize, 3), decoded.len());
        for ([_]mzml.model.ArrayRole{ .mz, .intensity, .other }, 0..) |role, i| {
            const array = decoded.get(i).?;
            try std.testing.expectEqual(role, array.role.?);
            if (precision == .decoded) {
                @memcpy(&wide[i], array.values.float64);
            } else if (i == 2) {
                // An integer declaration keeps the decoded f64 values.
                try std.testing.expectEqual(mzml.model.Primitive.int32, array.encoding.primitive);
                try std.testing.expectEqualSlices(f64, &wide[i], array.values.float64);
            } else {
                for (wide[i], array.values.float32) |value, narrow| try std.testing.expectEqual(@as(f32, @floatCast(value)), narrow);
            }
        }
    }
}

test "[integration] - [mzML items]: streams selected arrays and XML across short reads" {
    const source = support.HEADER ++ "<spectrumList count='1'><future/>" ++ support.SPECTRUM ++
        "<tail/></spectrumList><between/><chromatogramList count='0'><empty/></chromatogramList>" ++
        "<runTail/></run><documentTail/></mzML>";
    for ([_]usize{ 1, 7, 31 }) |chunk| {
        var buffer: [31]u8 = undefined;
        var input: std.testing.Reader = .init(buffer[0..chunk], &.{.{ .buffer = source }});
        input.artificial_limit = .limited(chunk);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input.interface, .{
            .array_selector = .{ .select = selectSecond },
        });
        defer reader.deinit();
        var fixed = std.Io.Reader.fixed(source);
        var expected = try mzml.StreamReader.init(std.testing.allocator, &fixed, .{ .payload = .skip });
        defer expected.deinit();
        var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
        defer decoded.deinit();
        var records: usize = 0;
        var fragments: usize = 0;
        while (try expected.nextItem()) |item| {
            const actual = (try reader.nextDecodedItem(&decoded)).?;
            try support.expectItem(item, actual);
            if (actual == .record) {
                records += 1;
                try std.testing.expectEqual(@as(usize, 1), decoded.len());
                try std.testing.expectEqual(@as(usize, 1), decoded.get(0).?.source_position);
                try std.testing.expectEqualSlices(f64, &.{1}, decoded.get(0).?.values.float64);
            } else {
                try std.testing.expectEqual(@as(usize, 0), decoded.len());
                if (actual == .xml) fragments += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 1), records);
        try std.testing.expectEqual(@as(usize, 6), fragments);
        try std.testing.expectEqual(null, try reader.nextDecodedItem(&decoded));
        try std.testing.expectEqual(@as(usize, 0), decoded.len());
    }
}

test "[edge] - [mzML reader]: reuses cursor storage for discarded XML" {
    const fragment = "<e:note xmlns:e='urn:note' e:label='A&amp;B'>before<e:part/>after<![CDATA[<&>]]></e:note>";
    const source = "<mzML xmlns='http://psi.hupo.org/ms/mzml'><run><spectrumList>" ++
        fragment ++ "<spectrum id='s'/>" ++ fragment ++ "</spectrumList></run></mzML>";
    var allocations = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var input = std.Io.Reader.fixed(source);
    var reader = try mzml.StreamReader.init(allocations.allocator(), &input, .{});
    defer reader.deinit();
    try std.testing.expectEqualStrings("s", (try reader.nextRecord()).?.id);
    allocations.fail_index = allocations.alloc_index;
    allocations.resize_fail_index = allocations.resize_index;
    try std.testing.expectEqual(null, try reader.nextRecord());
    try std.testing.expectEqual(null, reader.diagnostic());
    try std.testing.expect(!allocations.has_induced_failure);
}

test "[property] - [mzML items]: discarding XML preserves parser errors and diagnostic locations" {
    const prefix = "<mzML xmlns='http://psi.hupo.org/ms/mzml'><run><spectrumList>";
    const Case = struct {
        fragment: []const u8,
        limits: mzml.StreamReader.Limits = .{},
        failure: anyerror = error.InvalidXml,
    };
    for ([_]Case{
        .{ .fragment = "<future><part>" },
        .{ .fragment = "<future></other>" },
        .{ .fragment = "<future>&missing;</future>" },
        .{ .fragment = "<future><![CDATA[unfinished" },
        .{ .fragment = "<future><!--unfinished" },
        .{ .fragment = "<future><part label='unfinished" },
        .{ .fragment = "<future><e:part/></future>" },
        .{ .fragment = "<future xmlns:a='urn:a' xmlns:b='urn:a'><part a:x='1' b:x='2'/></future>" },
        .{ .fragment = "<future>\x01</future>" },
        .{ .fragment = "<future><a/><b/><c/></future>", .limits = .{ .nodes = 3 }, .failure = error.LimitExceeded },
        .{ .fragment = "<future>" ** mzml.MAX_DEPTH, .failure = error.LimitExceeded },
        .{ .fragment = "<future a='1' b='2'/>", .limits = .{ .attributes = 1 }, .failure = error.LimitExceeded },
        .{ .fragment = "<future a='" ++ "x" ** 129 ++ "'/>", .limits = .{ .attribute_bytes = 128 }, .failure = error.LimitExceeded },
    }) |case| {
        const source = try std.mem.concat(std.testing.allocator, u8, &.{ prefix, case.fragment });
        defer std.testing.allocator.free(source);
        const utf16 = try std.testing.allocator.alloc(u8, source.len * 2 + 2);
        defer std.testing.allocator.free(utf16);
        for ([_]?std.builtin.Endian{ null, .little, .big }) |endian| {
            const bytes = if (endian) |order| encoded: {
                support.utf16(utf16, source, order);
                break :encoded utf16;
            } else source;
            var expected: ?mzml.Diagnostic = null;
            for ([_]usize{ 1, 7, 31 }) |chunk| {
                for ([_]bool{ true, false }) |retain| {
                    var buffer: [31]u8 = undefined;
                    var input: std.testing.Reader = .init(buffer[0..chunk], &.{.{ .buffer = bytes }});
                    input.artificial_limit = .limited(chunk);
                    var reader = try mzml.StreamReader.init(std.testing.allocator, &input.interface, .{ .limits = case.limits });
                    defer reader.deinit();
                    try std.testing.expectEqual(.list_start, std.meta.activeTag((try reader.nextItem()).?));
                    if (retain) {
                        try std.testing.expectError(case.failure, reader.nextItem());
                    } else try std.testing.expectError(case.failure, reader.nextRecord());
                    const saved = reader.diagnostic().?;
                    try std.testing.expectError(error.FailedState, reader.nextRecord());
                    try std.testing.expectEqualDeep(saved, reader.diagnostic().?);
                    var report = saved;
                    report.operation = .read_item;
                    if (expected) |value| {
                        try std.testing.expectEqualDeep(value, report);
                    } else expected = report;
                }
            }
        }
    }
}

test "[failure] - [mzML items]: bounds each XML item and stops at truncated input" {
    const prefix = "<mzML xmlns='http://psi.hupo.org/ms/mzml'><run><spectrumList count='0'>";
    const suffix = "</spectrumList></run></mzML>";
    const Check = struct {
        fn read(allocator: std.mem.Allocator, source: []const u8, options: mzml.StreamReader.Options) !void {
            var input = std.Io.Reader.fixed(source);
            var reader = try mzml.StreamReader.init(allocator, &input, options);
            defer reader.deinit();
            while (try reader.nextItem()) |_| {}
        }
        fn copyFirst(allocator: std.mem.Allocator) !void {
            var input = std.Io.Reader.fixed(prefix ++ "<future><part/></future>" ++ suffix);
            var reader = try mzml.StreamReader.init(allocator, &input, .{});
            defer reader.deinit();
            _ = try reader.nextItem();
            var copy = try mzml.owned.Item.init(allocator, (try reader.nextItem()).?, .{});
            defer copy.deinit();
            var output: [4096]u8 = undefined;
            var sink: std.Io.Writer = .fixed(&output);
            var writer = try mzml.Writer.init(allocator, &sink, .{});
            defer writer.deinit();
            try writer.writeHeader((try reader.readHeader()).*);
            try writer.beginListWithAttributes(.spectrum_list, 0, &.{});
            try writer.writeItem(copy.value);
            try writer.endList();
            try writer.finish();
        }
    };
    try Check.read(std.testing.allocator, prefix ++ "<future/>" ** 100 ++ suffix, .{ .limits = .{ .record_bytes = 128, .nodes = 3 } });
    try std.testing.expectError(error.LimitExceeded, Check.read(std.testing.allocator, prefix ++ "<future>" ++ "x" ** 129 ++ "</future>" ++ suffix, .{ .limits = .{ .record_bytes = 128 } }));
    try std.testing.expectError(error.LimitExceeded, Check.read(std.testing.allocator, prefix ++ "<future><a/><b/><c/></future>" ++ suffix, .{ .limits = .{ .nodes = 3 } }));
    inline for (.{ "<future><nested>", "<future></other>", "<future>&missing;</future>" }) |fragment| {
        var input = std.Io.Reader.fixed(prefix ++ fragment);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        _ = try reader.nextItem();
        try std.testing.expectError(error.InvalidXml, reader.nextItem());
        try std.testing.expectError(error.FailedState, reader.nextItem());
    }
    for ([_][]const u8{
        prefix ++ "</spectrumList>",
        prefix ++ "</spectrumList></run><future>",
        prefix ++ "</spectrumList></run><future/>",
    }) |source| {
        var input = std.Io.Reader.fixed(source);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        while (reader.nextItem()) |item| {
            try std.testing.expect(item != null);
        } else |err| try std.testing.expectEqual(error.InvalidXml, err);
        try std.testing.expectError(error.FailedState, reader.nextItem());
    }
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.copyFirst, .{});
}

test "[integration] - [mzML extensions]: selected decoding keeps unfamiliar metadata" {
    for ([_]usize{ 1, 7, 31 }) |chunk| {
        try compareDecoded(support.EXTENSIONS, chunk);
        try compareDecodedWithSelection(support.EXTENSIONS, chunk, true);
    }
    try std.testing.checkAllAllocationFailures(std.testing.allocator, readDecodedRecord, .{ support.EXTENSIONS, mzml.DecodedArrays.Options{} });
}

test "[integration] - [mzML children]: keeps misplaced known names out of metadata and decoding" {
    var input = std.Io.Reader.fixed(support.KNOWN_CHILDREN);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    const header = try reader.readHeader();
    try std.testing.expectEqual(@as(usize, 1), header.document.children.len);
    try std.testing.expectEqual(@as(usize, 1), header.groups.len);
    try std.testing.expectEqualStrings("encoding", header.groups[0].id);
    try std.testing.expectEqual(@as(usize, 0), header.run.params.len);
    try std.testing.expectEqual(@as(usize, 0), header.run.children.len);
    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();
    const record = (try reader.nextDecodedRecord(&decoded)).?;
    try std.testing.expectEqualStrings("s0", record.id);
    try std.testing.expectEqual(@as(?i32, 1), try record.msLevel(header.groups));
    try std.testing.expectEqual(@as(usize, 2), record.node.children.len);
    try std.testing.expectEqual(@as(usize, 1), record.scans().len);
    try std.testing.expectEqual(@as(usize, 2), record.binaryArrays().len);
    try std.testing.expectEqual(@as(usize, 2), decoded.len());
    for (0..2) |position| {
        try std.testing.expectEqual(position, decoded.get(position).?.source_position);
        try std.testing.expectEqual(@as(usize, 2), record.binaryArrays()[position].params.len);
        try std.testing.expectEqualSlices(f64, &.{@floatFromInt(position + 1)}, decoded.get(position).?.values.float64);
    }
    const next = (try reader.nextDecodedRecord(&decoded)).?;
    try std.testing.expectEqualStrings("c0", next.id);
    try std.testing.expectEqual(@as(usize, 0), next.node.children.len);
    try std.testing.expectEqual(@as(usize, 0), decoded.len());
    try std.testing.expectEqual(null, try reader.nextDecodedRecord(&decoded));
    try std.testing.expectEqual(@as(usize, 1), header.spectrum_list.?.observed_count);
    try std.testing.expectEqual(@as(usize, 1), header.chromatogram_list.?.observed_count);
    for ([_]usize{ 1, 7, 31 }) |chunk| {
        try compareDecoded(support.KNOWN_CHILDREN, chunk);
        try compareDecodedWithSelection(support.KNOWN_CHILDREN, chunk, true);
    }
    try std.testing.checkAllAllocationFailures(std.testing.allocator, readDecodedRecord, .{ support.KNOWN_CHILDREN, mzml.DecodedArrays.Options{} });
}

test "[integration] - [mzML containers]: retains later occurrences without merging their contents" {
    var input = std.Io.Reader.fixed(support.REPEATED_CONTAINERS);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    const header = try reader.readHeader();
    try std.testing.expectEqual(@as(usize, 2), header.document.children.len);
    try std.testing.expectEqual(@as(usize, 1), header.groups.len);
    try std.testing.expectEqualStrings("encoding", header.groups[0].id);
    try std.testing.expectEqual(@as(usize, 1), header.run.children.len);
    try std.testing.expectEqual(mzml.model.Content.Item{ .children = 1 }, header.document.content.?.items[1]);
    try std.testing.expect(std.mem.indexOf(u8, header.document.content.?.items[2].xml, "zmz-reencoded-0") != null);
    try std.testing.expect(std.mem.indexOf(u8, header.run.content.?.items[2].xml, "second-source") != null);
    var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer decoded.deinit();
    const record = (try reader.nextDecodedRecord(&decoded)).?;
    try std.testing.expectEqual(@as(usize, 1), record.scans().len);
    try std.testing.expectEqual(@as(f64, 1), (try record.scans()[0].scanStartTime(header.groups)).?.value);
    try std.testing.expectEqual(@as(usize, 1), record.precursors().len);
    try std.testing.expectEqualStrings("first", record.precursors()[0].attribute("spectrumRef").?);
    const ions = try record.precursors()[0].selectedIons();
    try std.testing.expectEqual(@as(usize, 1), ions.len);
    try std.testing.expectEqualStrings("first ion", ions[0].params[0].user.name.?);
    try std.testing.expectEqual(@as(usize, 1), record.products().len);
    try std.testing.expectEqual(@as(usize, 2), record.binaryArrays().len);
    try std.testing.expectEqual(@as(usize, 2), decoded.len());
    for (0..2) |i| try std.testing.expectEqualSlices(f64, &.{@floatFromInt(i + 1)}, decoded.get(i).?.values.float64);
    try std.testing.expectEqual(record.binaryArrays()[0], (try record.arrayByRole(header.groups, mzml.model.Terms.MZ_ARRAY)).?);
    try std.testing.expect(std.mem.indexOf(u8, record.node.content.?.items[record.node.content.?.items.len - 1].xml, "AAAAAAAACEA=") != null);
    const chrom = (try reader.nextDecodedRecord(&decoded)).?;
    try std.testing.expectEqual(@as(usize, 1), chrom.precursors().len);
    try std.testing.expectEqual(@as(usize, 1), chrom.products().len);
    try std.testing.expectEqual(@as(usize, 0), chrom.binaryArrays().len);
    try std.testing.expectEqual(@as(usize, 0), decoded.len());
    try std.testing.expectEqual(null, try reader.nextDecodedRecord(&decoded));
    for ([_]usize{ 1, 7, 31 }) |chunk| {
        try compareDecoded(support.REPEATED_CONTAINERS, chunk);
        try compareDecodedWithSelection(support.REPEATED_CONTAINERS, chunk, true);
    }
    try std.testing.checkAllAllocationFailures(std.testing.allocator, readDecodedRecord, .{ support.REPEATED_CONTAINERS, mzml.DecodedArrays.Options{} });
}

test "[failure] - [mzML containers]: bounds extra XML and leaves extra group definitions unexpanded" {
    const prefix = "<mzML xmlns='http://psi.hupo.org/ms/mzml'><run><spectrumList><spectrum id='s'><scanList/>";
    const suffix = "</spectrum></spectrumList></run></mzML>";
    const nodes = prefix ++ "<scanList><scan/><scan/></scanList>" ++ suffix;
    try support.readAll(std.testing.allocator, nodes, .{ .limits = .{ .nodes = 5 } });
    try std.testing.expectError(error.LimitExceeded, support.readAll(std.testing.allocator, nodes, .{ .limits = .{ .nodes = 4 } }));
    try std.testing.expectError(error.LimitExceeded, support.readAll(std.testing.allocator, prefix ++ "<scanList>" ++ "x" ** 2048 ++ "</scanList>" ++ suffix, .{ .limits = .{ .record_bytes = 2048 } }));
    inline for (.{ "<scanList></other>", "<scanList><scan>", "<scanList>&missing;</scanList>" }) |body| {
        var input = std.Io.Reader.fixed(prefix ++ body ++ suffix);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        try std.testing.expectError(error.InvalidXml, reader.nextRecord());
        try std.testing.expectError(error.FailedState, reader.nextRecord());
    }
    const source = try std.mem.replaceOwned(u8, std.testing.allocator, support.REPEATED_CONTAINERS, "ref=\"encoding\"", "ref=\"zmz-reencoded-0\"");
    defer std.testing.allocator.free(source);
    try support.readAll(std.testing.allocator, source, .{});
    try std.testing.expectError(error.MissingGroup, readDecoded(std.testing.allocator, source, .{}));
}

test "[failure] - [mzML extensions]: bounds retained XML and stops on malformed subtrees" {
    for ([_]mzml.StreamReader.Options{
        .{ .limits = .{ .header_bytes = 128 } },
        .{ .limits = .{ .record_bytes = 128 } },
        .{ .limits = .{ .nodes = 3 } },
        .{ .limits = .{ .attributes = 2 } },
    }) |options| try std.testing.expectError(error.LimitExceeded, support.readAll(std.testing.allocator, support.EXTENSIONS, options));
    const prefix = support.HEADER ++ "<spectrumList count='1'><spectrum id='x' index='0' defaultArrayLength='0'>";
    const minimal = "<mzML xmlns='http://psi.hupo.org/ms/mzml'><run><spectrumList count='1'><spectrum id='x' index='0' defaultArrayLength='0'>";
    const suffix = "</spectrum></spectrumList></run></mzML>";
    inline for (.{ "future", "software" }) |name| {
        const opening = "<" ++ name ++ ">";
        const closing = "</" ++ name ++ ">";
        const nodes = minimal ++ opening ++ "<a/><b/>" ++ closing ++ suffix;
        try support.readAll(std.testing.allocator, nodes, .{ .limits = .{ .nodes = 4 } });
        try std.testing.expectError(error.LimitExceeded, support.readAll(std.testing.allocator, nodes, .{ .limits = .{ .nodes = 3 } }));
        try std.testing.expectError(error.LimitExceeded, support.readAll(std.testing.allocator, minimal ++ opening ++ "x" ** 4096 ++ closing ++ suffix, .{ .limits = .{ .record_bytes = 2048 } }));
        inline for (.{ opening ++ "<nested>", opening ++ "</other>", opening ++ "&missing;" ++ closing }) |fragment| {
            var input = std.Io.Reader.fixed(prefix ++ fragment);
            var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
            defer reader.deinit();
            try std.testing.expectError(error.InvalidXml, reader.nextRecord());
            try std.testing.expectError(error.FailedState, reader.nextRecord());
        }
    }
}

test "[integration] - [mzML 1.0 reading]: streams exact values and selections across refills" {
    for ([_]usize{ 1, 7, 31 }) |chunk| {
        try compareDecoded(support.HISTORICAL, chunk);
        try compareDecodedWithSelection(support.HISTORICAL, chunk, true);
    }
    var input = std.Io.Reader.fixed(support.HISTORICAL);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer output.deinit();
    const first = (try reader.nextDecodedRecord(&output)).?;
    try std.testing.expectEqualSlices(f64, &.{ 1, 2 }, output.get(0).?.values.float64);
    try std.testing.expectEqualSlices(f64, &.{ 3, 4 }, output.get(1).?.values.float64);
    const start = std.mem.indexOf(u8, support.HISTORICAL, "<spectrum id=\"S19\"").?;
    try std.testing.expectEqual(@as(u64, start), first.node.start_offset);
    _ = (try reader.nextDecodedRecord(&output)).?;
    try std.testing.expectEqual(@as(usize, 0), output.len());
    _ = (try reader.nextDecodedRecord(&output)).?;
    try std.testing.expectEqualSlices(f64, &.{ 1, 2 }, output.get(0).?.values.float64);
    try std.testing.expectEqual(null, try reader.nextDecodedRecord(&output));
    try std.testing.checkAllAllocationFailures(std.testing.allocator, support.readAll, .{ support.HISTORICAL, mzml.StreamReader.Options{} });
}

test "[failure] - [mzML 1.0 reading]: stops at truncated historical metadata or payload" {
    for ([_][]const u8{ "<softwareParam", "<sourceFileRef ref=", "<spectrumDescription>", "<acquisition number=", "<binary>" }) |marker| {
        const end = std.mem.indexOf(u8, support.HISTORICAL, marker).? + marker.len;
        var input = std.Io.Reader.fixed(support.HISTORICAL[0..end]);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
        defer output.deinit();
        while (reader.nextDecodedRecord(&output)) |record| {
            try std.testing.expect(record != null);
        } else |err| {
            try std.testing.expectEqual(error.InvalidXml, err);
            try std.testing.expectEqual(@as(usize, 0), output.len());
            try std.testing.expectError(error.FailedState, reader.nextRecord());
            continue;
        }
        return error.TestUnexpectedResult;
    }
}

test "[integration] - [mzML parameters]: preserves source order and absent fields" {
    const params = "<userParam value=''/><cvParam accession='X:first'/>" ++
        "<referenceableParamGroupRef ref='encoding'/><cvParam/><userParam name='' unitName=''/>" ++
        "<referenceableParamGroupRef/>";
    const expected = [_]mzml.cv.Entry{
        .{ .user = .{ .value = "" } },
        .{ .cv = .{ .accession = .{ .raw = "X:first" } } },
        .{ .group_ref = .{ .ref = "encoding", .position = 0 } },
        .{ .cv = .{} },
        .{ .user = .{ .name = "", .unit = .{ .name = "" } } },
        .{ .group_ref = .{ .ref = null } },
    };
    const source = support.HEADER ++ params ++ "<spectrumList count='1' defaultDataProcessingRef='dp'>" ++
        "<spectrum id='x' index='0' defaultArrayLength='1'>" ++ params ++ support.ARRAYS ++
        "</spectrum></spectrumList></run></mzML>";
    var input = std.Io.Reader.fixed(source);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    const header = try reader.readHeader();
    // References read before the group list have no recorded group position.
    var header_expected = expected;
    header_expected[2].group_ref.position = null;
    try std.testing.expectEqualDeep(&header_expected, header.run.params);
    const record = (try reader.nextRecord()).?;
    try std.testing.expectEqualDeep(&expected, record.node.params);
    try std.testing.expectEqual(null, try reader.nextRecord());
    try compareDecoded(source, 1);
    var index = try mzml.IndexedReader.build(std.testing.allocator, .{ .bytes = source }, .{ .policy = .rebuild });
    defer index.deinit();
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer output.deinit();
    var fetched = (try index.atDecoded(std.testing.allocator, .spectrum, 0, &output)).?;
    defer fetched.deinit();
    try std.testing.expectEqualDeep(&header_expected, index.header().run.params);
    try std.testing.expectEqualDeep(&expected, fetched.value.node.params);
    try std.testing.expectEqual(@as(usize, 2), output.len());
    for (0..output.len()) |i| try std.testing.expectEqualSlices(f64, &.{1}, output.get(i).?.values.float64);
}

test "[property] - [mzML parameters]: read the same, with the same failure, at every input buffer size" {
    const Case = struct { params: []const u8, root: []const u8 = "", limits: mzml.StreamReader.Limits = .{} };
    const full = "<cvParam cvRef='MS' accession='MS:1' name='a' value='1' unitCvRef='UO' unitAccession='UO:1' unitName='u'/>";
    for ([_]Case{
        .{ .params = full ++ "<userParam name='n' value='v' type='xsd:int' unitCvRef='UO' unitAccession='UO:1' unitName='u'/>" },
        .{ .params = "<cvParam unitName=\"u\" value='' name='it\"s' accession='MS:1' />\r\n  <referenceableParamGroupRef ref='g' />\n<cvParam/>" },
        .{ .params = full ++ "<cvParam accession='MS:2' type='x'/>" ++ full },
        .{ .params = full ++ "<userParam name='n' ref='g' other='1'/>" ++ full },
        .{ .params = full ++ "<cvParam name='a&lt;b&#x41;' value='\xc2\xb5'/><userParam name='two\nlines'/>" ++ full },
        .{ .params = full ++ "<cvParam name='a'></cvParam><userParam name='b'>text<x/></userParam>" ++ full },
        .{ .params = full ++ "<!-- between --><cvParams name='a'/><cvParam name = 'a'/>" ++ full },
        .{ .params = full ++ "<cvParam xmlns:x='urn:x' x:name='a'/>" ++ full },
        .{ .params = full ++ "<other xmlns='urn:x'><cvParam name='a'/></other>" ++ full },
        .{ .params = full ++ "<m:cvParam name='a'/>" ++ full, .root = "xmlns:m='http://psi.hupo.org/ms/mzml'" },
        .{ .params = full, .root = "xmlns:x='urn:x'" },
        .{ .params = full, .root = "xmlns:xsi='http://www.w3.org/2001/XMLSchema-instance' xsi:schemaLocation='a b'" },
        .{ .params = full ++ "<cvParam name='a' name='b'/>" },
        .{ .params = full ++ "<cvParam name='a'value='b'/>" },
        .{ .params = full ++ "<cvParam name='a<b'/>" },
        .{ .params = full ++ "<cvParam name='\x01'/>" },
        .{ .params = full ++ "<cvParam name='a'" },
        .{ .params = full ++ "<x:cvParam name='a'/>" },
        .{ .params = full ++ full, .limits = .{ .attributes = 6 } },
        .{ .params = "<cvParam name='" ++ "x" ** 60 ++ "'/>", .limits = .{ .attribute_bytes = 70 } },
        .{ .params = "<cvParam name='" ++ "x" ** 60 ++ "'/>", .limits = .{ .attribute_bytes = 71 } },
        .{ .params = full ++ full, .limits = .{ .list_entries = 1 } },
        .{ .params = full ++ full, .limits = .{ .list_entries = 2 } },
        .{ .params = full ++ full, .limits = .{ .record_bytes = 700 } },
    }) |case| {
        const source = try std.mem.concat(std.testing.allocator, u8, &.{
            "<mzML xmlns='http://psi.hupo.org/ms/mzml' ",                                      case.root,
            "><referenceableParamGroupList count='1'><referenceableParamGroup id='g'>",        case.params,
            "</referenceableParamGroup></referenceableParamGroupList><run id='r'>",            case.params,
            "<spectrumList count='1'><spectrum id='s' index='0' defaultArrayLength='0'>",      case.params,
            "<scanList count='1'><scan>",                                                      case.params,
            "</scan></scanList><precursorList count='1'><precursor><activation/></precursor>", case.params,
            "</precursorList></spectrum></spectrumList></run></mzML>",
        });
        defer std.testing.allocator.free(source);
        const buffer = try std.testing.allocator.alloc(u8, source.len);
        defer std.testing.allocator.free(buffer);
        // Double quotes, as writers use, are read in place where the tag is whole in the buffer.
        for ("'\"") |quote| {
            std.mem.replaceScalar(u8, source, '\'', quote);
            var whole = std.Io.Reader.fixed(source);
            var expected = try mzml.StreamReader.init(std.testing.allocator, &whole, .{ .limits = case.limits });
            defer expected.deinit();
            const header: ?mzml.model.Header = if (expected.readHeader()) |value| value.* else |_| null;
            const record: ?mzml.model.Record = if (expected.nextRecord()) |value| value.? else |_| null;
            for ([_]usize{ 1, 15, 32, 33, 64, 150, 400 }) |size| {
                var input: std.testing.Reader = .init(buffer[0..size], &.{.{ .buffer = source }});
                input.artificial_limit = .limited(size);
                var reader = try mzml.StreamReader.init(std.testing.allocator, &input.interface, .{ .limits = case.limits });
                defer reader.deinit();
                if (reader.readHeader()) |value| try std.testing.expectEqualDeep(header.?, value.*) else |_| try std.testing.expect(header == null);
                if (reader.nextRecord()) |value| try std.testing.expectEqualDeep(record.?, value.?) else |_| try std.testing.expect(record == null);
                try std.testing.expectEqualDeep(expected.diagnostic(), reader.diagnostic());
            }
        }
    }
}

test "[integration] - [mzML parameters]: an attribute of another kind of parameter is kept as the parameter's own XML" {
    var source = ("<mzML xmlns='http://psi.hupo.org/ms/mzml'><run id='r'><spectrumList count='1'><spectrum id='s'>" ++
        "<cvParam cvRef='MS' accession='MS:1' name='n' value='v' type='t' ref='r'/>" ++
        "<userParam name='n' value='v' type='t' cvRef='MS' accession='MS:1' ref='r'/>" ++
        "<referenceableParamGroupRef ref='r' name='n' value='v' type='t' unitName='u'/>" ++
        "</spectrum></spectrumList></run></mzML>").*;
    for ("'\"") |quote| {
        std.mem.replaceScalar(u8, &source, '\'', quote);
        var input = std.Io.Reader.fixed(&source);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        const params = (try reader.nextRecord()).?.node.params;
        const kept = [_][]const []const u8{ &.{ "type", "ref" }, &.{ "cvRef", "accession", "ref" }, &.{ "name", "value", "type", "unitName" } };
        const extras = [_]*const mzml.cv.ParameterXml{ params[0].cv.xml.?, params[1].user.xml.?, params[2].group_ref.xml.? };
        for (kept, extras) |names, extra| {
            // The declaration of the default namespace comes first.
            try std.testing.expectEqual(names.len + 1, extra.attributes.len);
            for (names, extra.attributes[1..]) |name, attribute| try std.testing.expectEqualStrings(name, attribute.name);
        }
        try std.testing.expectEqualStrings("t", params[1].user.value_type.?);
        try std.testing.expectEqualStrings("r", params[2].group_ref.ref.?);
    }
}

test "[integration] - [mzML parameters]: preserves parent parameters between child elements" {
    const source = support.HEADER ++ "<spectrumList count='1'><spectrum id='s' index='0' defaultArrayLength='1'>" ++
        "<userParam name='first'/><scanList><scan><userParam name='scan-first'/><scanWindowList/>" ++
        "<userParam name='scan-last'/></scan></scanList><cvParam accession='MS:1000511' value='2'/>" ++
        "<precursorList><precursor><selectedIonList><selectedIon><userParam name='ion'/></selectedIon></selectedIonList></precursor></precursorList>" ++
        "<referenceableParamGroupRef ref='encoding'/>" ++ support.ARRAYS ++ "<userParam name='last'/>" ++
        "</spectrum></spectrumList></run></mzML>";
    var input = std.Io.Reader.fixed(source);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    const record = (try reader.nextRecord()).?;
    try std.testing.expectEqualDeep(&[_]mzml.cv.Entry{
        .{ .user = .{ .name = "first" } },
        .{ .cv = .{ .accession = .{ .raw = "MS:1000511" }, .value = "2" } },
        .{ .group_ref = .{ .ref = "encoding", .position = 0 } },
        .{ .user = .{ .name = "last" } },
    }, record.node.params);
    try std.testing.expectEqual(@as(?i32, 2), try record.msLevel((try reader.readHeader()).groups));
    try std.testing.expectEqualDeep(&[_]mzml.cv.Entry{
        .{ .user = .{ .name = "scan-first" } }, .{ .user = .{ .name = "scan-last" } },
    }, record.scans()[0].params);
    try std.testing.expectEqualStrings("ion", (try record.precursors()[0].selectedIons())[0].params[0].user.name.?);
    try std.testing.expectEqual(@as(usize, 3), record.node.children.len);
    try compareDecoded(source, 1);
    var index = try mzml.IndexedReader.build(std.testing.allocator, .{ .bytes = source }, .{ .policy = .rebuild });
    defer index.deinit();
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer output.deinit();
    var fetched = (try index.atDecoded(std.testing.allocator, .spectrum, 0, &output)).?;
    defer fetched.deinit();
    try expectSelectedNode(record.node, fetched.value.node);
    try std.testing.expectEqual(@as(usize, 2), output.len());
    for (0..output.len()) |i| try std.testing.expectEqualSlices(f64, &.{1}, output.get(i).?.values.float64);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, readDecodedRecord, .{ source, mzml.DecodedArrays.Options{} });
    try support.readAll(std.testing.allocator, source, .{ .limits = .{ .list_entries = 4 } });
    try std.testing.expectError(error.LimitExceeded, support.readAll(std.testing.allocator, source, .{ .limits = .{ .list_entries = 3 } }));
    try std.testing.expectError(error.LimitExceeded, mzml.IndexedReader.build(std.testing.allocator, .{ .bytes = source }, .{ .policy = .rebuild, .reader = .{ .limits = .{ .list_entries = 3 } } }));
}

test "[integration] - [mzML parameters]: retains late array declarations without streaming guessed values" {
    const source = support.HEADER ++ "<spectrumList count='1'><spectrum id='s' index='0' defaultArrayLength='1'>" ++
        "<binaryDataArrayList><binaryDataArray><referenceableParamGroupRef ref='encoding'/>" ++
        "<binary>AAAAAAAA8D8=</binary><cvParam accession='X:role' value='late'/></binaryDataArray>" ++
        "</binaryDataArrayList></spectrum></spectrumList></run></mzML>";
    var input = std.Io.Reader.fixed(source);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    const record = (try reader.nextRecord()).?;
    const array = record.binaryArrays()[0];
    try std.testing.expectEqualStrings("late", (try array.parameter((try reader.readHeader()).groups, .{ .raw = "X:role" })).?.value.?);
    var values: [1]f64 = undefined;
    var scratch: [8]u8 = undefined;
    _ = try mzml.model.decodeArray(f64, &values, array, 1, (try reader.readHeader()).groups, .{ .wire = &scratch, .transformed = &.{} });
    try std.testing.expectEqual(@as(f64, 1), values[0]);
    try compareDecoded(source, 1);
    var index = try mzml.IndexedReader.build(std.testing.allocator, .{ .bytes = source }, .{ .policy = .rebuild });
    defer index.deinit();
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer output.deinit();
    var decoded = (try index.atDecoded(std.testing.allocator, .spectrum, 0, &output)).?;
    defer decoded.deinit();
    try expectSelectedNode(record.node, decoded.value.node);
    try std.testing.expectEqual(@as(usize, 1), output.len());
    try std.testing.expectEqualSlices(f64, &.{1}, output.get(0).?.values.float64);
    var fetched = (try index.at(std.testing.allocator, .spectrum, 0)).?;
    defer fetched.deinit();
    try std.testing.expectEqualDeep(record, fetched.value);
    inline for (.{
        .{ "MS:1000521", error.ConflictingPrimitive },
        .{ "MS:1000574", error.ConflictingCompression },
    }) |case| {
        const conflicting = try std.mem.replaceOwned(u8, std.testing.allocator, source, "X:role", case[0]);
        defer std.testing.allocator.free(conflicting);
        try support.readAll(std.testing.allocator, conflicting, .{});
        try std.testing.expectError(case[1], readDecoded(std.testing.allocator, conflicting, .{}));
        var conflicting_input = std.Io.Reader.fixed(conflicting);
        var conflicting_reader = try mzml.StreamReader.init(std.testing.allocator, &conflicting_input, .{});
        defer conflicting_reader.deinit();
        try std.testing.expectError(case[1], conflicting_reader.nextDecodedRecord(&output));
        const report = conflicting_reader.diagnostic().?;
        try std.testing.expectEqual(.binary_data_array, report.element.?);
        try std.testing.expectEqual(@as(usize, 0), report.array_position.?);
    }
}

test "[integration] - [mzML parameters]: checks every run of late declarations against the decoded bytes" {
    const runs = "<cvParam accession='MS:1000523'/><x xmlns='urn:x'/>" ** 3;
    const source = support.HEADER ++ "<spectrumList count='1'><spectrum id='s' index='0' defaultArrayLength='1'>" ++
        "<binaryDataArrayList><binaryDataArray><referenceableParamGroupRef ref='encoding'/>" ++
        "<binary>AAAAAAAA8D8=</binary>" ++ runs ++ "<cvParam accession='X:end'/></binaryDataArray>" ++
        "</binaryDataArrayList></spectrum></spectrumList></run></mzML>";
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer output.deinit();
    var input = std.Io.Reader.fixed(source);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    _ = (try reader.nextDecodedRecord(&output)).?;
    try std.testing.expectEqualSlices(f64, &.{1}, output.get(0).?.values.float64);
    // A conflict in the third run is found as when every run is classified again.
    const conflicting = try std.mem.replaceOwned(u8, std.testing.allocator, source, "<cvParam accession='X:end'/>", "<cvParam accession='MS:1000574'/>");
    defer std.testing.allocator.free(conflicting);
    var conflicting_input = std.Io.Reader.fixed(conflicting);
    var conflicting_reader = try mzml.StreamReader.init(std.testing.allocator, &conflicting_input, .{});
    defer conflicting_reader.deinit();
    try std.testing.expectError(error.ConflictingCompression, conflicting_reader.nextDecodedRecord(&output));
    try std.testing.expectEqual(.binary_data_array, conflicting_reader.diagnostic().?.element.?);
}

test "[integration] - [mzML arrays]: retains repeated encoding terms across numeric reads" {
    const declarations = "<cvParam accession='MS:1000523' name='source primitive label' extra='keep'/>" ++
        "<cvParam accession='MS:1000576' name='source codec label'><note xmlns='urn:producer'>keep</note></cvParam>";
    const reference = "<referenceableParamGroupRef ref='encoding'/>";
    inline for (.{
        .{ reference, declarations ++ declarations },
        .{ reference, reference ++ declarations },
        .{ reference, declarations ++ reference },
        .{ reference, reference ++ reference },
        .{ "</referenceableParamGroup>", declarations ++ "</referenceableParamGroup>" },
        .{ "</binary>", "</binary>" ++ declarations },
    }) |case| {
        const source = try std.mem.replaceOwned(u8, std.testing.allocator, support.DOCUMENT, case[0], case[1]);
        defer std.testing.allocator.free(source);
        try compareDecoded(source, 1);
        try compareDecodedWithSelection(source, 7, true);
        var input = std.Io.Reader.fixed(source);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        const header = try reader.readHeader();
        var index = try mzml.IndexedReader.build(std.testing.allocator, .{ .bytes = source }, .{ .policy = .rebuild });
        defer index.deinit();
        var decoded = mzml.DecodedArrays.init(std.testing.allocator, .{});
        defer decoded.deinit();
        while (try reader.nextRecord()) |record| {
            for (record.binaryArrays()) |array| {
                var value: [1]f64 = undefined;
                _ = try mzml.model.decodeArray(f64, &value, array, 1, header.groups, .{ .wire = &.{}, .transformed = &.{} });
                try std.testing.expectEqualSlices(f64, &.{1}, &value);
            }
            var fetched = (try index.byIdDecoded(std.testing.allocator, record.id, &decoded)).?;
            defer fetched.deinit();
            try expectSelectedNode(record.node, fetched.value.node);
            try std.testing.expectEqual(@as(usize, 2), decoded.len());
            for (0..decoded.len()) |i| try std.testing.expectEqualSlices(f64, &.{1}, decoded.get(i).?.values.float64);
        }
    }
}

test "[integration] - [mzML parameters]: defers group and encoding errors until requested" {
    const cases = .{
        .{ "<referenceableParamGroup id='encoding'>", "<referenceableParamGroup id='encoding'><referenceableParamGroupRef ref='other'/>", error.NestedGroup },
        .{ "<referenceableParamGroupRef ref='encoding'/>", "<referenceableParamGroupRef/>", error.MissingGroup },
        .{ "accession='MS:1000523'", "", error.MissingPrimitive },
    };
    inline for (cases) |case| {
        const source = try std.mem.replaceOwned(u8, std.testing.allocator, support.DOCUMENT, case[0], case[1]);
        defer std.testing.allocator.free(source);
        try support.readAll(std.testing.allocator, source, .{});
        try std.testing.expectError(case[2], readDecoded(std.testing.allocator, source, .{}));
        var index = try mzml.IndexedReader.build(std.testing.allocator, .{ .bytes = source }, .{ .policy = .rebuild });
        defer index.deinit();
        var ordinary = (try index.at(std.testing.allocator, .spectrum, 0)).?;
        defer ordinary.deinit();
        var arrays = ordinary.value.arrays(index.header().groups);
        try std.testing.expectError(case[2], arrays.next());
        var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
        defer output.deinit();
        try std.testing.expectError(case[2], index.atDecoded(std.testing.allocator, .spectrum, 0, &output));
        try std.testing.expectEqual(@as(usize, 0), output.len());
    }
}

test "[integration] - [mzML decoded reading]: preserves metadata and values across fragments and codecs" {
    for ([_]usize{ 1, 7, 31 }) |chunk| try compareDecoded(support.DOCUMENT, chunk);
    var utf16: [support.DOCUMENT.len * 2 + 2]u8 = undefined;
    inline for (.{ std.builtin.Endian.little, .big }) |endian| {
        support.utf16(&utf16, support.DOCUMENT, endian);
        try compareDecoded(&utf16, 7);
    }
    var buffer: [32768]u8 = undefined;
    var sink = std.Io.Writer.fixed(&buffer);
    try support.constructFixture(std.testing.allocator, &sink, true, std.meta.tags(mzml.arrays.Pipeline));
    try compareDecoded(sink.buffered(), 7);
    for ([_][]const u8{ "", " \t\r\n" }) |text| {
        const source = try decodedDocument(std.testing.allocator, text, 0, 0, "MS:1000574");
        defer std.testing.allocator.free(source);
        try compareDecoded(source, 1);
        try compareDecodedWithSelection(source, 1, true);
    }
}

test "[integration] - [mzML array selection]: preserves source positions, metadata, and codec values" {
    for ([_]usize{ 1, 7, 31 }) |chunk| try compareDecodedWithSelection(support.DOCUMENT, chunk, true);
    const source = @embedFile("data/writer_plain.mzML");
    try compareDecodedWithSelection(source, 7, true);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, readSelectedDecoded, .{source});
}

test "[integration] - [mzML array selection]: selects MS1 from record parameters available before the array list" {
    const RecordSelection = struct {
        records: usize = 0,
        arrays: usize = 0,
        saw_late: bool = false,

        fn record(data: ?*anyopaque, view: mzml.StreamReader.Selection) mzml.model.MetadataError!mzml.StreamReader.Payload {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            self.records += 1;
            if (view.node.kind != .spectrum) return .skip;
            self.saw_late = self.saw_late or try view.node.parameter(view.groups, .{ .raw = "X:late" }) != null;
            return if (try view.node.integer(i32, view.groups, mzml.model.Terms.MS_LEVEL) == 1) .retain else .skip;
        }

        fn array(data: ?*anyopaque, view: mzml.StreamReader.Selection) mzml.model.MetadataError!mzml.StreamReader.Payload {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            self.arrays += 1;
            return if (view.position == 1) .retain else .skip;
        }
    };
    const header = try std.mem.replaceOwned(u8, std.testing.allocator, support.HEADER, "</referenceableParamGroup>", "<cvParam accession='MS:1000511' value='1'/></referenceableParamGroup>");
    defer std.testing.allocator.free(header);
    const source = try std.mem.concat(std.testing.allocator, u8, &.{
        header,
        "<spectrumList count='4' defaultDataProcessingRef='dp'>" ++
            "<spectrum id='ms1' index='0' defaultArrayLength='1'><scanList count='0'/>" ++
            "<referenceableParamGroupRef ref='encoding'/>" ++ support.ARRAYS ++ "<cvParam accession='X:late'/></spectrum>" ++
            "<spectrum id='ms2' index='1' defaultArrayLength='1'><cvParam accession='MS:1000511' value='2'/>" ++
            "<binaryDataArrayList count='1'><binaryDataArray encodedLength='1'><binary>!</binary></binaryDataArray></binaryDataArrayList></spectrum>" ++
            "<spectrum id='empty-list' index='2' defaultArrayLength='0'><cvParam accession='MS:1000511' value='1'/><binaryDataArrayList count='0'/></spectrum>" ++
            "<spectrum id='no-list' index='3' defaultArrayLength='0'/></spectrumList>" ++
            "<chromatogramList count='1' defaultDataProcessingRef='dp'><chromatogram id='tic' index='0' defaultArrayLength='1'>" ++
            support.ARRAYS ++ "</chromatogram></chromatogramList></run></mzML>",
    });
    defer std.testing.allocator.free(source);
    for ([_]bool{ false, true }) |numeric| {
        var selection: RecordSelection = .{};
        var input = std.Io.Reader.fixed(source);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{
            .payload = if (numeric) .skip else .retain,
            .array_selector = .{ .user_data = &selection, .select = RecordSelection.array, .select_record = RecordSelection.record },
        });
        defer reader.deinit();
        const groups = (try reader.readHeader()).groups;
        var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
        defer output.deinit();
        var count: usize = 0;
        while (if (numeric) try reader.nextDecodedRecord(&output) else try reader.nextRecord()) |record| {
            defer count += 1;
            if (count == 0) {
                try std.testing.expect((try record.node.parameter(groups, .{ .raw = "X:late" })) != null);
                if (numeric) {
                    try std.testing.expectEqual(@as(usize, 1), output.len());
                    try std.testing.expectEqual(@as(usize, 1), output.get(0).?.source_position);
                    try std.testing.expectEqualSlices(f64, &.{1}, output.get(0).?.values.float64);
                }
            } else try std.testing.expectEqual(@as(usize, 0), output.len());
            for (record.binaryArrays(), 0..) |array, position|
                try std.testing.expectEqual(!numeric and count == 0 and position == 1, array.child(.binary).?.text != null);
        }
        try std.testing.expectEqual(@as(usize, 5), count);
        try std.testing.expectEqual(@as(usize, 4), selection.records);
        try std.testing.expectEqual(@as(usize, 2), selection.arrays);
        try std.testing.expect(!selection.saw_late);
    }
}

// Records the precursor m/z each record selection sees, the isolation window target or else the
// first selected ion's m/z, and keeps the arrays of records at 500 or with no precursor.
const PrecursorSelection = struct {
    seen: [4]?f64 = @splat(null),
    calls: usize = 0,

    fn record(data: ?*anyopaque, view: mzml.StreamReader.Selection) mzml.model.MetadataError!mzml.StreamReader.Payload {
        const self: *@This() = @ptrCast(@alignCast(data.?));
        const value = precursorMz(view) catch null;
        self.seen[self.calls] = value;
        self.calls += 1;
        return if (value == null or value.? == 500) .retain else .skip;
    }

    fn array(_: ?*anyopaque, _: mzml.StreamReader.Selection) mzml.model.MetadataError!mzml.StreamReader.Payload {
        return .retain;
    }

    // mzML 1.0 nests precursorList in spectrumDescription; mzML 1.1 has it in the spectrum.
    fn precursorMz(view: mzml.StreamReader.Selection) !?f64 {
        const description = view.node.child(.spectrum_description) orelse view.node;
        const list = description.child(.precursor_list) orelse return null;
        const precursor = list.child(.precursor) orelse return null;
        if (precursor.child(.isolation_window)) |window|
            if ((try window.isolationWindowValues(view.groups)).target) |target| return target.value;
        const ion = (precursor.child(.selected_ion_list) orelse return null).child(.selected_ion) orelse return null;
        return if ((try ion.selectedIonValues(view.groups)).mz) |mz| mz.value else null;
    }
};

// A document of MS2 spectra with these isolation targets; the precursors come before the array
// list unless `arrays_first`.
fn precursorDocument(allocator: std.mem.Allocator, targets: []const []const u8, arrays_first: bool) ![]u8 {
    var document: std.Io.Writer.Allocating = .init(allocator);
    errdefer document.deinit();
    try document.writer.print("{s}<spectrumList count='{d}' defaultDataProcessingRef='dp'>", .{ support.HEADER, targets.len });
    for (targets, 0..) |target, i| {
        try document.writer.print("<spectrum id='s{d}' index='{d}' defaultArrayLength='1'><cvParam cvRef='MS' accession='MS:1000511' name='ms level' value='2'/>", .{ i, i });
        if (arrays_first) try document.writer.writeAll(support.ARRAYS);
        try document.writer.print("<precursorList count='1'><precursor><isolationWindow><cvParam cvRef='MS' accession='MS:1000827' name='isolation window target m/z' value='{s}'/></isolationWindow><activation/></precursor></precursorList>", .{target});
        if (!arrays_first) try document.writer.writeAll(support.ARRAYS);
        try document.writer.writeAll("</spectrum>");
    }
    try document.writer.writeAll("</spectrumList></run></mzML>");
    return document.toOwnedSlice();
}

// Reads every record with the selector, by record, decoded record, or item, and returns what
// the selector saw and, per record, whether its arrays were kept.
fn readWithPrecursorSelection(source: []const u8, method: enum { record, decoded, item }, kept: []bool) !PrecursorSelection {
    var selection: PrecursorSelection = .{};
    var input = std.Io.Reader.fixed(source);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{
        .array_selector = .{ .user_data = &selection, .select = PrecursorSelection.array, .select_record = PrecursorSelection.record },
    });
    defer reader.deinit();
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer output.deinit();
    var count: usize = 0;
    while (true) : (count += 1) {
        const record = switch (method) {
            .record => try reader.nextRecord(),
            .decoded => try reader.nextDecodedRecord(&output),
            .item => while (try reader.nextItem()) |item| {
                if (item == .record) break item.record;
            } else null,
        } orelse break;
        const arrays = record.binaryArrays();
        kept[count] = if (method == .decoded) output.len() != 0 else arrays.len > 1 and arrays[1].child(.binary).?.text != null;
    }
    return selection;
}

test "[integration] - [mzML record selection]: passes the precursors read before binaryDataArrayList" {
    const source = try precursorDocument(std.testing.allocator, &.{ "500", "600", "500" }, false);
    defer std.testing.allocator.free(source);
    inline for (.{ .record, .decoded, .item }) |method| {
        var kept: [3]bool = undefined;
        const selection = try readWithPrecursorSelection(source, method, &kept);
        try std.testing.expectEqual(@as(usize, 3), selection.calls);
        try std.testing.expectEqualSlices(?f64, &.{ 500, 600, 500 }, selection.seen[0..3]);
        try std.testing.expectEqualSlices(bool, &.{ true, false, true }, &kept);
    }
}

test "[edge] - [mzML record selection]: gives no precursor when binaryDataArrayList comes first" {
    const source = try precursorDocument(std.testing.allocator, &.{ "600", "600" }, true);
    defer std.testing.allocator.free(source);
    var kept: [2]bool = undefined;
    const selection = try readWithPrecursorSelection(source, .decoded, &kept);
    try std.testing.expectEqualSlices(?f64, &.{ null, null }, selection.seen[0..2]);
    try std.testing.expectEqualSlices(bool, &.{ true, true }, &kept);
}

test "[integration] - [mzML record selection]: reads the mzML 1.0 precursor through spectrumDescription" {
    var selection: PrecursorSelection = .{};
    var input = std.Io.Reader.fixed(support.HISTORICAL);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{
        .array_selector = .{ .user_data = &selection, .select = PrecursorSelection.array, .select_record = PrecursorSelection.record },
    });
    defer reader.deinit();
    while (try reader.nextRecord()) |_| {}
    // S19 has no precursor; S20's selected ion is in its spectrumDescription.
    try std.testing.expect(selection.calls >= 2);
    try std.testing.expectEqual(@as(?f64, null), selection.seen[0]);
    try std.testing.expectEqual(@as(?f64, 445.34), selection.seen[1]);
}

test "[edge] - [mzML record selection]: skips the callback for a record without binaryDataArrayList" {
    const source = try std.mem.concat(std.testing.allocator, u8, &.{
        support.HEADER,
        "<spectrumList count='2' defaultDataProcessingRef='dp'><spectrum id='none' index='0' defaultArrayLength='0'/>",
        "<spectrum id='one' index='1' defaultArrayLength='1'>" ++ support.ARRAYS ++ "</spectrum></spectrumList></run></mzML>",
    });
    defer std.testing.allocator.free(source);
    var kept: [2]bool = undefined;
    const selection = try readWithPrecursorSelection(source, .record, &kept);
    try std.testing.expectEqual(@as(usize, 1), selection.calls);
}

test "[failure] - [mzML array selection]: fails the read with a diagnostic when a callback fails" {
    const Level = struct {
        fn record(_: ?*anyopaque, view: mzml.StreamReader.Selection) mzml.model.MetadataError!mzml.StreamReader.Payload {
            return if (try view.node.integer(i32, view.groups, mzml.model.Terms.MS_LEVEL) == 1) .retain else .skip;
        }
    };
    const level = "<cvParam cvRef='MS' accession='MS:1000511' name='ms level' value='1'/>";
    const source = try std.mem.replaceOwned(u8, std.testing.allocator, support.DOCUMENT, "defaultArrayLength='1'><scanList", "defaultArrayLength='1'>" ++ level ++ level ++ "<scanList");
    defer std.testing.allocator.free(source);
    for ([_]bool{ false, true }) |numeric| {
        var input = std.Io.Reader.fixed(source);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{
            .array_selector = .{ .select = selectSecond, .select_record = Level.record },
        });
        defer reader.deinit();
        var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
        defer output.deinit();
        try std.testing.expectError(error.RepeatedParameter, if (numeric) reader.nextDecodedRecord(&output) else reader.nextRecord());
        try std.testing.expectEqual(.invalid_value, reader.diagnostic().?.id);
        try std.testing.expectError(error.FailedState, reader.nextRecord());
    }
}

test "[failure] - [mzML array selection]: interprets only selected bytes and clears partial results" {
    inline for (.{
        .{ "MS:1003089", "AAAA", error.UnsupportedEncoding },
        .{ "MS:1000576", "!AAA", error.InvalidCharacter },
    }) |case| {
        const source = try decodedDocument(std.testing.allocator, case[1], 4, 1, case[0]);
        defer std.testing.allocator.free(source);
        try readSelectedDecoded(std.testing.allocator, source);
        try std.testing.expectError(case[2], readDecoded(std.testing.allocator, source, .{}));
    }
    for ([_][]const u8{
        "<binary>!</binary><cvParam accession='MS:1000521'/>",
        "<referenceableParamGroupRef ref='missing'/>",
    }) |replacement| {
        const skipped = try std.mem.replaceOwned(u8, std.testing.allocator, support.DOCUMENT, "<binary>AAAA<![CDATA[AAAA]]>8D8&#61;</binary>", replacement);
        defer std.testing.allocator.free(skipped);
        try readSelectedDecoded(std.testing.allocator, skipped);
    }
    const source = try std.mem.replaceOwned(u8, std.testing.allocator, support.DOCUMENT, "<binary>AAAAAAAA8D8=</binary>", "<binary>!AAAAAAA8D8=</binary>");
    defer std.testing.allocator.free(source);
    var input = std.Io.Reader.fixed(source);
    var selection: Selection = .{ .mode = .all };
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{
        .array_selector = .{ .user_data = &selection, .select = Selection.select },
    });
    defer reader.deinit();
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer output.deinit();
    try std.testing.expectError(error.InvalidCharacter, reader.nextDecodedRecord(&output));
    try std.testing.expectEqual(@as(usize, 0), output.len());
    try std.testing.expectEqual(null, output.get(0));
    try std.testing.expectEqual(error.InvalidCharacter, reader.diagnostic().?.code);
    try std.testing.expectError(error.FailedState, reader.nextDecodedRecord(&output));
}

test "[failure] - [mzML reader]: returns completed results before a broken next opening" {
    const opening = support.HEADER ++ "<spectrumList count='2' defaultDataProcessingRef='dp'>";
    for ([_][]const u8{ "", "<spectrum id='empty' index='0' defaultArrayLength='0'/>", support.SPECTRUM }) |record_text| {
        const source = try std.fmt.allocPrint(std.testing.allocator, "{s}{s}<spectrum id='unfinished", .{ opening, record_text });
        defer std.testing.allocator.free(source);
        for ([_]?std.builtin.Endian{ null, .little, .big }) |encoding| {
            const width: usize = if (encoding != null) 2 else 1;
            const bom: usize = if (encoding != null) 2 else 0;
            const bytes = try std.testing.allocator.alloc(u8, bom + source.len * width);
            defer std.testing.allocator.free(bytes);
            if (encoding) |endian| support.utf16(bytes, source, endian) else @memcpy(bytes, source);
            for ([_]usize{ 1, 31 }) |chunk| {
                var buffer: [31]u8 = undefined;
                var input: std.testing.Reader = .init(buffer[0..chunk], &.{.{ .buffer = bytes }});
                input.artificial_limit = .limited(chunk);
                var reader = try mzml.StreamReader.init(std.testing.allocator, &input.interface, .{});
                defer reader.deinit();
                const header = try reader.readHeader();
                try std.testing.expectEqual(@as(usize, 0), header.spectrum_list.?.observed_count);
                if (record_text.len != 0) {
                    const record = (try reader.nextRecord()).?;
                    try std.testing.expectEqual(bom + opening.len * width, record.node.start_offset);
                    try std.testing.expectEqual(bom + (opening.len + record_text.len) * width, record.node.end_offset);
                    try std.testing.expectEqual(@as(usize, 1), header.spectrum_list.?.observed_count);
                }
                const position = input.interface.seek;
                try std.testing.expectEqual(header, try reader.readHeader());
                try std.testing.expectEqual(position, input.interface.seek);
                try std.testing.expectError(error.InvalidXml, reader.nextRecord());
                const diagnostic = reader.diagnostic().?;
                try std.testing.expectEqual(error.InvalidXml, diagnostic.code);
                try std.testing.expectError(error.FailedState, reader.nextRecord());
                try std.testing.expectEqualDeep(diagnostic, reader.diagnostic().?);
            }
        }
    }
}

test "[failure] - [mzML decoded reading]: stops at the first error and clears failed output" {
    inline for (DECODING_FAILURES) |case| {
        const source = try decodedDocument(std.testing.allocator, case[0], case[1], case[2], case[3]);
        defer std.testing.allocator.free(source);
        var input = std.Io.Reader.fixed(source);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
        defer output.deinit();
        try std.testing.expectError(case[4], reader.nextDecodedRecord(&output));
        try std.testing.expectEqual(@as(usize, 0), output.len());
        const diagnostic = reader.diagnostic() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(case[4], diagnostic.code);
        try std.testing.expectEqual(@as(mzml.Diagnostic.Stage, switch (@as(anyerror, case[4])) {
            error.DecodedSizeMismatch, error.MissingCompression => .array,
            else => .base64,
        }), diagnostic.stage);
        try std.testing.expectError(error.FailedState, reader.nextDecodedRecord(&output));
        try std.testing.expectError(error.FailedState, reader.nextRecord());
        try std.testing.expectEqualDeep(diagnostic, reader.diagnostic().?);
    }
    const initial = try decodedDocument(std.testing.allocator, "AAAAAAAA8D8=", 12, 1, "MS:1000574");
    defer std.testing.allocator.free(initial);
    const source = try std.mem.replaceOwned(u8, std.testing.allocator, initial, "encodedLength='0' arrayLength='0'><referenceableParamGroupRef ref='encoding'/><binary/>", "encodedLength='1' arrayLength='0'><referenceableParamGroupRef ref='encoding'/><binary>!</binary>");
    defer std.testing.allocator.free(source);
    try std.testing.expectError(error.InvalidData, readDecoded(std.testing.allocator, source, .{}));
}

test "[failure] - [mzML decoded reading]: bounds storage and releases failed allocations" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, readDecoded, .{ support.DOCUMENT, mzml.DecodedArrays.Options{} });
    var storage: [32768]u8 = undefined;
    var compressed = std.Io.Writer.fixed(&storage);
    try support.constructFixture(std.testing.allocator, &compressed, false, std.meta.tags(mzml.arrays.Pipeline));
    try std.testing.checkAllAllocationFailures(std.testing.allocator, readDecoded, .{ compressed.buffered(), mzml.DecodedArrays.Options{} });
    try std.testing.expectError(error.LimitExceeded, readDecoded(std.testing.allocator, support.DOCUMENT, .{ .array_bytes = 7 }));
    const text = "!" ++ "A" ** 70000;
    const source = try decodedDocument(std.testing.allocator, text, text.len, 1, "MS:1000576");
    defer std.testing.allocator.free(source);
    try std.testing.expectError(error.InvalidCharacter, readDecoded(std.testing.allocator, source, .{}));
}

test "[integration] - [mzML decoded reading]: preserves encoded length hints without using them" {
    const cases = .{
        .{ "AAAAAAAA8D8=", "MS:1000576" },
        .{ "eJxjYACBD/YAAicBMA==", "MS:1000574" },
    };
    inline for (cases) |case| {
        const original = try decodedDocument(std.testing.allocator, case[0], 0, 1, case[1]);
        defer std.testing.allocator.free(original);
        for ([_]?[]const u8{ null, "", "0", "1", "12", "20", "1048576", "bad", "-1" }) |hint| {
            const attribute = if (hint) |value|
                try std.fmt.allocPrint(std.testing.allocator, "encodedLength='{s}'", .{value})
            else
                try std.testing.allocator.dupe(u8, "");
            defer std.testing.allocator.free(attribute);
            const source = try std.mem.replaceOwned(u8, std.testing.allocator, original, "encodedLength='0'", attribute);
            defer std.testing.allocator.free(source);
            var input = std.Io.Reader.fixed(source);
            var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
            defer reader.deinit();
            // Room for the fixed streaming state (window and zlib decompressor), far below the
            // largest hint, which would not fit if it sized anything.
            const backing = try std.testing.allocator.alloc(u8, 256 * 1024);
            defer std.testing.allocator.free(backing);
            var allocator = std.heap.FixedBufferAllocator.init(backing);
            var output = mzml.DecodedArrays.init(allocator.allocator(), .{ .array_bytes = 8 });
            defer output.deinit();

            const record = (try reader.nextDecodedRecord(&output)).?;
            try std.testing.expectEqualDeep(hint, record.binaryArrays()[0].attribute("encodedLength"));
            try std.testing.expectEqualSlices(f64, &.{1}, output.get(0).?.values.float64);
        }
    }
}

test "[integration] - [mzML decoded reading]: decodes zlib text across fragments within byte limits" {
    var values: [256]f64 = undefined;
    var random: std.Random.DefaultPrng = .init(0);
    random.random().bytes(std.mem.sliceAsBytes(&values));
    var compressor = try mzml.zlib.Compressor.init(std.testing.allocator, .fast);
    defer compressor.deinit();
    var wire_buffer: [4096]u8 = undefined;
    var transformed: [2048]u8 = undefined;
    const wire = try mzml.arrays.encodeWire(f64, &values, .{ .pipeline = .zlib }, .{
        .wire = &wire_buffer,
        .transformed = &transformed,
    }, .{ .zlib = &compressor });
    var text_buffer: [8192]u8 = undefined;
    const text = try mzml.base64.encode(&text_buffer, wire);
    var fragments: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer fragments.deinit();
    var position: usize = 0;
    while (position < text.len) {
        const end = @min(position + 13, text.len);
        try fragments.writer.print("<![CDATA[{s}]]>", .{text[position..end]});
        position = end;
    }
    const source = try decodedDocument(std.testing.allocator, fragments.written(), text.len, values.len, "MS:1000574");
    defer std.testing.allocator.free(source);
    try compareDecoded(source, 7);
    const limits: mzml.DecodedArrays.Options = .{ .array_bytes = @sizeOf(@TypeOf(values)) };
    // EOF can attempt optional arena consolidation, whose allocation failure is recoverable.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, readDecodedRecord, .{ source, limits });
    for ([_]mzml.Diagnostic.Limit{ .array_bytes, .binary_text_bytes }) |name| {
        var input = std.Io.Reader.fixed(source);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{
            .limits = .{ .binary_text_bytes = if (name == .binary_text_bytes) text.len - 1 else text.len },
        });
        defer reader.deinit();
        var output = mzml.DecodedArrays.init(std.testing.allocator, .{
            .array_bytes = if (name == .array_bytes) limits.array_bytes - 1 else limits.array_bytes,
        });
        defer output.deinit();
        try std.testing.expectError(error.LimitExceeded, reader.nextDecodedRecord(&output));
        try std.testing.expectEqual(name, reader.diagnostic().?.detail.limit.name);
    }
}

test "[failure] - [mzML decoded reading]: does not read beyond a known payload error" {
    const source = try decodedDocument(std.testing.allocator, "!AAAAAAA8D8=", 12, 1, "MS:1000576");
    defer std.testing.allocator.free(source);
    const first_end = std.mem.indexOf(u8, source, "</binary>").? + "</binary>".len;
    var input = std.Io.Reader.failing;
    input.buffer = source;
    input.end = first_end;
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer output.deinit();
    try std.testing.expectError(error.InvalidCharacter, reader.nextDecodedRecord(&output));
    try std.testing.expect(input.seek < first_end);
    try std.testing.expectEqual(@as(usize, 0), output.len());
    const diagnostic = reader.diagnostic().?;
    try std.testing.expectEqual(error.InvalidCharacter, diagnostic.code);
    try std.testing.expectEqual(.binary, diagnostic.element.?);
    try std.testing.expect(diagnostic.location.?.input_event < first_end);
    const position = input.seek;
    try std.testing.expectError(error.FailedState, reader.nextDecodedRecord(&output));
    try std.testing.expectEqual(position, input.seek);
}

test "[integration] - [mzML decoded reading]: keeps numeric lifetimes independent of ordinary and selected reads" {
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer output.deinit();
    {
        var input = std.Io.Reader.fixed(support.DOCUMENT);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{ .payload = .skip });
        defer reader.deinit();
        const record = (try reader.nextDecodedRecord(&output)).?;
        try std.testing.expectEqual(@as(usize, 2), output.len());
        try std.testing.expectEqual(null, record.binaryArrays()[0].child(.binary).?.text);
        const values = output.get(0).?.values.float64;
        try std.testing.expectEqualStrings("tic", (try reader.nextRecord()).?.id);
        try std.testing.expectEqualSlices(f64, &.{1}, values);
    }
    try std.testing.expectEqualSlices(f64, &.{1}, output.get(0).?.values.float64);
    output.reset();
    try std.testing.expectEqual(null, output.get(0));
    {
        var input = std.Io.Reader.fixed(support.DOCUMENT);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{ .array_selector = .{ .select = selectSecond } });
        defer reader.deinit();
        try std.testing.expectEqualStrings("native=a&b", (try reader.nextDecodedRecord(&output)).?.id);
        try std.testing.expectEqual(@as(usize, 1), output.len());
        try std.testing.expectEqual(@as(usize, 1), output.get(0).?.source_position);
        try std.testing.expectEqualSlices(f64, &.{1}, output.get(0).?.values.float64);
        try std.testing.expectEqual(null, reader.diagnostic());
        try std.testing.expectEqualStrings("tic", (try reader.nextRecord()).?.id);
    }
    for ([_]usize{ 0, support.HEADER.len, support.DOCUMENT.len / 2, support.DOCUMENT.len }) |length| {
        var bytes: [support.DOCUMENT.len]u8 = undefined;
        @memcpy(&bytes, support.DOCUMENT);
        var input = std.Io.Reader.failing;
        input.buffer = &bytes;
        input.end = length;
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        while (reader.nextDecodedRecord(&output)) |_| {} else |err| {
            try std.testing.expectEqual(error.ReadFailed, err);
            try std.testing.expectEqual(@as(usize, 0), output.len());
            try std.testing.expectError(error.FailedState, reader.nextDecodedRecord(&output));
            continue;
        }
        return error.TestUnexpectedResult;
    }
}

test "[unit] - [package API]: exposes mzML through one namespace" {
    try std.testing.expect(@hasDecl(zmz, "mzml"));
    try std.testing.expect(!@hasDecl(zmz, "StreamReader"));
    try std.testing.expect(!@hasDecl(zmz, "Writer"));
    try std.testing.expect(!@hasDecl(mzml.StreamReader, "Scope"));
    try std.testing.expect(!@hasDecl(mzml.StreamReader, "parseFragment"));
    try std.testing.expect(!@hasDecl(mzml.StreamReader, "readFragment"));
    try std.testing.expect(!@hasDecl(mzml.StreamReader, "parseFooter"));
    try std.testing.expect(!@hasDecl(mzml.StreamReader, "resumeFollowingList"));
    try std.testing.expect(!@hasDecl(mzml.StreamReader, "finishEmptySpectrumList"));
    try std.testing.expect(@hasDecl(mzml.StreamReader, "indexTrailer"));
    try std.testing.expect(!@hasDecl(mzml.owned, "Copier"));
    try std.testing.expect(@hasDecl(mzml.arrays, "Pipeline"));
    try std.testing.expect(@hasDecl(mzml.cv, "Resolver"));
}

test "[regression] - [mzML arrays]: reads empty producer arrays with zlib declarations" {
    const array = "<binaryDataArray encodedLength='0' arrayLength='0'><cvParam cvRef='MS' accession='MS:1000523' name='64-bit float'/>" ++
        "<cvParam cvRef='MS' accession='MS:1000574' name='zlib compression'/><binary> \t\r\n</binary></binaryDataArray>";
    const source = support.HEADER ++ "<spectrumList count='1' defaultDataProcessingRef='dp'><spectrum id='scan=1' index='0' defaultArrayLength='0'>" ++
        "<binaryDataArrayList count='2'>" ++ array ++ array ++ "</binaryDataArrayList></spectrum></spectrumList></run></mzML>";
    var input = std.Io.Reader.fixed(source);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    const record = (try reader.nextRecord()).?;
    var scratch: [32]u8 = undefined;
    const node = record.binaryArrays()[0];
    _ = try mzml.model.decodeArray(f64, &.{}, node, 5, &.{}, .{ .wire = &scratch, .transformed = &.{} });
    var typed_arrays = record.arrays(&.{});
    const typed_array = (try typed_arrays.next()).?;
    _ = try typed_array.decode(f64, &.{}, .{ .wire = &scratch, .transformed = &.{} });
    var one: [1]f64 = undefined;
    var nonempty = node;
    nonempty.attributes = &.{.{ .name = "encodedLength", .value = "0" }};
    try std.testing.expectError(error.TruncatedInput, mzml.model.decodeArray(f64, &one, nonempty, 1, &.{}, .{ .wire = &scratch, .transformed = &.{} }));
    try std.testing.expectEqual(null, try reader.nextRecord());
}

test "[regression] - [mzML reader]: oversized count hints do not exhaust bounded storage" {
    const source = support.HEADER ++ "<spectrumList count='1' defaultDataProcessingRef='dp'>" ++
        "<spectrum id='x' index='0' defaultArrayLength='0'><scanList count='1'><scan/></scanList></spectrum>" ++
        "</spectrumList></run></mzML>";
    const backing = try std.testing.allocator.alloc(u8, 64 * 1024);
    defer std.testing.allocator.free(backing);
    for ([_][]const u8{ "cvList", "scanList" }) |name| {
        const before = try std.fmt.allocPrint(std.testing.allocator, "<{s} count='1'>", .{name});
        defer std.testing.allocator.free(before);
        for ([_][]const u8{ "0", "100000", "bad", "18446744073709551616" }) |count| {
            const after = try std.fmt.allocPrint(std.testing.allocator, "<{s} count='{s}'>", .{ name, count });
            defer std.testing.allocator.free(after);
            const changed = try std.mem.replaceOwned(u8, std.testing.allocator, source, before, after);
            defer std.testing.allocator.free(changed);
            var fixed = std.heap.FixedBufferAllocator.init(backing);
            var input = std.Io.Reader.fixed(changed);
            var reader = try mzml.StreamReader.init(fixed.allocator(), &input, .{
                .limits = .{ .header_bytes = 8192, .record_bytes = 1024, .list_entries = 8 },
            });
            defer reader.deinit();
            const record = (try reader.nextRecord()).?;
            const node = if (std.mem.eql(u8, name, "cvList"))
                (try reader.readHeader()).document.child(.cv_list).?
            else
                record.node.child(.scan_list).?;
            try std.testing.expectEqual(@as(usize, 1), node.children.len);
            try std.testing.expectEqualStrings(count, node.attribute("count").?);
            try std.testing.expectEqual(null, try reader.nextRecord());
        }
    }
}

test "[property] - [mzML binary text]: retains or skips text without interpreting encoded length" {
    var buffer: [8192]u8 = undefined;
    var text: [257]u8 = undefined;
    const alphabet = "A =+/!\t\n";
    for ([_]usize{ 0, 1, 15, 16, 17, 31, 32, 33, 63, 64, 65, 127, 128, 129, 257 }) |length| {
        for (text[0..length], 0..) |*byte, i| byte.* = alphabet[i % alphabet.len];
        var source = std.Io.Writer.fixed(&buffer);
        try source.writeAll(support.HEADER ++ "<spectrumList count='1' defaultDataProcessingRef='dp'><spectrum id='scan=1' index='0' defaultArrayLength='0'><binaryDataArrayList count='2'>");
        for (0..2) |_| {
            try source.print("<binaryDataArray encodedLength='unused'><binary><![CDATA[{s}]]></binary></binaryDataArray>", .{text[0..length]});
        }
        try source.writeAll("</binaryDataArrayList></spectrum></spectrumList></run></mzML>");
        for ([_]mzml.StreamReader.Payload{ .retain, .skip }) |payload| {
            var input = std.Io.Reader.fixed(source.buffered());
            var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{ .payload = payload });
            defer reader.deinit();
            const record = (try reader.nextRecord()).?;
            try std.testing.expectEqual(@as(usize, 2), record.binaryArrays().len);
            for (record.binaryArrays()) |array| {
                try std.testing.expectEqualStrings("unused", array.attribute("encodedLength").?);
                try std.testing.expectEqualDeep(if (payload == .retain) @as(?[]const u8, text[0..length]) else null, array.child(.binary).?.text);
            }
            try std.testing.expectEqual(null, try reader.nextRecord());
        }
    }
}

test "[integration] - [mzML reader]: reuses storage across growing and shrinking fragmented records" {
    var source: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer source.deinit();
    const lengths = [_]usize{ 1, 512, 0, 16, 1 };
    try source.writer.writeAll(support.HEADER ++ "<spectrumList count='5' defaultDataProcessingRef='dp'>");
    var zeros: [4096]u8 = @splat(0);
    var encoded: [5464]u8 = undefined;
    for (lengths, 0..) |length, index| {
        const text = try mzml.base64.encode(&encoded, zeros[0 .. length * 8]);
        try source.writer.print("<spectrum index='{d}' id='scan={d}' defaultArrayLength='{d}'><binaryDataArrayList count='2'>", .{ index, index, length });
        for (0..2) |_| {
            try source.writer.print("<binaryDataArray encodedLength='{d}'><referenceableParamGroupRef ref='encoding'/><binary>", .{text.len});
            const split = @min(37, text.len);
            try source.writer.writeAll(text[0..split]);
            try source.writer.writeAll("<![CDATA[");
            try source.writer.writeAll(text[split..]);
            try source.writer.writeAll("]]></binary></binaryDataArray>");
        }
        try source.writer.writeAll("</binaryDataArrayList></spectrum>");
    }
    try source.writer.writeAll("</spectrumList></run></mzML>");
    var input = std.Io.Reader.fixed(source.written());
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    const header = try reader.readHeader();
    var wire_buffer: [4096]u8 = undefined;
    var output: [512]f64 = undefined;
    for (lengths, 0..) |length, index| {
        const record = (try reader.nextRecord()).?;
        try std.testing.expectEqual(index, record.index);
        try std.testing.expectEqual(length, record.default_array_length);
        try std.testing.expectEqual(@as(usize, 2), record.binaryArrays().len);
        for (record.binaryArrays()) |array| {
            const text = try mzml.base64.encode(&encoded, zeros[0 .. length * 8]);
            try std.testing.expectEqualStrings(text, array.child(.binary).?.text.?);
            _ = try mzml.model.decodeArray(f64, output[0..length], array, length, header.groups, .{ .wire = &wire_buffer, .transformed = &.{} });
            try std.testing.expectEqualSlices(u8, zeros[0 .. length * 8], std.mem.sliceAsBytes(output[0..length]));
        }
    }
    try std.testing.expectEqual(null, try reader.nextRecord());
    try compareDecoded(source.written(), 7);
}

test "[integration] - [mzML children]: reads present metadata without schema order or minimum counts" {
    const header = "<mzML xmlns='http://psi.hupo.org/ms/mzml' version='1.1.0'>" ++
        "<userParam name='document-first'/>" ++
        "<instrumentConfigurationList><instrumentConfiguration><softwareRef ref='sw'/>" ++
        "<componentList><analyzer order='3'/><userParam name='components'/><source order='1'/><analyzer order='2'/></componentList>" ++
        "<userParam name='instrument'/></instrumentConfiguration></instrumentConfigurationList>" ++
        "<referenceableParamGroupList><referenceableParamGroup id='encoding'>" ++
        "<cvParam accession='MS:1000523'/><cvParam accession='MS:1000576'/>" ++
        "</referenceableParamGroup></referenceableParamGroupList><userParam name='document-last'/><run>";
    const source = header ++ "<spectrumList count='1'><spectrum id='s' index='0' defaultArrayLength='1'>" ++
        support.ARRAYS ++ "<productList/><precursorList><precursor><selectedIonList/></precursor></precursorList>" ++
        "<scanList><scan><scanWindowList/></scan><scan/></scanList></spectrum></spectrumList>" ++
        "<chromatogramList count='1'><chromatogram id='c' index='0' defaultArrayLength='0'/>" ++
        "</chromatogramList></run></mzML>";
    var input = std.Io.Reader.fixed(source);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    const document = (try reader.readHeader()).document;
    try std.testing.expectEqualDeep(&[_]mzml.cv.Entry{
        .{ .user = .{ .name = "document-first" } }, .{ .user = .{ .name = "document-last" } },
    }, document.params);
    const instrument = document.child(.instrument_configuration_list).?.children[0];
    try std.testing.expectEqualStrings("instrument", instrument.params[0].user.name.?);
    try std.testing.expectEqual(.software_ref, instrument.children[0].kind);
    try std.testing.expectEqualStrings("components", instrument.child(.component_list).?.params[0].user.name.?);
    const components = instrument.child(.component_list).?.children;
    try std.testing.expectEqual(@as(usize, 3), components.len);
    for ([_]mzml.model.Kind{ .analyzer, .source, .analyzer }, components) |kind, node|
        try std.testing.expectEqual(kind, node.kind);
    const record = (try reader.nextRecord()).?;
    try std.testing.expectEqual(@as(usize, 4), record.node.children.len);
    try std.testing.expectEqual(.binary_data_array_list, record.node.children[0].kind);
    try std.testing.expectEqual(@as(usize, 2), record.binaryArrays().len);
    try std.testing.expectEqual(@as(usize, 2), record.scans().len);
    try std.testing.expectEqual(@as(usize, 0), record.products().len);
    try std.testing.expectEqual(@as(usize, 0), (try record.precursors()[0].selectedIons()).len);
    const chrom = (try reader.nextRecord()).?;
    try std.testing.expectEqual(@as(usize, 0), chrom.binaryArrays().len);
    try std.testing.expectEqual(null, try reader.nextRecord());
    try compareDecoded(source, 1);
    var index = try mzml.IndexedReader.build(std.testing.allocator, .{ .bytes = source }, .{ .policy = .rebuild });
    defer index.deinit();
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer output.deinit();
    var fetched = (try index.atDecoded(std.testing.allocator, .spectrum, 0, &output)).?;
    defer fetched.deinit();
    try std.testing.expectEqual(@as(usize, 2), fetched.value.scans().len);
    try std.testing.expectEqual(@as(usize, 2), output.len());
    for (0..output.len()) |i| try std.testing.expectEqualSlices(f64, &.{1}, output.get(i).?.values.float64);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, readDecodedRecord, .{ source, mzml.DecodedArrays.Options{} });
}

test "[integration] - [mzML children]: distinguishes missing payloads from repeated payloads" {
    const prefix = support.HEADER ++ "<spectrumList count='1'><spectrum id='s' index='0' defaultArrayLength='1'>";
    const suffix = "</spectrum></spectrumList></run></mzML>";
    inline for (.{ "", "<binary>AAAAAAAA8D8=</binary>" }) |binary| {
        const source = prefix ++ "<binaryDataArrayList><binaryDataArray><referenceableParamGroupRef ref='encoding'/>" ++
            binary ++ "</binaryDataArray></binaryDataArrayList>" ++ suffix;
        var input = std.Io.Reader.fixed(source);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        const record = (try reader.nextRecord()).?;
        try std.testing.expectEqual(@as(usize, 1), record.binaryArrays().len);
        var values: [1]f64 = undefined;
        var wire_buffer: [8]u8 = undefined;
        const result = mzml.model.decodeArray(f64, &values, record.binaryArrays()[0], 1, (try reader.readHeader()).groups, .{ .wire = &wire_buffer, .transformed = &.{} });
        if (binary.len == 0) {
            try std.testing.expectError(error.PayloadNotRetained, result);
            try std.testing.expectError(error.PayloadNotRetained, readDecoded(std.testing.allocator, source, .{}));
        } else {
            try std.testing.expectEqualSlices(f64, &.{1}, try result);
            try compareDecoded(source, 1);
        }
    }
    inline for (.{
        "<scanList/><scanList/>",
        "<precursorList/><precursorList/>",
        "<binaryDataArrayList/><binaryDataArrayList/>",
        "<precursorList><precursor><selectedIonList/><selectedIonList/></precursor></precursorList>",
    }) |body| {
        const source = prefix ++ body ++ suffix;
        try compareDecoded(source, 1);
    }
    const ambiguous = prefix ++ "<binaryDataArrayList><binaryDataArray><referenceableParamGroupRef ref='encoding'/>" ++
        "<binary>AAAAAAAA8D8=</binary><binary/></binaryDataArray></binaryDataArrayList>" ++ suffix;
    try std.testing.expectError(error.InvalidStructure, support.readAll(std.testing.allocator, ambiguous, .{}));
    try std.testing.expectError(error.InvalidStructure, readDecoded(std.testing.allocator, ambiguous, .{}));
    try std.testing.expectError(error.InvalidStructure, mzml.IndexedReader.build(std.testing.allocator, .{ .bytes = ambiguous }, .{ .policy = .rebuild }));
}

test "[integration] - [mzML header]: preserves present sections without requiring schema order" {
    const group = "<referenceableParamGroupList><referenceableParamGroup id='encoding'>" ++
        "<cvParam accession='MS:1000523'/><cvParam accession='MS:1000576'/>" ++
        "</referenceableParamGroup></referenceableParamGroupList>";
    const software = "<softwareList><software id='sw'/></softwareList>";
    inline for (.{
        .{ group, &[_]mzml.model.Kind{.referenceable_param_group_list} },
        .{ software ++ group, &[_]mzml.model.Kind{ .software_list, .referenceable_param_group_list } },
    }) |case| {
        const source = "<mzML xmlns='http://psi.hupo.org/ms/mzml' version='1.1.0'>" ++ case[0] ++
            "<run><spectrumList count='1'>" ++ support.SPECTRUM ++ "</spectrumList></run></mzML>";
        var input = std.Io.Reader.fixed(source);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        const header = try reader.readHeader();
        try std.testing.expectEqual(null, header.document.child(.cv_list));
        try std.testing.expectEqual(case[1].len, header.document.children.len);
        for (case[1], header.document.children) |expected, node| try std.testing.expectEqual(expected, node.kind);
        try std.testing.expectEqualStrings("encoding", header.groups[0].id);
        try std.testing.expectEqual(@as(usize, 2), header.groups[0].entries.len);
        const record = (try reader.nextRecord()).?;
        try std.testing.expectEqualStrings("native=a&b", record.id);
        try std.testing.expectEqual(@as(usize, 2), record.binaryArrays().len);
        try std.testing.expectEqual(null, try reader.nextRecord());
        try compareDecoded(source, 1);
        var index = try mzml.IndexedReader.build(std.testing.allocator, .{ .bytes = source }, .{ .policy = .rebuild });
        defer index.deinit();
        var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
        defer output.deinit();
        var fetched = (try index.atDecoded(std.testing.allocator, .spectrum, 0, &output)).?;
        defer fetched.deinit();
        try std.testing.expectEqualStrings("native=a&b", fetched.value.id);
        try std.testing.expectEqual(@as(usize, 2), output.len());
        for (0..output.len()) |i| try std.testing.expectEqualSlices(f64, &.{1}, output.get(i).?.values.float64);
        try std.testing.checkAllAllocationFailures(std.testing.allocator, readDecodedRecord, .{ source, mzml.DecodedArrays.Options{} });
    }
    const opening = "<mzML xmlns='http://psi.hupo.org/ms/mzml' version='1.1.0'>";
    try support.readAll(std.testing.allocator, opening ++ group ++ group ++ "<run/></mzML>", .{});
    try std.testing.expectError(error.InvalidStructure, support.readAll(std.testing.allocator, opening ++ software ++ "</mzML>", .{}));
}

test "[integration] - [mzML lists]: reads absent and empty lists without requiring records" {
    const Case = struct { xml: []const u8, spectra: ?usize = null, chromatograms: ?usize = null };
    inline for ([_]Case{
        .{ .xml = "" },
        .{ .xml = "<spectrumList count='0'/>", .spectra = 0 },
        .{ .xml = "<chromatogramList count='0'/>", .chromatograms = 0 },
        .{ .xml = "<spectrumList count='8'/><chromatogramList count='3'/>", .spectra = 8, .chromatograms = 3 },
    }) |case| {
        const source = support.HEADER ++ case.xml ++ "</run></mzML>";
        var input = std.Io.Reader.fixed(source);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        const header = try reader.readHeader();
        try std.testing.expectEqual(null, try reader.nextRecord());
        try std.testing.expectEqual(case.spectra != null, header.spectrum_list != null);
        try std.testing.expectEqual(case.chromatograms != null, header.chromatogram_list != null);
        if (header.spectrum_list) |list| {
            try std.testing.expectEqual(case.spectra.?, list.declared_count);
            try std.testing.expectEqual(@as(usize, 0), list.observed_count);
        }
        if (header.chromatogram_list) |list| {
            try std.testing.expectEqual(case.chromatograms.?, list.declared_count);
            try std.testing.expectEqual(@as(usize, 0), list.observed_count);
        }
        try readDecoded(std.testing.allocator, source, .{});
        var index = try mzml.IndexedReader.build(std.testing.allocator, .{ .bytes = source }, .{ .policy = .rebuild });
        defer index.deinit();
        try std.testing.expectEqual(@as(usize, 0), index.entryCount());
        try std.testing.expectEqual(null, try index.at(std.testing.allocator, .chromatogram, 0));
    }
    const prefix = "<indexedmzML xmlns='http://psi.hupo.org/ms/mzml'><mzML version='1.1.0'>" ++
        "<run><chromatogramList count='0'/></run></mzML>";
    var buffer: [512]u8 = undefined;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    for ([_][]const u8{
        "<indexList/>",
        "<indexList count='0'></indexList>",
        "<indexList><index name='chromatogram'/></indexList>",
    }) |trailer| {
        const indexed = try std.fmt.bufPrint(&buffer, prefix ++ "{s}" ++
            "<indexListOffset>{d}</indexListOffset><fileChecksum/></indexedmzML>", .{ trailer, prefix.len });
        try support.readAll(std.testing.allocator, indexed, .{ .retain_index = true });
        const file = try directory.dir.createFile(std.testing.io, "empty.mzML", .{ .read = true });
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, indexed);
        for ([_]mzml.IndexedReader.Source{ .{ .bytes = indexed }, .{ .file = .{ .handle = file, .io = std.testing.io } } }) |source| {
            for (std.enums.values(mzml.IndexedReader.Policy)) |policy| {
                var index = try mzml.IndexedReader.build(std.testing.allocator, source, .{ .policy = policy, .records = 0 });
                defer index.deinit();
                try std.testing.expectEqual(@as(usize, 0), index.entryCount());
                try std.testing.expectEqualDeep([_]usize{ 0, 0 }, support.kindCounts(&index));
                try std.testing.expectEqual(@as(usize, 0), index.header().chromatogram_list.?.declared_count);
                try std.testing.expectEqual(null, try index.byId(std.testing.allocator, "missing"));
                try std.testing.expectEqual(null, try index.at(std.testing.allocator, .spectrum, 0));
                try std.testing.expectEqual(null, try index.at(std.testing.allocator, .chromatogram, 0));
                var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
                defer output.deinit();
                try std.testing.expectEqual(null, try index.byIdDecoded(std.testing.allocator, "missing", &output));
                try std.testing.expectEqual(null, try index.atDecoded(std.testing.allocator, .chromatogram, 0, &output));
                try std.testing.expectEqual(@as(usize, 0), output.len());
            }
        }
    }
}

test "[failure] - [mzML lists]: refuses repeated lists and a spectrum list after chromatograms" {
    inline for (.{
        "<spectrumList count='0'/><spectrumList count='0'/>",
        "<chromatogramList count='0'/><spectrumList count='0'/>",
        "<spectrumList count='0'/><chromatogramList count='0'/><chromatogramList count='0'/>",
    }) |lists| {
        const source = support.HEADER ++ lists ++ "</run></mzML>";
        try std.testing.expectError(error.InvalidStructure, support.readAll(std.testing.allocator, source, .{}));
    }
}

test "[integration] - [mzML attributes]: preserves extras without requiring unused fields" {
    const source = "<mzML xmlns='http://psi.hupo.org/ms/mzml' version='1.1.0' extra='document'>" ++
        "<cvList><cv/></cvList><fileDescription><fileContent/><sourceFileList><sourceFile/></sourceFileList></fileDescription>" ++
        "<referenceableParamGroupList><referenceableParamGroup id='encoding'>" ++
        "<cvParam accession='MS:1000523'/><cvParam accession='MS:1000576'/></referenceableParamGroup></referenceableParamGroupList>" ++
        "<sampleList><sample/></sampleList><softwareList><software/></softwareList>" ++
        "<scanSettingsList><scanSettings><sourceFileRefList><sourceFileRef/></sourceFileRefList><targetList><target/></targetList></scanSettings></scanSettingsList>" ++
        "<instrumentConfigurationList><instrumentConfiguration><componentList><source/><analyzer/><detector/></componentList><softwareRef/></instrumentConfiguration></instrumentConfigurationList>" ++
        "<dataProcessingList><dataProcessing><processingMethod/></dataProcessing></dataProcessingList>" ++
        "<run extra='run'><spectrumList count='1'><spectrum id='x' index='0' defaultArrayLength='1' extra='record'>" ++
        "<scanList extra='scans'><scan/></scanList>" ++ support.ARRAYS ++ "</spectrum></spectrumList></run></mzML>";
    var input = std.Io.Reader.fixed(source);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    const header = try reader.readHeader();
    try std.testing.expectEqualStrings("document", header.document.attribute("extra").?);
    try std.testing.expectEqualStrings("run", header.run.attribute("extra").?);
    try std.testing.expectEqual(null, header.run.attribute("id"));
    const cv_list = header.document.child(.cv_list).?;
    try std.testing.expectEqual(null, try cv_list.declaredCount());
    try std.testing.expectEqual(@as(usize, 0), cv_list.children[0].attributes.len);
    const record = (try reader.nextRecord()).?;
    try std.testing.expectEqualStrings("record", record.node.attribute("extra").?);
    try std.testing.expectEqualStrings("scans", record.node.child(.scan_list).?.attribute("extra").?);
    try std.testing.expectEqual(null, try record.node.child(.scan_list).?.declaredCount());
    try std.testing.expectEqual(@as(usize, 2), record.binaryArrays().len);
    try std.testing.expectEqual(null, try reader.nextRecord());
    try compareDecoded(source, 1);
    var index = try mzml.IndexedReader.build(std.testing.allocator, .{ .bytes = source }, .{ .policy = .rebuild });
    defer index.deinit();
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer output.deinit();
    var fetched = (try index.atDecoded(std.testing.allocator, .spectrum, 0, &output)).?;
    defer fetched.deinit();
    try std.testing.expectEqualStrings("record", fetched.value.node.attribute("extra").?);
    try std.testing.expectEqualStrings("scans", fetched.value.node.child(.scan_list).?.attribute("extra").?);
    try std.testing.expectEqual(@as(usize, 2), output.len());
    for (0..output.len()) |i| try std.testing.expectEqualSlices(f64, &.{1}, output.get(i).?.values.float64);
}

test "[integration] - [mzML numeric attributes]: retains absent source numbers without inventing values" {
    inline for (.{ "index='0'", "defaultArrayLength='1'", "count='1'" }) |removed| {
        const source = try std.mem.replaceOwned(u8, std.testing.allocator, support.DOCUMENT, removed, "");
        defer std.testing.allocator.free(source);
        for ([_]mzml.StreamReader.Payload{ .retain, .skip }) |payload| {
            var input = std.Io.Reader.fixed(source);
            var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{ .payload = payload });
            defer reader.deinit();
            const header = try reader.readHeader();
            var records: usize = 0;
            while (try reader.nextItem()) |item| switch (item) {
                .list_start => |start| {
                    try std.testing.expectEqual(if (std.mem.startsWith(u8, removed, "count")) @as(?usize, null) else 1, start.list.declared_count);
                    try std.testing.expectEqual(@as(usize, 0), start.list.observed_count);
                },
                .record => |record| {
                    try std.testing.expectEqual(if (std.mem.startsWith(u8, removed, "index")) @as(?usize, null) else 0, record.index);
                    try std.testing.expectEqual(if (std.mem.startsWith(u8, removed, "default")) @as(?usize, null) else 1, record.default_array_length);
                    var retained = try mzml.owned.Record.init(std.testing.allocator, record, .{});
                    defer retained.deinit();
                    try std.testing.expectEqualDeep(record, retained.value);
                    records += 1;
                },
                else => {},
            };
            try std.testing.expectEqual(@as(usize, 2), records);
            try std.testing.expectEqual(@as(usize, 1), header.spectrum_list.?.observed_count);
            try std.testing.expectEqual(@as(usize, 1), header.chromatogram_list.?.observed_count);
            var retained = try mzml.owned.Header.init(std.testing.allocator, header.*, .{});
            defer retained.deinit();
            try std.testing.expectEqualDeep(header.*, retained.value);
        }
    }
}

test "[integration] - [mzML numeric attributes]: requires a length only for requested arrays" {
    const source = try std.mem.replaceOwned(u8, std.testing.allocator, support.DOCUMENT, "defaultArrayLength='1'", "");
    defer std.testing.allocator.free(source);
    var input = std.Io.Reader.fixed(source);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    const header = try reader.readHeader();
    while (try reader.nextRecord()) |record| {
        var descriptors = record.arrays(header.groups);
        try std.testing.expectError(error.MissingAttribute, descriptors.next());
        try std.testing.expectError(error.MissingAttribute, descriptors.next());
        var value: [1]f64 = undefined;
        const nodes = record.binaryArrays();
        try std.testing.expectError(error.MissingAttribute, mzml.model.decodeArray(f64, &value, nodes[0], record.default_array_length, header.groups, .{ .wire = &.{}, .transformed = &.{} }));
        // The absent length comes before the wrong output type.
        try std.testing.expectError(error.MissingAttribute, mzml.model.decodeArray(f32, &.{}, nodes[0], record.default_array_length, header.groups, .{ .wire = &.{}, .transformed = &.{} }));
        _ = try mzml.model.decodeArray(f64, &value, nodes[1], record.default_array_length, header.groups, .{ .wire = &.{}, .transformed = &.{} });
        try std.testing.expectEqualSlices(f64, &.{1}, &value);
    }
    // The absent length is reported as the attribute it is, whichever read finds it.
    var unsized_input = std.Io.Reader.fixed(source);
    var unsized_reader = try mzml.StreamReader.init(std.testing.allocator, &unsized_input, .{});
    defer unsized_reader.deinit();
    var unsized_output = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer unsized_output.deinit();
    try std.testing.expectError(error.MissingAttribute, unsized_reader.nextDecodedRecord(&unsized_output));
    try std.testing.expectEqual(.missing_attribute, unsized_reader.diagnostic().?.id);
    try std.testing.expectEqual(.array_length, unsized_reader.diagnostic().?.detail.attribute);
    try readSelectedDecoded(std.testing.allocator, source);
    var selection: Selection = .{ .mode = .none };
    var skipped_input = std.Io.Reader.fixed(source);
    var skipped = try mzml.StreamReader.init(std.testing.allocator, &skipped_input, .{
        .array_selector = .{ .user_data = &selection, .select = Selection.select },
    });
    defer skipped.deinit();
    var decoded = mzml.DecodedArrays.init(std.testing.failing_allocator, .{});
    defer decoded.deinit();
    var records: usize = 0;
    while (try skipped.nextDecodedRecord(&decoded)) |_| {
        try std.testing.expectEqual(@as(usize, 0), decoded.len());
        records += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), records);
    const explicit = try std.mem.replaceOwned(u8, std.testing.allocator, source, "<binaryDataArray encodedLength='12'>", "<binaryDataArray encodedLength='12' arrayLength='1'>");
    defer std.testing.allocator.free(explicit);
    try compareDecoded(explicit, 1);
    inline for (.{ "", " index='0' defaultArrayLength='0'" }) |attributes| {
        const empty = support.HEADER ++ "<spectrumList><spectrum id='empty'" ++ attributes ++ "/></spectrumList></run></mzML>";
        var empty_input = std.Io.Reader.fixed(empty);
        var empty_reader = try mzml.StreamReader.init(std.testing.allocator, &empty_input, .{});
        defer empty_reader.deinit();
        const record = (try empty_reader.nextDecodedRecord(&decoded)).?;
        try std.testing.expectEqual(if (attributes.len == 0) @as(?usize, null) else 0, record.index);
        try std.testing.expectEqual(if (attributes.len == 0) @as(?usize, null) else 0, record.default_array_length);
        try std.testing.expectEqual(@as(usize, 0), decoded.len());
        try std.testing.expectEqual(null, try empty_reader.nextDecodedRecord(&decoded));
    }
}

test "[failure] - [mzML attributes]: requires identifiers and requested groups" {
    for ([_][]const u8{ "id='encoding'", "id='native=a&amp;b'" }) |attribute| {
        const removed = try std.mem.replaceOwned(u8, std.testing.allocator, support.DOCUMENT, attribute, "");
        defer std.testing.allocator.free(removed);
        const source = try std.mem.replaceOwned(u8, std.testing.allocator, removed, "<binary>AAAA", "<binary>&missing;AAA");
        defer std.testing.allocator.free(source);
        try std.testing.expectError(error.MissingAttribute, support.readAll(std.testing.allocator, source, .{}));
        try std.testing.expectError(error.MissingAttribute, readDecoded(std.testing.allocator, source, .{}));
        try std.testing.expectError(error.MissingAttribute, mzml.IndexedReader.build(std.testing.allocator, .{ .bytes = source }, .{ .policy = .rebuild }));
    }
    const incomplete = support.HEADER ++ "<spectrumList><broken";
    try std.testing.expectError(error.InvalidXml, support.readAll(std.testing.allocator, incomplete, .{}));
    const unexpected_start = try std.mem.replaceOwned(u8, std.testing.allocator, support.DOCUMENT, "<referenceableParamGroup id='encoding'>", "<sourceFile>");
    defer std.testing.allocator.free(unexpected_start);
    const unexpected_group = try std.mem.replaceOwned(u8, std.testing.allocator, unexpected_start, "</referenceableParamGroup>", "</sourceFile>");
    defer std.testing.allocator.free(unexpected_group);
    try support.readAll(std.testing.allocator, unexpected_group, .{});
    try std.testing.expectError(error.MissingGroup, readDecoded(std.testing.allocator, unexpected_group, .{}));
}

test "[integration] - [mzML numeric attributes]: reads source text and checks numbers when used" {
    const cases = .{ "word", "1_0", "-1" };
    var builder = mzml.Builder.init(std.testing.allocator, .{});
    defer builder.deinit();
    inline for (cases) |case| {
        const source = try std.mem.replaceOwned(u8, std.testing.allocator, support.DOCUMENT, "order='0'", "order='" ++ case ++ "'");
        defer std.testing.allocator.free(source);
        var input = std.Io.Reader.fixed(source);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        const method = (try reader.readHeader()).document.child(.data_processing_list).?.children[0].children[0];
        try std.testing.expectEqualStrings(case, method.attribute("order").?);
        while (try reader.nextRecord()) |_| {}
        try support.expectNode(method, try builder.node(method));
    }
    inline for (.{ "2147483648", "-2147483649", "1.5" }) |value| {
        const components = "<instrumentConfiguration id='ic'><componentList count='3'>" ++
            "<source order='" ++ value ++ "'/><analyzer order='1'/><detector order='2'/>" ++
            "</componentList></instrumentConfiguration>";
        const source = try std.mem.replaceOwned(u8, std.testing.allocator, support.DOCUMENT, "<instrumentConfiguration id='ic'/>", components);
        defer std.testing.allocator.free(source);
        var input = std.Io.Reader.fixed(source);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        const component = (try reader.readHeader()).document.child(.instrument_configuration_list).?.children[0].child(.component_list).?.children[0];
        try std.testing.expectEqualStrings(value, component.attribute("order").?);
        while (try reader.nextRecord()) |_| {}
        try support.expectNode(component, try builder.node(component));
    }
    inline for (.{ "-2147483648", "-1", "-0", "+2147483647" }) |value| {
        _ = try builder.node(.{ .kind = .source, .attributes = &.{.{ .name = "order", .value = value }} });
    }
    inline for (.{
        .{ "defaultArrayLength='1'", "defaultArrayLength='2147483648'" },
        .{ "<scanWindowList count='1'>", "<scanWindowList count='2147483648'>" },
    }) |case| {
        const source = try std.mem.replaceOwned(u8, std.testing.allocator, support.DOCUMENT, case[0], case[1]);
        defer std.testing.allocator.free(source);
        try support.readAll(std.testing.allocator, source, .{
            .limits = .{ .list_entries = std.math.maxInt(usize), .header_bytes = 8192, .record_bytes = 8192 },
        });
    }
    const large = try builder.record(.spectrum, "scan=1", 0, 2147483648, &.{}, &.{}, &.{});
    try std.testing.expectEqual(@as(usize, 2147483648), large.default_array_length);

    const record_cases = [_]struct { length: []const u8, index: []const u8, read_error: ?mzml.cv.ValueError }{
        .{ .length = "2147483648", .index = "bad", .read_error = error.InvalidValue },
        .{ .length = "-1", .index = "bad", .read_error = error.InvalidValue },
        .{ .length = "-1", .index = "0", .read_error = error.Overflow },
        .{ .length = "2147483648", .index = "0", .read_error = null },
        .{ .length = " +2147483647 ", .index = "0", .read_error = null },
    };
    for (record_cases) |case| {
        const source = try std.fmt.allocPrint(std.testing.allocator, support.HEADER ++
            "<spectrumList count='1' defaultDataProcessingRef='dp'><spectrum id='scan=1' index='{s}' defaultArrayLength='{s}'/></spectrumList></run></mzML>", .{ case.index, case.length });
        defer std.testing.allocator.free(source);
        const node: mzml.model.Node = .{ .kind = .spectrum, .attributes = &.{
            .{ .name = "id", .value = "scan=1" },
            .{ .name = "index", .value = case.index },
            .{ .name = "defaultArrayLength", .value = case.length },
        } };
        if (case.read_error) |failure| {
            try std.testing.expectError(failure, support.readAll(std.testing.allocator, source, .{}));
        } else {
            var input = std.Io.Reader.fixed(source);
            var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
            defer reader.deinit();
            const record = (try reader.nextRecord()).?;
            try std.testing.expectEqual(try mzml.cv.parseInteger(usize, case.length), record.default_array_length);
            try std.testing.expectEqualStrings(case.length, record.node.attribute("defaultArrayLength").?);
        }
        try support.expectNode(node, try builder.node(node));
    }
    const bad_length = try std.mem.replaceOwned(u8, std.testing.allocator, support.DOCUMENT, "arrayLength='1'", "arrayLength='bad'");
    defer std.testing.allocator.free(bad_length);
    var input = std.Io.Reader.fixed(bad_length);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    const header = try reader.readHeader();
    const record = (try reader.nextRecord()).?;
    try std.testing.expectEqualStrings("bad", record.binaryArrays()[1].attribute("arrayLength").?);
    var descriptors = record.arrays(header.groups);
    _ = try descriptors.next();
    try std.testing.expectError(error.InvalidValue, descriptors.next());
    try std.testing.expectError(error.InvalidValue, readDecoded(std.testing.allocator, bad_length, .{}));
}

test "[edge] - [mzML reader]: counts record offsets in UTF-16 source bytes" {
    var buffer: [7]u8 = undefined;
    var utf16: [support.DOCUMENT.len * 2 + 2]u8 = undefined;
    inline for (.{ std.builtin.Endian.little, .big }) |endian| {
        support.utf16(&utf16, support.DOCUMENT, endian);
        var input: std.testing.Reader = .init(buffer[0..7], &.{.{ .buffer = &utf16 }});
        input.artificial_limit = .limited(7);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input.interface, .{});
        defer reader.deinit();
        const record = (try reader.nextRecord()).?;
        const expected_offset = 2 + 2 * std.mem.indexOf(u8, support.DOCUMENT, "<spectrum id").?;
        try std.testing.expectEqual(@as(u64, expected_offset), record.node.start_offset);
        try std.testing.expectEqualStrings("native=a&b", record.id);
        while (try reader.nextRecord()) |_| {}
    }
}

test "[integration] - [mzML reader]: decodes Latin-1 metadata without changing physical offsets or numeric arrays" {
    const source = "<?xml version='1.0' encoding='iSo-8859-1'?>" ++ support.HEADER ++
        "<spectrumList count='1' defaultDataProcessingRef='dp'>" ++
        "<spectrum id='scan=\xe9' index='0' defaultArrayLength='1'>" ++
        "<userParam name='\xb5' value='\xff&#x20AC;'/><scanList count='1'><scan spectrumRef='scan=\xe9'/></scanList>" ++
        support.ARRAYS ++ "</spectrum></spectrumList></run></mzML>";
    var buffer: [4096]u8 = undefined;
    for ([_]usize{ 1, 7, buffer.len }) |size| {
        for ([_]bool{ false, true }) |numeric| {
            var input: std.testing.Reader = .init(buffer[0..size], &.{.{ .buffer = source }});
            input.artificial_limit = .limited(size);
            var reader = try mzml.StreamReader.init(std.testing.allocator, &input.interface, .{});
            defer reader.deinit();
            var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
            defer output.deinit();
            const record = (if (numeric) try reader.nextDecodedRecord(&output) else try reader.nextRecord()).?;
            try std.testing.expectEqualStrings("scan=\xc3\xa9", record.id);
            try std.testing.expectEqualStrings("\xc2\xb5", record.node.params[0].user.name.?);
            try std.testing.expectEqualStrings("\xc3\xbf\xe2\x82\xac", record.node.params[0].user.value.?);
            try std.testing.expectEqualStrings(record.id, record.node.child(.scan_list).?.children[0].attribute("spectrumRef").?);
            try std.testing.expectEqual(@as(u64, std.mem.indexOf(u8, source, "<spectrum id").?), record.node.start_offset);
            if (numeric) {
                try std.testing.expectEqual(@as(usize, 2), output.len());
                try std.testing.expectEqualSlices(f64, &.{1}, output.get(0).?.values.float64);
            } else {
                try std.testing.expectEqualStrings("AAAAAAAA8D8=", record.binaryArrays()[0].child(.binary).?.text.?);
            }
            try std.testing.expectEqual(null, try reader.nextRecord());
        }
    }
}

test "[integration] - [mzML reader]: reads a US-ASCII declaration as seven-bit text" {
    inline for (.{ "us-ascii", "US-ASCII", "ascii" }) |name| {
        var input = std.Io.Reader.fixed("<?xml version='1.0' encoding='" ++ name ++ "'?>" ++ support.DOCUMENT);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        try std.testing.expectEqualStrings("native=a&b", (try reader.nextRecord()).?.id);
        while (try reader.nextRecord()) |_| {}
    }
}

test "[failure] - [mzML reader]: rejects a byte above seven bits or a UTF-8 mark under a US-ASCII declaration" {
    const declaration = "<?xml version='1.0' encoding='us-ascii'?>";
    const cases = .{
        .{ declaration ++ support.DOCUMENT, "value=''", "value='\xe9'" },
        .{ declaration ++ support.DOCUMENT, "value=''", "value='caf\xc3\xa9'" },
        .{ "\xef\xbb\xbf" ++ declaration ++ support.DOCUMENT, "value=''", "value=''" },
    };
    inline for (cases) |case| {
        const source = try std.mem.replaceOwned(u8, std.testing.allocator, case[0], case[1], case[2]);
        defer std.testing.allocator.free(source);
        try std.testing.expectError(error.InvalidEncoding, support.readAll(std.testing.allocator, source, .{}));
    }
}

test "[integration] - [mzML reader]: retains hierarchy parameters and decodes grouped arrays" {
    var input = std.Io.Reader.fixed(support.DOCUMENT);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();

    const header = try reader.readHeader();
    try std.testing.expectEqualStrings("example", header.document.attribute("id").?);
    const param = header.document.child(.file_description).?.child(.file_content).?.params[0].cv;
    try std.testing.expectEqualStrings("A&B", param.name.?);
    try std.testing.expectEqualStrings("", param.value.?);
    try std.testing.expectEqualStrings("", header.document.child(.cv_list).?.children[0].attribute("version").?);
    const spectrum = (try reader.nextRecord()).?;
    try std.testing.expectEqualStrings("native=a&b", spectrum.id);
    try std.testing.expectEqual(@as(usize, 2), spectrum.binaryArrays().len);
    try std.testing.expectEqual(@as(u64, std.mem.indexOf(u8, support.DOCUMENT, "<spectrum id").?), spectrum.node.start_offset);
    try std.testing.expectEqual(@as(usize, 1), spectrum.node.child(.scan_list).?.children.len);
    const precursor = spectrum.node.child(.precursor_list).?.children[0];
    try std.testing.expectEqualStrings("earlier", precursor.attribute("spectrumRef").?);
    try std.testing.expectEqualStrings("", precursor.child(.selected_ion_list).?.children[0].params[0].user.value.?);
    try std.testing.expect(spectrum.node.child(.product_list).?.children[0].child(.isolation_window) != null);
    var values: [1]f64 = undefined;
    var wire_buffer: [32]u8 = undefined;
    var transformed: [32]u8 = undefined;
    _ = try mzml.model.decodeArray(f64, &values, spectrum.binaryArrays()[0], 1, header.groups, .{
        .wire = &wire_buffer,
        .transformed = &transformed,
    });
    try std.testing.expectEqual(@as(f64, 1), values[0]);
    _ = try mzml.model.decodeArray(f64, &values, spectrum.binaryArrays()[1], 2, header.groups, .{
        .wire = &wire_buffer,
        .transformed = &transformed,
    });
    try std.testing.expectEqual(@as(f64, 1), values[0]);
    // The buffer is the caller's: short is OutputTooSmall, long decodes into its start.
    try std.testing.expectError(error.OutputTooSmall, mzml.model.decodeArray(
        f64,
        &values,
        spectrum.binaryArrays()[0],
        2,
        header.groups,
        .{ .wire = &wire_buffer, .transformed = &transformed },
    ));
    var longer: [3]f64 = undefined;
    try std.testing.expectEqualSlices(f64, &.{1}, try mzml.model.decodeArray(f64, &longer, spectrum.binaryArrays()[0], 1, header.groups, .{ .wire = &wire_buffer, .transformed = &transformed }));
    var typed_arrays = spectrum.arrays(header.groups);
    const typed_array = (try typed_arrays.next()).?;
    try std.testing.expectEqual(spectrum.binaryArrays()[0], typed_array.node);
    try std.testing.expectEqual(mzml.model.Primitive.float64, typed_array.encoding.primitive);
    try std.testing.expectEqual(mzml.arrays.Pipeline.none, typed_array.encoding.pipeline);
    try std.testing.expectEqual(@as(usize, 1), typed_array.length);
    _ = try typed_array.decode(f64, &values, .{ .wire = &wire_buffer, .transformed = &transformed });
    try std.testing.expectEqual(@as(f64, 1), values[0]);
    var wrong_type: [1]i32 = undefined;
    try std.testing.expectError(error.TypeMismatch, typed_array.decode(i32, &wrong_type, .{
        .wire = &wire_buffer,
        .transformed = &transformed,
    }));
    const second_typed_array = (try typed_arrays.next()).?;
    try std.testing.expectEqual(@as(usize, 1), second_typed_array.length);
    try std.testing.expectEqual(null, try typed_arrays.next());
    var invalid_arrays = mzml.model.BinaryArrayIterator{
        .nodes = &.{.{ .kind = .binary_data_array }},
        .groups = &.{},
        .default_length = 0,
    };
    try std.testing.expectError(error.MissingPrimitive, invalid_arrays.next());
    try std.testing.expectError(error.MissingPrimitive, invalid_arrays.next());
    const chromatogram = (try reader.nextRecord()).?;
    try std.testing.expectEqual(.chromatogram, chromatogram.node.kind);
    try std.testing.expectEqualStrings("tic", chromatogram.id);
    try std.testing.expectEqualStrings("A&B", param.name.?);
    try std.testing.expectEqual(null, try reader.nextRecord());
    try std.testing.expectEqual(null, try reader.nextRecord());
    try std.testing.expectEqual(@as(usize, 1), header.spectrum_list.?.observed_count);
    try std.testing.expectEqual(@as(usize, 1), header.chromatogram_list.?.observed_count);
    try std.testing.expectEqual(@as(u64, support.DOCUMENT.len), header.document.end_offset);
}

fn expectFragmentedRead(bytes: []const u8, payload: mzml.StreamReader.Payload) !void {
    var expected_input = std.Io.Reader.fixed(bytes);
    var expected = try mzml.StreamReader.init(std.testing.allocator, &expected_input, .{ .payload = payload, .retain_index = true });
    defer expected.deinit();
    var buffer: [7]u8 = undefined;
    var actual_input: std.testing.Reader = .init(&buffer, &.{.{ .buffer = bytes }});
    actual_input.artificial_limit = .limited(buffer.len);
    var actual = try mzml.StreamReader.init(std.testing.allocator, &actual_input.interface, .{ .payload = payload, .retain_index = true });
    defer actual.deinit();
    const expected_header = try expected.readHeader();
    const actual_header = try actual.readHeader();
    while (try expected.nextRecord()) |record| {
        try std.testing.expectEqualDeep(record, (try actual.nextRecord()).?);
    }
    try std.testing.expectEqual(null, try actual.nextRecord());
    try std.testing.expectEqualDeep(expected_header.*, actual_header.*);
    try std.testing.expectEqualDeep(expected.indexTrailer(), actual.indexTrailer());
}

test "[integration] - [mzML reader]: preserves complete metadata across fragmented encodings" {
    const prefixed = support.HEADER ++ "<spectrumList xmlns:p='http://psi.hupo.org/ms/mzml' count='1' defaultDataProcessingRef='dp'>" ++
        "<p:spectrum xmlns:q='http://www.w3.org/2001/XMLSchema-instance' q:schemaLocation='unchanged' id='scan=1' index='0' defaultArrayLength='0'>" ++
        "<p:userParam name='note' value='e&#x301;&#x9;&amp;'/></p:spectrum></spectrumList></run></mzML>";
    const sources = [_][]const u8{ support.DOCUMENT, support.EXTENSIONS, prefixed, @embedFile("data/scientific_metadata.mzML"), @embedFile("data/writer_indexed.mzML"), @embedFile("empty_run") };
    for (sources) |source| {
        for (std.enums.values(mzml.StreamReader.Payload)) |payload| try expectFragmentedRead(source, payload);
    }
    var utf16: [prefixed.len * 2 + 2]u8 = undefined;
    for (std.enums.values(std.builtin.Endian)) |endian| {
        support.utf16(&utf16, prefixed, endian);
        try expectFragmentedRead(&utf16, .retain);
    }
}

test "[integration] - [mzML reader]: rejects unreadable metadata without decoding payloads" {
    const retained = .{
        .{ "value=''", "value='&#x1;'", error.InvalidXml },
        .{ "value=''", "value='\xff'", error.InvalidEncoding },
        .{ "<activation/>", "<!--a--b--><activation/>", error.InvalidXml },
        .{ "<activation/>", "<activation></precursor>", error.InvalidXml },
        .{ "index='0'", "index='bad'", error.InvalidValue },
        .{ "index='0'", "index=''", error.EmptyValue },
        .{ "defaultArrayLength='1'", "defaultArrayLength=''", error.EmptyValue },
        .{ "count='1'", "count=''", error.EmptyValue },
        .{ "count='1'", "count='bad'", error.InvalidValue },
        .{ "defaultArrayLength='1'", "defaultArrayLength='-1'", error.Overflow },
        .{ "index='0'", "index='0' index='1'", error.InvalidXml },
    };
    inline for (retained) |case| {
        const source = try std.mem.replaceOwned(u8, std.testing.allocator, support.DOCUMENT, case[0], case[1]);
        defer std.testing.allocator.free(source);
        try std.testing.expectError(case[2], support.readAll(std.testing.allocator, source, .{}));
    }
    const invalid_payload = try std.mem.replaceOwned(u8, std.testing.allocator, support.DOCUMENT, "<binary>AAAA", "<binary>!AAA");
    defer std.testing.allocator.free(invalid_payload);
    var invalid_input = std.Io.Reader.fixed(invalid_payload);
    var invalid = try mzml.StreamReader.init(std.testing.allocator, &invalid_input, .{});
    defer invalid.deinit();
    const record = (try invalid.nextRecord()).?;
    var values: [1]f64 = undefined;
    var wire_buffer: [32]u8 = undefined;
    try std.testing.expectError(error.InvalidCharacter, mzml.model.decodeArray(f64, &values, record.binaryArrays()[0], record.default_array_length, (try invalid.readHeader()).groups, .{ .wire = &wire_buffer, .transformed = &.{} }));
}

test "[failure] - [mzML reader]: rejects unsafe XML, wrong namespaces, and malformed structure" {
    const cases = .{
        .{ "<!DOCTYPE mzML>" ++ support.DOCUMENT, error.DtdForbidden },
        .{ "<mzML xmlns='wrong' version='1.1.0'/>", error.WrongNamespace },
        .{ "<mzML xmlns='http://psi.hupo.org/ms/mzml' version='1.0.0'/>", error.InvalidStructure },
        .{ "<?xml version='1.1'?>" ++ support.DOCUMENT, error.UnsupportedVersion },
        .{ "<mzML xmlns='http://psi.hupo.org/ms/mzml' version='1.1.0'/>", error.InvalidStructure },
    };
    inline for (cases) |case| {
        try std.testing.expectError(case[1], support.readAll(std.testing.allocator, case[0], .{}));
    }
    var input = std.Io.Reader.fixed("<mzML xmlns='wrong'/>");
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    try std.testing.expectError(error.WrongNamespace, reader.readHeader());
    try std.testing.expectEqual(@as(u64, 0), reader.diagnostic().?.location.?.input_event);
    try std.testing.expectError(error.FailedState, reader.nextRecord());
}

test "[edge] - [mzML reader]: skips payload storage without dropping array descriptors" {
    var input = std.Io.Reader.fixed(support.DOCUMENT);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{ .payload = .skip });
    defer reader.deinit();
    const spectrum = (try reader.nextRecord()).?;
    const descriptors = spectrum.binaryArrays();
    try std.testing.expectEqual(@as(usize, 2), descriptors.len);
    try std.testing.expectEqual(null, descriptors[0].child(.binary).?.text);
    while (try reader.nextRecord()) |_| {}
}

test "[integration] - [mzML array selection]: preserves metadata and selected values across fragmented encodings" {
    const document = try std.mem.replaceOwned(u8, std.testing.allocator, support.DOCUMENT, "arrayLength='1'><referenceableParamGroupRef ref='encoding'/>", "arrayLength='1'><referenceableParamGroupRef ref='encoding'/><cvParam cvRef='MS' accession='X:unknown-role' name='future array' value='other'/>");
    defer std.testing.allocator.free(document);
    const utf16 = try std.testing.allocator.alloc(u8, document.len * 2 + 2);
    defer std.testing.allocator.free(utf16);
    for (0..3) |encoding| {
        const source = if (encoding == 0) document else blk: {
            const endian: std.builtin.Endian = if (encoding == 1) .little else .big;
            support.utf16(utf16, document, endian);
            break :blk utf16;
        };
        for (std.enums.values(@FieldType(Selection, "mode"))) |mode| {
            for ([_]bool{ false, true }) |numeric| {
                var selection: Selection = .{ .mode = mode };
                var buffer: [7]u8 = undefined;
                var input: std.testing.Reader = .init(&buffer, &.{.{ .buffer = source }});
                input.artificial_limit = .limited(1);
                var reader = try mzml.StreamReader.init(std.testing.allocator, &input.interface, .{
                    .array_selector = .{ .user_data = &selection, .select = Selection.select },
                });
                defer reader.deinit();
                const header = try reader.readHeader();
                try std.testing.expectEqual(@as(usize, 0), selection.calls);

                var reference_input = std.Io.Reader.fixed(source);
                var reference = try mzml.StreamReader.init(std.testing.allocator, &reference_input, .{});
                defer reference.deinit();
                var output = mzml.DecodedArrays.init(if (mode == .none) std.testing.failing_allocator else std.testing.allocator, .{});
                defer output.deinit();
                while (if (numeric) try reader.nextDecodedRecord(&output) else try reader.nextRecord()) |record| {
                    const expected = (try reference.nextRecord()).?;
                    try expectSelectedNode(expected.node, record.node);
                    var selected_count: usize = 0;
                    for (record.binaryArrays(), 0..) |array, position| {
                        const keep = switch (mode) {
                            .second => position == 1,
                            .named => position == 0,
                            .all, .group => true,
                            .none => false,
                        };
                        const text = array.child(.binary).?.text;
                        try std.testing.expectEqual(keep and !numeric, text != null);
                        if (numeric) {
                            if (keep) {
                                const decoded = output.get(selected_count).?;
                                selected_count += 1;
                                try std.testing.expectEqual(position, decoded.source_position);
                                try std.testing.expectEqualSlices(f64, &.{1}, decoded.values.float64);
                            }
                            continue;
                        }
                        var values: [1]f64 = undefined;
                        var wire_buffer: [8]u8 = undefined;
                        const descriptor = try mzml.model.BinaryArray.init(array, record.default_array_length, header.groups);
                        const decoded = descriptor.decode(f64, &values, .{ .wire = &wire_buffer, .transformed = &.{} });
                        if (keep) {
                            try std.testing.expectEqualSlices(f64, &.{1}, try decoded);
                        } else try std.testing.expectError(error.PayloadNotRetained, decoded);
                    }
                    try std.testing.expectEqual(selected_count, output.len());
                }
                try std.testing.expectEqual(@as(usize, 0), output.len());
                try std.testing.expectEqual(null, try reference.nextRecord());
                try std.testing.expectEqualDeep((try reference.readHeader()).*, header.*);
                try std.testing.expectEqual(@as(usize, 4), selection.calls);
                try std.testing.expect(!selection.wrong_position);
            }
        }
    }
}

test "[failure] - [mzML array selection]: preserves skipped XML errors and diagnostics" {
    const cases = .{
        .{ "<binary>AAAA", "<binary>\x01AAA", error.InvalidXml },
        .{ "<binary>AAAA", "<binary>\xffAAA", error.InvalidEncoding },
        .{ "<binary>AAAA", "<binary>&missing;AAA", error.InvalidXml },
        .{ "</binary>", "</broken>", error.InvalidXml },
    };
    inline for (cases) |case| {
        const source = try std.mem.replaceOwned(u8, std.testing.allocator, support.DOCUMENT, case[0], case[1]);
        defer std.testing.allocator.free(source);
        var expected: ?mzml.Diagnostic = null;
        for (0..3) |mode| {
            var input = std.Io.Reader.fixed(source);
            var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{
                .array_selector = if (mode != 0) .{ .select = selectSecond } else null,
            });
            defer reader.deinit();
            var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
            defer output.deinit();
            try std.testing.expectError(case[2], if (mode == 2) reader.nextDecodedRecord(&output) else reader.nextRecord());
            try std.testing.expectEqual(@as(usize, 0), output.len());
            if (expected) |diagnostic| {
                try std.testing.expectEqualDeep(diagnostic, reader.diagnostic().?);
            } else expected = reader.diagnostic().?;
            try std.testing.expectError(error.FailedState, reader.nextRecord());
            try std.testing.expectEqualDeep(expected, reader.diagnostic());
        }
    }
}

test "[edge] - [mzML array selection]: keeps deferred errors and ignores selectors when all text is skipped" {
    const repeated = try std.mem.replaceOwned(u8, std.testing.allocator, support.DOCUMENT, "<referenceableParamGroupRef ref='encoding'/>", "<referenceableParamGroupRef ref='encoding'/><cvParam cvRef='MS' accession='MS:1000514' name='m/z array'/>");
    defer std.testing.allocator.free(repeated);
    var input = std.Io.Reader.fixed(repeated);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{ .array_selector = .{ .select = selectSecond } });
    defer reader.deinit();
    const header = try reader.readHeader();
    const record = (try reader.nextRecord()).?;
    try std.testing.expectError(error.RepeatedArray, record.arrayByRole(header.groups, mzml.model.Terms.MZ_ARRAY));
    while (try reader.nextRecord()) |_| {}

    inline for (.{ "missing", "encoding" }) |group| {
        const source = try std.mem.replaceOwned(u8, std.testing.allocator, support.DOCUMENT, "<referenceableParamGroupRef ref='encoding'/>", "<referenceableParamGroupRef ref='" ++ group ++ "'/><cvParam cvRef='MS' accession='X:future-codec' name='future codec'/>");
        defer std.testing.allocator.free(source);
        try support.readAll(std.testing.allocator, source, .{ .array_selector = .{ .select = selectSecond } });
    }
    inline for (.{ "MS:1000523", "MS:1000576" }) |accession| {
        const source = try std.mem.replaceOwned(u8, std.testing.allocator, support.DOCUMENT, accession, "X:future-encoding");
        defer std.testing.allocator.free(source);
        try support.readAll(std.testing.allocator, source, .{ .array_selector = .{ .select = selectSecond } });
    }
    var selection: Selection = .{ .mode = .all };
    try support.readAll(std.testing.allocator, support.DOCUMENT, .{
        .payload = .skip,
        .array_selector = .{ .user_data = &selection, .select = Selection.select },
    });
    try std.testing.expectEqual(@as(usize, 0), selection.calls);
    try support.readAll(std.testing.allocator, support.REFERENCED_DOCUMENT, .{
        .array_selector = .{ .select = selectSecond },
    });
}

test "[edge] - [mzML array selection]: excludes skipped text from record storage and retains empty selections" {
    var source: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer source.deinit();
    try source.writer.writeAll(support.HEADER ++ "<spectrumList count='1' defaultDataProcessingRef='dp'>" ++
        "<spectrum id='scan=1' index='0' defaultArrayLength='0'><binaryDataArrayList count='3'>" ++
        "<binaryDataArray encodedLength='65537'><binary>");
    try source.writer.splatByteAll('A', 65537);
    try source.writer.writeAll("</binary></binaryDataArray>" ++
        "<binaryDataArray encodedLength='0'><referenceableParamGroupRef ref='encoding'/><binary/></binaryDataArray>" ++
        "<binaryDataArray encodedLength='0'><binary/></binaryDataArray>" ++
        "</binaryDataArrayList></spectrum></spectrumList></run></mzML>");
    const limits: mzml.StreamReader.Limits = .{ .record_bytes = 8192, .binary_text_bytes = 65537 };
    try std.testing.expectError(error.LimitExceeded, support.readAll(std.testing.allocator, source.written(), .{ .limits = limits }));
    var input = std.Io.Reader.fixed(source.written());
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{
        .limits = limits,
        .array_selector = .{ .select = selectSecond },
    });
    defer reader.deinit();
    const header = try reader.readHeader();
    const record = (try reader.nextRecord()).?;
    const arrays = record.binaryArrays();
    try std.testing.expectEqual(@as(usize, 3), arrays.len);
    try std.testing.expectEqual(null, arrays[0].child(.binary).?.text);
    try std.testing.expectEqualStrings("", arrays[1].child(.binary).?.text.?);
    try std.testing.expectEqual(null, arrays[2].child(.binary).?.text);
    _ = try mzml.model.decodeArray(f64, &.{}, arrays[1], 0, header.groups, .{ .wire = &.{}, .transformed = &.{} });
    try std.testing.expectEqual(null, try reader.nextRecord());
}

test "[failure] - [mzML array selection]: releases allocations and bounds skipped text" {
    const options: mzml.StreamReader.Options = .{ .array_selector = .{ .select = selectSecond } };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, support.readAll, .{ support.DOCUMENT, options });
    var limited = options;
    limited.limits.binary_text_bytes = 11;
    try std.testing.expectError(error.LimitExceeded, support.readAll(std.testing.allocator, support.DOCUMENT, limited));
    limited.limits.binary_text_bytes = 12;
    try support.readAll(std.testing.allocator, support.DOCUMENT, limited);
    limited.limits.record_bytes = 1;
    try std.testing.expectError(error.LimitExceeded, support.readAll(std.testing.allocator, support.DOCUMENT, limited));
}

test "[failure] - [mzML reader]: releases partial allocations and enforces retention limits" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, support.readAll, .{ support.DOCUMENT, mzml.StreamReader.Options{} });
    // The fixture's binary texts are 12 bytes each.
    try std.testing.expectError(error.LimitExceeded, support.readAll(std.testing.allocator, support.DOCUMENT, .{
        .limits = .{ .binary_text_bytes = 11 },
    }));
    try support.readAll(std.testing.allocator, support.DOCUMENT, .{ .limits = .{ .binary_text_bytes = 12 } });
    try std.testing.expectError(error.LimitExceeded, support.readAll(std.testing.allocator, support.DOCUMENT, .{
        .limits = .{ .binary_text_bytes = 11 },
        .payload = .skip,
    }));
}

// One spectrum whose only array is `binary` as uncompressed 64-bit floats, with `attribute`
// written into the binaryDataArray start tag.
fn arrayTextDocument(allocator: std.mem.Allocator, binary: []const u8, attribute: []const u8, length: usize) ![]u8 {
    return std.fmt.allocPrint(allocator, support.HEADER ++
        "<spectrumList count='1' defaultDataProcessingRef='dp'><spectrum id='x' index='0' defaultArrayLength='{d}'>" ++
        "<binaryDataArrayList count='1'><binaryDataArray{s}>" ++
        "<cvParam cvRef='MS' accession='MS:1000523' name='64-bit float'/>" ++
        "<cvParam cvRef='MS' accession='MS:1000576' name='no compression'/><binary>{s}</binary>" ++
        "</binaryDataArray></binaryDataArrayList></spectrum></spectrumList></run></mzML>", .{ length, attribute, binary });
}

const TextPath = enum { retain, skip, decode };

// The first record's verdict, and a hash of the retained text or decoded values.
const TextOutcome = struct {
    err: ?anyerror = null,
    limit: ?mzml.Diagnostic.Limit = null,
    needed: ?u64 = null,
    hash: u64 = 0,
};

// Reads the first record through a reader buffer of `buffer_len` bytes, or the whole source in
// one buffer when null.
fn readArrayText(source: []const u8, buffer_len: ?usize, path: TextPath, limits: mzml.StreamReader.Limits) !TextOutcome {
    const storage = try std.testing.allocator.alloc(u8, buffer_len orelse 1);
    defer std.testing.allocator.free(storage);
    var whole = std.Io.Reader.fixed(source);
    var split: std.testing.Reader = .init(storage, &.{.{ .buffer = source }});
    return readArrayTextFrom(if (buffer_len == null) &whole else &split.interface, path, limits);
}

fn readArrayTextFrom(input: *std.Io.Reader, path: TextPath, limits: mzml.StreamReader.Limits) !TextOutcome {
    const allocator = std.testing.allocator;
    var reader = try mzml.StreamReader.init(allocator, input, .{
        .limits = limits,
        .payload = if (path == .skip) .skip else .retain,
    });
    defer reader.deinit();
    var output = mzml.DecodedArrays.init(allocator, .{});
    defer output.deinit();
    const record = (if (path == .decode) reader.nextDecodedRecord(&output) else reader.nextRecord()) catch |err| {
        const report = reader.diagnostic().?;
        return .{
            .err = err,
            .limit = if (report.detail == .limit) report.detail.limit.name else null,
            .needed = if (report.detail == .limit) report.detail.limit.needed else null,
        };
    };
    const text = record.?.binaryArrays()[0].child(.binary).?.text;
    return .{ .hash = switch (path) {
        .retain => std.hash.Wyhash.hash(0, text.?),
        .skip => @intFromBool(text == null),
        .decode => std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(output.get(0).?.values.float64)),
    } };
}

// 70,016 Base64 characters of zeros: one full 64 KiB chunk, then a chunk of 4,480.
const TEXT_LENGTH = 70_016;
const TEXT_VALUES = TEXT_LENGTH / 4 * 3 / 8;
const TEXT_BUFFERS = [_]?usize{ null, 1024, 4096, 64 * 1024 };

test "[failure] - [mzML reader]: refuses an array past binary_text_bytes with the same error and needed at 1, 4, and 64 KiB reader buffers" {
    const text = try std.testing.allocator.alloc(u8, TEXT_LENGTH);
    defer std.testing.allocator.free(text);
    @memset(text, 'A');
    // Inside the chunk that crosses the limit, so the limit is found before the character.
    text[66_000] = '!';
    const source = try arrayTextDocument(std.testing.allocator, text, "", TEXT_VALUES);
    defer std.testing.allocator.free(source);
    for (std.enums.values(TextPath)) |path| for (TEXT_BUFFERS) |buffer_len| {
        try std.testing.expectEqualDeep(TextOutcome{
            .err = error.LimitExceeded,
            .limit = .binary_text_bytes,
            .needed = TEXT_LENGTH,
        }, try readArrayText(source, buffer_len, path, .{ .binary_text_bytes = 68_000 }));
    };
}

test "[edge] - [mzML reader]: accepts text of exactly binary_text_bytes and refuses one byte more" {
    const text = try std.testing.allocator.alloc(u8, TEXT_LENGTH);
    defer std.testing.allocator.free(text);
    @memset(text, 'A');
    const source = try arrayTextDocument(std.testing.allocator, text, "", TEXT_VALUES);
    defer std.testing.allocator.free(source);
    for (std.enums.values(TextPath)) |path| for (TEXT_BUFFERS) |buffer_len| {
        const accepted = try readArrayText(source, buffer_len, path, .{ .binary_text_bytes = TEXT_LENGTH });
        try std.testing.expectEqual(null, accepted.err);
        try std.testing.expectEqualDeep(TextOutcome{
            .err = error.LimitExceeded,
            .limit = .binary_text_bytes,
            .needed = TEXT_LENGTH,
        }, try readArrayText(source, buffer_len, path, .{ .binary_text_bytes = TEXT_LENGTH - 1 }));
    };
}

test "[property] - [mzML reader]: reports the same needed for a skipped text run at every reader buffer size" {
    // Logical chunks end at an entity, a comment, a CDATA section, and the chunk size, with
    // line ends and tabs between; the invalid variant ends with a bracket pair before '>'.
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    try text.writer.splatByteAll('A', 40_000);
    try text.writer.writeAll("&#65;");
    try text.writer.splatByteAll('A', 30_000);
    try text.writer.writeAll("<!--c-->\r\n");
    try text.writer.splatByteAll('A', 70_000);
    try text.writer.writeAll("<![CDATA[AAAA]]>\tAAA\n");
    try text.writer.splatByteAll('B', 100);
    const valid_length = text.written().len;
    try text.writer.writeAll("A]]>");
    const limits = [_]usize{ 1, 39_999, 40_000, 40_001, 70_001, 100_000, 140_010, 140_030, 140_200 };
    for ([_][]const u8{ text.written()[0..valid_length], text.written() }) |binary| {
        const source = try arrayTextDocument(std.testing.allocator, binary, "", 0);
        defer std.testing.allocator.free(source);
        var refused: usize = 0;
        for (limits) |limit| {
            const expected = try readArrayText(source, null, .skip, .{ .binary_text_bytes = limit });
            if (expected.limit != null) refused += 1;
            // Tiny buffers are covered by the short text below, split at every offset.
            for ([_]usize{ 1000, 4096, 65_536, 70_001 }) |buffer_len|
                try std.testing.expectEqualDeep(expected, try readArrayText(source, buffer_len, .skip, .{ .binary_text_bytes = limit }));
        }
        try std.testing.expect(refused >= 6);
    }
    // A short text read in two parts split at every offset, against every limit, so each kind
    // of chunk end falls where the buffered input ends.
    const short = "AAAA&#65;AAAA<!--c-->AAAA\r\nAA<![CDATA[AA]]>AAAA\tA";
    const source = try arrayTextDocument(std.testing.allocator, short, "", 0);
    defer std.testing.allocator.free(source);
    const text_start = std.mem.indexOf(u8, source, "<binary>").?;
    var buffer: [4096]u8 = undefined;
    for (0..short.len + 1) |limit| {
        const expected = try readArrayText(source, null, .skip, .{ .binary_text_bytes = limit });
        for (text_start..text_start + "<binary>".len + short.len + 2) |cut| {
            var input: std.testing.Reader = .init(&buffer, &.{ .{ .buffer = source[0..cut] }, .{ .buffer = source[cut..] } });
            try std.testing.expectEqualDeep(expected, try readArrayTextFrom(&input.interface, .skip, .{ .binary_text_bytes = limit }));
        }
    }
}

test "[edge] - [mzML reader]: gives the same values and errors for encodedLength absent, 0, smaller, larger, and above binary_text_bytes" {
    const text = try std.testing.allocator.alloc(u8, TEXT_LENGTH);
    defer std.testing.allocator.free(text);
    @memset(text, 'A');
    const declarations = [_][]const u8{
        "",
        " encodedLength='0'",
        " encodedLength='12'",
        " encodedLength='90000'",
        " encodedLength='1000000'",
        " encodedLength='x'",
        " encodedLength='-1'",
        " encodedLength='99999999999999999999999'",
    };
    const cases = [_]mzml.StreamReader.Limits{
        .{ .binary_text_bytes = 100_000 },
        .{ .binary_text_bytes = TEXT_LENGTH - 1 },
        .{ .record_bytes = 50_000 },
    };
    const default_limits: mzml.StreamReader.Limits = .{};
    var expected: [cases.len][std.enums.values(TextPath).len]TextOutcome = undefined;
    for (declarations, 0..) |declaration, d| {
        const source = try arrayTextDocument(std.testing.allocator, text, declaration, TEXT_VALUES);
        defer std.testing.allocator.free(source);
        // Buffer splits are the other tests' subject; one whole read and one split read suffice here.
        for (cases, 0..) |limits, c| for (std.enums.values(TextPath), 0..) |path, p| for ([_]?usize{ null, 1024 }) |buffer_len| {
            const outcome = try readArrayText(source, buffer_len, path, limits);
            // The record_bytes count includes the attribute itself, so it compares per declaration.
            if (buffer_len == null and (d == 0 or limits.record_bytes != default_limits.record_bytes)) expected[c][p] = outcome;
            try std.testing.expectEqualDeep(expected[c][p], outcome);
        };
    }
    try std.testing.expectEqual(std.hash.Wyhash.hash(0, text), expected[0][@intFromEnum(TextPath.retain)].hash);
    try std.testing.expectEqual(error.LimitExceeded, expected[2][@intFromEnum(TextPath.retain)].err.?);
}

test "[edge] - [mzML reader]: reserves no more than 2 MiB or the record's room for a declared encodedLength" {
    var peaks: [2][2]usize = undefined;
    for ([_][]const u8{ "", " encodedLength='1000000000000'" }, 0..) |declaration, d| {
        const source = try arrayTextDocument(std.testing.allocator, "AAAAAAAAAAA=", declaration, 1);
        defer std.testing.allocator.free(source);
        for ([_]usize{ 256 * 1024 * 1024, 64 * 1024 }, 0..) |record_bytes, r| {
            var tracker: support.PeakAllocator = .{ .child = std.testing.allocator };
            try support.readAll(tracker.allocator(), source, .{ .limits = .{ .record_bytes = record_bytes } });
            peaks[d][r] = tracker.peak;
        }
    }
    // The record arena sizes a new chunk at half again the request, plus its bookkeeping.
    try std.testing.expect(peaks[1][0] <= peaks[0][0] + 2 * 1024 * 1024 * 3 / 2 + 4096);
    try std.testing.expect(peaks[1][1] <= peaks[0][1] + 64 * 1024 * 3 / 2 + 4096);
}

test "[edge] - [mzML reader]: arrays that declare more text than they hold reserve no more than the record's room in all" {
    // Forty arrays each declaring 2 MiB of text and holding twelve characters: each would reserve
    // 2 MiB if the reservations left unused were not counted against the record's room.
    var arrays: std.ArrayList(u8) = .empty;
    defer arrays.deinit(std.testing.allocator);
    for (0..40) |_| try arrays.appendSlice(std.testing.allocator, "<binaryDataArray encodedLength='2097152'>" ++
        "<cvParam cvRef='MS' accession='MS:1000523' name='64-bit float'/>" ++
        "<cvParam cvRef='MS' accession='MS:1000576' name='no compression'/><binary>AAAAAAAAAAA=</binary></binaryDataArray>");
    const source = try std.fmt.allocPrint(std.testing.allocator, support.HEADER ++
        "<spectrumList count='1' defaultDataProcessingRef='dp'><spectrum id='x' index='0' defaultArrayLength='1'>" ++
        "<binaryDataArrayList count='40'>{s}</binaryDataArrayList></spectrum></spectrumList></run></mzML>", .{arrays.items});
    defer std.testing.allocator.free(source);
    const record_bytes = 4 * 1024 * 1024;
    var tracker: support.PeakAllocator = .{ .child = std.testing.allocator };
    // The verdict counts stored bytes, so the record still reads.
    try support.readAll(tracker.allocator(), source, .{ .limits = .{ .record_bytes = record_bytes } });
    // Reservations stay within the record's room; the arena's chunks, each half again the larger
    // of the previous chunk and the request, hold at most about twice that, plus the reader's own
    // state. Without the count the forty reservations take 80 MiB.
    try std.testing.expect(tracker.peak <= record_bytes * 2 + 1024 * 1024);
}

test "[integration] - [mzML reader]: keeps declared and observed counts separate" {
    for ([_][]const u8{ "count='0'", "count='2'" }, [_]usize{ 0, 2 }) |replacement, declared| {
        const document = try std.mem.replaceOwned(u8, std.testing.allocator, support.DOCUMENT, "count='1'", replacement);
        defer std.testing.allocator.free(document);
        var input = std.Io.Reader.fixed(document);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        const header = try reader.readHeader();
        try std.testing.expectEqual(declared, header.spectrum_list.?.declared_count);
        try std.testing.expectEqual(@as(usize, 0), header.spectrum_list.?.observed_count);
        try std.testing.expectEqualStrings("native=a&b", (try reader.nextRecord()).?.id);
        try std.testing.expectEqualStrings("tic", (try reader.nextRecord()).?.id);
        try std.testing.expectEqual(null, try reader.nextRecord());
        try std.testing.expectEqual(@as(usize, 1), header.spectrum_list.?.observed_count);
        try std.testing.expectEqual(declared, header.chromatogram_list.?.declared_count);
        try std.testing.expectEqual(@as(usize, 1), header.chromatogram_list.?.observed_count);
        try std.testing.expectEqual(null, reader.diagnostic());
    }
}

test "[integration] - [mzML reader]: reads indexed trailers only when requested" {
    const allocator = std.testing.allocator;
    const document = "<indexedmzML xmlns='http://psi.hupo.org/ms/mzml'>" ++ support.DOCUMENT;
    const trailer = "<indexList count='1'><index name='spectrum'><offset idRef='native=a&amp;b'>0</offset></index></indexList>" ++
        "<indexListOffset>0</indexListOffset><fileChecksum>unchecked</fileChecksum></indexedmzML>";
    for ([_][]const u8{ document, document ++ "<broken", document ++ trailer }) |text| {
        var utf16: [(document.len + trailer.len) * 2 + 2]u8 = undefined;
        for ([_]?std.builtin.Endian{ null, .little, .big }) |encoding| {
            const source = if (encoding) |endian| blk: {
                support.utf16(&utf16, text, endian);
                break :blk utf16[0 .. text.len * 2 + 2];
            } else text;
            for ([_]bool{ false, true }) |decode| {
                var buffer: [7]u8 = undefined;
                var input: std.testing.Reader = .init(&buffer, &.{.{ .buffer = source }});
                input.artificial_limit = .limited(1);
                var reader = try mzml.StreamReader.init(allocator, &input.interface, .{});
                defer reader.deinit();
                const header = try reader.readHeader();
                var output = mzml.DecodedArrays.init(allocator, .{});
                defer output.deinit();
                var count: usize = 0;
                while (if (decode) try reader.nextDecodedRecord(&output) else try reader.nextRecord()) |record| {
                    try std.testing.expectEqualStrings(if (count == 0) "native=a&b" else "tic", record.id);
                    if (decode) {
                        try std.testing.expectEqual(@as(usize, 2), output.len());
                        for (0..output.len()) |i| try std.testing.expectEqualSlices(f64, &.{1}, output.get(i).?.values.float64);
                    }
                    count += 1;
                }
                try std.testing.expectEqual(@as(usize, 2), count);
                try std.testing.expectEqual(@as(usize, 0), output.len());
                try std.testing.expectEqual(@as(u64, if (encoding != null) document.len * 2 + 2 else document.len), header.document.end_offset);
                try std.testing.expectEqual(null, reader.indexTrailer());
                try std.testing.expectEqual(null, reader.diagnostic());
                try std.testing.expectEqual(null, try reader.nextRecord());
            }
        }
    }
    for ([_]bool{ false, true }) |retain_index| {
        var bytes: [document.len]u8 = document.*;
        var input = std.Io.Reader.failing;
        input.buffer = &bytes;
        input.end = bytes.len;
        var reader = try mzml.StreamReader.init(allocator, &input, .{ .retain_index = retain_index });
        defer reader.deinit();
        _ = (try reader.nextRecord()).?;
        _ = (try reader.nextRecord()).?;
        if (retain_index) {
            try std.testing.expectError(error.ReadFailed, reader.nextRecord());
            try std.testing.expectError(error.FailedState, reader.nextRecord());
        } else try std.testing.expectEqual(null, try reader.nextRecord());
        try std.testing.expectEqual(null, reader.indexTrailer());
    }
    for ([_][]const u8{ document[0 .. document.len - 1], document ++ "<broken" }) |source| {
        try std.testing.expectError(error.InvalidXml, support.readAll(allocator, source, .{ .retain_index = true }));
    }
    try std.testing.expectError(error.InvalidXml, support.readAll(allocator, document[0 .. document.len - 1], .{}));
    var input = std.Io.Reader.fixed(document ++ trailer);
    var retained = try mzml.StreamReader.init(allocator, &input, .{ .retain_index = true });
    defer retained.deinit();
    while (try retained.nextRecord()) |_| {}
    const nodes = retained.indexTrailer().?;
    try std.testing.expectEqual(@as(usize, 3), nodes.len);
    try std.testing.expectEqualStrings("native=a&b", nodes[0].children[0].children[0].attribute("idRef").?);
    try std.testing.expectEqualStrings("0", nodes[1].text.?);
    try std.testing.expectEqualStrings("unchecked", nodes[2].text.?);
}

test "[failure] - [mzML reader]: refuses streaming input without buffer capacity and zero count limits" {
    var unbuffered = std.Io.Reader.failing;
    try std.testing.expectError(error.InvalidOptions, mzml.StreamReader.init(std.testing.allocator, &unbuffered, .{}));
    for ([_]mzml.StreamReader.Limits{ .{ .nodes = 0 }, .{ .list_entries = 0 }, .{ .attributes = 0 }, .{ .attribute_bytes = 0 } }) |limits| {
        var input = std.Io.Reader.fixed(support.DOCUMENT);
        try std.testing.expectError(error.InvalidOptions, mzml.StreamReader.init(std.testing.allocator, &input, .{ .limits = limits }));
    }
}

test "[integration] - [mzML reader]: distinguishes read failures from truncated XML" {
    const Case = struct { source: []const u8, cut: usize };
    const cases = [_]Case{
        .{ .source = support.DOCUMENT, .cut = support.HEADER.len },
        .{ .source = support.STREAM_EXTENSIONS, .cut = std.mem.indexOf(u8, support.STREAM_EXTENSIONS, "before").? + "before".len },
    };
    for ([_]mzml.StreamReader.Options{
        .{},
        .{ .array_selector = .{ .select = selectSecond } },
    }) |options| for (cases) |case| {
        const source = std.mem.trimEnd(u8, case.source, "\r\n");
        var bytes: [@max(support.DOCUMENT.len, support.STREAM_EXTENSIONS.len)]u8 = undefined;
        for ([_]usize{ 0, case.cut, source.len / 2, source.len }) |length| {
            @memcpy(bytes[0..source.len], source);
            var input = std.Io.Reader.failing;
            input.buffer = bytes[0..source.len];
            input.end = length;
            var reader = try mzml.StreamReader.init(std.testing.allocator, &input, options);
            defer reader.deinit();
            while (reader.nextRecord()) |_| {} else |err| {
                try std.testing.expectEqual(error.ReadFailed, err);
                try std.testing.expectError(error.FailedState, reader.nextRecord());
                continue;
            }
            return error.TestUnexpectedResult;
        }
        for ([_]usize{ 0, 1, case.cut, source.len / 2, source.len - 1 }) |length| {
            try std.testing.expectError(error.InvalidXml, support.readAll(std.testing.allocator, source[0..length], options));
        }
    };
}

test "[integration] - [mzML arrays]: classifies explicit encodings without guessing" {
    const primitives = .{
        .{ "MS:1000521", mzml.model.Primitive.float32 },
        .{ "MS:1000523", mzml.model.Primitive.float64 },
        .{ "MS:1000519", mzml.model.Primitive.int32 },
        .{ "MS:1000522", mzml.model.Primitive.int64 },
    };
    const pipelines = .{
        .{ "MS:1000576", mzml.arrays.Pipeline.none },
        .{ "MS:1000574", mzml.arrays.Pipeline.zlib },
        .{ "MS:1002312", mzml.arrays.Pipeline.linear },
        .{ "MS:1002313", mzml.arrays.Pipeline.pic },
        .{ "MS:1002314", mzml.arrays.Pipeline.slof },
        .{ "MS:1002746", mzml.arrays.Pipeline.linear_zlib },
        .{ "MS:1002747", mzml.arrays.Pipeline.pic_zlib },
        .{ "MS:1002748", mzml.arrays.Pipeline.slof_zlib },
        .{ "MS:1003780", mzml.arrays.Pipeline.zstd },
        .{ "MS:1003781", mzml.arrays.Pipeline.shuffle_zstd },
        .{ "MS:1003783", mzml.arrays.Pipeline.linear_zstd },
        .{ "MS:1003784", mzml.arrays.Pipeline.pic_zstd },
        .{ "MS:1003785", mzml.arrays.Pipeline.slof_zstd },
    };
    inline for (primitives) |primitive| {
        inline for (pipelines) |pipeline| {
            const entries = [_]mzml.cv.Entry{
                .{ .cv = .{ .accession = .{ .raw = primitive[0] } } },
                .{ .cv = .{ .accession = .{ .raw = pipeline[0] } } },
                .{ .cv = .{ .accession = .{ .raw = "X:future-role" } } },
            };
            const array: mzml.model.Node = .{ .kind = .binary_data_array, .params = &entries };
            try std.testing.expectEqualDeep(mzml.model.Encoding{
                .primitive = primitive[1],
                .pipeline = pipeline[1],
            }, try mzml.model.arrayEncoding(array, &.{}));
            const groups = [_]mzml.cv.Group{
                .{ .id = "encoding", .entries = &.{ entries[0], entries[1], entries[0], entries[1] } },
                .{ .id = "other", .entries = entries[0..2] },
            };
            const reference: mzml.cv.Entry = .{ .group_ref = .{ .ref = "encoding" } };
            for ([_][]const mzml.cv.Entry{
                &.{ entries[0], entries[0], entries[1], entries[1], entries[2] },
                &.{ reference, entries[0], entries[1] },
                &.{ entries[0], entries[1], reference },
                &.{ reference, reference, .{ .group_ref = .{ .ref = "other" } } },
            }) |params| {
                try std.testing.expectEqualDeep(mzml.model.Encoding{
                    .primitive = primitive[1],
                    .pipeline = pipeline[1],
                }, try mzml.model.arrayEncoding(.{ .kind = .binary_data_array, .params = params }, &groups));
            }
        }
    }
    const primitive: mzml.cv.Entry = .{ .cv = .{ .accession = .{ .raw = "MS:1000523" } } };
    const compression: mzml.cv.Entry = .{ .cv = .{ .accession = .{ .raw = "MS:1000576" } } };
    const other_primitive: mzml.cv.Entry = .{ .cv = .{ .accession = .{ .raw = "MS:1000522" } } };
    const other_compression: mzml.cv.Entry = .{ .cv = .{ .accession = .{ .raw = "MS:1000574" } } };
    const group: mzml.cv.Entry = .{ .group_ref = .{ .ref = "encoding" } };
    const conflict_groups = [_]mzml.cv.Group{.{ .id = "encoding", .entries = &.{ primitive, compression } }};
    const cases = .{
        .{ &[_]mzml.cv.Entry{}, error.MissingPrimitive },
        .{ &[_]mzml.cv.Entry{primitive}, error.MissingCompression },
        .{ &[_]mzml.cv.Entry{ primitive, primitive, other_primitive, compression }, error.ConflictingPrimitive },
        .{ &[_]mzml.cv.Entry{ primitive, compression, compression, other_compression }, error.ConflictingCompression },
        .{ &[_]mzml.cv.Entry{ group, other_primitive }, error.ConflictingPrimitive },
        .{ &[_]mzml.cv.Entry{ other_primitive, group }, error.ConflictingPrimitive },
        .{ &[_]mzml.cv.Entry{ group, other_compression }, error.ConflictingCompression },
        .{ &[_]mzml.cv.Entry{ other_compression, group }, error.ConflictingCompression },
        .{ &[_]mzml.cv.Entry{.{ .group_ref = .{ .ref = "absent" } }}, error.MissingGroup },
        .{ &[_]mzml.cv.Entry{.{ .cv = .{ .accession = .{ .raw = "MS:1003782" } } }}, error.UnsupportedEncoding },
    };
    inline for (cases) |case| {
        try std.testing.expectError(case[1], mzml.model.arrayEncoding(.{
            .kind = .binary_data_array,
            .params = case[0],
        }, &conflict_groups));
    }
    inline for (.{ "MS:1003088", "MS:1003089", "MS:1003090" }) |accession| {
        const unsupported: mzml.cv.Entry = .{ .cv = .{ .accession = .{ .raw = accession } } };
        const groups = [_]mzml.cv.Group{.{ .id = "codec", .entries = &.{unsupported} }};
        inline for (.{
            &[_]mzml.cv.Entry{ primitive, unsupported, compression },
            &[_]mzml.cv.Entry{ primitive, compression, unsupported },
            &[_]mzml.cv.Entry{ .{ .group_ref = .{ .ref = "codec" } }, primitive, compression },
        }) |entries| {
            var output: [0]f64 = .{};
            var wire_buffer: [1]u8 = undefined;
            var transformed: [1]u8 = undefined;
            try std.testing.expectError(error.UnsupportedEncoding, mzml.model.decodeArray(f64, &output, .{
                .kind = .binary_data_array,
                .params = entries,
                .children = &.{.{ .kind = .binary, .text = "" }},
            }, 0, &groups, .{ .wire = &wire_buffer, .transformed = &transformed }));
        }
    }
}

fn expectStreamedMatchesWhole(
    comptime T: type,
    allocator: std.mem.Allocator,
    decoded: *mzml.DecodedArrays,
    text: []const u8,
    primitive: []const u8,
    accession: []const u8,
    length: usize,
    source: std.Random,
) !void {
    const node: mzml.model.Node = .{
        .kind = .binary_data_array,
        .params = &.{
            .{ .cv = .{ .accession = .{ .raw = primitive }, .name = "primitive" } },
            .{ .cv = .{ .accession = .{ .raw = accession }, .name = "compression" } },
        },
        .children = &.{.{ .kind = .binary, .text = text }},
    };
    const array = try mzml.model.BinaryArray.init(node, length, &.{});
    const expected_values = try allocator.alloc(T, length);
    defer allocator.free(expected_values);
    const wire_buffer = try allocator.alloc(u8, text.len / 4 * 3 + 3);
    defer allocator.free(wire_buffer);
    const transformed = try allocator.alloc(u8, try mzml.arrays.wireBound(T, length, array.encoding.pipeline));
    defer allocator.free(transformed);
    const expected = array.decode(T, expected_values, .{ .wire = wire_buffer, .transformed = transformed });

    var fragments: Fragments = .{ .rest = text, .source = source };
    const actual = decoded.decodeArrayText(array.encoding, length, &fragments);
    if (expected) |_| {
        _ = try actual;
        const values = switch (decoded.get(0).?.values) {
            inline else => |v| std.mem.sliceAsBytes(v),
        };
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(expected_values), values);
    } else |err| {
        try std.testing.expectError(err, actual);
    }
}

// Text fragments of random sizes, as the reader hands them over.
const Fragments = struct {
    rest: []const u8,
    source: std.Random,

    pub fn next(self: *Fragments) error{}!?[]const u8 {
        if (self.rest.len == 0) return null;
        const piece = @min(self.rest.len, 1 + self.source.uintLessThan(usize, 40_000));
        defer self.rest = self.rest[piece..];
        return self.rest[0..piece];
    }
};

test "[property] - [mzML decoded arrays]: streamed decoding matches whole-payload decoding" {
    const allocator = std.testing.allocator;
    var random = std.Random.DefaultPrng.init(0x4e55_4d50_4152_5259);
    const source = random.random();
    const compressions = [_]struct { mzml.arrays.Pipeline, []const u8 }{
        .{ .none, "MS:1000576" },     .{ .zlib, "MS:1000574" },
        .{ .linear, "MS:1002312" },   .{ .pic, "MS:1002313" },
        .{ .slof, "MS:1002314" },     .{ .linear_zlib, "MS:1002746" },
        .{ .pic_zlib, "MS:1002747" }, .{ .slof_zlib, "MS:1002748" },
    };
    var encoder = mzml.arrays.Encoder.init(allocator, .fast);
    defer encoder.deinit();
    var decoded = mzml.DecodedArrays.init(allocator, .{});
    defer decoded.deinit();
    // 20,000 values compress past the 64 KiB window, so zlib arrays take both routes.
    const values = try allocator.alloc(f64, 20_000);
    defer allocator.free(values);
    var current: f64 = 100;
    for (values) |*value| {
        current += source.float(f64) * 4;
        value.* = current;
    }
    inline for (.{ f64, f32, i64, i32 }, .{ "MS:1000523", "MS:1000521", "MS:1000522", "MS:1000519" }) |T, primitive| {
        const typed = try allocator.alloc(T, values.len);
        defer allocator.free(typed);
        for (typed, values) |*out, value| out.* = if (@typeInfo(T) == .float) @floatCast(value) else @intFromFloat(value);
        for (compressions) |entry| {
            const pipeline, const accession = entry;
            if (T != f64 and pipeline.isNumpress()) continue;
            for ([_]usize{ 0, 1, 3, 600, 9_000, 20_000 }) |count| {
                const fixed_point: ?f64 = if (pipeline.transform()) |transform| switch (transform) {
                    .linear => try mzml.numpress.optimalLinearFixedPoint(values[0..count]),
                    .slof => try mzml.numpress.optimalSlofFixedPoint(values[0..count]),
                    .pic => null,
                } else null;
                encoder.reset();
                const wire = try encoder.encode(T, typed[0..count], .{ .pipeline = pipeline, .fixed_point = fixed_point });
                const damaged = try allocator.dupe(u8, wire);
                defer allocator.free(damaged);
                for (0..16) |variant| {
                    // Variants 1-5 flip a payload byte, 6-8 cut the payload, 9-11 misstate the
                    // length, 12-13 put an invalid character in the text, 14-15 cut the text.
                    @memcpy(damaged, wire);
                    var payload: []const u8 = damaged;
                    if (variant >= 1 and variant <= 5 and damaged.len != 0) {
                        damaged[source.uintLessThan(usize, damaged.len)] ^= @as(u8, 1) << source.int(u3);
                    } else if (variant >= 6 and variant <= 8) {
                        payload = damaged[0..source.uintLessThan(usize, damaged.len + 1)];
                    }
                    const length = switch (variant) {
                        9 => count + 1,
                        10 => count -| 1,
                        11 => count * 2 + 1,
                        else => count,
                    };
                    const full = try allocator.alloc(u8, std.base64.standard.Encoder.calcSize(payload.len));
                    defer allocator.free(full);
                    _ = std.base64.standard.Encoder.encode(full, payload);
                    var text: []u8 = full;
                    if (variant >= 12 and variant <= 13 and full.len != 0) {
                        full[source.uintLessThan(usize, full.len)] = '!';
                    } else if (variant >= 14) {
                        text = full[0..source.uintLessThan(usize, full.len + 1)];
                    }
                    try expectStreamedMatchesWhole(T, allocator, &decoded, text, primitive, accession, length, source);
                }
            }
        }
    }
}

test "[failure] - [mzML array selection]: callbacks cannot reenter the reader or reset its output" {
    const Reentry = struct {
        reader: ?*mzml.StreamReader = null,
        index: ?*mzml.IndexedReader = null,
        output: *mzml.DecodedArrays,
        calls: usize = 0,
        refused: usize = 0,

        fn refuse(self: *@This(), result: anytype) void {
            if (result) |value| {
                if (@TypeOf(value) == ?mzml.owned.Record) if (value) |record| {
                    var owned = record;
                    owned.deinit();
                };
            } else |err| {
                if (err == error.InvalidState) self.refused += 1;
            }
        }

        fn select(data: ?*anyopaque, view: mzml.StreamReader.Selection) mzml.model.MetadataError!mzml.StreamReader.Payload {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            self.calls += 1;
            if (self.reader) |reader| {
                self.refuse(reader.nextRecord());
                self.refuse(reader.nextDecodedRecord(self.output));
            }
            if (self.index) |index| {
                self.refuse(index.byId(std.testing.allocator, "scan=zlib"));
                self.refuse(index.atDecoded(std.testing.allocator, .spectrum, 1, self.output));
            }
            self.refuse(self.output.decodeArray(view.node, 1, view.groups));
            // A reset during the read does nothing; the read's arrays stay intact.
            self.output.reset();
            return .retain;
        }
    };
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer output.deinit();

    var state: Reentry = .{ .output = &output };
    var input = std.Io.Reader.fixed(support.DOCUMENT);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{ .array_selector = .{ .user_data = &state, .select = Reentry.select } });
    defer reader.deinit();
    state.reader = &reader;
    _ = (try reader.nextDecodedRecord(&output)).?;
    try std.testing.expectEqual(@as(usize, 2), output.len());
    try std.testing.expectEqualSlices(f64, &.{1}, output.get(0).?.values.float64);
    try std.testing.expect(state.calls != 0);
    try std.testing.expectEqual(3 * state.calls, state.refused);

    state = .{ .output = &output };
    var index = try mzml.IndexedReader.build(std.testing.allocator, .{ .bytes = @embedFile("data/writer_indexed.mzML") }, .{
        .policy = .open_embedded,
        .reader = .{ .array_selector = .{ .user_data = &state, .select = Reentry.select } },
    });
    defer index.deinit();
    state.index = &index;
    var record = (try index.byIdDecoded(std.testing.allocator, "scan=none", &output)).?;
    defer record.deinit();
    try std.testing.expectEqual(@as(usize, 2), output.len());
    try std.testing.expectEqualSlices(f64, &.{ 1, 2, 3 }, output.get(1).?.values.float64);
    try std.testing.expect(state.calls != 0);
    try std.testing.expectEqual(3 * state.calls, state.refused);
}

test "[failure] - [mzML reader]: an input reader cannot reenter the reader it feeds" {
    const Reentrant = struct {
        interface: std.Io.Reader,
        rest: []const u8,
        target: ?*mzml.StreamReader = null,
        refused: usize = 0,

        fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
            const self: *@This() = @alignCast(@fieldParentPtr("interface", r));
            if (self.target) |target| {
                if (target.nextRecord()) |_| {} else |err| {
                    if (err == error.InvalidState) self.refused += 1;
                }
            }
            if (self.rest.len == 0) return error.EndOfStream;
            const length = limit.minInt(@min(self.rest.len, 7));
            try w.writeAll(self.rest[0..length]);
            self.rest = self.rest[length..];
            return length;
        }
    };
    var buffer: [64]u8 = undefined;
    var input: Reentrant = .{ .interface = .{ .vtable = &.{ .stream = Reentrant.stream }, .buffer = &buffer, .seek = 0, .end = 0 }, .rest = support.DOCUMENT };
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input.interface, .{});
    defer reader.deinit();
    input.target = &reader;
    var expected_input = std.Io.Reader.fixed(support.DOCUMENT);
    var expected = try mzml.StreamReader.init(std.testing.allocator, &expected_input, .{});
    defer expected.deinit();
    _ = try reader.readHeader();
    _ = try expected.readHeader();
    while (try expected.nextRecord()) |record| try support.expectNode(record.node, (try reader.nextRecord()).?.node);
    try std.testing.expectEqual(null, try reader.nextRecord());
    try std.testing.expect(input.refused != 0);
}

test "[failure] - [mzML decoded arrays]: refuses text that lies in the owner's own storage" {
    const int32 = mzml.cv.Entry{ .cv = .{ .accession = .{ .raw = "MS:1000519" }, .name = "32-bit integer" } };
    const plain = mzml.cv.Entry{ .cv = .{ .accession = .{ .raw = "MS:1000576" }, .name = "no compression" } };
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{ .array_bytes = 64 });
    defer output.deinit();
    // "QUFB" twice decodes to the int32 values whose bytes spell "AAAAAA" and so on.
    const first: mzml.model.Node = .{ .kind = .binary_data_array, .params = &.{ int32, plain }, .children = &.{.{ .kind = .binary, .text = "QUFBQUFBQUE=" }} };
    const values = (try output.decodeArray(first, 2, &.{})).int32;
    const text = std.mem.sliceAsBytes(values);
    const aliased: mzml.model.Node = .{ .kind = .binary_data_array, .params = &.{ int32, plain }, .children = &.{.{ .kind = .binary, .text = text }} };
    try std.testing.expectError(error.OverlappingBuffers, output.decodeArray(aliased, 16, &.{}));
}

test "[failure] - [mzML diagnostics]: a valid zlib stream that ends short reports both sizes" {
    // Whole-window streams and streams past the 64 KiB window take different paths.
    for ([_]usize{ 1, 10_000 }) |count| {
        const values = try std.testing.allocator.alloc(f64, count);
        defer std.testing.allocator.free(values);
        var random = std.Random.DefaultPrng.init(count);
        for (values) |*value| value.* = random.random().float(f64);
        var compressor = try mzml.zlib.Compressor.init(std.testing.allocator, .fast);
        defer compressor.deinit();
        const wire = try std.testing.allocator.alloc(u8, mzml.zlib.compressBound(count * 8));
        defer std.testing.allocator.free(wire);
        const compressed = try compressor.compress(wire, std.mem.sliceAsBytes(values));
        const text = try std.testing.allocator.alloc(u8, try mzml.base64.encodedSize(compressed.len));
        defer std.testing.allocator.free(text);
        _ = try mzml.base64.encode(text, compressed);
        const source = try decodedDocument(std.testing.allocator, text, text.len, count + 1, "MS:1000574");
        defer std.testing.allocator.free(source);
        var input = std.Io.Reader.fixed(source);
        var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
        defer reader.deinit();
        var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
        defer output.deinit();
        try std.testing.expectError(error.DecodedSizeMismatch, reader.nextDecodedRecord(&output));
        const size = reader.diagnostic().?.detail.size;
        try std.testing.expectEqual(@as(u64, (count + 1) * 8), size.expected);
        try std.testing.expectEqual(@as(u64, count * 8), size.actual);
        try std.testing.expectEqual(.bytes, size.unit);
    }
}

test "[unit] - [mzML diagnostics]: names option, encoding, and work-cap errors for what they are" {
    // A fixed point is the caller's option when writing and a payload header when reading.
    try std.testing.expectEqual(.invalid_options, mzml.Diagnostic.init(error.InvalidFixedPoint, .write_record, .array, .none).id);
    try std.testing.expectEqual(.array_decode_failed, mzml.Diagnostic.init(error.InvalidFixedPoint, .read_record, .array, .none).id);
    // A type the transform cannot take is the caller's option when writing and a declaration when
    // reading.
    try std.testing.expectEqual(.invalid_options, mzml.Diagnostic.init(error.TypeMismatch, .write_record, .array, .none).id);
    try std.testing.expectEqual(.array_declaration_error, mzml.Diagnostic.init(error.TypeMismatch, .read_record, .array, .none).id);
    for ([_]mzml.Diagnostic.Operation{ .write_record, .read_record }) |operation| {
        inline for (.{ error.MissingCompressor, error.MissingFixedPoint, error.UnexpectedFixedPoint }) |code|
            try std.testing.expectEqual(.invalid_options, mzml.Diagnostic.init(code, operation, .array, .none).id);
    }
    const encode = mzml.Diagnostic.init(error.ValueOutOfRange, .write_record, .array, .none);
    try std.testing.expectEqualStrings("array bytes cannot be encoded or decoded", encode.id.description());
    const expansion = mzml.Diagnostic.init(error.ExpansionLimit, .read_record, .metadata, .none);
    try std.testing.expectEqual(.limit_exceeded, expansion.id);
    try std.testing.expectEqual(.expansion_work, expansion.detail.limit.name);
    try std.testing.expectEqual(@as(u64, mzml.cv.EXPANSION_WORK), expansion.detail.limit.maximum);
}

test "[unit] - [mzML diagnostics]: formats limit and size details in full" {
    const cases = .{
        .{
            mzml.Diagnostic{
                .id = .limit_exceeded,
                .code = error.LimitExceeded,
                .operation = .read_record,
                .stage = .metadata,
                .location = .{ .input_event = 42 },
                .element = .spectrum,
                .record = .{ .kind = .spectrum, .ordinal = 3 },
                .detail = .{ .limit = .{ .name = .record_bytes, .maximum = 16, .needed = 17 } },
            },
            "[ZMZ0002] read_record: configured limit exceeded (LimitExceeded); stage=metadata; input_event=42; " ++
                "element=spectrum; spectrum_ordinal=3; limit=record_bytes; maximum=16; needed=17",
        },
        .{
            mzml.Diagnostic{
                .id = .limit_exceeded,
                .code = error.LimitExceeded,
                .operation = .read_event,
                .stage = .xml,
                .detail = .{ .limit = .{ .name = .depth, .maximum = 128 } },
            },
            "[ZMZ0002] read_event: configured limit exceeded (LimitExceeded); stage=xml; limit=depth; maximum=128",
        },
        .{
            mzml.Diagnostic{
                .id = .count_mismatch,
                .code = error.CountMismatch,
                .operation = .write_record,
                .stage = .array,
                .location = .{ .output_byte = 900 },
                .element = .binary_data_array,
                .array_position = 1,
                .detail = .{ .size = .{ .expected = 2, .actual = 1, .unit = .arrays } },
            },
            "[ZMZ0029] write_record: count differs from the expected count (CountMismatch); stage=array; output_byte=900; " ++
                "element=binaryDataArray; array_position=1; expected=2; actual=1; unit=arrays",
        },
    };
    inline for (cases) |case| {
        var buffer: [256]u8 = undefined;
        var sink = std.Io.Writer.fixed(&buffer);
        try case[0].format(&sink);
        try std.testing.expectEqualStrings(case[1], sink.buffered());
    }
}

// Writes each record's kind, ID, and decoded values, then the failure if any, so two reads of the
// same bytes compare exactly.
fn summarizeDecoded(input: *std.Io.Reader, out: *std.Io.Writer) !void {
    var reader = try mzml.StreamReader.init(std.testing.allocator, input, .{});
    defer reader.deinit();
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer output.deinit();
    while (true) {
        const record = (reader.nextDecodedRecord(&output) catch |err| {
            const report = reader.diagnostic().?;
            try out.print("{s} {any} {any}\n", .{ @errorName(err), report.detail, report.location });
            return;
        }) orelse return;
        try out.print("{t} {s}:", .{ record.node.kind, record.id });
        for (0..output.len()) |i| switch (output.get(i).?.values) {
            inline else => |values| try out.print(" {x}", .{std.mem.sliceAsBytes(values)}),
        };
        try out.writeByte('\n');
    }
}

// Bytes fuzzed documents are drawn from: markup and Base64 most often, any byte sometimes.
const DOCUMENT_BYTES = [_]std.testing.Smith.Weight{
    .rangeAtMost(u8, 0x00, 0xff, 1), .rangeAtMost(u8, 'a', 'z', 4), .rangeAtMost(u8, 'A', 'Z', 2),
    .rangeAtMost(u8, '0', '9', 3),   .value(u8, '<', 6),            .value(u8, '>', 6),
    .value(u8, '/', 4),              .value(u8, '=', 4),            .value(u8, '\'', 4),
    .value(u8, ' ', 4),              .value(u8, '+', 1),            .value(u8, '&', 1),
};

fn readingAtAnySplit(_: void, draws: support.Draws) !void {
    var source: [4096]u8 = undefined;
    const bytes = source[0..draws.sliceWeightedBytes(&source, &DOCUMENT_BYTES)];
    const size = draws.valueRangeAtMost(u8, 1, 64);
    var whole: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer whole.deinit();
    var fixed = std.Io.Reader.fixed(bytes);
    try summarizeDecoded(&fixed, &whole.writer);
    var split: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer split.deinit();
    var buffer: [64]u8 = undefined;
    var input: std.testing.Reader = .init(buffer[0..size], &.{.{ .buffer = bytes }});
    input.artificial_limit = .limited(size);
    try summarizeDecoded(&input.interface, &split.writer);
    try std.testing.expectEqualStrings(whole.written(), split.written());
}

const READING_CORPUS = [_][]const u8{
    support.corpusDocument(support.DOCUMENT),
    support.corpusDocument(support.REFERENCED_DOCUMENT),
    support.corpusDocument(support.HEADER ++ "<spectrumList count='1'><spectrum id='s' index='0' defaultArrayLength='2'><binaryDataArrayList count='1'>" ++
        "<binaryDataArray encodedLength='20'><cvParam accession='MS:1000523'/><cvParam accession='MS:1000574'/>" ++
        "<binary>eJxjYAABBgQIAP//AwAJ+AGi</binary></binaryDataArray></binaryDataArrayList></spectrum></spectrumList></run></mzML>"),
};

test "[fuzz] - [mzML reader]: any bytes decode to the same records and failure at any split" {
    try std.testing.fuzz({}, support.underSmith(void, readingAtAnySplit), .{ .corpus = &READING_CORPUS });
    try support.fuzzSeeded({}, readingAtAnySplit, &READING_CORPUS, 300);
}

// Bytes fuzzed array text is drawn from: the Base64 alphabet most often, any byte sometimes.
const BASE64_BYTES = [_]std.testing.Smith.Weight{
    .rangeAtMost(u8, 0x00, 0xff, 1), .rangeAtMost(u8, 'A', 'Z', 8), .rangeAtMost(u8, 'a', 'z', 8),
    .rangeAtMost(u8, '0', '9', 4),   .value(u8, '+', 2),            .value(u8, '/', 2),
    .value(u8, '=', 3),              .value(u8, ' ', 1),            .value(u8, '\n', 1),
};

// Writes the decoded values or the failure.
fn decodeText(encoding: mzml.model.Encoding, length: usize, runs: []const []const u8, out: *std.Io.Writer) !void {
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer output.deinit();
    const Runs = struct {
        parts: []const []const u8,
        pub fn next(self: *@This()) error{}!?[]const u8 {
            if (self.parts.len == 0) return null;
            defer self.parts = self.parts[1..];
            return self.parts[0];
        }
    };
    var source: Runs = .{ .parts = runs };
    const values = output.decodeArrayText(encoding, length, &source) catch |err| {
        try out.print("{s} {any}\n", .{ @errorName(err), output.diagnostic().?.detail });
        return;
    };
    switch (values) {
        inline else => |decoded| {
            try std.testing.expectEqual(length, decoded.len);
            try out.print("{x}\n", .{std.mem.sliceAsBytes(decoded)});
        },
    }
}

fn arrayTextInAnyRuns(_: void, draws: support.Draws) !void {
    var text: [1024]u8 = undefined;
    const bytes = text[0..draws.sliceWeightedBytes(&text, &BASE64_BYTES)];
    const encoding: mzml.model.Encoding = .{
        .primitive = draws.value(@FieldType(mzml.model.Encoding, "primitive")),
        .pipeline = draws.value(@FieldType(mzml.model.Encoding, "pipeline")),
    };
    const length = draws.valueRangeAtMost(u16, 0, 512);
    var whole: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer whole.deinit();
    try decodeText(encoding, length, &.{bytes}, &whole.writer);
    // The same text cut into runs at chosen places.
    var runs: [16][]const u8 = undefined;
    var count: usize = 0;
    var rest = bytes;
    while (count < runs.len - 1 and rest.len != 0 and draws.more(2, 1)) : (count += 1) {
        const cut = draws.index(rest.len + 1);
        runs[count] = rest[0..cut];
        rest = rest[cut..];
    }
    runs[count] = rest;
    var split: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer split.deinit();
    try decodeText(encoding, length, runs[0 .. count + 1], &split.writer);
    try std.testing.expectEqualStrings(whole.written(), split.written());
}

const ARRAY_TEXT_CORPUS = [_][]const u8{ support.corpusDocument("AAAAAAAA8D8="), support.corpusDocument("eJxjYAABBgQIAP//AwAJ+AGi") };

test "[fuzz] - [mzML decoded arrays]: any array text decodes to the same values or failure in any runs" {
    try std.testing.fuzz({}, support.underSmith(void, arrayTextInAnyRuns), .{ .corpus = &ARRAY_TEXT_CORPUS });
    try support.fuzzSeeded({}, arrayTextInAnyRuns, &ARRAY_TEXT_CORPUS, 400);
}

// A document of `count` spectra shaped like support's, each with its own ID and index.
fn repeatedSpectra(allocator: std.mem.Allocator, count: usize) ![]u8 {
    var document: std.Io.Writer.Allocating = .init(allocator);
    errdefer document.deinit();
    const body = support.SPECTRUM["<spectrum id='native=a&amp;b' index='0' defaultArrayLength='1'>".len..];
    try document.writer.print("{s}<spectrumList count='{d}' defaultDataProcessingRef='dp'>", .{ support.HEADER, count });
    for (0..count) |i| try document.writer.print("<spectrum id='scan={d}' index='{d}' defaultArrayLength='1'>{s}", .{ i + 1, i, body });
    try document.writer.writeAll("</spectrumList></run></mzML>");
    return document.toOwnedSlice();
}

// Spectra shaped like support's, the first with `params` extra user parameters.
fn spectraWithLargeFirst(allocator: std.mem.Allocator, params: usize) ![]u8 {
    var document: std.Io.Writer.Allocating = .init(allocator);
    errdefer document.deinit();
    const body = support.SPECTRUM["<spectrum id='native=a&amp;b' index='0' defaultArrayLength='1'>".len..];
    try document.writer.print("{s}<spectrumList count='4' defaultDataProcessingRef='dp'>", .{support.HEADER});
    for (0..4) |i| {
        try document.writer.print("<spectrum id='scan={d}' index='{d}' defaultArrayLength='1'>", .{ i + 1, i });
        if (i == 0) for (0..params) |_| try document.writer.writeAll("<userParam name='p' value='1'/>");
        try document.writer.writeAll(body);
    }
    try document.writer.writeAll("</spectrumList></run></mzML>");
    return document.toOwnedSlice();
}

// The bytes the reader still holds after its last record.
fn heldAfterRecords(source: []const u8) !usize {
    var tracker: support.PeakAllocator = .{ .child = std.testing.allocator };
    var input = std.Io.Reader.fixed(source);
    var reader = try mzml.StreamReader.init(tracker.allocator(), &input, .{});
    defer reader.deinit();
    var records: usize = 0;
    while (try reader.nextRecord()) |_| records += 1;
    try std.testing.expectEqual(@as(usize, 4), records);
    return tracker.held;
}

test "[regression] - [mzML reader]: returns to the small footprint after one large record" {
    const small = try spectraWithLargeFirst(std.testing.allocator, 0);
    defer std.testing.allocator.free(small);
    const large = try spectraWithLargeFirst(std.testing.allocator, 90_000);
    defer std.testing.allocator.free(large);
    const baseline = try heldAfterRecords(small);
    // The record arena keeps at most 1 MiB, and scratch lists above 1 MiB are freed; the
    // large record alone needs several MiB.
    try std.testing.expect(try heldAfterRecords(large) <= baseline + 1024 * 1024 + 64 * 1024);
}

test "[property] - [mzML reader]: holds no more memory for ten times the records" {
    var peaks: [2]usize = undefined;
    for ([_]usize{ 300, 3_000 }, &peaks) |count, *peak| {
        const document = try repeatedSpectra(std.testing.allocator, count);
        defer std.testing.allocator.free(document);
        var tracker: support.PeakAllocator = .{ .child = std.testing.allocator };
        const allocator = tracker.allocator();
        {
            var input = std.Io.Reader.fixed(document);
            var reader = try mzml.StreamReader.init(allocator, &input, .{});
            defer reader.deinit();
            var output = mzml.DecodedArrays.init(allocator, .{});
            defer output.deinit();
            var records: usize = 0;
            while (try reader.nextDecodedRecord(&output)) |_| records += 1;
            try std.testing.expectEqual(count, records);
        }
        try std.testing.expectEqual(@as(usize, 0), tracker.held);
        peak.* = tracker.peak;
    }
    // Longer IDs may round one buffer up; nothing grows with the record count.
    try std.testing.expect(peaks[1] <= peaks[0] + 256);
}

test "[failure] - [mzML arrays]: refuses to decode an array whose values are in another file" {
    // An imzML document: the array's values are at an offset of a binary file, the mzML lengths
    // say zero, and the binary element is empty.
    const source = support.HEADER ++ "<spectrumList count='1' defaultDataProcessingRef='dp'>" ++
        "<spectrum id='s' index='0' defaultArrayLength='0'><binaryDataArrayList count='1'>" ++
        "<binaryDataArray encodedLength='0'><referenceableParamGroupRef ref='encoding'/>" ++
        "<cvParam cvRef='IMS' accession='IMS:1000102' name='external offset' value='16'/>" ++
        "<cvParam cvRef='IMS' accession='IMS:1000103' name='external array length' value='3'/>" ++
        "<binary/></binaryDataArray></binaryDataArrayList></spectrum></spectrumList></run></mzML>";
    const offset: mzml.cv.Accession = .{ .raw = "IMS:1000102" };

    // Reading without decoding keeps the document as it is.
    var input = std.Io.Reader.fixed(source);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    const header = try reader.readHeader();
    const record = (try reader.nextRecord()).?;
    const array = record.binaryArrays()[0];
    try std.testing.expectEqualStrings("16", (try array.parameter(header.groups, offset)).?.value.?);

    // Every way to the values says the document does not hold them.
    try std.testing.expectError(error.UnsupportedEncoding, mzml.model.arrayEncoding(array, header.groups));
    var arrays = record.arrays(header.groups);
    try std.testing.expectError(error.UnsupportedEncoding, arrays.next());
    var buffer: [4]f64 = undefined;
    var wire: [1]u8 = undefined;
    var transformed: [1]u8 = undefined;
    try std.testing.expectError(error.UnsupportedEncoding, mzml.model.decodeArray(f64, &buffer, array, record.default_array_length, header.groups, .{ .wire = &wire, .transformed = &transformed }));
    var output = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer output.deinit();
    try std.testing.expectError(error.UnsupportedEncoding, output.decodeRecord(record, header.groups));
    try std.testing.expectEqual(.array_encoding_unavailable, output.diagnostic().?.id);
    try std.testing.expectEqual(@as(usize, 0), output.len());

    var decoded_input = std.Io.Reader.fixed(source);
    var decoded_reader = try mzml.StreamReader.init(std.testing.allocator, &decoded_input, .{});
    defer decoded_reader.deinit();
    try std.testing.expectError(error.UnsupportedEncoding, decoded_reader.nextDecodedRecord(&output));
    const report = decoded_reader.diagnostic().?;
    try std.testing.expectEqual(.array_encoding_unavailable, report.id);
    try std.testing.expectEqual(.array, report.stage);
    try std.testing.expectEqual(@as(usize, 0), report.array_position.?);

    // An array the selector skips is never classified, so the record still reads.
    var skipping_input = std.Io.Reader.fixed(source);
    var skipping_reader = try mzml.StreamReader.init(std.testing.allocator, &skipping_input, .{ .array_selector = .{ .select = selectSecond } });
    defer skipping_reader.deinit();
    try std.testing.expect(try skipping_reader.nextDecodedRecord(&output) != null);
    try std.testing.expectEqual(@as(usize, 0), output.len());

    // Re-encoding values under such an array's metadata would keep the offset beside Base64 text.
    var builder = mzml.Builder.init(std.testing.allocator, .{});
    defer builder.deinit();
    var encoder = mzml.arrays.Encoder.init(std.testing.allocator, .fast);
    defer encoder.deinit();
    try std.testing.expectError(error.UnsupportedEncoding, builder.prepareArrayFrom(f64, &buffer, array, header.groups, .{}, &encoder));

    var index = try mzml.IndexedReader.build(std.testing.allocator, .{ .bytes = source }, .{ .policy = .rebuild });
    defer index.deinit();
    try std.testing.expectError(error.UnsupportedEncoding, index.atDecoded(std.testing.allocator, .spectrum, 0, &output));
    var kept = (try index.at(std.testing.allocator, .spectrum, 0)).?;
    defer kept.deinit();

    // The term counts wherever it sits: through a group, and after the type and compression.
    const groups = [_]mzml.cv.Group{.{ .id = "placed", .entries = &.{.{ .cv = .{ .accession = offset, .value = "16" } }} }};
    try std.testing.expectError(error.UnsupportedEncoding, mzml.model.arrayEncoding(.{ .kind = .binary_data_array, .params = &.{
        .{ .cv = .{ .accession = .{ .raw = "MS:1000523" } } },
        .{ .cv = .{ .accession = .{ .raw = "MS:1000576" } } },
        .{ .group_ref = .{ .ref = "placed" } },
    } }, &groups));
    // Another imaging term alone changes nothing: only an offset moves the values.
    try std.testing.expectEqual(mzml.model.Encoding{ .primitive = .float64, .pipeline = .none }, try mzml.model.arrayEncoding(.{ .kind = .binary_data_array, .params = &.{
        .{ .cv = .{ .accession = .{ .raw = "MS:1000523" } } },
        .{ .cv = .{ .accession = .{ .raw = "MS:1000576" } } },
        .{ .cv = .{ .accession = .{ .raw = "IMS:1000101" }, .value = "true" } },
    } }, &.{}));
}

test "[regression] - [mzML decoded arrays]: gives an array its role from parameters after the binary element too" {
    // The schema puts an array's parameters before its binary element; a file that puts the
    // array type after it is read the same by every route.
    const source = support.HEADER ++ "<spectrumList count='1'><spectrum id='s' index='0' defaultArrayLength='1'>" ++
        "<binaryDataArrayList>" ++
        "<binaryDataArray><referenceableParamGroupRef ref='encoding'/><binary>AAAAAAAA8D8=</binary>" ++
        "<cvParam cvRef='MS' accession='MS:1000514' name='m/z array'/></binaryDataArray>" ++
        "<binaryDataArray><referenceableParamGroupRef ref='encoding'/><binary>AAAAAAAAAEA=</binary>" ++
        "<userParam name='note'/><cvParam cvRef='MS' accession='MS:1000515' name='intensity array'/></binaryDataArray>" ++
        "<binaryDataArray><referenceableParamGroupRef ref='encoding'/><cvParam cvRef='MS' accession='MS:1000595' name='time array'/>" ++
        "<binary>AAAAAAAACEA=</binary><userParam name='late'/></binaryDataArray>" ++
        "</binaryDataArrayList></spectrum></spectrumList></run></mzML>";
    const expected = [_]mzml.model.ArrayRole{ .mz, .intensity, .time };

    var retained_input = std.Io.Reader.fixed(source);
    var retained_reader = try mzml.StreamReader.init(std.testing.allocator, &retained_input, .{});
    defer retained_reader.deinit();
    const groups = (try retained_reader.readHeader()).groups;
    const record = (try retained_reader.nextRecord()).?;
    var retained = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer retained.deinit();
    try retained.decodeRecord(record, groups);

    var input = std.Io.Reader.fixed(source);
    var reader = try mzml.StreamReader.init(std.testing.allocator, &input, .{});
    defer reader.deinit();
    var streamed = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer streamed.deinit();
    _ = (try reader.nextDecodedRecord(&streamed)).?;

    var index = try mzml.IndexedReader.build(std.testing.allocator, .{ .bytes = source }, .{ .policy = .rebuild });
    defer index.deinit();
    var looked_up = mzml.DecodedArrays.init(std.testing.allocator, .{});
    defer looked_up.deinit();
    var owned = (try index.atDecoded(std.testing.allocator, .spectrum, 0, &looked_up)).?;
    defer owned.deinit();

    for (expected, 0..) |role, position| {
        try std.testing.expectEqual(role, retained.get(position).?.role.?);
        try std.testing.expectEqual(role, streamed.get(position).?.role.?);
        try std.testing.expectEqual(role, looked_up.get(position).?.role.?);
        try std.testing.expectEqual(@as(f64, @floatFromInt(position + 1)), streamed.get(position).?.values.float64[0]);
    }
}
