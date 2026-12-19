//! Finds MGF blocks by position or title without reading the file again. `build` reads the source
//! once with `Reader`, keeping each block's byte span and first line number, and its title in the
//! shared compact ID index; a title seen again is kept in a list of repeated titles, so every block
//! stays reachable by position and a lookup of a repeated title is AmbiguousId. A lookup made
//! while another runs, from the caller's allocator, returns InvalidState and changes nothing, the
//! report included.

const std = @import("std");
const seekable = @import("../input.zig");
const IdIndex = @import("../id_index.zig").IdIndex;
const text_table = @import("../text_table.zig");
const Block = @import("block.zig");
const Reader = @import("reader.zig");
const Diagnostic = @import("diagnostic.zig");

const IndexedReader = @This();

pub const Source = seekable.Source;

pub const Options = struct {
    /// Blocks in the index.
    records: usize = 16_000_000,
    /// Bytes for block spans (16 each) and titles: each distinct title's stored bytes, 16 for its
    /// share of the table that finds it, and 4 for its block.
    index_bytes: usize = 1024 * 1024 * 1024,
    /// The limits of reading the source, and of each block a lookup returns.
    limits: Reader.Limits = .{},
};

pub const Error = Reader.Error || std.Io.File.StatError || std.Io.File.ReadPositionalError ||
    error{ InvalidOptions, UnsupportedSource, StaleSource, AmbiguousId };

// Input buffer size for a source file.
const BUFFER_BYTES = 64 * 1024;

// Offsets and line numbers take 48 bits, which `buildReporting` checks the source's size against.
const Entry = packed struct(u128) { offset: u48, first_line: u48, len: u32 };

/// A block a lookup returned, owning its bytes and line table; call deinit.
pub const OwnedBlock = struct {
    allocator: std.mem.Allocator,
    block: Block,

    pub fn deinit(self: *OwnedBlock) void {
        self.allocator.free(self.block.bytes);
        self.allocator.free(self.block.params);
        self.* = undefined;
    }
};

allocator: std.mem.Allocator,
source: Source,
options: Options,
size: u64,
stamp: ?std.Io.File.Stat,
entries: std.ArrayList(Entry) = .empty,
titles: IdIndex = .{},
/// The block position of each title in `titles`, by the title's position. Empty while each block
/// so far has had a title of its own, since the two positions are then the same.
title_blocks: std.ArrayList(u32) = .empty,
repeated: text_table.TextTable = .{},
repeated_bytes: std.heap.ArenaAllocator,
remaining: usize,
failure: ?Diagnostic = null,
/// Set while a lookup runs, so that one made from the allocator it calls is refused.
active: bool = false,

pub fn build(allocator: std.mem.Allocator, source: Source, options: Options) Error!IndexedReader {
    var report: ?Diagnostic = null;
    return buildWithDiagnostic(allocator, source, options, &report);
}

/// As `build`, and saves the failure's report in `failure`.
pub fn buildWithDiagnostic(allocator: std.mem.Allocator, source: Source, options: Options, failure: *?Diagnostic) Error!IndexedReader {
    failure.* = null;
    // Every failure saves a report, those before reading starts too.
    return buildReporting(allocator, source, options, failure) catch |err| {
        if (failure.* == null) failure.* = .{ .id = Diagnostic.idOf(err), .code = err, .operation = .index };
        return err;
    };
}

fn buildReporting(allocator: std.mem.Allocator, source: Source, options: Options, failure: *?Diagnostic) Error!IndexedReader {
    // Block positions are 32 bits.
    if (options.records > std.math.maxInt(u32)) return error.InvalidOptions;
    const stamp = try seekable.documentStamp(source);
    var self: IndexedReader = .{
        .allocator = allocator,
        .source = source,
        .options = options,
        .size = seekable.size(source, stamp),
        .stamp = stamp,
        .repeated_bytes = .init(allocator),
        .remaining = options.index_bytes,
    };
    errdefer self.deinit();
    errdefer failure.* = self.failure;
    if (self.size > std.math.maxInt(u48)) return error.LimitExceeded;

    const buffer: []u8 = if (source == .file) try allocator.alloc(u8, BUFFER_BYTES) else &.{};
    defer allocator.free(buffer);
    var fixed = std.Io.Reader.fixed(if (source == .bytes) source.bytes else &.{});
    var file_reader: std.Io.File.Reader = undefined;
    const input = switch (source) {
        .bytes => &fixed,
        .file => |file| blk: {
            file_reader = file.handle.reader(file.io, buffer);
            file_reader.mode = .positional_simple;
            break :blk &file_reader.interface;
        },
    };
    var reader = Reader.init(allocator, input, .{ .limits = options.limits }) catch return error.InvalidOptions;
    defer reader.deinit();
    errdefer if (self.failure == null) {
        self.failure = reader.diagnostic();
    };
    while (try reader.next()) |block| try self.add(block);
    self.entries.shrinkAndFree(allocator, self.entries.items.len);
    self.title_blocks.shrinkAndFree(allocator, self.title_blocks.items.len);
    self.titles.trim(allocator) catch return self.crowded();
    return self;
}

pub fn deinit(self: *IndexedReader) void {
    self.entries.deinit(self.allocator);
    self.titles.deinit(self.allocator);
    self.title_blocks.deinit(self.allocator);
    self.repeated.deinit(self.allocator);
    self.repeated_bytes.deinit();
    self.* = undefined;
}

pub fn entryCount(self: *const IndexedReader) usize {
    return self.entries.items.len;
}

/// The last lookup's failure, if any. Each lookup clears it first, and a failure does not stop
/// later lookups.
pub fn diagnostic(self: *const IndexedReader) ?Diagnostic {
    return self.failure;
}

/// The block at `position`, or null past the end. Each lookup's failure replaces the report.
pub fn at(self: *IndexedReader, allocator: std.mem.Allocator, position: usize) Error!?OwnedBlock {
    try self.enter();
    defer self.active = false;
    self.failure = null;
    if (position >= self.entries.items.len) return null;
    return self.load(allocator, self.entries.items[position]) catch |err| self.fail(err, .none);
}

/// The block whose TITLE is `title`, or null when no block has it; AmbiguousId when several do.
pub fn byTitle(self: *IndexedReader, allocator: std.mem.Allocator, title: []const u8) Error!?OwnedBlock {
    try self.enter();
    defer self.active = false;
    self.failure = null;
    if (self.repeated.find(title) != null) return self.fail(error.AmbiguousId, .none);
    const found = self.titles.find(title) orelse return null;
    const position = if (self.title_blocks.items.len == 0) found else self.title_blocks.items[found];
    return self.load(allocator, self.entries.items[position]) catch |err| self.fail(err, .none);
}

fn enter(self: *IndexedReader) error{InvalidState}!void {
    if (self.active) return error.InvalidState;
    self.active = true;
}

fn add(self: *IndexedReader, block: *const Block) Error!void {
    const limit = self.options.records;
    if (self.entries.items.len == limit)
        return self.fail(error.LimitExceeded, .{ .limit = .{ .name = .records, .maximum = limit, .needed = limit + 1 } });
    const position: u32 = @intCast(self.entries.items.len);
    try self.charge(@sizeOf(Entry));
    if (position == self.entries.capacity) try self.makeRoom(block);
    self.entries.appendAssumeCapacity(.{ .offset = @intCast(block.offset), .first_line = @intCast(block.first_line), .len = @intCast(block.bytes.len) });
    const title = block.title() orelse return;
    if (self.repeated.find(title) != null) return;
    const prepared = self.titles.prepare(title);
    // A title costs its encoded bytes, its share of the table (10 to 15 bytes, charged as 16, as
    // mzML's index charges an ID), and its block position.
    try self.charge(prepared.length + 16 + @sizeOf(u32));
    self.titles.add(self.allocator, title, prepared) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.LimitExceeded => return self.crowded(),
        error.DuplicateId => {
            try self.charge(title.len);
            const copy = try self.repeated_bytes.allocator().dupe(u8, title);
            _ = self.repeated.add(self.allocator, copy) catch |failure| switch (failure) {
                error.OutOfMemory => return error.OutOfMemory,
                error.LimitExceeded => return self.crowded(),
            };
            return;
        },
    };
    const before = self.titles.count() - 1;
    if (self.title_blocks.items.len == 0) {
        if (before == position) return;
        // The first title out of step: those before it are at their own positions.
        try self.title_blocks.ensureTotalCapacity(self.allocator, before + 1);
        for (0..before) |earlier| self.title_blocks.appendAssumeCapacity(@intCast(earlier));
    }
    try self.title_blocks.append(self.allocator, position);
}

// Makes room for `block` and more once the list is full. Titles get theirs too while every block has
// had its own.
fn makeRoom(self: *IndexedReader, block: *const Block) Error!void {
    const count = self.entries.items.len;
    const first = if (count == 0) block.offset else self.entries.items[0].offset;
    const end = block.offset + block.bytes.len;
    const wanted = IdIndex.roomFor(count, seekable.recordsToCome(count + 1, null, end - first, self.size -| end));
    const more = @min(wanted, self.options.records - count, self.remaining / (@sizeOf(Entry) + 16) + 1);
    try self.entries.ensureTotalCapacityPrecise(self.allocator, count + more);
    if (self.titles.count() == count) self.titles.expect(self.allocator, more) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.LimitExceeded => return self.crowded(),
    };
}

fn crowded(self: *IndexedReader) Error {
    return self.fail(error.LimitExceeded, .{ .limit = .{ .name = .id_search, .maximum = text_table.MAX_STEPS } });
}

fn load(self: *IndexedReader, allocator: std.mem.Allocator, entry: Entry) Error!OwnedBlock {
    try seekable.check(self.source, self.stamp);
    const bytes = try allocator.alloc(u8, entry.len);
    errdefer allocator.free(bytes);
    try seekable.readAt(self.source, self.size, bytes, entry.offset);
    // A file rewritten while it was read gave bytes of both versions.
    try seekable.check(self.source, self.stamp);
    // The span holds the lines before the block and the block, as the reader returned them; the
    // builder reads them as the reader did.
    var params: std.ArrayList(Block.Param) = .empty;
    errdefer params.deinit(allocator);
    var builder: Block.Builder = .init(false);
    var position: usize = 0;
    while (position < bytes.len) {
        if (builder.in_block and std.ascii.isDigit(bytes[position])) {
            const run = Block.peakRun(bytes, position, std.math.maxInt(usize), std.math.maxInt(u32));
            builder.addPeaks(@intCast(run.lines), @intCast(position), @intCast(run.end));
            position = run.end;
        }
        const start = position;
        const end = Block.nextLine(bytes, start);
        position = end.next;
        var text_start = start;
        if (start == 0 and entry.offset == 0 and std.mem.startsWith(u8, bytes[0..end.text_end], Block.BOM)) text_start = Block.BOM.len;
        _ = try builder.add(allocator, &params, bytes[text_start..end.text_end], @intCast(text_start), @intCast(end.next));
    }
    const owned = try params.toOwnedSlice(allocator);
    return .{ .allocator = allocator, .block = builder.block(bytes, owned, entry.first_line, entry.offset) };
}

fn charge(self: *IndexedReader, bytes: usize) Error!void {
    if (bytes > self.remaining) {
        const limit = self.options.index_bytes;
        return self.fail(error.LimitExceeded, .{ .limit = .{ .name = .index_bytes, .maximum = limit, .needed = limit - self.remaining +| bytes } });
    }
    self.remaining -= bytes;
}

fn fail(self: *IndexedReader, err: anytype, detail: Diagnostic.Detail) @TypeOf(err) {
    if (self.failure == null) self.failure = .{ .id = Diagnostic.idOf(err), .code = err, .operation = .index, .detail = detail };
    return err;
}
