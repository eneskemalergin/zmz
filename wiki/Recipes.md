# Recipes

Complete programs, one job each. Copy one, build it as [Getting started](Getting-started) shows, and change what your job needs. Two public files stand in for yours: the small `tiny.pwiz.1.1.mzML` of the other pages, and ProteoWizard's [`small.pwiz.1.1.mzML`](https://raw.githubusercontent.com/ProteoWizard/pwiz/master/example_data/small.pwiz.1.1.mzML), 48 spectra from a real instrument.

- [Extract an ion chromatogram](#extract-an-ion-chromatogram)
- [Export MS2 spectra as MGF](#export-ms2-spectra-as-mgf)
- [Find the spectrum at a given time](#find-the-spectrum-at-a-given-time)
- [Shift every m/z by a few ppm](#shift-every-mz-by-a-few-ppm)
- [Give a file an index](#give-a-file-an-index)
- [Read one file with several threads](#read-one-file-with-several-threads)
- [Verify the checksum of an indexed file](#verify-the-checksum-of-an-indexed-file)

Four more are on the pages that explain them: [keep some of the spectra](Rewriting-files#keep-some-of-the-spectra), [compress every array](Rewriting-files#change-the-numbers-or-how-they-are-stored), [draw an ion image](imzML#find-a-pixel), and [count the terms a file uses](XML-events#count-the-terms-of-a-file).

## Extract an ion chromatogram

How much of one ion there was over time: for each MS1 spectrum, the sum of the intensities within a few ppm of one m/z. The two callbacks see to it that no other spectrum is decoded.

<!-- file: xic.zig -->
```zig
const std = @import("std");
const mzml = @import("zmz").mzml;
const Reader = mzml.StreamReader;
const Values = mzml.DecodedArrays.Values;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const target = try std.fmt.parseFloat(f64, args[2]);
    const tolerance = target * try std.fmt.parseFloat(f64, args[3]) * 1e-6;

    const file = try std.Io.Dir.cwd().openFile(init.io, args[1], .{});
    defer file.close(init.io);
    var in_buffer: [64 * 1024]u8 = undefined;
    var input = file.reader(init.io, &in_buffer);
    var out_buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &out_buffer);

    var reader = try Reader.init(init.gpa, &input.interface, .{
        .array_selector = .{ .select_record = onlyMs1, .select = everyArray },
    });
    defer reader.deinit();
    const groups = (try reader.readHeader()).groups;
    var arrays = mzml.DecodedArrays.init(init.gpa, .{});
    defer arrays.deinit();

    while (try reader.nextDecodedRecord(&arrays)) |record| {
        const mz = find(&arrays, .mz) orelse continue;
        const intensity = find(&arrays, .intensity) orelse continue;
        const minutes = try startMinutes(record, groups) orelse continue;
        var total: f64 = 0;
        for (0..@min(length(mz), length(intensity))) |i| {
            if (@abs(number(mz, i) - target) <= tolerance) total += number(intensity, i);
        }
        try output.interface.print("{d:.4}\t{d:.0}\n", .{ minutes, total });
    }
    try output.interface.flush();
}

fn onlyMs1(_: ?*anyopaque, view: Reader.Selection) mzml.model.MetadataError!Reader.Payload {
    if (view.node.kind != .spectrum) return .skip;
    const level = try view.node.integer(i32, view.groups, mzml.model.Terms.MS_LEVEL);
    return if (level == 1) .retain else .skip;
}

fn everyArray(_: ?*anyopaque, _: Reader.Selection) mzml.model.MetadataError!Reader.Payload {
    return .retain;
}

/// When the record's first scan started, in minutes whichever unit the file uses.
fn startMinutes(record: mzml.model.Record, groups: []const mzml.cv.Group) !?f64 {
    const scans = record.scans();
    if (scans.len == 0) return null;
    const time = try scans[0].scanStartTime(groups) orelse return null;
    const unit = time.parameter.unit.accession orelse return error.NoTimeUnit;
    if (std.mem.eql(u8, unit.raw, "UO:0000031")) return time.value; // minute
    if (std.mem.eql(u8, unit.raw, "UO:0000010")) return time.value / 60; // second
    return error.UnknownTimeUnit;
}

fn find(arrays: *const mzml.DecodedArrays, role: mzml.model.ArrayRole) ?Values {
    for (0..arrays.len()) |i| {
        const array = arrays.get(i).?;
        if (array.role == role) return array.values;
    }
    return null;
}

fn length(values: Values) usize {
    return switch (values) {
        inline else => |v| v.len,
    };
}

fn number(values: Values, i: usize) f64 {
    return switch (values) {
        inline .float32, .float64 => |v| v[i],
        inline .int32, .int64 => |v| @floatFromInt(v[i]),
    };
}
```

```console
$ xic small.pwiz.1.1.mzML 810.4152 20
0.0049	6171130
0.0079	0
0.0750	6853309
0.0778	0
0.1435	8388711
0.1464	0
0.2137	8453973
0.2167	0
0.2855	11218134
0.2889	0
0.3586	7248978
0.3614	0
0.4285	5495722
0.4332	0
```

- **Every second value is 0, and rightly so.** This instrument took each survey twice, and the ion trap's points lie 0.09 m/z apart, too far for a window of 20 ppm. To keep one analyzer, test `scan.attribute("instrumentConfigurationRef")` as well.
- **Every point is compared,** since nothing in mzML says that m/z values are sorted. If you know that yours are, search for the window's edges instead.
- **Profile and centroid data differ.** In a profile spectrum the sum runs over the points of a peak's shape, in a centroid one over whole peaks. Do not mix the two in one trace; `record.representation(groups)` tells them apart.
- **For a time range,** return `.skip` from `onlyMs1` by the scan's time. The scans come before the arrays, so the callback sees them.

## Export MS2 spectra as MGF

A search engine wants the fragment spectra with their precursors, and nothing else of the run:

<!-- file: to-mgf.zig -->
```zig
const std = @import("std");
const zmz = @import("zmz");
const mzml = zmz.mzml;
const Values = mzml.DecodedArrays.Values;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const dir = std.Io.Dir.cwd();
    const source = try dir.openFile(init.io, args[1], .{});
    defer source.close(init.io);
    var in_buffer: [64 * 1024]u8 = undefined;
    var input = source.reader(init.io, &in_buffer);
    const target = try dir.createFile(init.io, args[2], .{ .exclusive = true });
    defer target.close(init.io);
    var out_buffer: [64 * 1024]u8 = undefined;
    var output = target.writer(init.io, &out_buffer);

    var reader = try mzml.StreamReader.init(init.gpa, &input.interface, .{});
    defer reader.deinit();
    const groups = (try reader.readHeader()).groups;
    var arrays = mzml.DecodedArrays.init(init.gpa, .{});
    defer arrays.deinit();
    var writer = zmz.mgf.Writer.init(&output.interface);
    var mz: std.ArrayList(f64) = .empty;
    defer mz.deinit(init.gpa);
    var intensity: std.ArrayList(f64) = .empty;
    defer intensity.deinit(init.gpa);

    var written: usize = 0;
    var skipped: usize = 0;
    while (try reader.nextDecodedRecord(&arrays)) |record| {
        if (record.node.kind != .spectrum or try record.msLevel(groups) != 2) continue;
        const ion = try firstIon(record, groups);
        if (ion == null or try record.representation(groups) != .centroid) {
            skipped += 1; // no precursor, or a profile spectrum that has no peaks yet
            continue;
        }
        mz.clearRetainingCapacity();
        intensity.clearRetainingCapacity();
        for (0..arrays.len()) |i| {
            const array = arrays.get(i).?;
            switch (array.role.?) {
                .mz => try append(init.gpa, &mz, array.values),
                .intensity => try append(init.gpa, &intensity, array.values),
                .time, .other => {},
            }
        }

        try writer.begin();
        try writer.param("TITLE", record.id);
        try writer.precursor(.{
            .mz = ion.?.mz.?.value,
            .intensity = if (ion.?.intensity) |value| value.value else null,
        });
        if (ion.?.charge) |charge| try writer.charges(&.{charge});
        if (try startSeconds(record, groups)) |seconds| try writer.retentionTime(seconds);
        try writer.peaks(mz.items, intensity.items, null);
        try writer.end();
        written += 1;
    }
    try writer.finish();
    std.debug.print("{d} spectra written, {d} skipped\n", .{ written, skipped });
}

/// The first selected ion with an m/z.
fn firstIon(record: mzml.model.Record, groups: []const mzml.cv.Group) !?mzml.model.SelectedIon {
    for (record.precursors()) |precursor| {
        for (try precursor.selectedIons()) |node| {
            const ion = try node.selectedIonValues(groups);
            if (ion.mz != null) return ion;
        }
    }
    return null;
}

fn startSeconds(record: mzml.model.Record, groups: []const mzml.cv.Group) !?f64 {
    const scans = record.scans();
    if (scans.len == 0) return null;
    const time = try scans[0].scanStartTime(groups) orelse return null;
    const unit = time.parameter.unit.accession orelse return error.NoTimeUnit;
    if (std.mem.eql(u8, unit.raw, "UO:0000010")) return time.value; // second
    if (std.mem.eql(u8, unit.raw, "UO:0000031")) return time.value * 60; // minute
    return error.UnknownTimeUnit;
}

fn append(allocator: std.mem.Allocator, list: *std.ArrayList(f64), values: Values) !void {
    try list.ensureUnusedCapacity(allocator, switch (values) {
        inline else => |v| v.len,
    });
    switch (values) {
        inline .float32, .float64 => |v| for (v) |x| list.appendAssumeCapacity(x),
        inline .int32, .int64 => |v| for (v) |x| list.appendAssumeCapacity(@floatFromInt(x)),
    }
}
```

```console
$ to-mgf small.pwiz.1.1.mzML ms2.mgf
34 spectra written, 0 skipped
$ head -7 ms2.mgf
BEGIN IONS
TITLE=controllerType=0 controllerNumber=1 scan=3
PEPMASS=810.79
RTINSECONDS=0.6731
231.3888397216797 26.54511260986328
233.33982849121094 20.447954177856445
239.39614868164062 17.99915885925293
```

- **Profile spectra are left out,** because MGF holds peaks and zmz does not pick any. Centroid the file first if it has none.
- **The title is the record's ID,** so a search result leads back to the spectrum. Some tools expect another form, such as `run.7.7.2`.
- **More than one precursor:** this program takes the first. MGF allows several `PEPMASS` lines, one `writer.precursor` call for each, but not every search engine reads them.
- **`f32` intensities** come out with the digits of their `f64` value. Print them through `f32` yourself if the file must stay short.

## Find the spectrum at a given time

An index finds records by ID and by position, not by time. But spectra nearly always stand in the order they were measured, so a binary search over positions gets there in a handful of lookups:

<!-- file: at-time.zig -->
```zig
const std = @import("std");
const mzml = @import("zmz").mzml;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const wanted = try std.fmt.parseFloat(f64, args[2]);
    const file = try std.Io.Dir.cwd().openFile(init.io, args[1], .{});
    defer file.close(init.io);
    const source: mzml.IndexedReader.Source = .{ .file = .{ .handle = file, .io = init.io } };
    var index = try mzml.IndexedReader.build(init.gpa, source, .{
        .reader = .{ .payload = .skip },
    });
    defer index.deinit();

    var spectra: usize = 0; // they come first in the index
    while (index.entryAt(spectra)) |entry| : (spectra += 1) if (entry.kind != .spectrum) break;

    // Narrow down to the first spectrum that starts after the wanted time.
    var low: usize = 0;
    var high = spectra;
    var lookups: usize = 0;
    while (low < high) : (lookups += 1) {
        const middle = low + (high - low) / 2;
        const minutes = try startMinutes(&index, init.gpa, middle);
        if (minutes <= wanted) low = middle + 1 else high = middle;
    }
    if (low == 0) return std.debug.print("the run starts later\n", .{});
    var record = (try index.at(init.gpa, .spectrum, low - 1)).?;
    defer record.deinit();
    std.debug.print("{s} of {d} spectra, found in {d} lookups\n", .{
        record.value.id, spectra, lookups + 1,
    });
}

fn startMinutes(index: *mzml.IndexedReader, allocator: std.mem.Allocator, at: usize) !f64 {
    var record = (try index.at(allocator, .spectrum, at)).?;
    defer record.deinit();
    const scans = record.value.scans();
    if (scans.len == 0) return error.NoScan;
    const groups = index.header().groups;
    const time = try scans[0].scanStartTime(groups) orelse return error.NoTime;
    const unit = time.parameter.unit.accession orelse return error.NoTimeUnit;
    if (std.mem.eql(u8, unit.raw, "UO:0000031")) return time.value; // minute
    if (std.mem.eql(u8, unit.raw, "UO:0000010")) return time.value / 60; // second
    return error.UnknownTimeUnit;
}
```

```console
$ at-time small.pwiz.1.1.mzML 0.2
controllerType=0 controllerNumber=1 scan=20 of 48 spectra, found in 7 lookups
```

It finds the last spectrum that starts at or before the time, and stops with an error at one that states no time.

> [!WARNING]
> mzML does not promise the order, and on a file that breaks it this search gives a wrong answer without noticing. When you cannot be sure, or have many times to look up, read the file once with `.payload = .skip`, and keep each spectrum's time and position in a list of your own.

## Shift every m/z by a few ppm

A mass correction touches one array of each record. The others keep their text byte for byte:

<!-- file: shift-mz.zig -->
```zig
const std = @import("std");
const mzml = @import("zmz").mzml;
const Node = mzml.model.Node;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const factor = 1 + try std.fmt.parseFloat(f64, args[3]) * 1e-6;
    const dir = std.Io.Dir.cwd();
    const source = try dir.openFile(init.io, args[1], .{});
    defer source.close(init.io);
    var in_buffer: [64 * 1024]u8 = undefined;
    var input = source.reader(init.io, &in_buffer);
    var reader = try mzml.StreamReader.init(init.gpa, &input.interface, .{});
    defer reader.deinit();
    const header = try reader.readHeader();

    const target = try dir.createFile(init.io, args[2], .{ .exclusive = true, .read = true });
    errdefer dir.deleteFile(init.io, args[2]) catch {};
    defer target.close(init.io);
    var out_buffer: [64 * 1024]u8 = undefined;
    var output = target.writer(init.io, &out_buffer);
    var writer = try mzml.Writer.initFile(init.gpa, &output, .{}, .{});
    defer writer.deinit();

    var decoded = mzml.DecodedArrays.init(init.gpa, .{});
    defer decoded.deinit();
    var builder = mzml.Builder.init(init.gpa, .{});
    defer builder.deinit();
    var encoder = mzml.arrays.Encoder.init(init.gpa, .fast);
    defer encoder.deinit();
    var scratch = std.heap.ArenaAllocator.init(init.gpa);
    defer scratch.deinit();

    try writer.writeHeader(header.*);
    while (try reader.nextItem()) |item| switch (item) {
        .record => |record| {
            builder.reset();
            encoder.reset();
            _ = scratch.reset(.retain_capacity);
            const arena = scratch.allocator();
            const nodes = try arena.dupe(Node, record.binaryArrays());
            const payloads = try arena.alloc(?mzml.Writer.ArrayPayload, nodes.len);
            for (nodes, payloads) |*node, *payload| {
                payload.* = null; // this array's text stays as it is
                if (try mzml.model.arrayRole(node.*, header.groups) != .mz) continue;
                const length = record.default_array_length;
                const old = try decoded.decodeArray(node.*, length, header.groups);
                const new = try shift(arena, old, factor); // must live until the record is written
                const prepared = try builder.prepareArrayFrom(
                    f64,
                    new,
                    node.*,
                    header.groups,
                    .{ .pipeline = .zlib },
                    &encoder,
                );
                node.* = prepared.array.node;
                payload.* = prepared.payload;
            }
            const changed = try withArrays(arena, record.node, nodes);
            try writer.writeRecordWithSelectedArrays(changed, payloads);
        },
        else => try writer.writeItem(item),
    };
    try writer.finish();
    try output.interface.flush();
}

fn shift(arena: std.mem.Allocator, old: mzml.DecodedArrays.Values, factor: f64) ![]const f64 {
    const new = try arena.alloc(f64, switch (old) {
        inline else => |v| v.len,
    });
    switch (old) {
        inline .float32, .float64 => |v| for (new, v) |*to, from| {
            to.* = from * factor;
        },
        inline .int32, .int64 => |v| for (new, v) |*to, from| {
            to.* = @as(f64, @floatFromInt(from)) * factor;
        },
    }
    return new;
}

fn withArrays(arena: std.mem.Allocator, source: Node, arrays: []const Node) !Node {
    const children = try arena.dupe(Node, source.children);
    for (children) |*child| {
        if (child.kind == .binary_data_array_list) child.children = arrays;
    }
    var node = source;
    node.children = children;
    return node;
}
```

```console
$ shift-mz tiny.pwiz.1.1.mzML shifted.mzML 1000
$ list-arrays shifted.mzML
scan=19  mz, float64, zlib: { 0, 1.001, 2.002, 3.0029999999999997 }
scan=19  intensity, float64, none: { 15, 14, 13, 12 }
scan=20  mz, float64, zlib: { 0, 2.002, 4.004, 6.005999999999999 }
scan=20  intensity, float64, none: { 20, 18, 16, 14 }
scan=21  mz, float64, zlib: {  }
scan=21  intensity, float64, none: {  }
sample=1 period=1 cycle=22 experiment=1  mz, float64, zlib: { 0, 1.001, 2.002, 3.0029999999999997 }
sample=1 period=1 cycle=22 experiment=1  intensity, float64, none: { 15, 14, 13, 12 }
tic  time, float64, none: { 0, 1, 2, 3 }
tic  intensity, float64, none: { 15, 14, 13, 12 }
sic  time, float64, none: { 0, 1, 2, 3 }
sic  intensity, float64, none: { 10, 9, 8, 7 }
```

The shifted arrays are stored as zlib-compressed `f64`, and the time and intensity arrays did not change at all. A precursor's m/z is metadata and not an array, so it still has its old value here: change its parameter too if your correction covers MS1.

## Give a file an index

For a file without an index, or one whose index broke when somebody edited it. The reader never looks at the old index, so a wrong one does no harm:

<!-- file: add-index.zig -->
```zig
const std = @import("std");
const mzml = @import("zmz").mzml;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const dir = std.Io.Dir.cwd();
    const source = try dir.openFile(init.io, args[1], .{});
    defer source.close(init.io);
    var in_buffer: [64 * 1024]u8 = undefined;
    var input = source.reader(init.io, &in_buffer);
    var reader = try mzml.StreamReader.init(init.gpa, &input.interface, .{});
    defer reader.deinit();
    errdefer if (reader.diagnostic()) |report| std.debug.print("{f}\n", .{report});
    const header = try reader.readHeader();

    const target = try dir.createFile(init.io, args[2], .{ .exclusive = true, .read = true });
    errdefer dir.deleteFile(init.io, args[2]) catch {};
    defer target.close(init.io);
    var out_buffer: [64 * 1024]u8 = undefined;
    var output = target.writer(init.io, &out_buffer);
    var writer = try mzml.Writer.initFile(init.gpa, &output, .{}, .{});
    defer writer.deinit();

    try writer.writeHeader(header.*);
    while (try reader.nextItem()) |item| switch (item) {
        // Count the records again: what the file declares may be wrong too.
        .list_start => |start| try writer.beginListWithAttributes(
            start.kind,
            null,
            start.list.attributes,
        ),
        else => try writer.writeItem(item),
    };
    try writer.finish();
    try output.interface.flush();
}
```

```console
$ sed 's/William Pennington/W. Pennington/' tiny.pwiz.1.1.mzML > edited.mzML
$ lookup edited.mzML scan=20
[ZMZ0008] open_index: record index or index entry is invalid (InvalidIndex); stage=index; input_event=24498; xml_rule=unexpected_text
error: InvalidIndex
$ add-index edited.mzML indexed.mzML
$ lookup indexed.mzML scan=20
scan=20: MS2, 2 arrays
```

To keep the file as it is and only look records up, `.policy = .rebuild` makes the same index in memory ([Indexed access](Indexed-access#use-the-files-index-or-make-one)).

## Read one file with several threads

zmz never starts a thread, and none of its types serves two at once. Several readers over one file are fine, though, so each thread opens its own, and takes the next record that nobody has taken:

<!-- file: threads.zig -->
```zig
const std = @import("std");
const mzml = @import("zmz").mzml;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const count = @max(1, try std.fmt.parseInt(usize, args[2], 10));

    const totals = try init.gpa.alloc(f64, try countSpectra(init, args[1]));
    defer init.gpa.free(totals);
    const workers = try init.gpa.alloc(Worker, count);
    defer init.gpa.free(workers);
    const threads = try init.gpa.alloc(std.Thread, count);
    defer init.gpa.free(threads);
    var next: std.atomic.Value(usize) = .init(0);
    {
        var started: usize = 0;
        // Wait for them also when one cannot be started: they use what this function owns.
        defer for (threads[0..started]) |thread| thread.join();
        for (workers, threads) |*worker, *thread| {
            worker.* = .{ .init = init, .path = args[1], .next = &next, .totals = totals };
            thread.* = try std.Thread.spawn(.{}, Worker.run, .{worker});
            started += 1;
        }
    }
    for (workers) |worker| if (worker.failure) |err| return err;

    var sum: f64 = 0;
    for (totals) |total| sum += total;
    std.debug.print("{d} spectra, summed intensity {d:.0}\n", .{ totals.len, sum });
}

const Worker = struct {
    init: std.process.Init,
    path: []const u8,
    next: *std.atomic.Value(usize), // the first spectrum nobody has taken
    totals: []f64, // shared, one place for each spectrum
    failure: ?anyerror = null,

    fn run(self: *Worker) void {
        self.work() catch |err| {
            self.failure = err;
        };
    }

    fn work(self: *Worker) !void {
        const io = self.init.io;
        const allocator = self.init.gpa; // safe to share between threads
        const file = try std.Io.Dir.cwd().openFile(io, self.path, .{});
        defer file.close(io);
        const source: mzml.IndexedReader.Source = .{ .file = .{ .handle = file, .io = io } };
        var index = try mzml.IndexedReader.build(allocator, source, .{});
        defer index.deinit();
        var arrays = mzml.DecodedArrays.init(allocator, .{});
        defer arrays.deinit();

        while (true) {
            const at = self.next.fetchAdd(1, .monotonic);
            if (at >= self.totals.len) return;
            var record = (try index.atDecoded(allocator, .spectrum, at, &arrays)).?;
            defer record.deinit();
            self.totals[at] = totalIntensity(&arrays);
        }
    }
};

fn countSpectra(init: std.process.Init, path: []const u8) !usize {
    const file = try std.Io.Dir.cwd().openFile(init.io, path, .{});
    defer file.close(init.io);
    const source: mzml.IndexedReader.Source = .{ .file = .{ .handle = file, .io = init.io } };
    var index = try mzml.IndexedReader.build(init.gpa, source, .{});
    defer index.deinit();
    var count: usize = 0;
    while (index.entryAt(count)) |entry| : (count += 1) if (entry.kind != .spectrum) break;
    return count;
}

fn totalIntensity(arrays: *const mzml.DecodedArrays) f64 {
    var total: f64 = 0;
    for (0..arrays.len()) |i| {
        const array = arrays.get(i).?;
        if (array.role != .intensity) continue;
        switch (array.values) {
            inline .float32, .float64 => |v| for (v) |x| {
                total += x;
            },
            inline .int32, .int64 => |v| for (v) |x| {
                total += @floatFromInt(x);
            },
        }
    }
    return total;
}
```

```console
$ threads small.pwiz.1.1.mzML 1
48 spectra, summed intensity 581114595
$ threads small.pwiz.1.1.mzML 4
48 spectra, summed intensity 581114595
```

- **It scales.** On a 241 MB file with zlib arrays, one thread took 0.47 s, two 0.24 s, four 0.13 s, and eight 0.07 s with 10 MB of memory.
- **Hand records out one by one,** as the counter does. With fixed shares, every second record for each of two threads, that same file was no faster with two than with one: its large and small spectra alternate, and one thread got all the large ones.
- **The file needs its index.** For plain mzML give it one [first](#give-a-file-an-index): a rebuilt index would cost every thread a pass over the whole file.
- **Order costs nothing here,** because each result has its place. To write records in order, collect each thread's output and write from one thread.
- **Many files at once** is simpler still: one thread for each file, each with a `StreamReader`.

## Verify the checksum of an indexed file

An indexed file ends with a SHA-1 of itself, from the first byte through the opening tag `<fileChecksum>`. zmz writes it and does not check it unasked, since that takes a second pass over the file:

<!-- file: checksum.zig -->
```zig
const std = @import("std");
const mzml = @import("zmz").mzml;
const Sha1 = std.crypto.hash.Sha1;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const file = try std.Io.Dir.cwd().openFile(init.io, args[1], .{});
    defer file.close(init.io);
    var buffer: [64 * 1024]u8 = undefined;
    var input = file.reader(init.io, &buffer);

    var reader = try mzml.StreamReader.init(init.gpa, &input.interface, .{
        .payload = .skip,
        .retain_index = true, // keep what follows the records
    });
    defer reader.deinit();
    while (try reader.nextRecord()) |_| {}
    const trailer = reader.indexTrailer() orelse
        return std.debug.print("no index, so no checksum\n", .{});
    const declared = for (trailer) |node| {
        if (node.kind == .file_checksum) break node;
    } else return std.debug.print("the index has no checksum\n", .{});

    try input.seekTo(0);
    var hash_buffer: [64 * 1024]u8 = undefined;
    var hashing: std.Io.Writer.Hashing(Sha1) = .init(&hash_buffer);
    try input.interface.streamExact64(&hashing.writer, declared.content_offset);
    try hashing.writer.flush();
    const actual = std.fmt.bytesToHex(hashing.hasher.finalResult(), .lower);
    const text = std.mem.trim(u8, declared.text orelse "", " \t\r\n");
    const same = std.ascii.eqlIgnoreCase(text, &actual);
    std.debug.print("{s}: {s}\n", .{ if (same) "ok" else "DIFFERS", actual });
}
```

```console
$ checksum tiny.pwiz.1.1.mzML
ok: 8a908dc1c5c31c43adca79dbe1a5b72e76686cb4
$ checksum edited.mzML
DIFFERS: f046da4c0d003cb2f2c6e7615c4e64bbdb775771
```
