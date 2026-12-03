//! The library suites, built as one test executable per group so the build runs the groups in
//! parallel; `suite_group` names the group. Each suite keeps its own file and fixtures.

const group = @import("suite_group").name;

comptime {
    if (is("indexing")) {
        _ = @import("mzml/test_indexing.zig");
    } else if (is("lookup")) {
        _ = @import("mzml/test_encoded_lookup.zig");
        _ = @import("mgf/test_mgf.zig");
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
        inline for (.{ "cv", "base64", "zlib", "numpress", "arrays", "sha1" }) |name|
            try std.testing.expect(@field(zmz, name) == @field(zmz.mzml, name));
    }
};
