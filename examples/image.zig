//! Prints, for every pixel of an imzML image, the intensity at the m/z nearest a requested one: the
//! values an ion image is drawn from.
//!
//! It takes the document and expects the binary file beside it, under the same name with the
//! extension `.ibd`. The index finds the pixels, and each spectrum's arrays come from the binary
//! file alone. The spectra of a continuous pair share one m/z array, so the nearest m/z is looked
//! for once.

const std = @import("std");
const zmz = @import("zmz");
const imzml = zmz.imzml;
const mzml = zmz.mzml;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const target = if (args.len == 3) std.fmt.parseFloat(f64, args[2]) catch null else null;
    if (target == null) {
        try std.Io.File.stderr().writeStreamingAll(init.io, "usage: imzml-image FILE.imzML MZ\n");
        return error.InvalidArguments;
    }
    const document_path = args[1];
    const stem = document_path[0 .. document_path.len - std.fs.path.extension(document_path).len];
    const binary_path = try std.fmt.allocPrint(init.arena.allocator(), "{s}.ibd", .{stem});

    const document = try std.Io.Dir.cwd().openFile(init.io, document_path, .{});
    defer document.close(init.io);
    const binary = try std.Io.Dir.cwd().openFile(init.io, binary_path, .{});
    defer binary.close(init.io);

    var report: ?imzml.Diagnostic = null;
    var index = imzml.IndexedReader.buildWithDiagnostic(
        init.gpa,
        .{ .file = .{ .handle = document, .io = init.io } },
        .{ .file = .{ .handle = binary, .io = init.io } },
        .{},
        &report,
    ) catch |err| {
        if (report) |found| std.debug.print("{s}: {f}\n", .{ document_path, found });
        return err;
    };
    defer index.deinit();
    errdefer if (index.diagnostic()) |found| std.debug.print("{s}: {f}\n", .{ document_path, found });

    var output_buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &output_buffer);
    if (index.bounds()) |bounds| {
        try output.interface.print("# x {d}..{d}, y {d}..{d}, {d} spectra\n", .{ bounds.x[0], bounds.x[1], bounds.y[0], bounds.y[1], index.len() });
    }
    try output.interface.writeAll("# x y m/z intensity\n");

    var mz_arrays = mzml.DecodedArrays.init(init.gpa, .{});
    defer mz_arrays.deinit();
    var intensity_arrays = mzml.DecodedArrays.init(init.gpa, .{});
    defer intensity_arrays.deinit();
    var searched: ?imzml.External = null;
    var nearest: ?Nearest = null;

    for (0..index.len()) |at| {
        const position = index.position(at) orelse continue;
        const mz_place = index.place(at, .mz) orelse continue;
        if (searched == null or !std.meta.eql(searched.?, mz_place)) {
            const mz = (try index.readArray(at, .mz, &mz_arrays)).?;
            nearest = nearestTo(mz, target.?);
            searched = mz_place;
        }
        const found = nearest orelse continue;
        const intensity = (try index.readArray(at, .intensity, &intensity_arrays)) orelse continue;
        const value = numberAt(intensity, found.index) orelse continue;
        try output.interface.print("{d} {d} {d} {d}\n", .{ position.x, position.y, found.mz, value });
    }
    try output.interface.flush();
}

const Nearest = struct { index: usize, mz: f64 };

fn numberAt(values: mzml.DecodedArrays.Values, index: usize) ?f64 {
    return switch (values) {
        .float32 => |numbers| if (index < numbers.len) numbers[index] else null,
        .float64 => |numbers| if (index < numbers.len) numbers[index] else null,
        .int32 => |numbers| if (index < numbers.len) @floatFromInt(numbers[index]) else null,
        .int64 => |numbers| if (index < numbers.len) @floatFromInt(numbers[index]) else null,
    };
}

fn nearestTo(values: mzml.DecodedArrays.Values, target: f64) ?Nearest {
    var best: ?Nearest = null;
    var index: usize = 0;
    while (numberAt(values, index)) |mz| : (index += 1) {
        if (best == null or @abs(mz - target) < @abs(best.?.mz - target)) best = .{ .index = index, .mz = mz };
    }
    return best;
}
