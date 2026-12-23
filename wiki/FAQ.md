# FAQ

## What it reads

**Can it read `.raw`, `.d`, or `.wiff` files?**

No. Vendor files need vendor libraries. Convert them to mzML first, for example with ProteoWizard's `msconvert`.

**And mzXML or mzData?**

No. Both were replaced by mzML, and `msconvert` converts them. mzPeak, the binary format that is being made now, is planned.

**How large may a file be?**

Offsets are 64-bit, and memory does not grow with the file. The largest one in the [benchmark](Benchmarks) has 4 GB and takes 4 MiB of memory.

**Can I read from memory, or from the network?**

Yes. A reader takes any `std.Io.Reader`. For bytes you already have:

```zig
var input = std.Io.Reader.fixed(bytes);
var reader = try mzml.StreamReader.init(allocator, &input, .{});
defer reader.deinit();
while (try reader.nextRecord()) |record| std.debug.print("{s}\n", .{record.id});
```

An index wants to jump about, so it takes bytes or an open file: [Indexed access](Indexed-access#a-source-is-a-file-or-bytes).

**Does it open `.mzML.gz` by itself?**

No, you put a decompressor in front, in two lines: [Gzipped files](Gzipped-files#read-one).

## What it does with the data

**Does it pick peaks, centroid, smooth, or sort?**

No. You get the numbers the file holds, in the order it holds them.

**Does it convert units?**

No. It gives you the unit beside the number, and the [resolver](Vocabulary#numbers-with-units) to be sure of it.

**Why does it refuse files that other tools read?**

Because the other choice is to guess. When a file says two different things, any answer is wrong for somebody, and a wrong number is worse than an error: nobody notices it. For single values you decide yourself, since [those errors](Metadata-and-parameters#the-rules-behind-every-helper) do not stop the reader.

**Can it repair a file?**

Two things it can: [write a new index](Recipes#give-a-file-an-index), and count the records again. It does not touch what a file means.

**Does it validate mzML?**

Only what it needs to read and write correctly. [mzValidate](https://github.com/eneskemalergin/mzValidate) checks a file against the standard.

## In your program

**Is it safe to use from several threads?**

One object belongs to one thread. Open one reader for each: [the recipe](Recipes#read-one-file-with-several-threads) is short.

**Is there a C or Python interface?**

No. zmz is a Zig library.

**Does it work on Windows or macOS?**

It is not tested on either, so there is no promise. The tests run on x86_64 and aarch64 Linux ([Versions and compatibility](Versions-and-compatibility#zig-and-machines)).

**How much does it add to my program?**

Only what you call. The vocabularies are the large part, and a program that never asks for a term has none of them ([Vocabulary](Vocabulary#what-is-in-the-library)).

**Is the API stable?**

Not before 1.0. Pin a release, and read the [changelog](https://github.com/eneskemalergin/zmz/blob/main/CHANGELOG.md) before you move to the next.

**How do I turn a record into JSON, CSV, or a table?**

You write that part: zmz has no opinion on what a spectrum should look like in your output. The [cheat sheet's program](Cheat-sheet#a-program-to-start-from) is a good place to start from.

## The project

**What may I do with it?**

It is under the [Apache License 2.0](https://github.com/eneskemalergin/zmz/blob/main/LICENSE). Keep `LICENSE` and `NOTICE` with what you distribute.

**How do I cite it?**

[CITATION.cff](https://github.com/eneskemalergin/zmz/blob/main/CITATION.cff) has the entry, and GitHub shows it under "Cite this repository".

**I found a file it reads wrong. What now?**

That is the best bug report there is. [Checking files](Checking-files) says what to attach. If an input crashes zmz, please report it privately, as [SECURITY.md](https://github.com/eneskemalergin/zmz/blob/main/SECURITY.md) says.
