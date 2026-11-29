//! Finds MGF blocks by position or title without reading the file again. `build` reads the source
//! once with `Reader`, keeping each block's byte span and first line number, and its title in the
//! shared compact ID index; a title seen again is kept in a list of repeated titles, so every block
//! stays reachable by position and a lookup of a repeated title is AmbiguousId.

const std = @import("std");
const seekable = @import("../input.zig");
const IdIndex = @import("../id_index.zig").IdIndex;
const Block = @import("block.zig");
const Reader = @import("reader.zig");
const Diagnostic = @import("diagnostic.zig");

const IndexedReader = @This();

pub const Source = seekable.Source;

pub const Options = struct {
    /// Blocks in the index.
    records: usize = 16_000_000,
    /// Bytes for titles and block spans.
    index_bytes: usize = 1024 * 1024 * 1024,
    /// The limits of reading the source, and of each block a lookup returns.
    limits: Reader.Limits = .{},
};

pub const Error = Reader.Error || std.Io.File.StatError || std.Io.File.ReadPositionalError ||
    error{ InvalidOptions, UnsupportedSource, StaleSource, AmbiguousId };

const Entry = struct { offset: u64, first_line: u64, len: u32 };

/// A block a lookup returned, owning its bytes and line table; call deinit.
pub const OwnedBlock = struct {
    allocator: std.mem.Allocator,
    block: Block,

    pub fn deinit(self: *OwnedBlock) void {
        self.allocator.free(self.block.bytes);
        self.allocator.free(self.block.spans);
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
/// The block position of each title in `titles`, by the title's position.
title_blocks: std.ArrayList(u32) = .empty,
repeated: std.StringHashMapUnmanaged(void) = .empty,
repeated_bytes: std.heap.ArenaAllocator,
remaining: usize,
failure: ?Diagnostic = null,

pub fn build(allocator: std.mem.Allocator, source: Source, options: Options) Error!IndexedReader {
    var report: ?Diagnostic = null;
    return buildWithDiagnostic(allocator, source, options, &report);
}

/// As `build`, and saves the failure's report in `failure`.
pub fn buildWithDiagnostic(allocator: std.mem.Allocator, source: Source, options: Options, failure: *?Diagnostic) Error!IndexedReader {
    failure.* = null;
    // Block positions are 32 bits.
    if (options.records > std.math.maxInt(u32)) return error.InvalidOptions;
    const stamp = try seekable.stamp(source);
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

    const buffer = try allocator.alloc(u8, 64 * 1024);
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

/// The first failure, if any.
pub fn diagnostic(self: *const IndexedReader) ?Diagnostic {
    return self.failure;
}

/// The block at `position`, or null past the end.
pub fn at(self: *IndexedReader, allocator: std.mem.Allocator, position: usize) Error!?OwnedBlock {
    if (position >= self.entries.items.len) return null;
    return try self.load(allocator, self.entries.items[position]);
}

/// The block whose TITLE is `title`, or null when no block has it; AmbiguousId when several do.
pub fn byTitle(self: *IndexedReader, allocator: std.mem.Allocator, title: []const u8) Error!?OwnedBlock {
    if (self.repeated.contains(title)) return self.fail(error.AmbiguousId, .none);
    const found = self.titles.find(title) orelse return null;
    return try self.load(allocator, self.entries.items[self.title_blocks.items[found]]);
}

fn add(self: *IndexedReader, block: *const Block) Error!void {
    const limit = self.options.records;
    if (self.entries.items.len == limit)
        return self.fail(error.LimitExceeded, .{ .limit = .{ .name = .records, .maximum = limit, .needed = limit + 1 } });
    const position: u32 = @intCast(self.entries.items.len);
    try self.charge(@sizeOf(Entry));
    try self.entries.append(self.allocator, .{ .offset = block.offset, .first_line = block.first_line, .len = @intCast(block.bytes.len) });
    const title = block.title() orelse return;
    if (self.repeated.contains(title)) return;
    try self.charge(title.len + @sizeOf(u32));
    const prepared = self.titles.prepare(title);
    self.titles.add(self.allocator, title, prepared) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.DuplicateId => {
            try self.charge(title.len);
            const copy = try self.repeated_bytes.allocator().dupe(u8, title);
            try self.repeated.put(self.allocator, copy, {});
            return;
        },
    };
    try self.title_blocks.append(self.allocator, position);
}

fn load(self: *IndexedReader, allocator: std.mem.Allocator, entry: Entry) Error!OwnedBlock {
    try seekable.check(self.source, self.stamp);
    const bytes = try allocator.alloc(u8, entry.len);
    errdefer allocator.free(bytes);
    try seekable.readAt(self.source, self.size, bytes, entry.offset);
    // The span holds the lines before the block and the block, as the reader returned them.
    var spans: std.ArrayList(Block.Span) = .empty;
    errdefer spans.deinit(allocator);
    var in_block = false;
    var peaks: usize = 0;
    var start: usize = 0;
    while (start < bytes.len) {
        const newline = std.mem.indexOfScalarPos(u8, bytes, start, '\n');
        const next = if (newline) |n| n + 1 else bytes.len;
        var text_end = if (newline) |n| n else bytes.len;
        if (text_end > start and bytes[text_end - 1] == '\r') text_end -= 1;
        var text_start = start;
        if (entry.offset == 0 and start == 0 and std.mem.startsWith(u8, bytes[0..text_end], "\xEF\xBB\xBF")) text_start = 3;
        const kind = Block.classify(bytes[text_start..text_end], in_block);
        if (kind == .begin) in_block = true;
        peaks += @intFromBool(kind == .peak);
        try spans.append(allocator, .{ .start = @intCast(text_start), .len = @intCast(text_end - text_start), .kind = kind });
        start = next;
    }
    const owned_spans = try spans.toOwnedSlice(allocator);
    return .{ .allocator = allocator, .block = .{
        .bytes = bytes,
        .spans = owned_spans,
        .peak_count = peaks,
        .first_line = entry.first_line,
        .offset = entry.offset,
    } };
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
