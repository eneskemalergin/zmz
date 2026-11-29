//! Streams MGF from a `std.Io.Reader`: the header (every line before the first `BEGIN IONS`), then
//! each block with the lines before it, then the trailer. Every byte is kept: a block's bytes run
//! from its first leading line through its `END IONS` line ending. Memory is bounded by the largest
//! block and the header, under `Limits`.
//!
//! A `BEGIN IONS` inside a block or an `END IONS` outside one is InvalidStructure; the input ending
//! inside a block is TruncatedSource; each saves a `Diagnostic` and the first error sticks.

const std = @import("std");
const Block = @import("block.zig");
const Diagnostic = @import("diagnostic.zig");

const Reader = @This();

pub const Limits = struct {
    /// Bytes in one line, its line ending included.
    line_bytes: usize = 1024 * 1024,
    /// Bytes in one block, its leading lines included.
    block_bytes: usize = 256 * 1024 * 1024,
    /// Lines in one block, its leading lines included.
    lines: usize = 16_000_000,
    /// Bytes in the header, and separately in the trailer.
    header_bytes: usize = 64 * 1024 * 1024,
};

pub const Options = struct { limits: Limits = .{} };

pub const Error = error{ OutOfMemory, ReadFailed, LimitExceeded, InvalidStructure, TruncatedSource, FailedState };

const Part = struct {
    bytes: std.ArrayList(u8) = .empty,
    spans: std.ArrayList(Block.Span) = .empty,
    block: Block = .{ .bytes = &.{}, .spans = &.{}, .peak_count = 0, .first_line = 1, .offset = 0 },

    fn deinit(self: *Part, allocator: std.mem.Allocator) void {
        self.bytes.deinit(allocator);
        self.spans.deinit(allocator);
    }

    fn clear(self: *Part) void {
        self.bytes.clearRetainingCapacity();
        self.spans.clearRetainingCapacity();
    }

    fn finish(self: *Part, first_line: u64, offset: u64) *Block {
        var peaks: usize = 0;
        for (self.spans.items) |span| peaks += @intFromBool(span.kind == .peak);
        self.block = .{ .bytes = self.bytes.items, .spans = self.spans.items, .peak_count = peaks, .first_line = first_line, .offset = offset };
        return &self.block;
    }
};

const State = enum { start, between, in_block, done, failed };

allocator: std.mem.Allocator,
input: *std.Io.Reader,
options: Options,
state: State = .start,
head: Part = .{},
current: Part = .{},
tail: Part = .{},
/// The number of the next line to read, and the input offset of its first byte.
line_number: u64 = 1,
offset: u64 = 0,
failure: ?Diagnostic = null,

/// Call deinit even after a failure.
pub fn init(allocator: std.mem.Allocator, input: *std.Io.Reader, options: Options) error{InvalidOptions}!Reader {
    const limits = options.limits;
    // Line spans are 32 bits.
    if (limits.block_bytes > std.math.maxInt(u32) or limits.header_bytes > std.math.maxInt(u32) or
        limits.line_bytes == 0 or limits.lines == 0) return error.InvalidOptions;
    return .{ .allocator = allocator, .input = input, .options = options };
}

pub fn deinit(self: *Reader) void {
    self.head.deinit(self.allocator);
    self.current.deinit(self.allocator);
    self.tail.deinit(self.allocator);
    self.* = undefined;
}

/// The lines before the first block, read on the first call.
pub fn header(self: *Reader) Error!*Block {
    if (self.state == .start) try self.readHeader();
    if (self.state == .failed) return error.FailedState;
    return &self.head.block;
}

/// The next block, valid until the next call or deinit; null at the end of the input.
pub fn next(self: *Reader) Error!?*Block {
    if (self.state == .start) try self.readHeader();
    switch (self.state) {
        .failed => return error.FailedState,
        .done => return null,
        .start => unreachable,
        .between => {
            self.current.clear();
            const first_line = self.line_number;
            const offset = self.offset;
            if (!try self.readLeading()) {
                std.mem.swap(Part, &self.current, &self.tail);
                _ = self.tail.finish(first_line, offset);
                self.state = .done;
                return null;
            }
            self.current.block.first_line = first_line;
            self.current.block.offset = offset;
        },
        .in_block => {},
    }
    return try self.readBlock();
}

/// The lines after the last block; empty until next() has returned null.
pub fn trailer(self: *Reader) *Block {
    return &self.tail.block;
}

/// The first failure of reading, if any.
pub fn diagnostic(self: *const Reader) ?Diagnostic {
    return self.failure;
}

fn readHeader(self: *Reader) Error!void {
    while (try self.readLine(&self.head, self.options.limits.header_bytes, .header_bytes)) |kind_line| {
        const kind = Block.classify(kind_line.text, false);
        if (kind == .end) return self.fail(error.InvalidStructure, kind_line, .none);
        if (kind == .begin) {
            // The marker starts the first block; it leaves the header's bytes.
            self.current.clear();
            try self.current.bytes.appendSlice(self.allocator, self.head.bytes.items[kind_line.start..]);
            try self.current.spans.append(self.allocator, .{ .start = kind_line.text_start - kind_line.start, .len = @intCast(kind_line.text.len), .kind = .begin });
            self.head.bytes.shrinkRetainingCapacity(kind_line.start);
            _ = self.head.finish(1, 0);
            self.current.block.first_line = kind_line.number;
            self.current.block.offset = kind_line.offset;
            self.state = .in_block;
            return;
        }
        try self.head.spans.append(self.allocator, .{ .start = kind_line.text_start, .len = @intCast(kind_line.text.len), .kind = kind });
    }
    _ = self.head.finish(1, 0);
    _ = self.tail.finish(self.line_number, self.offset);
    self.state = .done;
}

// Reads the lines before a block's marker into `current`; false at the end of input.
fn readLeading(self: *Reader) Error!bool {
    while (try self.readLine(&self.current, self.options.limits.block_bytes, .block_bytes)) |found| {
        const kind = Block.classify(found.text, false);
        if (kind == .end) return self.fail(error.InvalidStructure, found, .none);
        try self.appendSpan(found, kind);
        if (kind == .begin) return true;
    }
    return false;
}

fn readBlock(self: *Reader) Error!*Block {
    while (try self.readLine(&self.current, self.options.limits.block_bytes, .block_bytes)) |found| {
        const kind = Block.classify(found.text, true);
        if (kind == .begin) return self.fail(error.InvalidStructure, found, .none);
        try self.appendSpan(found, kind);
        if (kind == .end) {
            self.state = .between;
            return self.current.finish(self.current.block.first_line, self.current.block.offset);
        }
    }
    return self.fail(error.TruncatedSource, null, .none);
}

fn appendSpan(self: *Reader, found: RawLine, kind: Block.Kind) Error!void {
    const limit = self.options.limits.lines;
    if (self.current.spans.items.len == limit)
        return self.fail(error.LimitExceeded, found, .{ .limit = .{ .name = .lines, .maximum = limit, .needed = limit + 1 } });
    try self.current.spans.append(self.allocator, .{ .start = found.text_start, .len = @intCast(found.text.len), .kind = kind });
}

const RawLine = struct {
    /// Where the line's bytes start in its part, and where its text starts (after a byte-order mark).
    start: u32,
    text_start: u32,
    text: []const u8,
    number: u64,
    offset: u64,
};

// Appends one line's bytes to `part`; null at the end of input with nothing read.
fn readLine(self: *Reader, part: *Part, budget: usize, budget_name: Diagnostic.Limit) Error!?RawLine {
    const list = &part.bytes;
    const start = list.items.len;
    const line_limit = self.options.limits.line_bytes;
    while (true) {
        const available = self.input.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return self.fail(error.ReadFailed, null, .none),
        };
        const newline = std.mem.indexOfScalar(u8, available, '\n');
        const take = if (newline) |at| at + 1 else available.len;
        const line_len = list.items.len - start + take;
        if (line_len > line_limit)
            return self.fail(error.LimitExceeded, null, .{ .limit = .{ .name = .line_bytes, .maximum = line_limit } });
        if (list.items.len + take > budget)
            return self.fail(error.LimitExceeded, null, .{ .limit = .{ .name = budget_name, .maximum = budget } });
        try list.appendSlice(self.allocator, available[0..take]);
        self.input.toss(take);
        if (newline != null) break;
    }
    const end = list.items.len;
    if (end == start) return null;
    var text_end = end;
    if (list.items[text_end - 1] == '\n') text_end -= 1;
    if (text_end > start and list.items[text_end - 1] == '\r') text_end -= 1;
    var text_start = start;
    if (self.offset == 0 and std.mem.startsWith(u8, list.items[start..text_end], "\xEF\xBB\xBF")) text_start += 3;
    const found: RawLine = .{
        .start = @intCast(start),
        .text_start = @intCast(text_start),
        .text = list.items[text_start..text_end],
        .number = self.line_number,
        .offset = self.offset,
    };
    self.line_number += 1;
    self.offset += end - start;
    return found;
}

fn fail(self: *Reader, err: anytype, at: ?RawLine, detail: Diagnostic.Detail) @TypeOf(err) {
    if (self.failure == null) self.failure = .{
        .id = Diagnostic.idOf(err),
        .code = err,
        .operation = .read,
        .line = if (at) |found| found.number else self.line_number,
        .offset = if (at) |found| found.offset else self.offset,
        .detail = detail,
    };
    self.state = .failed;
    return err;
}
