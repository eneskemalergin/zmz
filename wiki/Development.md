# Development

The repository builds with Zig alone: the library, its tests, the example programs, three checkers for real files, and a benchmark. If you want to contribute, [CONTRIBUTING.md](https://github.com/eneskemalergin/zmz/blob/main/CONTRIBUTING.md) says what a change needs; this page is the map.

## Build steps

All you need is Zig 0.16.0. zipir, the only dependency, is fetched by hash on the first build.

- `zig build test --summary all`: every test in Debug: library, examples, tools, and benchmark. With `-Doptimize=ReleaseFast` it runs the library tests in a release build; the other tests check logic the build mode does not change. `-Dtest-filter=TEXT` (repeatable) runs only the tests whose names contain `TEXT`, for a quick check while editing.
- `zig build examples`: builds the six [example programs](https://github.com/eneskemalergin/zmz/blob/main/examples/README.md) into `zig-out/bin/`. `zig build test-examples` runs them on small fixtures.
- `zig build bench`: the [benchmark](Performance#measuring).
- `zig build check-mzml -- FILE.mzML ...`: reads real files end to end (see below).
- `zig build check-mgf -- FILE.mgf ...`: the same for MGF: every value read, the copy's SHA-256 compared with the file's, and index lookups checked.
- `zig build check-imzml -- FILE.imzML [FILE.ibd] ...`: the same for imzML pairs: every array read from the binary file, lookups by pixel checked, and the declared checksums verified.
- `zig build vocabulary -- ...`: maintains the bundled vocabulary tables; see the [vocabulary README](https://github.com/eneskemalergin/zmz/blob/main/vocabularies/README.md#offline-updates).
- `zig build libm-data -- MUSL_MATH_DIR OUTPUT.zig`: regenerates the `exp` and `log` tables SLOF uses, from a musl source tree.

Build options:

- `-Dkernel-backend=portable` leaves out the code zmz picks for the CPU at run time (AVX2 Base64 and text scans, SHA-1 extensions, the x86-64-v3 zlib and Zstandard decoders); `dispatch`, the default, picks it. Instructions the build target already has, as with `-Dcpu=native`, are still used, and give the same results.
- `-Dcpu=native` builds for your CPU instead of the baseline.

## Where things live

```mermaid
flowchart TD
    root["src/root.zig<br/>exports mzml, mgf, imzml,<br/>and the shared modules"] --> mzml
    root --> mgf["src/mgf: the MGF layer<br/>reader, writer, indexed_reader"]
    root --> imzml["src/imzml: the imzML layer<br/>ibd, reader, indexed_reader, writer"]
    imzml --> mzml
    subgraph mzml ["src/mzml: the mzML layer"]
        direction LR
        readers["stream_reader, events,<br/>indexed_reader"]
        engine["internal/reader_engine"]
        writing["writer, builder"]
        model["model, schema,<br/>owned, diagnostic"]
        decoded[decoded_arrays]
    end
    mzml --> xml["src/xml/mzml_adapter<br/>XML cursor and writer"]
    mzml --> binary["src/binary<br/>base64, zlib, zstd, numpress,<br/>arrays, encoding, sha1"]
    mzml --> cv["src/cv<br/>parameters, vocabulary,<br/>resolver, OBO parser"]
    mzml --> shared["src/number, id_index,<br/>input, diagnostic_id"]
    mgf --> shared
    imzml --> shared
    binary --> zipir[(zipir)]
```

- **`src/xml`** reads and writes XML: well-formedness, encodings, namespaces, and the limits that keep it bounded. Of mzML it knows only the two namespaces, and refuses a root element in any other.
- **`src/binary`** has the codecs. Nothing in it allocates except the zlib and Zstandard state and `arrays.Encoder`.
- **`src/cv`** has parameters as written (`source.zig`), the vocabulary tables and their generated data, the OBO parser, and the resolver.
- **`src/mzml`** builds the format on top: the model, the readers sharing one engine, the writer, and the builder.
- **`src/mgf`** is the MGF format: blocks kept as written, the reader, the writer, and the index.
- **`src/imzml`** is imzML, built on `src/mzml`: imaging values read from the document's nodes, the binary file, a reader over both files, the index by pixel, and the writer, which writes the document through the mzML writer.
- **The shared files at the top of `src/`** serve every format: `number.zig` (the strict decimal grammar), `id_index.zig` (the compact ID index), `input.zig` (bytes or a file to read spans from), and `diagnostic_id.zig` (the numbered causes every format reports). `root.zig` exports `cv` and the codecs at the top as well, so `zmz.cv` and `zmz.mzml.cv` are the same module.
- **`tests/`** holds tests of public behavior, one suite per area, with small fixtures under `tests/mzml/data`; MGF's are written inline in `tests/mgf`, and imzML pairs are built in memory by `tests/imzml/support.zig`. Tests never read files outside the repository.
- **`examples/`**, **`tools/`**, and **`bench/`** are programs built with the library and tested with it.
- **`vocabularies/`** records where the bundled tables came from: manifest, release history, and the update procedure.

## Checking real files

The tests use small fixtures on purpose. Real instrument files are where the surprises are, so `check-mzml` reads them:

```sh
zig build check-mzml -Doptimize=ReleaseFast -- run1.mzML run2.mzML
```

For each file it rebuilds the index from the records. When the file carries an index of its own, it also opens that one as `IndexedReader` does by default and checks that both list the same records in the same order, with stored offsets at each opening tag or only whitespace before it. Then it streams every record, reads its metadata, decodes its arrays, compares the first, middle, and last records with their indexed lookups, and prints the totals. The first line ends with `embedded_index=matches`, `none` for a file without an index, or `refused` with the reason on standard error for an index the library will not open, such as one whose offsets went stale when the file was changed after it was indexed; the records are still checked through the rebuilt index. An index the library opens but that disagrees with the records stops the file. A malformed selected-ion or isolation-window field (a bad value, or a group reference that does not resolve) is counted and the check moves on; any other failure stops that file with its diagnostic and exits with status 1. A failure inside a record first names it on standard error, as `record: spectrum 12 'scan=13'`: its kind, its position within that kind counted from zero, and its ID.

`check-mgf` does the same for MGF:

```sh
zig build check-mgf -Doptimize=ReleaseFast -- peaks.mgf
```

For each file it builds the index, reads every block and every value (precursors, charges, retention times, scans, peaks and their fragment charges), copies every part through the writer and checks the copy hashes like the file, and compares the first, middle, and last blocks with their lookups. A value that does not parse is counted, and the first one in the file is printed with its line. A peak's third column is read as a fragment charge: `fragment_charges` counts the peaks that have one, and `unread_third_columns` the blocks whose third column is something else, which may be an annotation or a malformed charge, since the two cannot be told apart. A structural failure (a nested or missing marker, a limit) stops the file with its diagnostic and exits with status 1.

Both checkers read `.gz` files too, forward only: without random access there is no index to check, and `check-mzml` prints `embedded_index=skipped`.

`check-imzml` checks imzML pairs:

```sh
zig build check-imzml -Doptimize=ReleaseFast -- image.imzML other.imzML elsewhere/other.ibd
```

Each argument is a document. Its binary file is the next argument when that ends in `.ibd`, and otherwise the document's path with its extension replaced by `.ibd`. For each pair it compares the two UUIDs, reads every record with its arrays, builds the index by pixel and compares the first, middle, and last spectrum read through it with the forward read, and verifies every checksum the document declares. The first line gives the counts, then `uuid=` (`matches`, `differs`, `guid_order` for a binary file that holds the UUID as a GUID's little-endian memory, or `absent`), `mode=` (the declared storage mode, `none`, or `both`), `mz_places=` (how many distinct m/z arrays the binary file holds: one in a continuous pair), and a field for each declared checksum (`matches`, `differs`, or `unreadable` for text that is not a digest).

What a reader can get past is counted on the second line, and the pair is still checked: spectra without a position or outside the declared pixel counts, positions more than one spectrum has, arrays kept in the document, arrays without the external data term, uncompressed arrays whose encoded length is not their count times their size, arrays that overlap without being one array, and bytes of the binary file that no array covers. A pair whose `uuid=` is not `matches`, or whose declared checksum is not `matches`, fails its own checks: both lines are still printed, a line on standard error names the failing fields, the next pair is checked, and the run exits with status 1. What the library refuses, such as an array that runs past the end of the binary file, stops that pair with its diagnostic and exits with status 1.

> [!TIP]
> Got a file that zmz reads wrong, or refuses? That is the most useful bug report there is. Run `check-mzml` on it and attach the output to an issue; even without the file, the diagnostic usually says enough to start.

## Continuous integration

- **Pushes to `main` and `release/**`, and pull requests:** format check and the full test suite in Debug on x86_64 and aarch64 Linux, plus a `CITATION.cff` check.
- **Pull requests to `main`:** the release gate adds ReleaseFast on x86_64 Linux (with code chosen for the CPU at run time, without CPU-specific code, and built for x86-64-v3), ReleaseFast on aarch64 Linux, and Debug on aarch64 macOS.
- **Weekly:** the vocabulary workflow checks for new PSI-MS and Unit Ontology releases and opens a pull request when there is one.
- **Workflow changes:** actionlint and zizmor check the workflow files themselves.
- **Changes to `wiki/` on `main`:** published to this wiki from `main`'s head, so the wiki always matches `main`.
- **Version tags (`vX.Y.Z`):** a release is published only if the tag is annotated and signed, matches the version in `build.zig.zon` and a dated `CHANGELOG.md` entry, sits on `main`, and `main`'s CI passed on that commit. Then the release gate runs again on the tagged commit, and the source archive is built from the package's `.paths` and used as a fresh dependency. Only when both pass is the release published, with the changelog entry as its notes, plus the archive, its SHA-256, and a build attestation. A release runs only from a tag push, or by hand with the tag as its ref.

## Style

The code is ordinary Zig: `zig fmt`, explicit allocators, error unions. A few conventions recur:

- Comments say why, in the format's terms: the invariant, the specification rule, the cost.
- Tests are named `[type] - [target]: behavior`, such as `[failure] - [MGF reading]: reports nested, stray, and unterminated markers with their line`.
- Everything that grows with input has a limit.

These conventions are not a gate for contributions; follow what is convenient. CI does check formatting (`zig fmt --check`) and the tests.
