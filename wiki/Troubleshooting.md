# Troubleshooting

Look for what you see, in the words you see it in. If zmz named an error, the [Error index](Error-index) has it by name; here is what goes wrong around it.

- [It does not compile](#it-does-not-compile)
- [It stops with an error](#it-stops-with-an-error)
- [It runs, and the result looks wrong](#it-runs-and-the-result-looks-wrong)
- [The file I wrote is bad](#the-file-i-wrote-is-bad)
- [It is slow, or takes too much memory](#it-is-slow-or-takes-too-much-memory)

## It does not compile

**`no module named 'zmz' available within module`**

The program does not know the dependency. `build.zig` needs both the `b.dependency("zmz", ...)` line and the `.imports` entry, as in [Getting started](Getting-started#1-make-a-project), and `build.zig.zon` the entry that `zig fetch --save` writes.

**`expected type '*Io.Reader', found '*Io.File.Reader'`**

Pass the interface of the file reader and not the reader itself: `&input.interface`. The same goes for writers, except where a parameter is a `*std.Io.File.Writer`, as in `Writer.initFile(gpa, &output, ...)`.

**`expected type '*T', found '*const T'`** on a zmz type

It is declared `const`. Readers, writers, builders, and `DecodedArrays` change as they work: use `var`.

**`switch must handle all possibilities`** on `array.values`

A file may store four number types. Handle them together with `inline else => |values| ...`, or see the `number` helper of the [Cheat sheet](Cheat-sheet#a-program-to-start-from).

**`expected type 'cv.source.Accession', found '*const [10:0]u8'`**, or the same with `?cv.source.Accession`

An accession is a struct around the text: `.{ .raw = "MS:1000285" }`.

**`invalid format string 'd' for type '?i32'`**

The value may be missing, since the file need not state it. Print it with `{?d}`, or unwrap it first.

**Errors inside the standard library, or about `std.Io`**

Check `zig version`. zmz builds with Zig 0.16.0, and examples for other versions, which much of what you find on the web is, do not fit it.

## It stops with an error

**`InvalidXml` with `input_event=0`**

The file is not XML at all. It may be empty, or still gzipped, in which case the report says `xml_rule=invalid_character` ([Gzipped files](Gzipped-files)).

**`DtdForbidden`**

Usually a web page that was saved in place of the download, such as an error page or a login form. Look at the first lines of the file. An mzML file with a `DOCTYPE` of its own is refused too: delete that line.

**`InvalidXml` with `xml_rule=unexpected_end`**

The file is cut short. `input_event` is its size in bytes. Compare it with the original, and copy or convert again.

**`WrongNamespace`**

XML, but not mzML: often mzXML or mzData, which are older formats. Convert the file with ProteoWizard's `msconvert`.

**`MissingIndex` or `InvalidIndex` when you open an `IndexedReader`**

The file has no index, or was edited after it was indexed. Open it with `.policy = .rebuild`, or [write it a new index](Recipes#give-a-file-an-index) once.

**`UnsupportedEncoding`**

`ZMZ0003` is about the text of the file, `ZMZ0004` about one array. For an array, the record's metadata is still readable: skip arrays you do not need with a [selector](Reading#decode-only-what-you-need).

**`FailedState`**

Not the real error. An earlier call failed, and its error was caught or ignored. Print `reader.diagnostic()` there.

**`InvalidOptions` from `StreamReader.init`**

The input has no buffer: `file.reader(io, &buffer)` with an empty `buffer`.

**Another tool reads the file, and zmz refuses it**

zmz refuses what it could only guess at, and many tools guess. The report says which byte to look at. If the file is right and zmz is wrong, that is a [bug report](Checking-files#what-these-do-not-do) worth having.

## It runs, and the result looks wrong

**IDs or names come out as garbage, or as text from somewhere else**

They were kept past their lifetime. `record.id` points into the reader, and the next read overwrites it. Copy what you keep: [Ownership and lifetimes](Ownership-and-lifetimes#what-a-stale-slice-looks-like).

**Nothing is printed**

Your output has a buffer that was never flushed: `try output.interface.flush();` at the end.

**A spectrum has no peaks**

`arrays.len() == 0` means that nothing was decoded: a selector skipped the record, or it has no arrays, which `record.binaryArrays().len` tells apart. Arrays of length 0 are an empty spectrum, which is common and legal.

**Retention times are off by a factor of 60**

The file states minutes, or seconds, and zmz never converts. Look at `time.parameter.unit` ([Metadata and parameters](Metadata-and-parameters#the-common-fields)).

**m/z and intensity are swapped, or peaks are out of order**

Arrays come in the order of the file, and the peaks in the order of the array. Find arrays by `role` and not by position, and sort if you need to.

**Values differ slightly from another tool's**

Three usual reasons. The other tool holds 32-bit numbers where the file has 64. The array is MS-Numpress, which [rounds when it is written](MS-Numpress), and with `numpress_precision = .declared` once more when it is read. Or the other tool centroids or converts units on the way.

**`msLevel` is null**

The file does not say. For chromatograms, `msLevel` is an error: test `record.node.kind == .spectrum` first.

## The file I wrote is bad

**It is empty, or breaks off**

Call `writer.finish()`, then flush the sink, then close the file, in this order.

**`CountMismatch`**

The list was opened with another number of records than you wrote. With `initFile`, open it with `null`.

**`InvalidIndex` after filtering**

Records are numbered from 0 without gaps, and yours still have their old `index`. [Keep some of the spectra](Rewriting-files#keep-some-of-the-spectra) shows how to renumber them.

**`NotOpenForReading` from `finish`**

The checksum needs to read the file back: `createFile(io, path, .{ .read = true })`.

**It is all on one line**

That is how zmz writes. `xmllint --format FILE` lays it out for you.

**The XML between spectra is gone**

The copy loop uses `nextRecord`. Use [`nextItem`](Rewriting-files).

## It is slow, or takes too much memory

**Everything takes twenty times as long as it should**

It is a Debug build. A pass that takes 0.18 s in ReleaseFast took 3.4 s in Debug. Use `zig build -Doptimize=ReleaseFast`.

**Memory grows with the file**

Something of yours keeps records or arrays: `owned.Record` for each spectrum, or a list of all peaks. zmz holds one record at a time. An index holds some 30 bytes for each, or more when the IDs follow no pattern.

**A second thread makes it no faster**

One reader cannot serve two threads, and records of different sizes need to be handed out one by one: [Read one file with several threads](Recipes#read-one-file-with-several-threads).
