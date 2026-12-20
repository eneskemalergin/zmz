# Limits and safety

mzML files come from instruments, converters, collaborators, and the internet. Some are broken, a few are hostile, and a parser that trusts them can be made to allocate 50 GB or follow an offset into nowhere. zmz treats every input as untrusted. This page lists the bounds it enforces and the guarantees behind them.

## The guarantees

- **No undefined behavior from input or misuse**, in any build mode, ReleaseFast included. Calling the API out of order, calling back into a reader from its own callback, or passing overlapping buffers returns an error. Lengths, offsets, and counts are checked before use; arithmetic that could overflow is checked; a bad file returns a named error.
- **Bounded memory.** Every buffer that grows with the input has a limit, and memory for one record does not depend on the size of the file.
- **Bounded work.** Parameter-group expansion and XML nesting have fixed budgets, and vocabulary comparisons stop at `cv.Resolver`'s `max_work` (100,000 steps by default, adjustable), and a search for an ID passes at most 2,048 slots of its table, so a small input cannot make zmz loop for minutes.
- **No network, no external files.** DTDs and external entities are rejected, never fetched. Vocabulary URIs in a file are never followed.

These are tested, not just intended. Fuzz targets cover mzML reading and events at every input split, array text in arbitrary runs, damaged Zstandard payloads, mutated indexes, written arrays read back, damaged MGF files, imzML pairs whole and damaged, the ID index, the reader's memory arena, and OBO parsing. Allocation-failure sweeps fail each allocation of an operation in turn and check that it returns `OutOfMemory` without leaking.

## The default limits

| Limit | Default | Set on |
|---|---:|---|
| `header_bytes` | 32 MiB | `StreamReader` |
| `record_bytes` | 256 MiB | `StreamReader` |
| `binary_text_bytes` | 256 MiB | `StreamReader` |
| `nodes` | 100,000 | `StreamReader` |
| `list_entries` | 100,000 | `StreamReader` |
| `group_params` | 1,000 | `StreamReader` |
| `attributes` | 64 | `StreamReader`, `Events` |
| `attribute_bytes` | 1 MiB | `StreamReader`, `Events` |
| `array_bytes` | 192 MiB | `DecodedArrays` |
| `record_array_bytes` | 512 MiB | `DecodedArrays` |
| `records` | 4,000,000 | `IndexedReader` |
| `index_bytes` | 256 MiB | `IndexedReader` |
| `record_span_bytes` | 256 MiB | `IndexedReader` |
| `tail_bytes` | 64 KiB | `IndexedReader` |
| `nodes` | 100,000 | `Writer` |
| `text_bytes` | 256 MiB | `Writer` |
| `bytes` | 256 MiB | `owned`, `Builder` |
| `output_bytes` | none | `zlib.gzip.Decompressor` |

Fixed bounds, not configurable:

| Bound | Value |
|---|---:|
| Nesting depth (`MAX_DEPTH`) | 64 |
| Group expansion work | 1,000,000 |
| Slots one ID search passes | 2,048 |
| XML text run | 64 KiB a piece |
| OBO file for `parseObo` | 32 MiB |
| Ancestor entries in a parsed OBO, all terms | 16,777,216 |
| Subsets or relation kinds in a parsed OBO | 255 each |

- An ID search passes that many slots only when a file chose its IDs to share them: among 16 million ordinary IDs the longest search measured was 418. Such a file is refused with `LimitExceeded`, naming `id_search`, or `TooLarge` from `parseObo`. This covers record IDs, parameter-group IDs, MGF titles, and OBO identifiers.
- A longer text run is not refused: `Events` delivers it in pieces of at most 64 KiB.
- `parseObo` holds about 1.7 times the file's size in its result, and takes about 4 times it while parsing: 3 MB and 8 MB for a 1.9 MB `psi-ms.obo`. It keeps every term's ancestors, which grow with the square of an `is_a` chain's depth; past the bound it returns `TooLarge`. The full PSI-MS file has about 24,000 such entries. More than 255 subsets or relation kinds is `InvalidObo`.
- MGF has its own limits, on lines, blocks, the header, and its index ([MGF](MGF#limits-and-errors)).
- An imzML pair is read under the limits above for its document and its arrays, and its index by pixel has its own `records` and `index_bytes`; every array is checked against the binary file's size before memory is sized for it ([imzML](imzML#limits)).

What the configurable limits count:

- **`header_bytes`, `record_bytes`**: bytes of stored strings and nodes for the header, and for one record. Allocator bookkeeping and reused scratch space are not counted.
- **`binary_text_bytes`**: the Base64 text of one array, also when it is decoded as it streams and never stored.
- **`nodes`, `list_entries`**: elements stored for one header or record, and the modeled children or parameters of any one element. Unfamiliar elements kept as XML count against `nodes`.
- **`group_params`**: the parameters of one `referenceableParamGroup`. Each element that references a group reads all of its parameters again, so a large group with many references makes a small file slow; instrument files put a handful of parameters in a group.
- **`array_bytes`, `record_array_bytes`**: decoded bytes of one array, and of all arrays of one record together, each array counted in whole 8-byte words. `record_array_bytes` also bounds all the array storage a `DecodedArrays` keeps between records. Arrays are sized from their declared lengths before their payloads are read, so a small compressed payload can claim the whole limit; lower it for untrusted files. `array_bytes` also bounds the compressed bytes of a Zstandard payload, which is gathered whole before it is decoded.
- **`records`, `index_bytes`**: entries and ID storage in an index.
- **`record_span_bytes`**: the size of one record's XML that a lookup reads.
- **`tail_bytes`**: how far from the end of the file to look for the embedded index's offset. The search takes at most eight steps for each of those bytes, so a tail filled with text that resembles the offset cannot stall it; a tail that uses them up gives `MissingIndex`.
- **`output_bytes`**: what a gzip file may decompress to. The decompressor's memory is fixed, 175 KB, so this bounds time: a byte of gzip can hold 1,032 bytes, all of which are read. The diagnostic calls this limit `decompressed_bytes`.
- **Writer `nodes`, `text_bytes`**: elements written by one call, and the size of one text such as an array's Base64.

## Changing a limit

Limits live in the options of the type that enforces them:

```zig
var reader = try mzml.StreamReader.init(allocator, &input.interface, .{
    .limits = .{ .record_bytes = 1024 * 1024 * 1024 },
});
var arrays = mzml.DecodedArrays.init(allocator, .{ .array_bytes = 1024 * 1024 * 1024 });
```

The defaults are sized for real instrument files, with room to spare. When a legitimate file needs more, the [diagnostic](Errors-and-diagnostics) names the limit and, for byte limits, how many bytes the request that crossed it needed: raise that limit past that number. Reading stops there, so the rest of the file may need more still.

> [!TIP]
> For a server that reads files from strangers, go the other way: lower `record_bytes`, `binary_text_bytes`, and `array_bytes` to what your workload actually needs. A limit is the cheapest defense there is.

## What is out of scope

- **Validation.** zmz checks what it needs to read and write correctly, not whether a file follows every rule of the mzML schema and its vocabulary mapping. That is [mzValidate](https://github.com/eneskemalergin/mzValidate)'s job.
- **Your allocator.** zmz bounds what it asks for and handles `OutOfMemory` cleanly everywhere, but how much memory is really available is up to the allocator you pass.
- **Files that change underneath.** A forward reader reads whatever bytes arrive. An `IndexedReader` notices a changed file (`StaleSource`) but cannot protect a lookup from a file rewritten in place between its checks.

If you find an input that crashes zmz or makes it misbehave, that is a security bug: please report it as [SECURITY.md](https://github.com/eneskemalergin/zmz/blob/main/SECURITY.md) describes.
