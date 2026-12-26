# Vocabulary

mzML puts its meaning in terms: `MS:1000511` is "ms level", `UO:0000031` is "minute". zmz carries the two vocabularies the terms come from, PSI-MS and the Unit Ontology, and can tell you what a term is, whether its unit fits, and whether the file still calls it by its name.

All of it is optional. Reading, writing, and decoding never touch the tables, and a program that does not call them does not carry them.

## Check a file against it

The `cvList` in a file's header says which vocabularies its references mean, and which release the producer claims. `cv.Resolver` starts from that. This program looks up every parameter of a file, header included, and prints what does not match:

<!-- file: check-terms.zig -->
```zig
const std = @import("std");
const mzml = @import("zmz").mzml;
const cv = mzml.cv;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const file = try std.Io.Dir.cwd().openFile(init.io, args[1], .{});
    defer file.close(init.io);
    var buffer: [64 * 1024]u8 = undefined;
    var input = file.reader(init.io, &buffer);

    var reader = try mzml.StreamReader.init(init.gpa, &input.interface, .{ .payload = .skip });
    defer reader.deinit();
    const header = try reader.readHeader();
    const declarations = try header.cvDeclarations(init.gpa);
    defer init.gpa.free(declarations);
    const resolver = cv.Resolver.init(declarations);

    try check(resolver, header.document);
    try check(resolver, header.run);
    while (try reader.nextRecord()) |record| try check(resolver, record.node);
}

fn check(resolver: cv.Resolver, node: mzml.model.Node) !void {
    for (node.params) |entry| {
        if (entry != .cv) continue;
        const written = entry.cv.name orelse "";
        const result = try resolver.resolve(entry.cv);
        const match = result.term.match orelse {
            std.debug.print("no such term: {s}\n", .{written});
            continue;
        };
        const term = match.term;
        if (result.term.issues.stale_name)
            std.debug.print("{s}: \"{s}\" is now \"{s}\"\n", .{ term.id(), written, term.name() });
        if (result.term.issues.obsolete) std.debug.print("{s} is obsolete\n", .{term.id()});
        if (result.unit_allowed == .disallowed)
            std.debug.print("{s} in the wrong unit: {?s}\n", .{ term.id(), entry.cv.unit.name });
    }
    for (node.children) |child| try check(resolver, child);
}
```

```console
$ check-terms tiny.pwiz.1.1.mzML
MS:1000567: "Bruker/Agilent YEP file" is now "Bruker/Agilent YEP format"
MS:1000562: "ABI WIFF file" is now "ABI WIFF format"
MS:1000590: "contact organization" is now "contact affiliation"
MS:1000615: "ProteoWizard" is now "ProteoWizard software"
```

The sample file dates from PSI-MS 2.26.0, and four of its terms have been renamed since. They still mean the same: the accession is the identity, and the name a label.

`resolve` changes nothing. `result.source` is what the file said, and beside it the result answers for the term and for its unit separately:

- **`match`**: the term, or null for an accession the vocabulary does not have.
- **`version`**: how the release the file declares relates to the one zmz carries: `exact`, `historical`, `unrecognized_version`, and others. (`future` comes only from what you put into `known_versions`.)
- **`issues`**: flags that can stand together:
  - `stale_name`: the file's name is not the current one. With `former_name` set too, it was right in an older release.
  - `obsolete`: the term is retired. `term.replacedBy()` and `term.consider()` name others, where the vocabulary does.
  - `unknown_accession`, `missing_accession`, `missing_declaration`: the reference itself is broken.
  - `namespace_mismatch`: a `UO:` accession under a reference to PSI-MS, for example.

How far to go from there is your choice. A viewer might show a warning, and a pipeline might stop. Duplicate declarations and ambiguous resources are errors, not flags, since no single answer would be right.

## Numbers with units

`quantity` parses a parameter's value and resolves its unit in one step. That makes it safe to convert, which zmz never does itself:

```zig
/// A scan's start time in seconds; null when the scan has none. A unit that is neither the
/// second nor the minute is an error.
fn startSeconds(resolver: cv.Resolver, scan: mzml.model.Node, groups: []const cv.Group) !?f64 {
    const time = try scan.scanStartTime(groups) orelse return null;
    const quantity = try resolver.quantity(f64, time.parameter);
    const unit = quantity.parameter.unit.match orelse return error.NoUnit;
    if (std.mem.eql(u8, unit.term.id(), "UO:0000010")) return quantity.value; // second
    if (std.mem.eql(u8, unit.term.id(), "UO:0000031")) return quantity.value * 60; // minute
    return error.UnexpectedUnit;
}
```

`quantity.parameter.unit_allowed` says whether the vocabulary lists the unit for the term: `allowed`, `disallowed`, `not_declared` (it lists none, which forbids nothing), or `unresolved`.

## Ask about a term

Each bundled vocabulary is a `cv.Vocabulary`, `cv.Resolver.BUNDLED[0]` PSI-MS and `[1]` the Unit Ontology. A lookup needs no file:

<!-- file: term.zig -->
```zig
const std = @import("std");
const cv = @import("zmz").cv;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const index: usize = if (std.mem.startsWith(u8, args[1], "UO:")) 1 else 0;
    const vocabulary = &cv.Resolver.BUNDLED[index];
    const term = (vocabulary.lookup(args[1]) orelse return error.NoSuchTerm).term;

    std.debug.print("{s}: {s}\n", .{ term.id(), term.name() });
    if (term.definition()) |definition| std.debug.print("  {s}\n", .{definition.value});
    var ancestors = term.ancestors();
    while (ancestors.next()) |a| std.debug.print("  is a {s}: {s}\n", .{ a.id(), a.name() });
    var units = term.targets("has_units");
    while (units.nextTarget()) |unit|
        std.debug.print("  unit {s}: {s}\n", .{ unit.id, if (unit.term) |t| t.name() else "" });
    var former = term.formerNames();
    while (former.next()) |old|
        std.debug.print("  was \"{s}\" until {s}\n", .{ old.name, old.last_release });
    if (term.firstRelease()) |release| std.debug.print("  since {s}\n", .{release});
}
```

```console
$ term MS:1000514
MS:1000514: m/z array
  A data array of m/z values.
  is a MS:1000513: binary data array
  unit MS:1000040: m/z
$ term MS:1000189
MS:1000189: Q-Tof Ultima
  Waters oa-ToF based Q-Tof Ultima.
  is a MS:1000031: instrument model
  is a MS:1000126: Waters instrument model
  is a MS:1003761: instrument class
  is a MS:1003763: quadrupole time-of-flight instrument
  was "Q-Tof ultima" until 4.0.2
```

Terms stand in a hierarchy through `is_a`, in which one may have several parents. So a program can ask a general question once instead of listing accessions:

```mermaid
flowchart BT
    mz["MS:1000514<br/>m/z array"] --> bda["MS:1000513<br/>binary data array"]
    int["MS:1000515<br/>intensity array"] --> bda
    time["MS:1000595<br/>time array"] --> bda
    linkStyle default stroke:#8b949e
```

<p align="center"><sub><b>Figure 1.</b> A corner of PSI-MS. <code>isA("MS:1000514", "MS:1000513")</code> follows the arrows, however many there are, and answers from a table made in advance.</sub></p>

```zig
const ms = &mzml.cv.Resolver.BUNDLED[0];
if (try ms.isA("MS:1000514", "MS:1000513")) std.debug.print("an array\n", .{});
```

A `Term` also gives its `synonyms`, `xrefs`, `parents`, `subsets`, `relationships`, `alternateIds`, and `obsoleteSince`. None of these calls allocates.

## What is in the library

- **PSI-MS 4.2.24:** 4,210 terms, and the release history back to 3.80.0_rc1 of December 2015. The chromatography column models that the full `psi-ms.obo` adds are left out.
- **Unit Ontology, release 2026-10-12:** 574 terms, and releases back to March 2011.

Both are generated Zig tables, compiled in. Nothing is downloaded or read at run time, and only the parts a program calls are linked: a small release build grows by about 280 KB with lookups, by 360 KB with `resolve`, and by 1.1 MB with definitions, synonyms, and `isA`. A weekly workflow in the repository proposes an update when either has a new release.

## Another release, or another vocabulary

`cv.Vocabulary.parseObo` reads an OBO file at run time into the same tables: a newer PSI-MS than zmz was built with, the full `psi-ms.obo`, or a vocabulary zmz does not carry, such as the imaging one of [imzML](imzML). The result takes the place of the bundled one, or stands beside it, in a resolver's `resources`:

```zig
const old = cv.Resolver.BUNDLED[0].identity;
const parsed = try cv.Vocabulary.parseObo(allocator, bytes, .{
    .key = old.key,
    .version = "4.2.30", // the release you downloaded
    .namespace = old.namespace,
    // How files declare PSI-MS: without these the resolver does not recognize them.
    .full_name = old.full_name,
    .uri = old.uri,
    .declaration_uris = old.declaration_uris,
    .declaration_names = old.declaration_names,
});
defer parsed.deinit();
const resources = [_]cv.Vocabulary{ parsed.vocabulary, cv.Resolver.BUNDLED[1] };
var resolver = cv.Resolver.init(declarations);
resolver.resources = &resources;
```

A parsed vocabulary has no release history, so a file that declares an earlier release comes out as `unrecognized_version`, where the bundled one may say `historical`. An OBO file stays below 4 GiB. Parsing one takes about four times its size, and the tables that remain 1.7 times, as long as the terms form no long chains: the tables hold all ancestors of every term.
