# API reference

Every public type, function, and field of zmz is on one of five pages, with the signature the source gives it. Here is which page, and what holds for all of them.

<!-- zig: skip the import lines -->
```zig
const zmz = @import("zmz");
const mzml = zmz.mzml;
```

```mermaid
flowchart TB
    imzml["zmz.imzml<br/>pairs of files"]:::fmt --> mzml["zmz.mzml<br/>readers, writer, model"]:::fmt
    mzml --> cv["zmz.cv<br/>parameters,<br/>vocabularies"]
    mzml --> arrays["zmz.arrays<br/>text to numbers"]
    mzml --> gz["zmz.zlib.gzip<br/>.gz files"]
    mgf["zmz.mgf<br/>peak lists"]:::fmt --> gz
    arrays --> codecs["zmz.base64, .zlib,<br/>.zstd, .numpress"]
    classDef fmt stroke:#2f81f7,stroke-width:2px
    linkStyle default stroke:#8b949e
```

<p align="center"><sub><b>Figure 1.</b> The modules, and which uses which. Most programs import a blue one and never name the others: <code>zmz.mzml</code> holds the shared modules under the same names.</sub></p>

## Where things are

**[mzML](API-mzML)**, `zmz.mzml`:

- `StreamReader` reads forward, `IndexedReader` finds single records, `Events` gives the XML.
- `DecodedArrays` holds a record's numbers.
- `model` has what reading returns: `Record`, `Node`, `Header`, `Item`, `Terms`.
- `owned` copies records, headers, and items that you want to keep.
- `Writer` writes, and `Builder` makes what it writes.
- `Diagnostic` says where and why a call failed.

**[Arrays and codecs](API-arrays-and-codecs)**, `zmz.arrays`, `zmz.numpress`, `zmz.zlib`, `zmz.zstd`, `zmz.base64`, `zmz.sha1`:

- `arrays.Encoder` encodes for a writer, and `arrays.decode` decodes into your buffer.
- `zlib.gzip.Decompressor` and `.Compressor` read and write whole `.gz` files.

**[Vocabulary](API-vocabulary)**, `zmz.cv`:

- `Param`, `Entry`, `Unit`, `Accession`, and `Group` are what parameters are made of. `EffectiveIterator` walks them.
- `Resolver` says what they mean, from a `Vocabulary` of `Term`s.

**[MGF](API-MGF)**, `zmz.mgf`: `Reader`, `Block`, `Writer`, `IndexedReader`, `Diagnostic`.

**[imzML](API-imzML)**, `zmz.imzml`: `Reader`, `IndexedReader`, `Writer`, `Ibd`, `External`, `Uuid`, `Diagnostic`, and functions for the imaging parameters.

The one name outside them is `zmz.version`, a `std.SemanticVersion`.

## Conventions

These hold everywhere, so the pages do not repeat them.

- **`Error!?T`** has three answers. An error: something is wrong. Null: there is nothing there, which is no failure: the end of a file, no such record, a term that a file does not carry. Otherwise the value.
- **`groups`** is always `header.groups`, the parameter groups of the file that the record came from.
- **An accession** is written `.{ .raw = "MS:1000511" }`.
- **Options** have defaults for everything: pass `.{}`, and name only what you change.
- **A type with a `deinit`** needs it called, also after a failure, and must not be copied. Keep it in one `var` and pass a pointer. `cv.Resolver` and every `Diagnostic` are plain values and may be copied.
- **An allocator** that you pass to `init` or `build` is kept until `deinit`. One that you pass to a lookup is for what the lookup returns.
- **What a call returns is borrowed,** unless the page says that it is yours. How long it lasts is under each type, and in one table in [Ownership and lifetimes](Ownership-and-lifetimes#what-lives-how-long).
- **What you pass is borrowed** until the call returns, and by an `init` until `deinit`: readers keep a pointer to your input, and writers to your sink.
- **`std.Io.Reader`** and **`std.Io.Writer`** are the `interface` field of a file reader or writer: `&input.interface`. A reader needs a buffer. The parameters of type `*std.Io.File.Writer` take the file writer itself.
- **One call at a time.** An object serves one thread, and a call from inside another on the same object returns `InvalidState`.
- **The first failure of a reader or an mzML writer is its last.** Later calls return `FailedState`. The writers of MGF and imzML refuse a wrong call and go on, and only a failing output stops them. An index's lookups stand alone, and a value of an MGF block that does not parse stops nothing.
- **`Error`** in a signature is the type's own error set. [Error index](Error-index) explains every name in all of them.
