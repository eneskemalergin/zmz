# Benchmarks

Speed numbers are easy to produce and easy to fool yourself with. A reader that skips half the arrays, rounds everything to 32 bits, or stops quietly at a damaged spectrum will look fast. So the comparison here checks correctness first and times second: a library is timed on a file only when it returned the same data as everyone else.

The short version: zmz was the fastest reader on every file, used 1 to 4 MiB of memory where the others used from 5.5 MiB to 5 GB, and read every file, damaged or unusual, correctly.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/eneskemalergin/zmz/main/assets/benchmark-summary-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="https://raw.githubusercontent.com/eneskemalergin/zmz/main/assets/benchmark-summary-light.svg">
    <img alt="zmz and five other mzML readers on the same real files: zmz decodes 443 MB/s, peaks at 2.8 MiB on a 673 MB file, and handles 69 of 69 damaged or unusual files." src="https://raw.githubusercontent.com/eneskemalergin/zmz/main/assets/benchmark-summary-light.svg" width="100%">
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

- **Libraries,** each in its newest release: zmz 0.5.0, mzdata 0.72.0 (Rust), OpenMS 3.6.0 (C++, natively and through pyopenms), and pyteomics 5.0.2, pymzML 2.7.2, and mzmlpy 0.11.1 (Python). Each is installed the way its documentation says, with its default options and, where it has one, its extra for MS-Numpress.
- **Task:** every spectrum and chromatogram with every array decoded, counting records and values. The time is that of the whole process, so on the smallest file it also shows how long a library takes to start: about two seconds for pyteomics.
- **Machine:** one core of an AMD Ryzen 9 3950X, under Linux, in December 2026. The other cores were busy with other work, so the libraries took turns on each file.
- **Runs:** files up to 162 MB were read once to warm up and then five times, those of 322 and 673 MB three times, and the 4 GB file once. A library's time is that of its fastest run, since the other work on the machine can only add to it.

> [!NOTE]
> This is one short session on one machine. Read the ratios between the libraries, not the last digit. The Python libraries, pyopenms included, were left out on the 4 GB file to keep it short.

## Speed

Megabytes of mzML per second, higher is better:

| File (MB) |     zmz | mzdata | OpenMS | pyopenms | mzmlpy |
| --------: | ------: | -----: | -----: | -------: | -----: |
|        15 | **421** |    177 |     45 |       32 |     28 |
|        50 | **440** |    209 |     66 |       55 |     40 |
|       162 | **515** |    212 |     66 |       61 |     36 |
|       322 | **406** |    191 |     69 |       64 |     40 |
|       673 | **465** |    202 |     64 |       62 |     34 |
|     4,000 | **445** |    251 |    103 |        - |      - |

- mzmlpy was the fastest of the three Python libraries on every file.
- In the median over these files mzdata took 2.2 times as long as zmz, pyopenms 8.0 times, and the Python readers from 14 times (mzmlpy) to 39 times (pyteomics).
- Per decoded value zmz retired about 260 instructions, mzdata 530, pyopenms 1,620, and the Python readers 3,200 to 8,100. This count does not depend on what else the machine does.

I'm proud of the last row: zmz read the whole 4 GB file in 9.1 seconds. mzdata took 16.1 seconds, and OpenMS 39.4.

## Memory

Peak memory of the whole process in MiB, lower is better:

| File (MB) |     zmz | mzdata | OpenMS | OpenMS streaming | pyopenms |
| --------: | ------: | -----: | -----: | ---------------: | -------: |
|        15 | **1.3** |    5.5 |     64 |               55 |      107 |
|        50 | **1.3** |    6.3 |     98 |               55 |      143 |
|       162 | **1.8** |     11 |    168 |               56 |      214 |
|       322 | **2.1** |     14 |    349 |               57 |      396 |
|       673 | **2.8** |     29 |    548 |               57 |      599 |
|     4,000 | **3.8** |     50 |  5,204 |               73 |        - |

- The three Python libraries took 44 to 154 MiB on the files up to 673 MB.
- From 15 MB to 4 GB, more than 260 times the size, zmz went from 1.3 to 3.8 MiB. That's the [streaming design](Performance#why-the-memory-stays-flat) doing its job. OpenMS's default reader loads the whole run; its streaming mode was measured in an earlier session, with the same version.

## Correctness

Each library read 21 files, and every field it returned was compared with the reference: IDs, MS level, polarity, spectrum type, retention time, precursors, and every value of every array. A file gets the library's worst verdict, and no library crashed on any of them:

| Library   | Exact | Equivalent | Rounded | Partial | Lossy | Wrong |
| --------- | ----: | ---------: | ------: | ------: | ----: | ----: |
| zmz       |    21 |          0 |       0 |       0 |     0 |     0 |
| mzmlpy    |    21 |          0 |       0 |       0 |     0 |     0 |
| pyteomics |    20 |          1 |       0 |       0 |     0 |     0 |
| pymzML    |    14 |          1 |       0 |       6 |     0 |     0 |
| pyopenms  |     2 |         12 |       5 |       0 |     2 |     0 |
| mzdata    |     4 |          0 |       9 |       0 |     1 |     7 |

- **Equivalent:** equal after a unit conversion, a reordering of peaks, or an omitted empty array.
- **Rounded:** kept at 32-bit precision, at most about 0.06 ppm off.
- **Partial:** some fields that the library's API cannot return.
- **Lossy:** a value the file does not declare was invented, or an ID or a summary rewritten.
- **Wrong:** another value, or missing or extra records, without an error.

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
| mzdata    |           0/5 |      37/64 |         27 |

mzdata's 0/5 deserves a sentence. A file cut off in the middle of a run reads as a shorter, complete file, with no error and exit status 0. That is exactly the silent failure this benchmark exists to catch.

## Writing

Three libraries can write mzML. Each rewrote the 21 files, plain and with zlib. The output was read back by the reference reader, checked against the mzML schema and OpenMS's semantic rules, and its index and checksum verified. Plain and zlib gave the same verdicts:

| Writer   | Exact | Equivalent | Rounded | Partial | Lossy | Wrong | Failed |
| -------- | ----: | ---------: | ------: | ------: | ----: | ----: | -----: |
| zmz      |    21 |          0 |       0 |       0 |     0 |     0 |      0 |
| pyopenms |     1 |         13 |       4 |       1 |     2 |     0 |      0 |
| mzdata   |     5 |          0 |       7 |       0 |     1 |     7 |      1 |

"Failed" is a crash or a refusal. What zmz wrote read back identical to the source on every file, valid and with a correct index. mzdata's seven wrong copies are of the seven files that it also reads wrong, so its writer is not to blame for them. By default that writer ends a file with total-ion and base-peak chromatograms of its own; here this was turned off (`wrote_summaries`), so that it writes those of the source.

## What turned up

Every result short of exact was traced to its cause, with a minimal file that shows it. Worth knowing if you use these libraries in the versions above:

- **mzdata:** a read error ends the iteration as if the file had ended, and is only logged. Four of the 21 files read as having no spectra at all for that reason: one has a malformed peak intensity, and three refer to an empty parameter group. Without a usable index, a file's chromatograms are not found.
- **OpenMS:** intensities are held as 32-bit floats, and absent isolation offsets read back as 0.0.
- **pymzML:** a chromatogram returns its time and intensity arrays, and no others that it holds.
- **pyteomics:** a charge state of 0 comes back as `None`.

## Run it yourself

`zig build bench` measures zmz alone, on files it generates ([Performance](Performance#measure-it-yourself)). The comparison above needs the other libraries and the real files, so it runs outside the repository.
