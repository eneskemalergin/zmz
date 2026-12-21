//! Gzip files: what the decompressor reads and refuses, what the compressor writes, and the
//! readers, writers, and indexes over them.

const std = @import("std");
const zmz = @import("zmz");
const mzml = zmz.mzml;
const mgf = zmz.mgf;
const gzip = zmz.zlib.gzip;

const allocator = std.testing.allocator;
const INDEXED = @embedFile("../mzml/data/writer_indexed.mzML");
const PEAKS = "COM=run\nBEGIN IONS\nTITLE=a\n1 2\n3 4\nEND IONS\nBEGIN IONS\nTITLE=b\n5 6\nEND IONS\n;end\n";

// Header bytes with no optional field, and with every one: extra bytes, a name, a comment.
const PLAIN = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\xff";
const FULL = "\x1f\x8b\x08\x1f\x01\x02\x03\x04\x00\x03" ++ "\x05\x00extra" ++ "name\x00" ++ "comment\x00";

// One member of stored blocks, with its checksums from std.
fn writeMember(out: *std.Io.Writer, header: []const u8, bytes: []const u8) !void {
    try out.writeAll(header);
    if (header[3] & 2 != 0) try out.writeInt(u16, @truncate(std.hash.Crc32.hash(header)), .little);
    var rest = bytes;
    while (true) {
        const length: u16 = @intCast(@min(rest.len, 0xffff));
        try out.writeByte(@intFromBool(length == rest.len));
        try out.writeInt(u16, length, .little);
        try out.writeInt(u16, ~length, .little);
        try out.writeAll(rest[0..length]);
        rest = rest[length..];
        if (rest.len == 0) break;
    }
    try out.writeInt(u32, std.hash.Crc32.hash(bytes), .little);
    try out.writeInt(u32, @truncate(bytes.len), .little);
}

fn compressed(bytes: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try writeMember(&out.writer, PLAIN, bytes);
    return out.toOwnedSlice();
}

// Reads a file to its end: its decompressed length, or its failure.
fn read(bytes: []const u8, options: gzip.Options) !u64 {
    var gz = try gzip.Decompressor.init(allocator);
    defer gz.deinit();
    var input = std.Io.Reader.fixed(bytes);
    var sink: std.Io.Writer.Discarding = .init(&.{});
    const length = gz.startReader(&input, options).streamRemaining(&sink.writer) catch |err| {
        try std.testing.expectEqual(error.ReadFailed, err);
        const cause = gz.failure().?;
        try std.testing.expectError(cause, gz.finish());
        return cause;
    };
    try std.testing.expectEqual(null, gz.failure());
    try gz.finish();
    return length;
}

test "[unit] - [gzip]: reads every member as one file, whatever its header and the input's pieces" {
    // `gzip -9n` of a block, as a Huffman stream.
    const gnu = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\x03\x73\x72\x75\xf7\xf4\x53\xf0\xf4\xf7\x0b\xe6\x0a\xf1\x0c\xf1\x71" ++
        "\xb5\x4d\xe4\x32\x54\x30\x82\x63\x57\x3f\x17\x88\x24\x00\xea\xdb\xd6\x45\x28\x00\x00\x00";
    var file: std.Io.Writer.Allocating = .init(allocator);
    defer file.deinit();
    try writeMember(&file.writer, FULL, "COM=x\n");
    try writeMember(&file.writer, PLAIN, "");
    try file.writer.writeAll(gnu);
    var gz = try gzip.Decompressor.init(allocator);
    defer gz.deinit();
    // The same storage reads one file after another.
    for ([_]usize{ 0, 1, 7 }) |piece| {
        var buffer: [16]u8 = undefined;
        var pieces: std.testing.Reader = .init(&buffer, &.{.{ .buffer = file.written() }});
        if (piece != 0) pieces.artificial_limit = .limited(piece);
        var whole = std.Io.Reader.fixed(file.written());
        const reader = gz.startReader(if (piece == 0) &whole else &pieces.interface, .{});
        const text = try reader.allocRemaining(allocator, .unlimited);
        defer allocator.free(text);
        try std.testing.expectEqualStrings("COM=x\nBEGIN IONS\nTITLE=a\n1 2\n1 2\n1 2\nEND IONS\n", text);
        try gz.finish();
    }
}

test "[failure] - [gzip]: names what is wrong with a file" {
    var file: std.Io.Writer.Allocating = .init(allocator);
    defer file.deinit();
    try writeMember(&file.writer, FULL, "first");
    const boundary = file.written().len;
    try writeMember(&file.writer, PLAIN, "second");
    const bytes = file.written();
    // A cut between members leaves a whole file, and one byte past it is no member.
    for (0..bytes.len + 1) |length| {
        const result = read(bytes[0..length], .{});
        if (length == boundary) {
            try std.testing.expectEqual(5, try result);
        } else if (length == bytes.len) {
            try std.testing.expectEqual(11, try result);
        } else {
            const expected: gzip.Error = if (length == boundary + 1) error.TrailingInput else error.TruncatedInput;
            try std.testing.expectError(expected, result);
        }
    }
    const Change = struct { at: usize, expected: gzip.Error };
    const checksum = FULL.len;
    const trailer = bytes.len - 8;
    for ([_]Change{
        .{ .at = 0, .expected = error.InvalidData }, // the magic
        .{ .at = 2, .expected = error.InvalidData }, // the method
        .{ .at = 3, .expected = error.InvalidData }, // a reserved flag
        .{ .at = checksum, .expected = error.ChecksumMismatch },
        .{ .at = checksum + 3, .expected = error.InvalidData }, // a stored block's length
        .{ .at = checksum + 7, .expected = error.ChecksumMismatch }, // its bytes
        .{ .at = boundary, .expected = error.TrailingInput },
        .{ .at = trailer, .expected = error.ChecksumMismatch },
        .{ .at = trailer + 3, .expected = error.ChecksumMismatch },
        .{ .at = trailer + 4, .expected = error.ChecksumMismatch }, // the length
        .{ .at = trailer + 7, .expected = error.ChecksumMismatch },
    }) |change| {
        bytes[change.at] ^= 0x80;
        defer bytes[change.at] ^= 0x80;
        try std.testing.expectError(change.expected, read(bytes, .{}));
    }
    try std.testing.expectEqual(11, try read(bytes, .{ .output_bytes = 11 }));
    try std.testing.expectError(error.LimitExceeded, read(bytes, .{ .output_bytes = 10 }));
    try file.writer.splatByteAll(0, 20);
    try std.testing.expectError(error.TrailingInput, read(file.written(), .{}));

    // A name of more than 1 MiB.
    const long = try allocator.alloc(u8, PLAIN.len + 1024 * 1024 + 1);
    defer allocator.free(long);
    @memset(long, 'n');
    @memcpy(long[0..PLAIN.len], PLAIN);
    long[3] = 8;
    try std.testing.expectError(error.InvalidData, read(long, .{}));

    var gz = try gzip.Decompressor.init(allocator);
    defer gz.deinit();
    try std.testing.expectError(error.InvalidState, gz.finish());
    try std.testing.expectEqual(null, gz.failure());
    var failing = std.Io.Reader.failing;
    var buffer: [16]u8 = undefined;
    failing.buffer = &buffer;
    _ = gz.startReader(&failing, .{});
    try std.testing.expectError(error.ReadFailed, gz.finish());
    try std.testing.expectError(error.OutOfMemory, gzip.Decompressor.init(std.testing.failing_allocator));
}

const Route = enum { records, pixels, events, blocks };

// Everything a reader returns, as one hash; a failure's report goes to `report`.
fn digest(route: Route, input: *std.Io.Reader, gz: ?*gzip.Decompressor, report: *std.Io.Writer) !u64 {
    var hash: std.hash.Wyhash = .init(0);
    switch (route) {
        // An imzML reader reads the same document, its arrays kept in it, beside an empty binary
        // file.
        inline .records, .pixels => |kind| {
            var reader = if (kind == .records)
                try mzml.StreamReader.init(allocator, input, .{ .gzip = gz })
            else
                try zmz.imzml.Reader.init(allocator, input, .{ .bytes = &@as([16]u8, @splat(0)) }, .{
                    .uuid = .ignore,
                    .reader = .{ .gzip = gz },
                });
            defer reader.deinit();
            errdefer report.print("{f}", .{reader.diagnostic().?}) catch {};
            var arrays = mzml.DecodedArrays.init(allocator, .{});
            defer arrays.deinit();
            while (if (kind == .records) try reader.nextDecodedRecord(&arrays) else try reader.next(&arrays)) |record| {
                hash.update(record.id);
                hash.update(std.mem.asBytes(&[_]u64{ record.node.start_offset, record.node.end_offset }));
                for (0..arrays.len()) |position| switch (arrays.get(position).?.values) {
                    inline else => |values| hash.update(std.mem.sliceAsBytes(values)),
                };
            }
        },
        .events => {
            var reader = try mzml.Events.init(allocator, input, .{ .gzip = gz });
            defer reader.deinit();
            errdefer report.print("{f}", .{reader.diagnostic().?}) catch {};
            while (try reader.next()) |event| {
                hash.update(std.mem.asBytes(&[_]u64{ event.span.start, event.span.end }));
                if (event.data == .text) hash.update(event.data.text.bytes);
            }
        },
        .blocks => {
            var reader = try mgf.Reader.init(allocator, input, .{ .gzip = gz });
            defer reader.deinit();
            errdefer report.print("{f}", .{reader.diagnostic().?}) catch {};
            hash.update((try reader.header()).bytes);
            while (try reader.next()) |block| hash.update(block.bytes);
            hash.update(reader.trailer().bytes);
        },
    }
    return hash.final();
}

test "[integration] - [gzip]: every reader gives what it gives for the plain file" {
    var gz = try gzip.Decompressor.init(allocator);
    defer gz.deinit();
    var report = std.Io.Writer.fixed(&.{});
    for (std.enums.values(Route)) |route| {
        const plain: []const u8 = if (route == .blocks) PEAKS else INDEXED;
        const file = try compressed(plain);
        defer allocator.free(file);
        var direct = std.Io.Reader.fixed(plain);
        const expected = try digest(route, &direct, null, &report);
        var input = std.Io.Reader.fixed(file);
        try std.testing.expectEqual(expected, try digest(route, gz.startReader(&input, .{}), &gz, &report));
        try gz.finish();
        // Damage is reported by the end of the records, also those of an indexed document, which
        // end before the file does.
        file[file.len - 8] ^= 1;
        input = std.Io.Reader.fixed(file);
        try std.testing.expectError(error.ReadFailed, digest(route, gz.startReader(&input, .{}), &gz, &report));
        try std.testing.expectError(error.ChecksumMismatch, gz.finish());
        // A plain file read with that decompressor in the options is not its file.
        for ([_]bool{ false, true }) |unread| {
            var other = std.Io.Reader.fixed(file[0..100]);
            if (unread) _ = gz.startReader(&other, .{});
            direct = std.Io.Reader.fixed(plain);
            try std.testing.expectEqual(expected, try digest(route, &direct, &gz, &report));
            try std.testing.expectEqual(0, other.seek);
        }
    }
}

test "[failure] - [gzip]: a reader's report names why its gzip input failed" {
    var gz = try gzip.Decompressor.init(allocator);
    defer gz.deinit();
    for (std.enums.values(Route)) |route| {
        const file = try compressed(if (route == .blocks) PEAKS else INDEXED);
        defer allocator.free(file);
        const Case = struct { length: usize, options: gzip.Options = .{}, named: bool = true, expected: []const u8 };
        for ([_]Case{
            .{ .length = 60, .expected = "compressed input is damaged (TruncatedInput)" },
            .{ .length = file.len, .options = .{ .output_bytes = 9 }, .expected = "configured limit exceeded (LimitExceeded)" },
            .{ .length = 60, .named = false, .expected = "input or output operation failed (ReadFailed)" },
        }) |case| {
            var input = std.Io.Reader.fixed(file[0..case.length]);
            var buffer: [256]u8 = undefined;
            var report = std.Io.Writer.fixed(&buffer);
            const source = gz.startReader(&input, case.options);
            try std.testing.expectError(error.ReadFailed, digest(route, source, if (case.named) &gz else null, &report));
            try std.testing.expect(std.mem.indexOf(u8, report.buffered(), case.expected) != null);
            if (case.options.output_bytes == 9)
                try std.testing.expect(std.mem.indexOf(u8, report.buffered(), "limit=decompressed_bytes; maximum=9") != null);
            if (case.named and route != .blocks)
                try std.testing.expect(std.mem.indexOf(u8, report.buffered(), "; stage=input; input_event=") != null);
        }
        // A failure of the file under the decompressor is no damage.
        var failing = std.Io.Reader.failing;
        var empty: [16]u8 = undefined;
        failing.buffer = &empty;
        var buffer: [256]u8 = undefined;
        var report = std.Io.Writer.fixed(&buffer);
        try std.testing.expectError(error.ReadFailed, digest(route, gz.startReader(&failing, .{}), &gz, &report));
        try std.testing.expect(std.mem.indexOf(u8, report.buffered(), "input or output operation failed (ReadFailed)") != null);
    }
}

test "[failure] - [gzip]: every index refuses a gzip file, and no reader takes one for text" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const io = std.testing.io;
    const file = try compressed(INDEXED);
    defer allocator.free(file);
    try dir.dir.writeFile(io, .{ .sub_path = "a.gz", .data = file });
    const handle = try dir.dir.openFile(io, "a.gz", .{});
    defer handle.close(io);
    for ([_]mzml.IndexedReader.Source{ .{ .bytes = file }, .{ .file = .{ .handle = handle, .io = io } } }) |source| {
        var report: ?mzml.Diagnostic = null;
        try std.testing.expectError(error.UnsupportedSource, mzml.IndexedReader.buildWithDiagnostic(allocator, source, .{}, &report));
        try std.testing.expectEqual(.unsupported_source, report.?.id);
        var mgf_report: ?mgf.Diagnostic = null;
        try std.testing.expectError(error.UnsupportedSource, mgf.IndexedReader.buildWithDiagnostic(allocator, source, .{}, &mgf_report));
        try std.testing.expectEqual(.unsupported_source, mgf_report.?.id);
        try std.testing.expectError(error.UnsupportedSource, zmz.imzml.IndexedReader.build(allocator, source, .{ .bytes = "" }, .{}));
    }
    // An index reads its own source, so it leaves a decompressor in its options alone.
    var gz = try gzip.Decompressor.init(allocator);
    defer gz.deinit();
    var other = std.Io.Reader.fixed(file[0..100]);
    _ = gz.startReader(&other, .{});
    for ([_]mzml.IndexedReader.Policy{ .open_embedded, .rebuild }) |policy| {
        var index = try mzml.IndexedReader.build(allocator, .{ .bytes = INDEXED }, .{ .policy = policy, .reader = .{ .gzip = &gz } });
        defer index.deinit();
        var record = (try index.at(allocator, .spectrum, 0)).?;
        record.deinit();
    }
    try std.testing.expectEqual(0, other.seek);
    var report = std.Io.Writer.fixed(&.{});
    for (std.enums.values(Route)) |route| {
        var input = std.Io.Reader.fixed(file);
        const expected: anyerror = if (route == .blocks) error.UnsupportedEncoding else error.InvalidXml;
        try std.testing.expectError(expected, digest(route, &input, null, &report));
    }
}

// Copies the indexed document, records and arrays as they are, or the peak list.
fn copyInto(sink: *std.Io.Writer, which: enum { plain, indexed, blocks }) !void {
    var input = std.Io.Reader.fixed(if (which == .blocks) PEAKS else INDEXED);
    if (which == .blocks) {
        var reader = try mgf.Reader.init(allocator, &input, .{});
        defer reader.deinit();
        var writer = mgf.Writer.init(sink);
        try writer.copy(try reader.header());
        while (try reader.next()) |block| try writer.copy(block);
        try writer.copy(reader.trailer());
        return writer.finish();
    }
    var reader = try mzml.StreamReader.init(allocator, &input, .{});
    defer reader.deinit();
    var writer = if (which == .indexed)
        try mzml.Writer.initIndexed(allocator, sink, .{}, .{})
    else
        try mzml.Writer.init(allocator, sink, .{});
    defer writer.deinit();
    try writer.writeHeader((try reader.readHeader()).*);
    while (try reader.nextItem()) |item| try writer.writeItem(item);
    try writer.finish();
}

test "[integration] - [gzip]: every writer's file decompresses to what it writes plain" {
    var gz = try gzip.Compressor.init(allocator, .fast);
    defer gz.deinit();
    inline for (.{ .plain, .indexed, .blocks }) |which| {
        var plain: std.Io.Writer.Allocating = .init(allocator);
        defer plain.deinit();
        try copyInto(&plain.writer, which);
        var file: std.Io.Writer.Allocating = .init(allocator);
        defer file.deinit();
        try copyInto(try gz.startWriter(&file.writer), which);
        try gz.finishWriter();
        // Zig's decoder reads the file, one member with no optional field.
        try std.testing.expectEqualStrings("\x1f\x8b\x08\x00\x00\x00\x00\x00", file.written()[0..8]);
        var input = std.Io.Reader.fixed(file.written());
        var window: [std.compress.flate.max_window_len]u8 = undefined;
        var std_decoder: std.compress.flate.Decompress = .init(&input, .gzip, &window);
        const text = try std_decoder.reader.allocRemaining(allocator, .unlimited);
        defer allocator.free(text);
        try std.testing.expectEqualStrings(plain.written(), text);
        try std.testing.expectEqual(plain.written().len, try read(file.written(), .{}));
    }
}

test "[failure] - [gzip]: a full sink fails the write, and the storage starts over" {
    var gz = try gzip.Compressor.init(allocator, .dense);
    defer gz.deinit();
    try std.testing.expectError(error.InvalidState, gz.finishWriter());
    var small: [40]u8 = undefined;
    for ([_]usize{ 4, small.len }) |room| {
        var full = std.Io.Writer.fixed(small[0..room]);
        if (gz.startWriter(&full)) |writer| {
            try writer.writeAll("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ");
            try std.testing.expectError(error.WriteFailed, gz.finishWriter());
        } else |err| try std.testing.expectEqual(error.WriteFailed, err);
        try std.testing.expectError(error.InvalidState, gz.finishWriter());
    }
    // More than the compressor holds at once, so a write fails before the end.
    var noise: [128 * 1024]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(1);
    prng.random().bytes(&noise);
    var full = std.Io.Writer.fixed(&small);
    try std.testing.expectError(error.WriteFailed, (try gz.startWriter(&full)).writeAll(&noise));
    try std.testing.expectError(error.WriteFailed, gz.finishWriter());

    var file: std.Io.Writer.Allocating = .init(allocator);
    defer file.deinit();
    _ = try gz.startWriter(&file.writer);
    try gz.finishWriter();
    try std.testing.expectEqual(0, try read(file.written(), .{}));
    try std.testing.expectError(error.OutOfMemory, gzip.Compressor.init(std.testing.failing_allocator, .fast));
}
