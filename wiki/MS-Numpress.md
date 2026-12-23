# MS-Numpress

A detector does not measure an m/z value to seventeen digits, but a 64-bit float stores them, and no general compressor can tell the digits that matter from those that do not. [MS-Numpress](https://github.com/ms-numpress/ms-numpress) can: it is a family of three small transforms that keep a mass-spectrometry array to a stated precision and leave out the rest. The numbers it saves are on [Binary arrays](Binary-arrays#what-each-encoding-costs): 212,416 characters down to 15,628 for one m/z array.

| Transform | Made for               | Keeps                     | You choose    |
| --------- | ---------------------- | ------------------------- | ------------- |
| Linear    | m/z and time           | a fixed absolute error    | the error     |
| SLOF      | intensities            | a fixed relative error    | the error     |
| PIC       | counts                 | whole numbers             | nothing       |

Each may be followed by zlib or Zstandard, and usually should be. All three are lossy for ordinary floats, so whether to use them is a decision about your data. zmz never makes it for you: nothing is written with Numpress unless you ask for it.

## Linear: store the surprise

Linear scales every value by a **fixed point** $`f`$ and rounds it to a whole number, $`x_i = \lfloor v_i f + \tfrac12 \rfloor`$. The first two are stored. For each later one the two before it make a prediction, as if the values lay on a line, and only the miss is stored, the **residual**:

```math
r_i = x_i - \left(2x_{i-1} - x_{i-2}\right)
```

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/numpress-linear-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/numpress-linear-light.png">
    <img alt="Seven neighbouring m/z values of a profile spectrum, evenly spaced: the predictions fall on the values and the residuals are 0, 0, 0, -1, and 1. Seven values of a centroid spectrum: the predictions miss, and the residuals shown are in the hundreds and thousands." src="assets/numpress-linear-light.png">
  </picture>
</p>
<p align="center"><sub><b>Figure 1.</b> Real neighbours from two spectra, at <i>f</i> = 10,000, four decimals of m/z. A profile spectrum is sampled evenly, so nearly every prediction hits; a centroid spectrum has a value where a peak is, so most of them miss.</sub></p>

Residuals are written in half-bytes, as many as their size needs: 0 takes one, numbers up to 15 two, up to 255 three, up to 4,095 four, and negative ones alike. That is why profile m/z arrays shrink to well under a byte a value and centroid ones do not.

Rounding is the only loss, and undoing the prediction adds none:

```math
\left| \hat v_i - v_i \right| \le \frac{1}{2f}
```

So a fixed point is an error you can state. `linearFixedPointForAbsoluteError` turns the largest error you accept into the fixed point; `optimalLinearFixedPoint` gives the largest one that fits, as the reference implementation does. This program tries both on the first spectrum of a file:

<!-- file: linear-tolerance.zig -->
```zig
const std = @import("std");
const zmz = @import("zmz");
const numpress = zmz.numpress;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const file = try std.Io.Dir.cwd().openFile(init.io, args[1], .{});
    defer file.close(init.io);
    var buffer: [64 * 1024]u8 = undefined;
    var input = file.reader(init.io, &buffer);
    var reader = try zmz.mzml.StreamReader.init(init.gpa, &input.interface, .{});
    defer reader.deinit();
    var arrays = zmz.mzml.DecodedArrays.init(init.gpa, .{});
    defer arrays.deinit();
    _ = try reader.nextDecodedRecord(&arrays) orelse return;
    const mz = switch (arrays.get(0).?.values) {
        .float64 => |values| values,
        else => return error.NotDoubles,
    };

    for ([_]f64{ 1e-2, 1e-3, 1e-4, 1e-5, 1e-6, 1e-9 }) |tolerance| {
        const fixed = numpress.linearFixedPointForAbsoluteError(mz, tolerance) catch |err| {
            std.debug.print("within {e}: {t}\n", .{ tolerance, err });
            continue;
        };
        try report(init.gpa, mz, tolerance, fixed);
    }
    const best = try numpress.optimalLinearFixedPoint(mz);
    try report(init.gpa, mz, 0.5 / best, best);
}

fn report(allocator: std.mem.Allocator, mz: []const f64, error_bound: f64, fixed: f64) !void {
    var encoder = zmz.arrays.Encoder.init(allocator, .even);
    defer encoder.deinit();
    const wire = try encoder.encode(f64, mz, .{ .pipeline = .linear_zlib, .fixed_point = fixed });
    std.debug.print("within {e:.1}: fixed point {d}, {d} bytes for {d} values\n", .{
        error_bound, fixed, wire.len, mz.len,
    });
}
```

```console
$ linear-tolerance small.pwiz.1.1.mzML
within 1.0e-2: fixed point 50, 4600 bytes for 19914 values
within 1.0e-3: fixed point 500, 6150 bytes for 19914 values
within 1.0e-4: fixed point 5000, 7459 bytes for 19914 values
within 1.0e-5: fixed point 49999.99999999999, 8448 bytes for 19914 values
within 1.0e-6: fixed point 500000, 9589 bytes for 19914 values
within 1e-9: ToleranceUnattainable
within 4.7e-8: fixed point 10737395, 11720 bytes for 19914 values
```

## SLOF: the same precision at every size

An intensity of 100,000 and one of 100 deserve the same number of good digits, not the same absolute error. SLOF, the short logged float, stores the logarithm in 16 bits:

```math
x_i = \mathrm{round}\big(f \ln(1+v_i)\big), \qquad \hat v_i = e^{x_i / f} - 1
```

The code is off by at most a half, so the error is relative, and the same at every size:

```math
\left| \ln\frac{1+\hat v_i}{1+v_i} \right| \le \frac{1}{2f}
```

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/numpress-error-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/numpress-error-light.png">
    <img alt="The relative error of 485 intensities after SLOF, plotted against intensity from 14 to 161,000. All points lie between plus and minus 0.0091 percent, evenly at every intensity." src="assets/numpress-error-light.png">
  </picture>
</p>
<p align="center"><sub><b>Figure 2.</b> Every intensity of one real MS2 spectrum, stored with SLOF and read back. The errors fill the band the formula allows and never leave it, for a weak peak and for the strongest alike.</sub></p>

`optimalSlofFixedPoint` picks the largest fixed point whose codes fit in 16 bits:

```math
f = \left\lfloor \frac{65535}{\max\big(1,\ \max_i \ln(1+v_i)\big)} \right\rfloor
```

A single very strong peak lowers it for the whole array, but only by its logarithm: 5,465 where the strongest intensity is 161,140. The error is relative to $`1 + v`$, so values well below 1 are kept to an absolute error of about $`1/(2f)`$ instead.

## PIC: whole numbers, exactly

PIC, positive integer compression, rounds each value to the nearest whole number and writes it in the half-byte code above. Ion counts from 0 to 4,294,967,295 come back exactly, and values between two of them as the nearest one. Anything outside that range is refused when it is written. PIC takes no fixed point.

## Writing an array with Numpress

Name the pipeline and the fixed point in the array's encoding. Linear and SLOF need one, `MissingFixedPoint` says that it is not there, and every other pipeline refuses one with `UnexpectedFixedPoint`:

```zig
const fixed_point = try mzml.numpress.linearFixedPointForAbsoluteError(mz, 0.0001);
const prepared = try builder.prepareArray(f64, mz, .{
    .cv_ref = "MS",
    .role = .{ .cv_ref = "MS", .accession = mzml.model.Terms.MZ_ARRAY, .name = "m/z array" },
    .encoding = .{ .pipeline = .linear_zlib, .fixed_point = fixed_point },
}, &encoder);
std.debug.print("{d} values\n", .{prepared.array.length});
```

- **The fixed point belongs to one array.** Choose it for each, from its own values. A fixed point that suits one spectrum may not fit the next, which is `ValueOutOfRange`.
- **Values must be finite and not negative,** in all three transforms. Anything else is `InvalidValue`.
- **A stream cannot use Numpress,** since choosing the fixed point needs every value ([Writing](Writing#arrays-you-never-hold-whole)).

## Reading it back

Nothing to do: the readers find the terms and decode. A Numpress array comes back as `f64`, unless you ask for the declared type ([Binary arrays](Binary-arrays#the-pipeline)).

zmz writes the same bytes as the C++ reference wherever the reference's input is valid. SLOF depends on how `exp` and `log` round their last bit, so zmz computes both exactly as glibc does. glibc has two forms, with and without fused multiply-add, which disagree on a small fraction of inputs; zmz uses the fused form when the build target has it (x86-64-v3, aarch64) and the plain one otherwise. Its codes then match C++ ms-numpress and numpress-rs on Linux.
