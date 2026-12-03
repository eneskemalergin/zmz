//! Exposes the public MGF (Mascot Generic Format) library API: a reader that keeps every line as
//! written and reads values on request, a writer, and an index by position and title.

pub const Reader = @import("reader.zig");
pub const Writer = @import("writer.zig");
pub const IndexedReader = @import("indexed_reader.zig");
pub const Block = @import("block.zig");
pub const Diagnostic = @import("diagnostic.zig");
pub const Line = Block.Line;
pub const Kind = Block.Kind;
pub const Param = Block.Param;
pub const Precursor = Block.Precursor;
pub const PeakOutput = Block.PeakOutput;
pub const Range = Block.Range;
