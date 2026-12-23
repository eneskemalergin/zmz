//! Deep copies of mzML headers, records, and items, which outlive the reader they came from.
//!
//! Each owns an arena until `deinit`, which also ends every view of its `value`, and must not be
//! copied itself. A copy does not bring back an array's skipped text. A record's references to
//! parameter groups stay references, so keep an owned header to resolve them with.

const std = @import("std");
const model = @import("model.zig");
const schema = @import("schema.zig");
const Arena = @import("internal/arena.zig");
const copy = @import("internal/owned_copy.zig");

pub const Limits = struct {
    bytes: usize = 256 * 1024 * 1024,
};

pub const Error = copy.HeaderError;
pub const RecordError = copy.Error;

pub const Item = Owned(model.Item, RecordError, copyItem);

pub const Record = Owned(model.Record, RecordError, copyRecord);

pub const Header = Owned(model.Header, Error, copy.Copier.header);

fn Owned(comptime T: type, comptime Failure: type, comptime copyValue: fn (*copy.Copier, T) Failure!T) type {
    return struct {
        arena: Arena,
        value: T,

        pub fn init(allocator: std.mem.Allocator, source: T, limits: Limits) Failure!@This() {
            var arena: Arena = .init(allocator);
            errdefer arena.deinit();
            var copier: copy.Copier = .{ .arena = &arena, .remaining = limits.bytes };
            const value = try copyValue(&copier, source);
            return .{ .arena = arena, .value = value };
        }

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
