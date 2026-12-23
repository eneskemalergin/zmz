# AI assistants

An assistant that has never seen zmz will invent an API for it, and most of the Zig it has seen is older than 0.16. Both have a cure: let it read these pages, and let it compile what it writes.

## Let it read the wiki

Every page is plain Markdown at a fixed address, where `PAGE` is the name at the end of the page's own address:

```text
https://raw.githubusercontent.com/wiki/eneskemalergin/zmz/PAGE.md
```

- **For any task:** [`Cheat-sheet`](Cheat-sheet), a program to start from and the whole library in 1,400 words.
- **For a whole program like yours:** [`Recipes`](Recipes), [`Rewriting-files`](Rewriting-files), [`Writing`](Writing), [`MGF`](MGF), or [`imzML`](imzML). Every complete program on them compiles as it stands.
- **For exact signatures:** [`API-mzML`](API-mzML), [`API-MGF`](API-MGF), [`API-imzML`](API-imzML), [`API-vocabulary`](API-vocabulary), and [`API-arrays-and-codecs`](API-arrays-and-codecs).
- **For an error it ran into:** [`Error-index`](Error-index).

If it cannot open addresses, paste the text of the cheat sheet and of the API page of your format.

## Rules to give it

Put this in the `AGENTS.md`, `CLAUDE.md`, or whatever file your assistant reads in your project:

```text
# zmz: mzML, MGF, and imzML in Zig

Documentation, as Markdown: https://raw.githubusercontent.com/wiki/eneskemalergin/zmz/PAGE.md
Read PAGE = Cheat-sheet before writing code. Signatures: API-mzML, API-MGF, API-imzML, API-vocabulary,
API-arrays-and-codecs. Whole programs: Recipes, Rewriting-files, Writing. Errors: Error-index.
Use no name that is not on one of those pages.

Zig 0.16.0, not older:
- `pub fn main(init: std.process.Init) !void`, with init.gpa, init.io, and init.arena.allocator().
- `const args = try init.minimal.args.toSlice(init.arena.allocator());`
- Files: `std.Io.Dir.cwd().openFile(init.io, path, .{})` and `file.close(init.io)`. Not std.fs.
- `var input = file.reader(init.io, &buffer);`, then pass `&input.interface` and leave `input` in place.
- Output: `var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);`, print to
  `out.interface`, and flush it at the end.
- std.ArrayList starts as `.empty` and takes the allocator in every call.

zmz:
- Readers, writers, builders, and DecodedArrays: one `var` each, `defer deinit()`, never copied.
- A record, an item, and the numbers in DecodedArrays are valid until the next read. Copy what you keep.
- `groups` is always header.groups.
- Null: the file does not say. Error: it says something unusable. Decide both, and do not turn
  one into the other.
- After its first error a reader returns FailedState for ever. Never `catch continue` around a read.
- When a call fails, print `diagnostic()` with `{f}`. Helpers such as msLevel save none: print the
  record's ID with the error.
- Switch on array.values with `inline else`, and find arrays by role, not by position.
- Units are never converted. Look at `parameter.unit.accession`: UO:0000031 minute, UO:0000010 second.
- A unit does not promise a number: "m/z array" has a unit and no value.
- Copy a file with nextItem, not nextRecord. A record from a decoding call has no array text left.
- In a written file `index` counts from 0, spectrum IDs look like `scan=1`, arrays have units, and
  every spectrumRef names a spectrum of the same file. Then finish(), then flush.
```

## Tell it what zmz leaves open

zmz answers "the file does not say" and "the file is wrong here", and leaves it to the program what follows. An assistant that you do not tell will decide for you, and may not mention it. Say in the task:

- what to print, or do, when a value is missing, and when it cannot be read
- whether a broken file stops the program or only that file
- the unit of every time in the output
- what to do with a spectrum that has several precursors, or a window without a width
- whether profile spectra count, or centroided ones only
- whether bounds are inclusive, and whether an existing output file may be overwritten

## Check what comes back

1. **Build in Debug and run it on the [sample file](Getting-started#3-run-it).** A Debug build stops at an overflow or a slice out of bounds, and reports leaks when the program ends. The pages here show what is in the sample, so you can see whether the answer is right.
2. **Run it on a broken file:** `head -c 12000` of the sample. It should say what is wrong, and not print half an answer as if it were whole.
3. **If it writes mzML,** read the result with [`check-mzml`](Checking-files), and check it with [mzValidate](https://github.com/eneskemalergin/mzValidate). A file can be readable and still break the [rules of mzML](Writing#what-only-you-can-get-right).
4. **Read the code for what compiles and is wrong:**
   - a `record.id` or an array slice stored in a list without a copy
   - a time used without a look at its unit
   - `arrays.get(0)` taken for m/z
   - `catch null` where a broken value should have been reported
   - a copy loop over `nextRecord`, which loses what lies between the records
