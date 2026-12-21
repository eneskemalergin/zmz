//! Exposes the package's format modules and the modules they share. Targets are little-endian and
//! 64-bit: array bytes are used in place, with no byte swapping, and any size or offset a file
//! gives fits a `usize`.

const std = @import("std");
const builtin = @import("builtin");

pub const mzml = @import("mzml/mzml.zig");
pub const mgf = @import("mgf/mgf.zig");
pub const imzml = @import("imzml/imzml.zig");

// Shared by every format; `zmz.mzml` re-exports the same declarations, which its types use.
pub const cv = @import("cv/cv.zig");
pub const base64 = @import("binary/base64.zig");
pub const zlib = @import("binary/zlib.zig");
pub const zstd = @import("binary/zstd.zig");
pub const numpress = @import("binary/numpress.zig");
pub const arrays = @import("binary/arrays.zig");
pub const sha1 = @import("binary/sha1.zig");

/// The package version, as build.zig.zon declares it.
pub const version: std.SemanticVersion = std.SemanticVersion.parse(@import("package_options").version) catch
    @compileError("build.zig.zon's version is not a semantic version");

comptime {
    if (builtin.cpu.arch.endian() != .little) @compileError("zmz supports little-endian targets only");
    if (@bitSizeOf(usize) != 64) @compileError("zmz supports 64-bit targets only");
}

// --- Tests ---

test {
    _ = @import("binary/core.zig");
    _ = @import("binary/zlib.zig");
    _ = @import("binary/zstd.zig");
    _ = @import("cv/source.zig");
    _ = @import("mzml/decoded_arrays.zig");
    _ = @import("id_index.zig");
    _ = @import("text_table.zig");
    _ = @import("number.zig");
    _ = @import("input.zig");
    _ = @import("mgf/block.zig");
    _ = @import("mgf/decimal.zig");
    _ = @import("imzml/ibd.zig");
    _ = @import("imzml/indexed_reader.zig");
    _ = @import("mzml/internal/reader_engine.zig");
    _ = @import("mzml/indexed_reader.zig");
    _ = @import("mzml/internal/arena.zig");
    _ = @import("xml/mzml_adapter.zig");
}
