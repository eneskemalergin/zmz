# XML events

`mzml.Events` gives you the document as it is written: every start tag, end tag, and run of text, each with the bytes it came from. It knows XML, and asks nothing of the document as mzML. A validator works at this level, and so does anything else that needs to see what a record reader leaves out, or to say where in the file it was.

## What comes out

Take one line of XML, with an empty element and a character reference in it:

<!-- file: snippet.xml -->
```xml
<run id="r1"><cvParam accession="MS:1000511" value="2"/>a &amp; b</run>
```

<!-- file: list-events.zig -->
```zig
const std = @import("std");
const mzml = @import("zmz").mzml;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const file = try std.Io.Dir.cwd().openFile(init.io, args[1], .{});
    defer file.close(init.io);
    var buffer: [64 * 1024]u8 = undefined;
    var input = file.reader(init.io, &buffer);

    var events = try mzml.Events.init(init.gpa, &input.interface, .{});
    defer events.deinit();
    errdefer if (events.diagnostic()) |report| std.debug.print("{f}\n", .{report});
    while (try events.next()) |event| {
        std.debug.print("{d}..{d}  ", .{ event.span.start, event.span.end });
        switch (event.data) {
            .start_element => |start| std.debug.print("start {s}, {d} attributes\n", .{
                start.name.raw, start.attributes.len,
            }),
            .end_element => |end| std.debug.print("end {s}\n", .{end.name.raw}),
            .text => |text| std.debug.print("text \"{s}\"\n", .{text.bytes}),
        }
    }
}
```

```console
$ list-events snippet.xml
0..13  start run, 1 attributes
13..56  start cvParam, 2 attributes
56..56  end cvParam
56..58  text "a "
58..65  text "& b"
65..71  end run
```

- **Names** come as written (`name.raw`, prefix included) and taken apart (`name.expanded`, with the namespace it resolves to).
- **Spans** are byte offsets in the file, start and one past the end. `& b` is three bytes to you and seven in the file.
- **Text arrives in runs,** and one element's text may be several, here cut where the reference begins. No run is longer than 64 KiB, so an array of megabytes streams past. Join them when you need the whole.
- **An empty element** gives a start and an end event, the end with an empty span.
- **References are resolved** (`&amp;`, `&#233;`), line ends are normalized, and CDATA arrives as text.
- **Comments, processing instructions, and the XML declaration** give no events. The gap between two spans is where they were.

Each event's slices last until the next call of `next`.

## Count the terms of a file

This program counts every accession a document uses, a quick way to see what a producer writes:

<!-- file: count-terms.zig -->
```zig
const std = @import("std");
const mzml = @import("zmz").mzml;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const file = try std.Io.Dir.cwd().openFile(init.io, args[1], .{});
    defer file.close(init.io);
    var buffer: [64 * 1024]u8 = undefined;
    var input = file.reader(init.io, &buffer);

    var events = try mzml.Events.init(init.gpa, &input.interface, .{});
    defer events.deinit();
    var counts: std.StringArrayHashMapUnmanaged(usize) = .empty;
    while (try events.next()) |event| {
        if (event.data != .start_element) continue;
        const start = event.data.start_element;
        if (!std.mem.eql(u8, start.name.expanded.local, "cvParam")) continue;
        const accession = (start.attributeRaw("accession") orelse continue).value;
        const name = (start.attributeRaw("name") orelse continue).value;
        const slot = try counts.getOrPut(arena, accession);
        if (!slot.found_existing) {
            // The event's slices end with the next call, so a new key is copied.
            slot.key_ptr.* = try arena.dupe(u8, accession);
            slot.value_ptr.* = 0;
            std.debug.print("{d: >6}  {s}  {s}\n", .{ event.span.start, accession, name });
        }
        slot.value_ptr.* += 1;
    }
    std.debug.print("{d} terms\n", .{counts.count()});
    const most = std.mem.findMax(usize, counts.values());
    std.debug.print("most used: {s}, {d} times\n", .{ counts.keys()[most], counts.values()[most] });
}
```

It prints where each term first appears, then the totals. The end of it, for the [sample file](Getting-started#3-run-it):

```console
$ count-terms tiny.pwiz.1.1.mzML 2>&1 | tail -8
 13589  MS:1000041  charge state
 13771  MS:1000133  collision-induced dissociation
 13879  MS:1000045  collision energy
 20773  MS:1000235  total ion current chromatogram
 21185  MS:1000595  time array
 22357  MS:1000627  selected ion current chromatogram
56 terms
most used: MS:1000523, 12 times
```

With `.skip_whitespace_text = true` in its options, `Events` leaves out text that is only indentation. `Events.kindOf(name)` maps an element's name to a `model.Kind` and `mzml.model.encodingTerm(accession)` an accession to what it says about an array's encoding, both from the tables the readers use, so an event program agrees with them.

## What it checks

`Events` checks the XML rules that reading depends on: tags that match, valid characters and references, no attribute given twice, namespaces that are declared, one root element. Any root is allowed, and any structure.

- A `DOCTYPE` is refused, with it every entity a document could declare.
- Names are ASCII only, which XML itself does not require.
- The first failure stops it, and `diagnostic()` gives the rule that broke and the byte it broke at. [Errors and diagnostics](Errors-and-diagnostics) reads such a report.

## Decode an array from events

A program that lives on events can still decode numbers as the readers do. Collect the array's type and compression from its parameters with `encodingTerm`, and its length from `arrayLength` or the record's `defaultArrayLength`. Then hand its text over through a small source of your own:

```zig
/// The text of one element, run by run, for decodeArrayText.
const TextRuns = struct {
    events: *mzml.Events,

    /// The next run, or null once the element has ended.
    pub fn next(self: *TextRuns) !?[]const u8 {
        const event = try self.events.next() orelse return null;
        return switch (event.data) {
            .text => |text| text.bytes,
            .end_element => null,
            .start_element => error.UnexpectedElement,
        };
    }
};

/// Decodes one array. The last event was the start tag of its binary element.
fn decodeBinary(
    events: *mzml.Events,
    arrays: *mzml.DecodedArrays,
    encoding: mzml.model.Encoding,
    length: usize,
) !mzml.DecodedArrays.Values {
    var text: TextRuns = .{ .events = events };
    return arrays.decodeArrayText(encoding, length, &text);
}
```

The limits and the order of errors are the readers' own. Remember that a file may give an array's terms in a parameter group of the header, which events show where it is defined and not where it is used.

Memory stays flat only if your program keeps it so: one small allocation for each parameter can cost more than the parsing. Reuse a buffer.
