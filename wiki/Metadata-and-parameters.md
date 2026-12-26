# Metadata and parameters

A record is a tree of nodes that mirrors the XML, and most of what you want from it is one call away: the MS level, the scan time, the precursor. The calls share a few strict rules, and one more call reaches every term they do not cover.

## The common fields

<!-- file: describe.zig -->
```zig
const std = @import("std");
const mzml = @import("zmz").mzml;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const file = try std.Io.Dir.cwd().openFile(init.io, args[1], .{});
    defer file.close(init.io);
    var buffer: [64 * 1024]u8 = undefined;
    var input = file.reader(init.io, &buffer);

    var reader = try mzml.StreamReader.init(init.gpa, &input.interface, .{ .payload = .skip });
    defer reader.deinit();
    const groups = (try reader.readHeader()).groups;

    while (try reader.nextRecord()) |record| {
        if (record.node.kind != .spectrum) continue;
        std.debug.print("{s}\n  MS{?d}, {?t}, {?t}\n", .{
            record.id,
            try record.msLevel(groups),
            try record.polarity(groups),
            try record.representation(groups),
        });
        for (record.scans()) |scan| {
            const time = try scan.scanStartTime(groups) orelse continue;
            std.debug.print("  at {d} {?s}\n", .{ time.value, time.parameter.unit.name });
        }
        for (record.precursors()) |precursor| try describePrecursor(precursor, groups);
    }
}

fn describePrecursor(precursor: mzml.model.Node, groups: []const mzml.cv.Group) !void {
    if (precursor.child(.isolation_window)) |node| {
        const window = try node.isolationWindowValues(groups);
        if (window.target) |target| {
            if (window.lower_offset != null and window.upper_offset != null) {
                const low = target.value - window.lower_offset.?.value;
                const high = target.value + window.upper_offset.?.value;
                std.debug.print("  isolated m/z {d} to {d}\n", .{ low, high });
            } else std.debug.print("  isolated around m/z {d}\n", .{target.value});
        }
    }
    for (try precursor.selectedIons()) |node| {
        const ion = try node.selectedIonValues(groups);
        const mz = if (ion.mz) |number| number.value else continue;
        std.debug.print("  selected m/z {d}, charge {?d}\n", .{ mz, ion.charge });
    }
}
```

```console
$ describe tiny.pwiz.1.1.mzML
scan=19
  MS1, positive, centroid
  at 5.8905 minute
scan=20
  MS2, positive, profile
  at 5.9905 minute
  isolated m/z 444.8 to 445.8
  selected m/z 445.34, charge 2
scan=21
  MS1, positive, centroid
sample=1 period=1 cycle=22 experiment=1
  MS1, positive, centroid
  at 42.05 second
```

- **On a record:** `msLevel`, `polarity`, `representation`, `scans`, `precursors`, `products`, `binaryArrays`, `arrays` (typed descriptors), and `arrayByRole`.
- **On a scan:** `scanStartTime`. **On a precursor:** `selectedIons`, and its isolation window as a child node. **On a selected ion:** `selectedIonValues`. **On an isolation window:** `isolationWindowValues`.
- **On any node:** `parameter`, `integer`, and `number`, for every other term ([below](#any-other-term)).

Numbers come back as a `model.Number`: the `value` as `f64`, and the `parameter` it was read from, with its unit and its text as written.

> [!IMPORTANT]
> Units are never converted. Look at the last spectrum above: its time is in seconds, while the others are in minutes, in one file. Read `time.parameter.unit.accession`, or let the [resolver](Vocabulary#numbers-with-units) name the unit.

The units you will meet most:

| Unit                      | Accession    | On                |
| ------------------------- | ------------ | ----------------- |
| minute                    | `UO:0000031` | scan start time   |
| second                    | `UO:0000010` | scan start time   |
| m/z                       | `MS:1000040` | ions and windows  |
| electronvolt              | `UO:0000266` | collision energy  |
| number of detector counts | `MS:1000131` | intensities       |

Compare accessions and not names: older files call the last one "number of counts".

## The isolation window is a target and two distances

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/isolation-window-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/isolation-window-light.png">
    <img alt="An m/z axis with the isolation window of scan=20: target 445.3, a lower offset of 0.5 and an upper offset of 0.5, so the window runs from 444.8 to 445.8. The selected ion lies at 445.34." src="assets/isolation-window-light.png">
  </picture>
</p>
<p align="center"><sub><b>Figure 1.</b> The window of <code>scan=20</code>. The offsets are lengths, not positions, and the selected ion need not lie on the target.</sub></p>

`lower_offset` and `upper_offset` are distances from `target`, as the file states them. Many files give no offsets, and some give no window, so each field is optional, and zmz fills in none of them. A target without offsets says where the instrument aimed and not how wide it looked: treat the width as unknown, not as zero.

## The rules behind every helper

These are strict on purpose. Ambiguous metadata is an error, not a coin toss.

| The file says               | You get                |
| --------------------------- | ---------------------- |
| nothing                     | `null`                 |
| the same term twice         | `RepeatedParameter`    |
| two contradicting flags     | `ConflictingParameter` |
| `value="abc"` for a number  | `InvalidValue`         |
| `value=""` for a number     | `EmptyValue`           |
| a number without `value`    | `MissingValue`         |
| an undefined group          | `MissingGroup`         |

- A term given twice is an error even when both agree, since nothing says which one was meant.
- A helper called on the wrong kind of node, such as `msLevel` on a chromatogram, is `UnexpectedElement`.
- When one bad field should not cost you the others, `selectedIonFields` and `isolationWindowFields` return each field as its own error union.
- Older files are helped where the standard changed. A selected ion's m/z falls back to the generic term `MS:1000040` that historical writers used, and polarity and centroid or profile flags are also found where mzML 1.0 allows them. Flags in more than one of those places must agree.

These errors are about one value. They do not stop the reader: catch them, and go on to the next record.

```zig
const level = record.msLevel(header.groups) catch |err| switch (err) {
    error.RepeatedParameter, error.InvalidValue => null, // this record's problem: skip the field
    else => return err,
};
if (level == 2) std.debug.print("{s}\n", .{record.id});
```

## Any other term

A parameter is found by its accession, on the node that carries it. `model.Terms` names the common ones, and any other is written out:

```zig
const groups = header.groups;
// The total ion current, a parameter of the spectrum itself.
if (try record.node.number(groups, .{ .raw = "MS:1000285" })) |tic|
    std.debug.print("TIC {d}\n", .{tic.value});
// The collision energy, a parameter of the precursor's activation.
for (record.precursors()) |precursor| {
    const activation = precursor.child(.activation) orelse continue;
    if (try activation.number(groups, .{ .raw = "MS:1000045" })) |energy|
        std.debug.print("{d} {?s}\n", .{ energy.value, energy.parameter.unit.name });
}
// A term that is a flag, or whose value is text: the parameter itself.
for (record.scans()) |scan| {
    if (try scan.parameter(groups, .{ .raw = "MS:1000512" })) |filter|
        std.debug.print("{?s}\n", .{filter.value});
}
```

`integer(T, groups, accession)` reads a whole number of the type you name, and `Overflow` says it does not fit. To find an accession, search the [PSI-MS vocabulary](https://www.ebi.ac.uk/ols4/ontologies/ms), or list what a file uses, as [XML events](XML-events#count-the-terms-of-a-file) does.

## Every parameter, groups included

A file can define parameters once in its header, in a **parameter group**, and refer to the group from many records. The sample's MS2 spectrum starts with such a reference:

```xml
<referenceableParamGroup id="CommonMS2SpectrumParams">
  <cvParam cvRef="MS" accession="MS:1000580" name="MSn spectrum" value=""/>
  <cvParam cvRef="MS" accession="MS:1000130" name="positive scan" value=""/>
</referenceableParamGroup>
```

zmz keeps the reference as a reference, and the helpers look through it. That is why they take `header.groups`. `cv.EffectiveIterator` does the same for a walk over all parameters:

```zig
fn printParameters(node: mzml.model.Node, groups: []const mzml.cv.Group) !void {
    var it: mzml.cv.EffectiveIterator = .{ .entries = node.params, .groups = groups };
    while (try it.next()) |entry| switch (entry) {
        .cv => |p| std.debug.print("{?s} = {?s}\n", .{ p.name, p.value }),
        .user => |p| std.debug.print("user {?s} = {?s}\n", .{ p.name, p.value }),
        .group_ref => unreachable, // the iterator has replaced it by the group's parameters
    };
}
```

`node.params` itself holds the entries as written. Each is a `cv.Entry`: a `.cv` parameter, a `.user` parameter, or a `.group_ref`. In all of them an absent attribute is `null` and an empty one is `""`, and nothing is corrected: an outdated name, a misspelled unit, or an accession that does not exist comes back as it stands. Whether it is right is a separate question, which the [Vocabulary](Vocabulary) answers.

A unit does not promise a number. The term that names an array, such as "m/z array", carries the unit of the array's numbers and has no value of its own, so a program that parses every parameter with a unit will stop at a perfectly good file.

> [!TIP]
> A group can hold any number of parameters. The helpers find a term in a large one without walking through it, however many elements refer to it. `EffectiveIterator` visits every parameter each time.

## The tree underneath

Every element zmz models is a `model.Node`. A `model.Record` holds the node of a spectrum or a chromatogram, `record.node`, with its `id`, `index`, and `default_array_length` read out of the attributes.

- **`kind`**: which element, such as `.spectrum`, `.scan`, or `.binary_data_array`.
- **`attributes`**: in source order; `node.attribute("id")` looks one up.
- **`params`** and **`children`**: in source order; `node.child(.scan_list)` returns the first child of a kind.
- **`content`**: how parameters, children, and unfamiliar XML interleave, when it is not simply parameters first. A copy keeps the original order because of it.
- **`text`**: an array's Base64 text, when it was kept.
- **`start_offset`**, **`content_offset`**, **`end_offset`**: byte positions in the file.

Files carry things zmz does not model: vendor extensions, elements of other namespaces, a second copy of a container that should appear once. They sit in `node.content` as self-contained XML, in their place, and writing the node writes them back. The helpers ignore them, so they never change what `msLevel` or `scans` returns.
