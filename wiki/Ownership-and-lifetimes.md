# Ownership and lifetimes

zmz hands you slices into its own buffers instead of copying, which is a big part of why it is fast and small. The price is that every slice has a lifetime, and using one after it ends reads memory that now holds something else. Honestly, this is the part that bites. The rules are few and regular, though.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/lifetimes-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/lifetimes-light.png">
    <img alt="A timeline of a reading loop. The header lives from readHeader to deinit. Record 1 lives until the second call of next, record 2 until the call that returns null, and the decoded numbers likewise. An owned record and a diagnostic outlive the reader." src="assets/lifetimes-light.png">
  </picture>
</p>
<p align="center"><sub><b>Figure 1.</b> One loop over two records. The call that returns null also ends the last record, so nothing borrowed is left to read after the loop but the header.</sub></p>

## What lives how long

| You hold                     | It lives until        |
| ---------------------------- | --------------------- |
| the header from `readHeader` | the reader's `deinit` |
| a reader's record            | the next read         |
| an item from `nextItem`      | the next read         |
| `arrays.get(i)`              | the next decode       |
| an event from `Events.next`  | the next event        |
| an `owned` copy              | its own `deinit`      |
| an index's record            | its own `deinit`      |
| `Entry.id` from `entryAt`    | the next `entryAt`    |
| what a `Builder` returned    | `reset` or `deinit`   |
| what an `Encoder` returned   | `reset` or `deinit`   |
| a block from `mgf.Reader`    | the next block        |
| an indexed MGF block         | its own `deinit`      |
| a record from `imzml.Reader` | the next read         |
| a `Diagnostic`               | you drop it           |

- **The next read** is any read call on the same reader, including one that fails and one that returns null.
- **The next decode** is any decoding call into the same `DecodedArrays`, by a reader or by its own methods, and `reset`.
- **A `Diagnostic`** is a plain value and outlives the reader it came from.

## What a stale slice looks like

This program collects every ID and prints the list at the end. It compiles, it runs, and it is wrong, because each ID is a slice into a record that is gone:

```zig
fn staleIds(allocator: std.mem.Allocator, reader: *mzml.StreamReader) !void {
    var ids: std.ArrayList([]const u8) = .empty;
    defer ids.deinit(allocator);
    while (try reader.nextRecord()) |record| try ids.append(allocator, record.id); // wrong
    for (ids.items) |id| std.debug.print("{s}\n", .{id});
}
```

For the six records of the [sample file](Getting-started#3-run-it), a Debug build printed this, with unprintable bytes shown as escapes:

```text
\xaa\xaa\xaa\xaa\xaa\xaa\xaa
\xaa\xaa\xaa\xaa\xaa\xaa\xaa
\x11\x00\x00\x00\x00\x00\x00
cessingMSMS:1000627selected ion current
sic
sic
```

The storage behind a record is reused for the next one, so a stale slice shows whatever lies there now. No error says so, and a release build may print something that looks right. The fix is one copy for each value you keep, and nothing else of the record:

```zig
fn keepIds(allocator: std.mem.Allocator, reader: *mzml.StreamReader) !std.ArrayList([]const u8) {
    var ids: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (ids.items) |id| allocator.free(id);
        ids.deinit(allocator);
    }
    while (try reader.nextRecord()) |record| {
        const id = try allocator.dupe(u8, record.id);
        errdefer allocator.free(id);
        try ids.append(allocator, id);
    }
    return ids;
}
```

## Keeping a whole record

`owned.Record.init` copies every slice of a record into storage of its own:

```zig
fn keepFirst(allocator: std.mem.Allocator, reader: *mzml.StreamReader) !?mzml.owned.Record {
    const record = try reader.nextRecord() orelse return null;
    return try mzml.owned.Record.init(allocator, record, .{});
}
```

Read it through `kept.value`, and call `kept.deinit()` when you are done. Its parameters may refer to groups in the header, which are not copied with it: keep an `owned.Header` beside it if you will ask it for its MS level or anything else that takes `groups`. `owned.Item` does the same for items.

> [!TIP]
> Copying each record of a file costs more than reading it. To remember the ID and MS level of every spectrum, keep those two values, not a record for each.

## Keeping numbers

`DecodedArrays` owns its buffers and fills them again for each record. Its numbers survive ordinary reads such as `nextRecord`, and even the reader's `deinit`, but not its own next decoding call. To keep some, copy them:

```zig
fn keepMz(allocator: std.mem.Allocator, arrays: *const mzml.DecodedArrays) !?[]f64 {
    const array = arrays.get(0) orelse return null;
    return switch (array.values) {
        .float64 => |values| try allocator.dupe(f64, values),
        else => null,
    };
}
```

`reset` empties it and keeps its memory for reuse. A failed read, and the end of the file, leave it empty.

## What must outlive the reader or writer

The other direction matters as much: zmz borrows from you.

- **The input.** A reader keeps a pointer to your `std.Io.Reader`, so the file reader and its buffer stay where they are until `deinit`. A writer keeps one to its sink.
- **An index's file.** It stays open and unchanged. A lookup in a file that has changed since returns `StaleSource`.
- **The values of a prepared array.** `Builder.prepareArray` copies the metadata and borrows the numbers and the encoder until the record is written. Reset the encoder after the record, never between its arrays.
- **Selector state.** What `user_data` points at stays valid while the reader is used.

## Do not copy the types themselves

Readers, writers, indexes, builders, `DecodedArrays`, encoders, and the `owned` types each have one owner. A copy shares the original's memory, so both would free it. Make each one where it will live, and pass a pointer to it:

```zig
fn sumOfPeaks(reader: *mzml.StreamReader, arrays: *mzml.DecodedArrays) !usize {
    var count: usize = 0;
    while (try reader.nextDecodedRecord(arrays)) |_| {
        const first = arrays.get(0) orelse continue;
        switch (first.values) {
            inline else => |values| count += values.len,
        }
    }
    return count;
}
```

## One call at a time

Your selection callbacks, input reader, allocator, and sink all run inside zmz calls. If one of them calls back into the same reader or writer, that inner call returns `InvalidState`, and the running one is unharmed. No reentrancy, by design.

Nothing in zmz locks, either: one reader, index, or writer serves one thread at a time. For parallel work, open one for each thread ([Recipes](Recipes#read-one-file-with-several-threads)).
