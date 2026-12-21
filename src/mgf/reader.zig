//! Streams MGF from a `std.Io.Reader`: the header (every line before the first `BEGIN IONS`), then
//! each block with the lines before it, then the trailer. Every byte is kept: a block's bytes run
//! from its first leading line through its `END IONS` line ending. Memory is the largest block and
//! the header, under `Limits`; lines are found in the input's buffer, many per refill, and copied
//! into the block once.
//!
//! A `BEGIN IONS` inside a block or an `END IONS` outside one is InvalidStructure; the input ending
//! inside a block is TruncatedSource; input that starts with a UTF-16 or UTF-32 byte-order mark, or
//! as a gzip file does, is UnsupportedEncoding. Each saves a `Diagnostic`, and the first error
//! sticks. A call made while another runs, from the input reader or the allocator, returns
//! InvalidState and changes nothing, the diagnostic included.

const std = @import("std");
const zlib = @import("../binary/zlib.zig");
const Block = @import("block.zig");
const Diagnostic = @import("diagnostic.zig");

const Reader = @This();

pub const Limits = struct {
    /// Bytes in one line, its line ending included; at most 1 GiB.
    line_bytes: usize = 1024 * 1024,
    /// Bytes in one block, its leading lines included, and in the trailer.
    block_bytes: usize = 256 * 1024 * 1024,
    /// Lines in one block, its leading lines included, in the header, and in the trailer.
    lines: usize = 16_000_000,
    /// Bytes in the header.
    header_bytes: usize = 64 * 1024 * 1024,
};

pub const Options = struct {
    limits: Limits = .{},
    /// The decompressor whose `startReader` returned the input, kept in place while reading, so
    /// that the diagnostic of a damaged gzip file, whose reads return `ReadFailed`, names the
    /// cause. Ignored for other inputs.
    gzip: ?*zlib.gzip.Decompressor = null,
};

pub const Error = error{
    OutOfMemory,
    ReadFailed,
    LimitExceeded,
    InvalidStructure,
    TruncatedSource,
    UnsupportedEncoding,
    FailedState,
    InvalidState,
};

const Part = struct {
    bytes: std.ArrayList(u8) = .empty,
    params: std.ArrayList(Block.Param) = .empty,
    builder: Block.Builder = .init(false),
    first_line: u64 = 1,
    offset: u64 = 0,
    block: Block = .{ .bytes = &.{}, .params = &.{}, .line_count = 0, .peak_count = 0, .first_line = 1, .offset = 0 },

    fn deinit(self: *Part, allocator: std.mem.Allocator) void {
        self.bytes.deinit(allocator);
        self.params.deinit(allocator);
    }

    fn reset(self: *Part, in_block: bool, first_line: u64, offset: u64) void {
        self.bytes.clearRetainingCapacity();
        self.params.clearRetainingCapacity();
        self.builder = .init(in_block);
        self.first_line = first_line;
        self.offset = offset;
    }

    fn finish(self: *Part) *Block {
        self.block = self.builder.block(self.bytes.items, self.params.items, self.first_line, self.offset);
        return &self.block;
    }
};

const Stage = enum { start, header, leading, in_block, done, failed };
const Which = enum { head, current };

allocator: std.mem.Allocator,
input: *std.Io.Reader,
options: Options,
stage: Stage = .start,
head: Part = .{},
current: Part = .{},
tail: Part = .{},
// The number of the next line, and the input offset of the next unread byte.
line_number: u64 = 1,
offset: u64 = 0,
// A line begun in the part's bytes at `pending` whose end is not read yet; `pending_cr` when its
// bytes end with a CR that an LF may still follow.
pending: ?usize = null,
pending_cr: bool = false,
failure: ?Diagnostic = null,
// Set while `header` or `next` runs, so that a call made from the caller's code it runs is refused.
active: bool = false,

// The largest `line_bytes` accepted: 1 GiB.
const MAX_LINE_BYTES = 1 << 30;

/// Call deinit even after a failure.
pub fn init(allocator: std.mem.Allocator, input: *std.Io.Reader, options: Options) error{InvalidOptions}!Reader {
    const limits = options.limits;
    // Offsets in a part, line indexes, and the lengths in a line are 32 bits.
    if (limits.block_bytes > std.math.maxInt(u32) or limits.header_bytes > std.math.maxInt(u32) or
        limits.line_bytes > MAX_LINE_BYTES or limits.lines > std.math.maxInt(u32) or limits.line_bytes == 0 or
        limits.lines == 0) return error.InvalidOptions;
    const gzip = zlib.gzip.Decompressor.behind(input, options.gzip);
    return .{ .allocator = allocator, .input = input, .options = .{ .limits = limits, .gzip = gzip } };
}

pub fn deinit(self: *Reader) void {
    self.head.deinit(self.allocator);
    self.current.deinit(self.allocator);
    self.tail.deinit(self.allocator);
    self.* = undefined;
}

/// The lines before the first block, read on the first call.
pub fn header(self: *Reader) Error!*Block {
    try self.enter();
    defer self.active = false;
    if (self.stage == .start) try self.readHeader();
    if (self.stage == .failed) return error.FailedState;
    return &self.head.block;
}

/// The next block, valid until the next call or deinit; null at the end of the input.
pub fn next(self: *Reader) Error!?*Block {
    try self.enter();
    defer self.active = false;
    if (self.stage == .start) try self.readHeader();
    switch (self.stage) {
        .failed => return error.FailedState,
        .done => return null,
        .leading => self.current.reset(false, self.line_number, self.offset),
        .in_block => {},
        .start, .header => unreachable,
    }
    if (try self.guard(self.run(.current))) return self.current.finish();
    // The input ended before a marker: the lines read are the trailer.
    std.mem.swap(Part, &self.current, &self.tail);
    _ = self.tail.finish();
    self.stage = .done;
    return null;
}

fn enter(self: *Reader) error{InvalidState}!void {
    if (self.active) return error.InvalidState;
    self.active = true;
}

/// The lines after the last block; empty until next() has returned null.
pub fn trailer(self: *Reader) *Block {
    return &self.tail.block;
}

pub fn diagnostic(self: *const Reader) ?Diagnostic {
    return self.failure;
}

fn readHeader(self: *Reader) Error!void {
    self.head.reset(false, 1, 0);
    self.stage = .header;
    if (!try self.guard(self.run(.head))) {
        // No block: the header is the whole input, and the trailer is empty.
        _ = self.head.finish();
        self.tail.reset(false, self.line_number, self.offset);
        _ = self.tail.finish();
        self.stage = .done;
    }
}

fn partOf(self: *Reader, which: Which) *Part {
    return if (which == .head) &self.head else &self.current;
}

fn budgetOf(self: *const Reader, which: Which) struct { bytes: usize, name: Diagnostic.Limit } {
    return if (which == .head)
        .{ .bytes = self.options.limits.header_bytes, .name = .header_bytes }
    else
        .{ .bytes = self.options.limits.block_bytes, .name = .block_bytes };
}

// Reads lines into the part until the header meets its first `BEGIN IONS` (which starts `current`
// and ends the header) or a block's `END IONS`; true then, false at the end of input.
fn run(self: *Reader, start_which: Which) Error!bool {
    var which = start_which;
    while (true) {
        if (self.pending != null) {
            switch (try self.continuePending(which)) {
                .more => continue,
                .eof => return self.atEnd(which),
                .line => |line| {
                    try self.checkPending(which, line);
                    if (try self.handle(&which, line)) return true;
                    continue;
                },
            }
        }
        const available = self.input.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => return self.atEnd(which),
            error.ReadFailed => return self.fail(error.ReadFailed, self.line_number, self.offset, .none),
        };
        var position: usize = 0;
        while (position < available.len) {
            if (self.stage == .in_block and std.ascii.isDigit(available[position])) {
                position = self.addPeaks(available, position);
                if (position == available.len) break;
            }
            const found = Block.findBreak(available, position);
            const at = found orelse break;
            // A CR that ends the buffer may be followed by an LF in the next one.
            if (available[at] == '\r' and at + 1 == available.len) break;
            const end: usize = if (available[at] == '\r' and available[at + 1] == '\n') at + 2 else at + 1;
            if (end - position > self.options.limits.line_bytes) return self.lineLimit(end - position);
            const part = self.partOf(which);
            const line = self.rawLine(available[position..at], part.bytes.items.len + position, end - position);
            // The header's first marker starts a block in `current`, so copy what came before it.
            if (which == .head and Block.classify(stripBom(line).text, false) == .begin) {
                try self.copy(which, available[0..position]);
                _ = self.head.finish();
                self.current.reset(true, line.number, line.input_offset);
                self.advance(end - position);
                _ = try self.addLine(&self.current, .{
                    .text = line.text,
                    .part_start = 0,
                    .line_end = end - position,
                    .input_offset = line.input_offset,
                    .number = line.number,
                });
                try self.copy(.current, available[position..end]);
                self.input.toss(end);
                self.stage = .in_block;
                return true;
            }
            try self.checkBudget(which, part.bytes.items.len + end, line.number, line.input_offset);
            self.advance(end - position);
            const stop = try self.handle(&which, line);
            position = end;
            if (stop) {
                try self.copy(which, available[0..position]);
                self.input.toss(position);
                return true;
            }
        }
        // The rest is a line whose end is not here yet; it counts against the part's budget once
        // complete (checkPending), when it is known whether it is the header's first marker.
        try self.checkBudget(which, self.partOf(which).bytes.items.len + position, self.line_number, self.offset);
        try self.copy(which, available[0..position]);
        if (position < available.len) {
            const part = self.partOf(which);
            if (available.len - position > self.options.limits.line_bytes) return self.lineLimit(available.len - position);
            self.pending = part.bytes.items.len;
            try self.copy(which, available[position..]);
            self.pending_cr = available[available.len - 1] == '\r';
        }
        self.input.toss(available.len);
    }
}

// Adds the run of peak lines at `position` to the current block and returns where it ends. The line
// after it is read on its own, which also reports a limit that one crosses.
fn addPeaks(self: *Reader, available: []const u8, position: usize) usize {
    const limits = self.options.limits;
    const part = &self.current;
    const room = limits.block_bytes -| part.bytes.items.len;
    if (position >= room) return position;
    const peaks = Block.peakRun(available[0..@min(available.len, room)], position, limits.line_bytes, limits.lines - part.builder.lines);
    const start = part.bytes.items.len + position;
    part.builder.addPeaks(@intCast(peaks.lines), @intCast(start), @intCast(start + (peaks.end - position)));
    self.line_number += peaks.lines;
    self.offset += peaks.end - position;
    return peaks.end;
}

const RawLine = struct {
    // The text with a byte-order mark not yet removed, its start and end in the part's bytes,
    // the input offset of its first byte, and its line number.
    text: []const u8,
    part_start: usize,
    line_end: usize,
    input_offset: u64,
    number: u64,
};

// The next line, of `len` bytes with its ending, which the part's bytes hold from `start` on.
inline fn rawLine(self: *const Reader, text: []const u8, start: usize, len: usize) RawLine {
    return .{ .text = text, .part_start = start, .line_end = start + len, .input_offset = self.offset, .number = self.line_number };
}

const Continued = union(enum) { more, eof, line: RawLine };

// Reads more of the pending line; a line once its end is found.
fn continuePending(self: *Reader, which: Which) Error!Continued {
    const part = self.partOf(which);
    const start = self.pending.?;
    const available = self.input.peekGreedy(1) catch |err| switch (err) {
        error.EndOfStream => return .eof,
        error.ReadFailed => return self.fail(error.ReadFailed, self.line_number, self.offset, .none),
    };
    var take: usize = undefined;
    var text_end: usize = undefined;
    if (self.pending_cr) {
        // The line ended with its CR; an LF here belongs to it.
        text_end = part.bytes.items.len - 1;
        take = @intFromBool(available[0] == '\n');
    } else if (Block.findBreak(available, 0)) |at| {
        if (available[at] == '\r' and at + 1 == available.len) {
            try self.extendPending(which, available, available.len);
            self.pending_cr = true;
            return .more;
        }
        text_end = part.bytes.items.len + at;
        take = if (available[at] == '\r' and available[at + 1] == '\n') at + 2 else at + 1;
    } else {
        try self.extendPending(which, available, available.len);
        return .more;
    }
    try self.extendPending(which, available, take);
    return .{ .line = self.takePending(part, start, text_end) };
}

// A pending line counts against its part's budget once it is complete, as a line read whole does:
// the header's first marker belongs to the block, not the header. The reader has moved past the
// line by then, so a failure is reported at the line's own number and offset.
fn checkPending(self: *Reader, which: Which, line: RawLine) Error!void {
    if (which == .head and Block.classify(stripBom(line).text, false) == .begin) return;
    try self.checkBudget(which, self.partOf(which).bytes.items.len, line.number, line.input_offset);
}

fn extendPending(self: *Reader, which: Which, available: []const u8, take: usize) Error!void {
    const part = self.partOf(which);
    const line_len = part.bytes.items.len - self.pending.? + take;
    if (line_len > self.options.limits.line_bytes) return self.lineLimit(line_len);
    try self.copy(which, available[0..take]);
    self.input.toss(take);
}

fn takePending(self: *Reader, part: *Part, start: usize, text_end: usize) RawLine {
    const line_len = part.bytes.items.len - start;
    const line = self.rawLine(part.bytes.items[start..text_end], start, line_len);
    self.pending = null;
    self.pending_cr = false;
    self.advance(line_len);
    return line;
}

// The input ended: a pending line is the last one, then the stage decides.
fn atEnd(self: *Reader, which: Which) Error!bool {
    var current_which = which;
    if (self.pending) |start| {
        const part = self.partOf(which);
        const text_end = part.bytes.items.len - @intFromBool(self.pending_cr);
        const line = self.takePending(part, start, text_end);
        try self.checkPending(which, line);
        if (try self.handle(&current_which, line)) return true;
    }
    if (current_which == .current and self.stage == .in_block) {
        // The report names the open block's marker.
        const part = &self.current;
        return self.fail(error.TruncatedSource, part.first_line + part.builder.begin_line, part.offset + part.builder.begin_start, .none);
    }
    return false;
}

// Adds one complete line to the part of `which`; true when it ends what `run` was reading.
fn handle(self: *Reader, which: *Which, line: RawLine) Error!bool {
    if (which.* == .head and Block.classify(stripBom(line).text, false) == .begin) {
        // Only a pending line reaches here: move its bytes to `current`.
        // A pending line's text starts at its first byte.
        const head = &self.head;
        self.current.reset(true, line.number, line.input_offset);
        try self.current.bytes.appendSlice(self.allocator, head.bytes.items[line.part_start..line.line_end]);
        head.bytes.shrinkRetainingCapacity(line.part_start);
        _ = try self.addLine(&self.current, .{
            .text = self.current.bytes.items[0..line.text.len],
            .part_start = 0,
            .line_end = line.line_end - line.part_start,
            .input_offset = line.input_offset,
            .number = line.number,
        });
        _ = head.finish();
        which.* = .current;
        self.stage = .in_block;
        return true;
    }
    const kind = try self.addLine(self.partOf(which.*), line);
    switch (self.stage) {
        .header => if (kind == .end) return self.fail(error.InvalidStructure, line.number, line.input_offset, .none),
        .leading => switch (kind) {
            .end => return self.fail(error.InvalidStructure, line.number, line.input_offset, .none),
            .begin => self.stage = .in_block,
            else => {},
        },
        .in_block => switch (kind) {
            .begin => return self.fail(error.InvalidStructure, line.number, line.input_offset, .none),
            .end => {
                self.stage = .leading;
                return true;
            },
            else => {},
        },
        else => unreachable,
    }
    return false;
}

fn stripBom(line: RawLine) RawLine {
    var result = line;
    if (line.input_offset == 0 and std.mem.startsWith(u8, line.text, Block.BOM)) result.text = line.text[Block.BOM.len..];
    return result;
}

fn addLine(self: *Reader, part: *Part, raw: RawLine) Error!Block.Kind {
    // The first line is complete here whatever the refill size, so its start shows a UTF-16 or
    // UTF-32 byte-order mark (UTF-16's line feed is two bytes, one of them LF), or gzip.
    if (raw.input_offset == 0 and (std.mem.startsWith(u8, raw.text, "\xFF\xFE") or std.mem.startsWith(u8, raw.text, "\xFE\xFF") or
        std.mem.startsWith(u8, raw.text, "\x00\x00\xFE\xFF") or std.mem.startsWith(u8, raw.text, "\x1f\x8b")))
        return self.fail(error.UnsupportedEncoding, 1, 0, .none);
    const line = stripBom(raw);
    if (part.builder.lines == self.options.limits.lines) {
        const limit = self.options.limits.lines;
        return self.limitError(.lines, limit, limit + 1, raw.number, raw.input_offset);
    }
    const text_start = raw.part_start + (raw.text.len - line.text.len);
    return part.builder.add(self.allocator, &part.params, line.text, @intCast(text_start), @intCast(raw.line_end));
}

fn copy(self: *Reader, which: Which, bytes: []const u8) Error!void {
    try self.partOf(which).bytes.appendSlice(self.allocator, bytes);
}

fn checkBudget(self: *Reader, which: Which, needed: usize, line: u64, offset: u64) Error!void {
    const budget = self.budgetOf(which);
    if (needed > budget.bytes) return self.limitError(budget.name, budget.bytes, needed, line, offset);
}

fn lineLimit(self: *Reader, needed: usize) Error {
    return self.limitError(.line_bytes, self.options.limits.line_bytes, needed, self.line_number, self.offset);
}

fn limitError(self: *Reader, name: Diagnostic.Limit, maximum: usize, needed: usize, line: u64, offset: u64) Error {
    return self.fail(error.LimitExceeded, line, offset, .{ .limit = .{ .name = name, .maximum = maximum, .needed = needed } });
}

fn advance(self: *Reader, bytes: usize) void {
    self.line_number += 1;
    self.offset += bytes;
}

// Every error stops the reader: one `fail` did not report (out of memory) is reported here, since
// the lines read before it are gone and reading on would skip them. A failed read whose cause is
// the gzip decompressor's gets its report here too, so that the line loop has no code for it.
fn guard(self: *Reader, result: Error!bool) Error!bool {
    return result catch |err| {
        if (self.stage != .failed) return self.fail(err, self.line_number, self.offset, .none);
        if (err == error.ReadFailed) {
            if (Diagnostic.ofGzip(self.options.gzip, self.line_number, self.offset)) |report| self.failure = report;
        }
        return err;
    };
}

fn fail(self: *Reader, err: anytype, line: u64, offset: u64, detail: Diagnostic.Detail) @TypeOf(err) {
    if (self.failure == null) self.failure = .{
        .id = Diagnostic.idOf(err),
        .code = err,
        .operation = .read,
        .line = line,
        .offset = offset,
        .detail = detail,
    };
    self.stage = .failed;
    return err;
}
