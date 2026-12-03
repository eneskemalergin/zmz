//! Tests indexed lookup and opening across file refills, in UTF-8 and UTF-16.

const std = @import("std");
const mzml = @import("zmz").mzml;
const support = @import("support.zig");

test "[integration] - [mzML indexed lookup]: crosses file refills with UTF-16 and wrapped payloads" {
    const allocator = std.testing.allocator;
    const spaces: [65537]u8 = @splat(' ');
    const split = comptime std.mem.indexOf(u8, support.SPECTRUM, "<binary>").? + "<binary>".len;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    for ([_]usize{ 65534, 65535, 65536, 65537 }) |padding| {
        var source: std.Io.Writer.Allocating = .init(allocator);
        defer source.deinit();
        try source.writer.writeAll(support.HEADER ++ "<spectrumList count='1' defaultDataProcessingRef='dp'>");
        try source.writer.writeAll(support.SPECTRUM[0..split]);
        try source.writer.writeAll(spaces[0..padding]);
        try source.writer.writeAll("\r\n&#x9;" ++ support.SPECTRUM[split..] ++ "</spectrumList></run></mzML>");
        for ([_]?std.builtin.Endian{ null, .little, .big }) |endian| {
            const encoded = try allocator.alloc(u8, if (endian != null) 2 + source.written().len * 2 else source.written().len);
            defer allocator.free(encoded);
            if (endian) |order| support.utf16(encoded, source.written(), order) else @memcpy(encoded, source.written());
            const file = try directory.dir.createFile(std.testing.io, "refills.mzML", .{ .read = true });
            defer file.close(std.testing.io);
            try file.writeStreamingAll(std.testing.io, encoded);
            for ([_]mzml.StreamReader.Payload{ .retain, .skip }) |payload| {
                var input = std.Io.Reader.fixed(encoded);
                var reader = try mzml.StreamReader.init(allocator, &input, .{ .payload = payload });
                defer reader.deinit();
                const expected = (try reader.nextRecord()).?;
                for ([_]mzml.IndexedReader.Source{ .{ .bytes = encoded }, .{ .file = .{ .handle = file, .io = std.testing.io } } }) |indexed_source| {
                    var index = try mzml.IndexedReader.build(allocator, indexed_source, .{ .policy = .rebuild, .reader = .{ .payload = payload } });
                    defer index.deinit();
                    const span: usize = @intCast(index.entryAt(0).?.end - index.entryAt(0).?.start);
                    index.options.record_span_bytes = span - 1;
                    try std.testing.expectError(error.LimitExceeded, index.at(allocator, .spectrum, 0));
                    try std.testing.expectEqual(.record_span_bytes, index.diagnostic().?.detail.limit.name);
                    index.options.record_span_bytes = span;
                    var record = (try index.byId(allocator, expected.id)).?;
                    defer record.deinit();
                    try std.testing.expectEqualDeep(expected, record.value);
                    var output = mzml.DecodedArrays.init(allocator, .{});
                    defer output.deinit();
                    var decoded = (try index.atDecoded(allocator, .spectrum, 0, &output)).?;
                    defer decoded.deinit();
                    try std.testing.expectEqual(@as(usize, 2), output.len());
                    try std.testing.expectEqualSlices(f64, &.{1}, output.get(0).?.values.float64);
                    try std.testing.expectEqualSlices(f64, &.{1}, output.get(1).?.values.float64);
                    if (payload == .retain) {
                        try support.expectDecodedRecord(record.value, index.header().groups, decoded.value, &output);
                        var arrays = record.value.arrays(index.header().groups);
                        var value: [1]f64 = undefined;
                        _ = try (try arrays.next()).?.decode(f64, &value, .{ .wire = &.{}, .transformed = &.{} });
                        try std.testing.expectEqual(@as(f64, 1), value[0]);
                    }
                }
            }
        }
    }
}

test "[integration] - [mzML index]: opens indented encoded targets and restores list namespaces" {
    const allocator = std.testing.allocator;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    for ([_]?std.builtin.Endian{ null, .little, .big }) |endian| {
        for ([_]bool{ false, true }) |padded| {
            for (0..2) |spectra| {
                const document = try support.indentedDocument(allocator, endian, padded, spectra);
                defer allocator.free(document.bytes);
                const bytes = document.bytes;
                const spectrum_start = document.spectrum_start;
                const chromatogram_start = document.chromatogram_start;
                const index_start = document.index_start;
                const file = try directory.dir.createFile(std.testing.io, "opening.mzML", .{ .read = true });
                defer file.close(std.testing.io);
                try file.writeStreamingAll(std.testing.io, bytes);
                for ([_]mzml.IndexedReader.Source{ .{ .bytes = bytes }, .{ .file = .{ .handle = file, .io = std.testing.io } } }) |indexed_source| {
                    var opened = try mzml.IndexedReader.build(allocator, indexed_source, .{});
                    defer opened.deinit();
                    var rebuilt = try mzml.IndexedReader.build(allocator, .{ .bytes = bytes }, .{ .policy = .rebuild });
                    defer rebuilt.deinit();
                    try std.testing.expectEqual(spectra + 1, opened.entryCount());
                    for (0..opened.entryCount()) |position| {
                        const entry = opened.entryAt(position).?;
                        var actual = (try opened.at(allocator, entry.kind, 0)).?;
                        defer actual.deinit();
                        var expected = (try rebuilt.at(allocator, entry.kind, 0)).?;
                        defer expected.deinit();
                        try support.expectNode(expected.value.node, actual.value.node);
                        try std.testing.expectEqual(expected.value.node.start_offset, actual.value.node.start_offset);
                        try std.testing.expectEqual(expected.value.node.end_offset, actual.value.node.end_offset);
                        var output = mzml.DecodedArrays.init(allocator, .{});
                        defer output.deinit();
                        var decoded = (try opened.byIdDecoded(allocator, entry.id, &output)).?;
                        defer decoded.deinit();
                        try support.expectDecodedRecord(actual.value, opened.header().groups, decoded.value, &output);
                    }
                    if (spectra != 0) try support.expectBuildLimit(indexed_source, .{
                        .policy = .open_embedded,
                        .record_span_bytes = chromatogram_start - spectrum_start - 1,
                    }, .record_span_bytes);
                    try support.expectBuildLimit(indexed_source, .{
                        .policy = .open_embedded,
                        .index_bytes = bytes.len - index_start - 1,
                    }, .index_bytes);
                }
            }
        }
    }
}
