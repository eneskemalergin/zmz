//! The library suites, built as one test executable per group so the build runs the groups in
//! parallel; `suite_group` names the group. Each suite keeps its own file and fixtures.

const group = @import("suite_group").name;

comptime {
    if (is("indexing")) {
        _ = @import("mzml/test_indexing.zig");
    } else if (is("lookup")) {
        _ = @import("mzml/test_encoded_lookup.zig");
        _ = @import("mgf/test_mgf.zig");
        _ = @import("imzml/test_imzml.zig");
        _ = @import("imzml/test_pair.zig");
        _ = @import("imzml/test_fuzz.zig");
        _ = @import("imzml/test_index.zig");
        _ = @import("imzml/test_writer.zig");
    } else if (is("reading")) {
        _ = @import("mzml/test_reader.zig");
        _ = @import("mzml/test_events.zig");
        _ = @import("mzml/test_metadata.zig");
        _ = @import("mzml/test_zstd.zig");
    } else if (is("writing")) {
        _ = @import("mzml/test_writing.zig");
        _ = @import("binary/test_codecs.zig");
        _ = @import("binary/test_numpress.zig");
        _ = @import("binary/test_zstd.zig");
        _ = @import("binary/test_gzip.zig");
    } else if (is("building")) {
        _ = @import("mzml/test_construction.zig");
        _ = @import("mzml/test_ownership.zig");
        _ = @import("cv/test_cv.zig");
        _ = package;
    } else @compileError("unknown suite group: " ++ group);
}

fn is(comptime name: []const u8) bool {
    return comptime std.mem.eql(u8, group, name);
}

const std = @import("std");
const zmz = @import("zmz");

// Package-level tests, in one group only.
const package = struct {
    test "[unit] - [package]: reports the version build.zig.zon declares" {
        var buffer: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "{f}", .{zmz.version});
        try std.testing.expectEqualStrings(@import("declared_version").text, text);
    }

    test "[unit] - [package]: names shared modules at the root and in the mzML namespace alike" {
        inline for (.{ "cv", "base64", "zlib", "zstd", "numpress", "arrays", "sha1" }) |name|
            try std.testing.expect(@field(zmz, name) == @field(zmz.mzml, name));
    }

    test "[unit] - [package]: keeps every published diagnostic number" {
        // The table in the wiki's Errors and diagnostics page; a published number is never reused.
        const published = [_]struct { []const u8, u16 }{
            .{ "out_of_memory", 1 },              .{ "limit_exceeded", 2 },           .{ "xml_encoding_unavailable", 3 },
            .{ "array_encoding_unavailable", 4 }, .{ "missing_attribute", 5 },        .{ "invalid_base64", 6 },
            .{ "decoded_size_mismatch", 7 },      .{ "invalid_index", 8 },            .{ "write_failed", 9 },
            .{ "array_decode_failed", 10 },       .{ "invalid_xml", 11 },             .{ "invalid_structure", 12 },
            .{ "invalid_value", 13 },             .{ "invalid_state", 14 },           .{ "invalid_options", 15 },
            .{ "size_overflow", 16 },             .{ "buffer_error", 17 },            .{ "missing_payload", 18 },
            .{ "group_error", 19 },               .{ "array_declaration_error", 20 }, .{ "missing_index", 21 },
            .{ "duplicate_id", 22 },              .{ "ambiguous_id", 23 },            .{ "source_changed", 24 },
            .{ "unsupported_source", 25 },        .{ "truncated_source", 26 },        .{ "io_failed", 27 },
            .{ "canceled", 28 },                  .{ "count_mismatch", 29 },          .{ "source_failed", 31 },
            .{ "pair_mismatch", 32 },             .{ "checksum_mismatch", 33 },       .{ "input_decompression_failed", 34 },
        };
        const Id = zmz.mzml.Diagnostic.Id;
        try std.testing.expectEqual(published.len, std.meta.fields(Id).len);
        for (published) |entry| {
            const id = std.meta.stringToEnum(Id, entry[0]) orelse return error.MissingId;
            try std.testing.expectEqual(entry[1], @intFromEnum(id));
        }
        try std.testing.expectEqual(null, std.enums.fromInt(Id, 30));
        // Every format shares the numbers.
        try std.testing.expect(zmz.mzml.Diagnostic.Id == zmz.mgf.Diagnostic.Id);
        try std.testing.expect(zmz.mzml.Diagnostic.Id == zmz.imzml.Diagnostic.Id);
    }
};
