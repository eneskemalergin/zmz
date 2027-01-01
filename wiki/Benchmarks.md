# Benchmarks

Speed numbers are easy to produce and easy to fool yourself with. A reader that skips half the arrays, rounds everything to 32 bits, or stops quietly at a damaged spectrum will look fast. So the comparison here checks correctness first and times second: a library is timed on a file only when it returned the same data as everyone else.

The short version: zmz was the fastest reader on every file, and used 1 to 4 MiB of memory where the others used from 5.5 MiB to 5 GB. It returned every value of 22 real files, and read 98% of the test files that 13 other projects publish.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/eneskemalergin/zmz/main/assets/benchmark-summary-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="https://raw.githubusercontent.com/eneskemalergin/zmz/main/assets/benchmark-summary-light.svg">
    <img alt="zmz and five other mzML readers on the same real files: zmz decodes 443 MB/s, peaks at 2.8 MiB on a 673 MB file, and reads 98% of 644 published test files right." src="https://raw.githubusercontent.com/eneskemalergin/zmz/main/assets/benchmark-summary-light.svg" width="100%">
  </picture>
</p>
<p align="center"><sub><b>Figure 1.</b> Speed, memory, and test files at a glance. The tables below have the numbers file by file.</sub></p>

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

- **Libraries,** each in its newest release: zmz 0.5.0, mzdata 0.72.0 (Rust), OpenMS 3.6.0 (C++, natively and through pyopenms), and pyteomics 5.0.2, pymzML 2.7.2, and mzmlpy 0.11.1 (Python). Each is installed the way its documentation says, with its default options and, where it has them, its extras for MS-Numpress and Zstandard.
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

Each library read 22 files, and every field it returned was compared with the reference: IDs, MS level, polarity, spectrum type, retention time, precursors, and every value of every array. A file gets the library's worst verdict, and no library crashed on any of them:

| Library   | Exact | Equivalent | Rounded | Partial | Lossy | Wrong |
| --------- | ----: | ---------: | ------: | ------: | ----: | ----: |
| zmz       |    22 |          0 |       0 |       0 |     0 |     0 |
| mzmlpy    |    22 |          0 |       0 |       0 |     0 |     0 |
| pyteomics |    21 |          1 |       0 |       0 |     0 |     0 |
| pymzML    |    15 |          1 |       0 |       6 |     0 |     0 |
| pyopenms  |     2 |         13 |       5 |       0 |     2 |     0 |
| mzdata    |     4 |          0 |       9 |       0 |     1 |     8 |

- **Equivalent:** equal after a unit conversion, a reordering of peaks, or an omitted empty array.
- **Rounded:** kept at 32-bit precision, at most about 0.06 ppm off.
- **Partial:** some fields that the library's API cannot return.
- **Lossy:** a value the file does not declare was invented, or an ID or a summary rewritten.
- **Wrong:** another value, or missing or extra records, without an error.

> [!IMPORTANT]
> "Wrong" is the verdict that matters most: the program gets other data and no error. zmz has none, by design. It does not guess, and it refuses what it cannot read.

Five of mzdata's eight have a fix that is not in a release yet ([details](#what-turned-up)).

## Test files of other projects

22 files are a small sample of what the many programs that write mzML put into it. So the mzML files that 13 other projects publish with their own tests were read as well: 670 files, of which 644 have one right answer. The other 26 are drafts from before mzML 1.0, are broken on purpose, or contradict themselves. This is how many came back right, which means exact, equivalent, or rounded:

| Library   | All 644 | OpenMS 365 | ProteoWizard 181 | Galaxy 43 | MZmine 18 | Others 39 |
| --------- | ------: | ---------: | ---------------: | --------: | --------: | --------: |
| mzmlpy    |     640 |        362 |              181 |        43 |        18 |        38 |
| pyteomics |     639 |        365 |              180 |        43 |        17 |        36 |
| zmz       |     632 |        360 |              180 |        43 |        13 |        38 |
| pyopenms  |     537 |        328 |              125 |        39 |        15 |        32 |
| pymzML    |     453 |        346 |               39 |        33 |        13 |        24 |
| mzdata    |     393 |        304 |               27 |        31 |        10 |        22 |

The others are jmzML, matchms, ms_deisotope, mzdata, mzmlpy, psims, pymzML, pyteomics, and the PSI, which maintains the format. A file that two projects publish counts for both.

A low number here is mostly one habit that many files meet:

- **mzdata** lost nothing but the chromatograms in 199 of the 251 files it missed. They have no index, or one that does not lead to them, and ProteoWizard publishes most of its test files without one. Every spectrum was right in 592 of the 644.
- **pymzML** lost nothing but the third array of a chromatogram in 170 of 191. ProteoWizard writes one with the MS level or the function of each point. Every spectrum was right in 623.
- **OpenMS** filled in isolation offsets or an ion's m/z that the file does not give in 78 of 107, and refused 22.
- **zmz** refused nine files with an error, and has no decoder for the arrays of text in three.

## Hard cases

Since one fault can be behind a hundred files, each was also tried alone: a small document that differs from a plain one in that single thing. With four damaged copies of a public file they make 34 hard cases, hard in the sense that at least one of the six libraries gets them wrong:

| Library   | Damaged 4 | Document 11 | Arrays 12 | Metadata 7 | All 34 |
| --------- | --------: | ----------: | --------: | ---------: | -----: |
| mzmlpy    |         4 |          10 |        11 |          7 |     32 |
| pyteomics |         3 |          11 |         9 |          7 |     30 |
| zmz       |         4 |           9 |         9 |          7 |     29 |
| pyopenms  |         3 |           8 |        10 |          3 |     24 |
| pymzML    |         3 |           7 |         6 |          7 |     23 |
| mzdata    |         0 |           6 |         8 |          3 |     17 |

- **Damaged:** an index that is cut off or wrong, which must not matter, and a file that ends between two spectra or inside one, which must end in an error.
- **Document:** for example no index, no namespace, mzML 1.0, text beyond ASCII, or an attribute left out.
- **Arrays:** for example line breaks in Base64, Zstandard, text, or MS-Numpress without a number type.
- **Metadata:** for example two selected ions, no scan time, or terms under their older names.

Two more sets are not among the 34. Of 24 documents with something valid that no file at hand has, such as UTF-16, CDATA, or namespace prefixes, zmz reads all, mzdata 11, and the others 19 to 23. Of 13 malformed ones, which a reader must refuse, mzdata refuses 4 and the others 12 or 13.

## Writing

Three libraries can write mzML. Each rewrote the 22 files, plain and with zlib. The output was read back by the reference reader, checked against the mzML schema and OpenMS's semantic rules, and its index and checksum verified. Plain and zlib gave the same verdicts:

| Writer   | Exact | Equivalent | Rounded | Partial | Lossy | Wrong | Failed |
| -------- | ----: | ---------: | ------: | ------: | ----: | ----: | -----: |
| zmz      |    22 |          0 |       0 |       0 |     0 |     0 |      0 |
| pyopenms |     1 |         14 |       4 |       1 |     2 |     0 |      0 |
| mzdata   |     5 |          0 |       7 |       0 |     1 |     7 |      2 |

"Failed" is a crash or a refusal. What zmz wrote read back identical to the source on every file, valid and with a correct index. mzdata's seven wrong copies are of files that it also reads wrong, so its writer is not to blame for them. Its two failures had chromatograms to write and no spectra. By default that writer ends a file with total-ion and base-peak chromatograms of its own; here this was turned off (`wrote_summaries`), so that it writes those of the source.

## What turned up

Every result short of right was traced to its cause. Worth knowing if you use these libraries in the versions above:

- **mzdata:**
  - Without an index that leads to them, a file's chromatograms are not found.
  - A read error ends the iteration as if the file had ended, and is only logged. A cut file then reads as a shorter one, and five of the 22 real files as having no spectra. To catch that, compare the number of spectra you read with `spectrum_count_hint()`, the number that the file declares. Three of the five refer to an empty parameter group, and every spectrum of those can be read with `reader.iter()` in place of a loop over the reader itself.
  - What it does not take yet: MS-Numpress Linear arrays declared as 32-bit floats, MS-Numpress arrays without a type, Base64 with line breaks, parameters with an end tag of their own, and an instrument component whose order is above 255.
  - Of two selected ions in one precursor, two chromatograms with one ID, or two arrays without a name, only one is kept.
  - A spectrum without a scan time has the time 0, and so has one that gives it under the term's older name.
  - Two of these have a fix that is not in a release yet: the chromatograms of a file without an index, and the files with an empty parameter group. Measured with it, mzdata reads 584 of the 644 test files right instead of 393, 18 of the 22 real files instead of 13, and 19 of the 34 hard cases instead of 17. It writes 17 of the 22 files right instead of 12.
- **OpenMS:** intensities are held as 32-bit floats. Absent isolation offsets read back as 0.0, and the absent m/z of a selected ion as the target of its isolation window. mzML 1.0 is refused, and so is a file that lacks an attribute such as `defaultDataProcessingRef`, which the schema requires and some converters leave out.
- **pymzML:** a chromatogram returns its time and intensity arrays, and no others that it holds. A document without a namespace stops the reader.
- **pyteomics:** a charge state of 0 comes back as `None`, and arrays with Zstandard are not decoded.
- **zmz:** four things that other tools read were refused with an error: MS-Numpress arrays without text, MS-Numpress arrays without a number type, a document without a namespace, and a list whose count is not a whole number. The main branch reads all four, and with them 641 of the 644 test files. The other three hold arrays of text, which zmz does not decode.

## Run it yourself

`zig build bench` measures zmz alone, on files it generates ([Performance](Performance#measure-it-yourself)). The comparison above needs the other libraries and the real files, so it runs outside the repository.
