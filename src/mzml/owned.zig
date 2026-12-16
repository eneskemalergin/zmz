//! Copies mzML headers, records, and forward items into independently owned arenas.
//!
//! Owners must not be copied: a copy and the original would free the same arena on deinit. Their
//! views remain valid until deinit; cloning does not restore skipped payloads. Keep an owned header
//! for group resolution. Failed copies release their allocated storage.

const std = @import("std");
const Arena = @import("internal/arena.zig");
const model = @import("model.zig");
const schema = @import("schema.zig");
const copy = @import("internal/owned_copy.zig");

/// Limits copied storage, excluding arena bookkeeping and alignment padding.
pub const Limits = struct {
    bytes: usize = 256 * 1024 * 1024,
};

/// What copying a header can fail with: a list it must count may lack its attribute.
pub const Error = copy.HeaderError;
/// What copying a record or an item can fail with.
pub const RecordError = copy.Error;

/// Independently owned forward item, including XML or list attributes.
pub const Item = Owned(model.Item, RecordError, copyItem);

/// Independently owned record. Group references remain references to header metadata.
pub const Record = Owned(model.Record, RecordError, copyRecord);

/// Independently owned metadata, including parameter groups and observed list descriptors.
/// Copies the current header state, not future counts or offsets from its reader.
pub const Header = Owned(model.Header, Error, copy.Copier.header);

fn Owned(comptime T: type, comptime Failure: type, comptime copyValue: fn (*copy.Copier, T) Failure!T) type {
    return struct {
        /// The copied slices' storage: a single-threaded arena, released by deinit.
        arena: Arena,
        value: T,

        /// Deep-copies every source slice; the caller releases the result with deinit.
        pub fn init(allocator: std.mem.Allocator, source: T, limits: Limits) Failure!@This() {
            var arena: Arena = .init(allocator);
            errdefer arena.deinit();
            var copier: copy.Copier = .{ .allocator = arena.allocator(), .remaining = limits.bytes };
            const value = try copyValue(&copier, source);
            return .{ .arena = arena, .value = value };
        }

        /// Releases all copied slices and invalidates value and any borrowed views of it.
        pub fn deinit(self: *@This()) void {
            self.arena.deinit();
            self.* = undefined;
        }
    };
}

fn copyItem(copier: *copy.Copier, source: model.Item) RecordError!model.Item {
    return switch (source) {
        .xml => |bytes| .{ .xml = try copier.text(bytes) },
        .list_start => |start| .{ .list_start = .{ .kind = start.kind, .list = (try copier.list(start.list)).? } },
        .record => |record| .{ .record = try copyRecord(copier, record) },
        .list_end, .run_end => source,
    };
}

fn copyRecord(copier: *copy.Copier, source: model.Record) RecordError!model.Record {
    var value = source;
    value.node = try copier.node(source.node, schema.MAX_DEPTH);
    value.id = try copier.text(source.id);
    return value;
}
