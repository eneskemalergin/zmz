# Benchmarks

Speed numbers are easy to produce and easy to fool yourself with. A reader that skips half the arrays, rounds everything to 32 bits, or stops quietly at a damaged spectrum will look fast. So the comparison here checks correctness first and times second: a library is timed on a file only when it returned the same data as everyone else.

The short version: zmz was the fastest reader on every file, used a few MiB of memory where the others used tens to thousands, and read every file, damaged or unusual, correctly.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/eneskemalergin/zmz/main/assets/benchmark-summary-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="https://raw.githubusercontent.com/eneskemalergin/zmz/main/assets/benchmark-summary-light.svg">
    <img alt="zmz and five other mzML readers on the same real files: zmz decodes 272 MB/s, peaks at 3.0 MiB on a 673 MB file, and handles 69 of 69 damaged or unusual files." src="https://raw.githubusercontent.com/eneskemalergin/zmz/main/assets/benchmark-summary-light.svg" width="100%">
  </picture>
</p>
<p align="center"><sub><b>Figure 1.</b> Speed, memory, and hard cases at a glance. The tables below have the numbers file by file.</sub></p>

## How it was measured

Every library reads the same real mzML files through its own public API. An independent reference reader, built only on lxml, zlib, and the C++ MS-Numpress reference, says what each file contains.

```mermaid
flowchart LR
    files[(real mzML files)]:::other --> ref["reference<br/>reader"] --> cmp{"same<br/>values?"}
    files --> libs["six<br/>libraries"] --> cmp
    cmp == yes ==> timing["timed"]:::ok
    cmp -- no --> verdict["a verdict<br/>below, no time"]:::fail
    classDef other stroke:#2f81f7,stroke-width:2px
    classDef ok fill:#116329,stroke:#4ac26b,color:#ffffff
    classDef fail fill:#a40e26,stroke:#ff8182,color:#ffffff
    linkStyle default stroke:#8b949e
```

<p align="center"><sub><b>Figure 2.</b> No library gets a time for work it did not do.</sub></p>

- **Libraries:** mzdata 0.67.4 (Rust), OpenMS 3.6.0 (C++, natively and through pyopenms), pyteomics 5.0.1, pymzML 2.7.0, mzmlpy 0.10.1 (Python), and zmz in a development build between 0.2.0 and 0.3.0. Most of them, zmz included, have had releases since.
- **Machine:** AMD Ryzen 9 3950X, Linux, one pinned core, in rotating rounds after a warm-up: three runs for most libraries, five for pyteomics.
- **Task:** every spectrum and chromatogram with every array decoded, counting records and values.
- **When:** the other libraries in October 2026, all in one run, and zmz in December 2026 on the same machine. Load differs from day to day, so read the ratios between zmz and the others as approximate. Memory does not depend on load.

> [!NOTE]
> The Python libraries were timed on files up to 673 MB. The 4 GB file takes them hours, and nothing here depends on it.

## Speed

Megabytes of mzML per second, higher is better:

| File (MB) |     zmz | mzdata | OpenMS | pyopenms | mzmlpy |
| --------: | ------: | -----: | -----: | -------: | -----: |
|        15 | **239** |    121 |     38 |       27 |     21 |
|        50 | **277** |    142 |     57 |       48 |     31 |
|       162 | **271** |    125 |     57 |       50 |     27 |
|       322 | **272** |    126 |     64 |       57 |     31 |
|       673 | **268** |    134 |     58 |       60 |     28 |
|     4,000 | **341** |    175 |     97 |        - |      - |

- mzmlpy was the fastest of the three Python libraries on every file.
- In the median over these files mzdata took 2.0 times as long as zmz, pyopenms 5.4 times, and the Python readers from 9.6 times (mzmlpy) to 27 times (the slowest).
- Per decoded value zmz retired about 420 instructions, mzdata 720, pyopenms 1,600, and the Python readers 3,300 to 8,500.

I'm proud of the last row: zmz read the whole 4 GB file in 11.8 seconds. mzdata took 23.1 seconds, and OpenMS 41.6 natively and 44.8 in its streaming mode.

## Memory

Peak memory of the whole process in MiB, lower is better:

| File (MB) |     zmz | mzdata | OpenMS | OpenMS streaming | pyopenms |
| --------: | ------: | -----: | -----: | ---------------: | -------: |
|        15 | **1.3** |    5.0 |     64 |               55 |      105 |
|        50 | **1.3** |    5.8 |     98 |               55 |      142 |
|       162 | **2.0** |     11 |    167 |               56 |      212 |
|       322 | **2.3** |     14 |    349 |               57 |      394 |
|       673 | **3.0** |     29 |    548 |               57 |      597 |
|     4,000 | **4.0** |     49 |  5,200 |               73 |        - |

- The three Python libraries took 43 to 151 MiB on the files up to 673 MB.
- From 15 MB to 4 GB, more than 260 times the size, zmz went from 1.3 to 4.0 MiB. That's the [streaming design](Performance#why-the-memory-stays-flat) doing its job. OpenMS's default reader loads the whole run.

## Correctness

Each library read 22 files, and every field it returned was compared with the reference: IDs, MS level, polarity, spectrum type, retention time, precursors, and every value of every array. A file gets the library's worst verdict:

| Library   | Exact | Equivalent | Rounded | Partial | Lossy | Wrong | Crash |
| --------- | ----: | ---------: | ------: | ------: | ----: | ----: | ----: |
| zmz       |    22 |          0 |       0 |       0 |     0 |     0 |     0 |
| mzmlpy    |    22 |          0 |       0 |       0 |     0 |     0 |     0 |
| pyteomics |    21 |          1 |       0 |       0 |     0 |     0 |     0 |
| pyopenms  |     2 |         13 |       5 |       0 |     2 |     0 |     0 |
| pymzML    |    14 |          1 |       0 |       6 |     0 |     0 |     1 |
| mzdata    |     4 |          0 |       9 |       0 |     1 |     4 |     4 |

- **Equivalent:** equal after a unit conversion, a reordering of peaks, or an omitted empty array.
- **Rounded:** kept at 32-bit precision, at most about 0.06 ppm off.
- **Partial:** some fields that the library's API cannot return.
- **Lossy:** a value the file does not declare was invented, or an ID or a summary rewritten.
- **Wrong:** another value, or missing or extra records, without an error.
- **Crash:** the library panicked or raised.

> [!IMPORTANT]
> "Wrong" is the verdict that matters most: the program gets other data and no error. zmz has none, by design. It does not guess, and it refuses what it cannot read.

## Damaged and unusual files

- **Five damaged copies** of a public file: the index cut off, an offset in it wrong, the index removed, the file cut between spectra, and cut inside an array. A correct reader reads the complete ones and reports an error on the cut ones.
- **74 edge cases,** each a small valid document with one thing changed that the specifications leave free, such as UTF-16, CDATA, comments, line breaks in Base64, or namespace prefixes, and malformed ones that must be refused. 64 of them have a scored answer.

| Library   | Damaged files | Edge cases | Mishandled |
| --------- | ------------: | ---------: | ---------: |
| zmz       |           5/5 |      64/64 |          0 |
| pyteomics |           4/5 |      63/64 |          1 |
| mzmlpy    |           5/5 |      60/64 |          4 |
| pyopenms  |           4/5 |      60/64 |          3 |
| pymzML    |           4/5 |      58/64 |          6 |
| mzdata    |           0/5 |      36/64 |         28 |

mzdata's 0/5 deserves a sentence. A file cut off in the middle of a run reads as a shorter, complete file, with no error and exit status 0. That is exactly the silent failure this benchmark exists to catch.

## Writing

Three libraries can write mzML. Each rewrote the 22 files, plain and with zlib. The output was read back by the reference reader, checked against the mzML schema and OpenMS's semantic rules, and its index and checksum verified. Plain and zlib gave the same verdicts:

| Writer   | Exact | Equivalent | Rounded | Partial | Lossy | Wrong | Failed |
| -------- | ----: | ---------: | ------: | ------: | ----: | ----: | -----: |
| zmz      |    22 |          0 |       0 |       0 |     0 |     0 |      0 |
| pyopenms |     1 |         14 |       4 |       1 |     2 |     0 |      0 |
| mzdata   |     0 |          0 |       0 |       0 |    15 |     1 |      6 |

"Failed" is a crash or a refusal. What zmz wrote read back identical to the source on every file, valid and with a correct index.

## What turned up

Every result short of exact was traced to its cause, with a minimal file that shows it. Worth knowing if you use these libraries in the versions above:

- **mzdata:** a read error ends the iteration as if the file had ended, and is only logged.
- **OpenMS:** intensities are held as 32-bit floats, and absent isolation offsets read back as 0.0.
- **pymzML:** every MS-Numpress array raises an `AttributeError`.
- **pyteomics:** a charge state of 0 comes back as `None`.

## Run it yourself

`zig build bench` measures zmz alone, on files it generates ([Performance](Performance#measure-it-yourself)). The comparison above needs the other libraries and the real files, so it runs outside the repository.
