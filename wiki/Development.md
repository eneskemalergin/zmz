# Development

The repository builds with Zig 0.16.0 and nothing else: the library, its tests, the example programs, the checkers for real files, and a benchmark. [CONTRIBUTING.md](https://github.com/eneskemalergin/zmz/blob/main/CONTRIBUTING.md) says what a change needs before it is merged.

```sh
git clone https://github.com/eneskemalergin/zmz
cd zmz
zig build test --summary all
```

## Build steps

- **`test`** runs every test in Debug: library, examples, tools, and benchmark. With `-Doptimize=ReleaseFast` it runs the library's tests in a release build. `-Dtest-filter=TEXT` picks the tests whose names contain the text, and may be given more than once.
- **`examples`** builds the [example programs](https://github.com/eneskemalergin/zmz/blob/main/examples/README.md) into `zig-out/bin/`, and **`test-examples`** runs them on small files.
- **`check-mzml`**, **`check-mgf`**, **`check-imzml`** read real files from end to end ([Checking files](Checking-files)).
- **`bench`** times the library on files it generates ([Performance](Performance#measure-it-yourself)).
- **`vocabulary`** maintains the bundled vocabulary tables, as the [vocabulary README](https://github.com/eneskemalergin/zmz/blob/main/vocabularies/README.md#offline-updates) describes, and **`libm-data`** the tables behind MS-Numpress SLOF.

Two options change what is built: `-Dkernel-backend=portable` leaves out [CPU-specific code](Performance#cpu-specific-code), and `-Dcpu=native` builds for your machine.

## Where things live

```mermaid
flowchart TB
    imzml["src/imzml<br/>pairs of files"]:::fmt --> mzml["src/mzml<br/>readers, writer,<br/>builder, model"]:::fmt
    mgf["src/mgf<br/>peak lists"]:::fmt
    mzml --> xml["src/xml<br/>XML in and out"]
    mzml --> cv["src/cv<br/>parameters,<br/>vocabularies"]
    mzml --> bin["src/binary<br/>the codecs"]
    mgf --> top["src/*.zig<br/>numbers, IDs,<br/>sources"]
    mzml --> top
    bin --> zipir[(zipir)]:::ext
    classDef fmt stroke:#2f81f7,stroke-width:2px
    classDef ext stroke:#8b949e,stroke-width:1.5px,stroke-dasharray:4 3
    linkStyle default stroke:#8b949e
```

<p align="center"><sub><b>Figure 1.</b> The source tree by who uses whom: a format in blue, what it stands on below. The dashed box is the one dependency, a Zig package.</sub></p>

- **`src/mzml`** is the model, the readers, the writer, and the builder. The forward reader and the index share one engine, `internal/reader_engine.zig`.
- **`src/imzml`** adds the binary file and the link between the two files to `src/mzml`, and **`src/mgf`** stands alone.
- **`src/xml`** knows XML, and of mzML only the namespaces. Well-formedness, encodings, namespaces, and the limits that keep a parser in bounds are here.
- **`src/binary`** allocates only for the zlib and Zstandard state and in `arrays.Encoder`.
- **`src/cv`** has parameters as written, the generated vocabulary tables, the OBO parser, and the resolver.
- **At the top of `src/`** is what every format needs: the decimal grammar, the compact ID index, files read by offset, and the numbered diagnostic IDs. `root.zig` is what `@import("zmz")` sees.
- **`tests/`** has one suite for each area of public behavior, on small fixtures. Tests never read files outside the repository.
- **`examples/`**, **`tools/`**, **`bench/`**, and **`vocabularies/`** are programs and data beside the library. A package that depends on zmz does not get them.

## What CI does

- **Every push** to `main` and to a release branch: formatting, and all tests in Debug on x86_64 and aarch64 Linux.
- **Every pull request** to `main`: the same, the tests in ReleaseFast on both, on x86_64 with and without CPU-specific code, and in Debug on aarch64 macOS.
- **Once a week** a workflow looks for new releases of PSI-MS and the Unit Ontology, and opens a pull request when there is one.
- **A release** starts from a signed version tag on `main`. All of the above runs again on that commit, and the source archive is used as a fresh dependency, before it is published with a checksum and a build attestation.
- **This wiki** is the `wiki/` folder of `main`. To correct a page, change it there.

## Style

Ordinary Zig: `zig fmt`, explicit allocators, error unions. Some habits recur in the code. Each file explains itself once, in the overview at its top, and has no other comments than the dividers between its parts. Tests are named by type, target, and behavior, such as `[failure] - [MGF reading]: reports nested, stray, and unterminated markers with their line`. Whatever grows with the input has a limit.

These are not a gate for contributions; follow what is convenient. CI checks the formatting and the tests.
