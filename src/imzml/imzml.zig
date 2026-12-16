//! Exposes the public imzML library API. An imzML data set is two files: an mzML document, which
//! `zmz.mzml` reads and writes, and a binary file that holds the arrays. This namespace reads the
//! imaging parameters of the document's nodes as typed values, reads arrays from the binary file
//! (`Ibd`), reads a pair forward (`Reader`), finds spectra by pixel (`IndexedReader`), and writes a
//! pair (`Writer`).

const parameters = @import("parameters.zig");

pub const Terms = parameters.Terms;
pub const Uuid = @import("uuid.zig").Uuid;
pub const Mode = parameters.Mode;
pub const Checksums = parameters.Checksums;
pub const Image = parameters.Image;
pub const Position = parameters.Position;
pub const External = @import("external.zig");
pub const Ibd = @import("ibd.zig");
pub const Reader = @import("reader.zig");
pub const IndexedReader = @import("indexed_reader.zig");
pub const Writer = @import("writer.zig");
pub const Diagnostic = @import("diagnostic.zig");
pub const Error = parameters.Error;

pub const uuid = parameters.uuid;
pub const mode = parameters.mode;
pub const checksums = parameters.checksums;
pub const image = parameters.image;
pub const imageOf = parameters.imageOf;
pub const position = parameters.position;
