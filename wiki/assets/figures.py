"""The wiki's figures, light and dark, drawn from three public files.

    python3 -I -B wiki/assets/figures.py KIT_DIR DATA_DIR SVG_DIR [NAME...]

KIT_DIR holds figkit.py and firefox.py, the drawing kit: SVG from the Python standard library,
rasterized to PNG in headless Firefox, offline. DATA_DIR holds the files every value comes from:

    tiny.pwiz.1.1.mzML     https://github.com/HUPO-PSI/mzML, examples/
    small.pwiz.1.1.mzML    https://github.com/ProteoWizard/pwiz, example_data/
    Example_Continuous     https://github.com/alexandrovteam/pyimzML, tests/data/ (.imzML and .ibd)

The PNGs go beside this script, the SVGs to SVG_DIR, which stays out of the repository. A colour has
one role in every figure: blue for spectra and m/z, green for intensity, violet for metadata, amber
for what the figure is about, grey for text and everything else.
"""

import base64
import math
import re
import struct
import sys
from pathlib import Path

if len(sys.argv) < 4:
    sys.exit(__doc__)
sys.path.insert(0, sys.argv[1])
from figkit import Figure, build

HERE = Path(__file__).resolve().parent
DATA = Path(sys.argv[2])


def spectrum(name, wanted):
    """The m/z and intensity values of one uncompressed spectrum."""
    text = (DATA / name).read_text(encoding="latin-1")
    body = re.search(rf'<spectrum [^>]*id="{re.escape(wanted)}".*?</spectrum>', text, re.S).group(0)
    out = []
    for array in re.findall(r"<binaryDataArray .*?</binaryDataArray>", body, re.S)[:2]:
        raw = base64.b64decode(re.search(r"<binary>(.*?)</binary>", array, re.S).group(1))
        code, size = ("f", 4) if "MS:1000521" in array else ("d", 8)
        out.append(struct.unpack(f"<{len(raw) // size}{code}", raw))
    return out


def short(n):
    return f"{n:,}"


def label_box(f, x0, x1, y0, y1, fill, label, size=12, mono=False, weight=None, stroke=True):
    f.box(x0, x1, y0, y1, fill, stroke=f.t["bg"] if stroke else None, width=1.2)
    f.text((x0 + x1) / 2, (y0 + y1) / 2, label, f.ink_on(fill), size, "middle", "middle", mono=mono, weight=weight)


# One precursor of small.pwiz.1.1.mzML: scan 1 (MS1, profile) and scan 3 (its MS2, centroid).
def run_spectra(t):
    f = Figure(t, width=760, height=470, xlim=(0, 760), ylim=(0, 470))
    mz1, in1 = spectrum("small.pwiz.1.1.mzML", "controllerType=0 controllerNumber=1 scan=1")
    mz3, in3 = spectrum("small.pwiz.1.1.mzML", "controllerType=0 controllerNumber=1 scan=3")
    lo, hi, left, right = 400, 1300, 46, 470
    x = lambda mz: left + (mz - lo) / (hi - lo) * (right - left)

    def sticks(mz, intensity, base, height, color):
        top = max(v for m, v in zip(mz, intensity) if lo <= m <= hi)
        columns = {}
        for m, v in zip(mz, intensity):
            if lo <= m <= hi and v > 0.004 * top:
                key = round(x(m) * 2) / 2
                columns[key] = max(columns.get(key, 0), v)
        for px, v in sorted(columns.items()):
            f.line(px, base, px, base + v / top * height, color, 1.1)
        f.hline(left - 6, right + 6, base, t["grid"], 1.2)
        for m in (400, 700, 1000, 1300):
            f.text(x(m), base - 7, m, t["ink2"], 11, "middle", "top", mono=True)

    f.band(x(810.79) - 5, x(810.79) + 5, y0=290, y1=420)
    sticks(mz1, in1, 290, 120, t["primary"])
    f.text(left - 6, 450, "MS1, scan 1: every ion arriving now", t["ink"], 13, weight="bold")
    f.arrow(x(810.79), 262, x(810.79), 206, t["accent"], 2.0, 10)
    f.text(x(810.79) - 12, 236, "isolate m/z 810.79,\nbreak it apart", t["accent_text"], 12, "end")
    sticks(mz3, in3, 50, 120, t["primary"])
    f.text(left - 6, 196, "MS2, scan 3: the pieces of that one ion", t["ink"], 13, weight="bold")
    f.text((left + right) / 2, 14, "m/z", t["ink2"], 12, "middle", "top")

    # The same precursor close up: the profile curve, and its four highest points.
    a, b = 810.15, 812.2
    zl, zr = 530, 745
    zx = lambda mz: zl + (mz - a) / (b - a) * (zr - zl)
    curve = [(m, v) for m, v in zip(mz1, in1) if a <= m <= b]
    top = max(v for _, v in curve)
    f.box(zl - 12, zr + 12, 176, 420, None, stroke=t["accent"], width=1.4, rx=4)
    f.line(x(810.79) + 5, 420, zl - 12, 420, t["accent"], 1.0, "3 3")
    f.line(x(810.79) + 5, 290, zl - 12, 176, t["accent"], 1.0, "3 3")
    f.polyline([(zx(m), 226 + v / top * 150) for m, v in curve], t["primary"], 1.6)
    f.hline(zl, zr, 226, t["grid"], 1.2)
    peaks = [p for i, p in enumerate(curve[1:-1], 1)
             if p[1] > curve[i - 1][1] and p[1] >= curve[i + 1][1] and p[1] > 0.05 * top]
    for m, v in peaks:
        f.dot(zx(m), 226 + v / top * 150, t["accent"], 4.2, t["bg"], 1.2)
        f.text(zx(m), 219, f"{m:.2f}", t["ink2"], 11, "middle", "top", mono=True)
    f.text(zl - 4, 406, "that ion, close up", t["ink"], 12, weight="bold")
    f.text((zl + zr) / 2, 190, "0.50 apart, so its charge is 2", t["accent_text"], 12, "middle")
    f.line(540, 140, 566, 140, t["primary"], 2.0)
    f.text(574, 140, "profile: the whole curve", t["ink"], 12)
    f.dot(553, 114, t["accent"], 4.2)
    f.text(574, 114, "centroid: one point a peak", t["ink"], 12)
    return f


# tiny.pwiz.1.1.mzML by its own index: where each record starts, and what a lookup of scan=20 reads.
def file_layout(t):
    text = (DATA / "tiny.pwiz.1.1.mzML").read_bytes()
    starts = [int(n) for n in re.findall(rb"<offset [^>]*>(\d+)</offset>", text)]
    index_at = int(re.search(rb"<indexListOffset>(\d+)<", text).group(1))
    f = Figure(t, width=760, height=250, xlim=(0, 760), ylim=(0, 250))
    left, right = 8, 752
    x = lambda n: left + n / len(text) * (right - left)
    edges = starts + [index_at]
    label_box(f, x(0), x(starts[0]), 130, 170, t["violet"], "header")
    names = ("scan=19", "scan=20", "scan=21", "sample=1 ...", "tic", "sic")
    for i, name in enumerate(names):
        fill = t["accent"] if i == 1 else t["primary"] if i < 4 else t["secondary"]
        label_box(f, x(edges[i]), x(edges[i + 1]), 130, 170, fill, "" if i == 2 else name, 12, mono=True)
    f.text((x(starts[2]) + x(starts[3])) / 2, 175, "scan=21", t["ink"], 12, "middle", "bottom", mono=True)
    label_box(f, x(index_at), x(len(text)), 130, 170, t["cell"], "")
    for n in [0] + starts + [index_at]:
        f.line(x(n), 126, x(n), 120, t["muted"], 1.0)
        f.text(x(n) + (4 if n == index_at else 0), 117, short(n), t["ink2"], 11, "end" if n == index_at else "middle" if n else "start",
               "top", mono=True)
    f.text(x(len(text)), 60, "the index lists these offsets by ID", t["ink2"], 12, "end")
    f.line(x((index_at + len(text)) / 2), 128, x((index_at + len(text)) / 2), 72, t["muted"], 1.0)
    f.span(x(starts[1]), x(starts[2]), 204, f"byId(\"scan=20\") reads {short(starts[2] - starts[1])} bytes", t["accent"], 13)
    for n in starts[1:3]:
        f.line(x(n), 198, x(n), 210, t["accent"], 1.4)
    f.text(left, 186, f"the whole file, {short(len(text))} bytes", t["ink"], 13, weight="bold")
    return f


# The isolation window of scan=20 in tiny.pwiz.1.1.mzML.
def isolation_window(t):
    f = Figure(t, width=700, height=200, xlim=(444.55, 446.05), ylim=(-1.25, 2.2))
    target, low, high, ion = 445.3, 0.5, 0.5, 445.34
    f.band(target - low, target + high, y0=0, y1=1.05)
    f.hline(444.6, 446.0, 0, t["grid"])
    for i in range(8):
        tick = 444.6 + 0.2 * i
        bound = i in (1, 6)
        f.line(tick, -0.1, tick, 0.1, t["ink"] if bound else t["muted"], 1.0)
        f.text(tick, -0.18, f"{tick:.1f}", t["ink"] if bound else t["ink2"], 12 if bound else 11, "middle", "top", mono=True,
               weight="bold" if bound else None)
    f.line(target, 0, target, 1.05, t["accent"], 2.0)
    f.dot(ion, 0.42, t["primary"], 5)
    f.text(ion + 0.02, 0.42, "selected ion, 445.34", t["ink"], 12)
    f.text(target, 1.12, "target m/z, 445.3", t["accent_text"], 12, "middle", "bottom")
    f.span(target - low, target, 1.62, "lower offset, 0.5", t["violet"], 12)
    f.span(target, target + high, 1.62, "upper offset, 0.5", t["violet"], 12)
    f.text(target, -0.62, "the window: the target minus one offset, and plus the other", t["ink2"], 12, "middle", "top")
    return f


# Five m/z values of scan 3 in small.pwiz.1.1.mzML as 32-bit floats, before and after the shuffle.
def byte_shuffle(t):
    mz, _ = spectrum("small.pwiz.1.1.mzML", "controllerType=0 controllerNumber=1 scan=3")
    values = mz[200:205]
    raw = [struct.pack("<f", v) for v in values]
    f = Figure(t, width=760, height=300, xlim=(0, 760), ylim=(0, 300))
    colors = (t["cell"], t["cell"], t["secondary"], t["accent"])
    w, x0 = 34, 150
    f.text(0, 286, "as stored: one value after another", t["ink"], 13, weight="bold")
    for i, (v, b) in enumerate(zip(values, raw)):
        gx = x0 + i * (4 * 27 + 13)
        f.text(gx + 54, 262, f"{v:.4f}", t["ink2"], 12, "middle", mono=True)
        for k in range(4):
            label_box(f, gx + k * 27, gx + (k + 1) * 27, 218, 246, colors[k], f"{b[k]:02x}", 12, mono=True)
    f.text(0, 262, "value", t["ink2"], 12)
    f.text(0, 232, "its 4 bytes", t["ink2"], 12)
    for k in range(4):
        gx = x0 + k * (5 * 27 + 17)
        for i, b in enumerate(raw):
            label_box(f, gx + i * 27, gx + (i + 1) * 27, 100, 128, colors[k], f"{b[k]:02x}", 12, mono=True)
        f.text(gx + 67, 94, f"byte {k}", t["ink2"], 12, "middle", "top")
        f.arrow(x0 + 2 * (4 * 27 + 13) + k * 27 + 13, 214, gx + 2 * 27 + 13, 132, colors[k] if k > 1 else t["muted"], 1.4, 8)
    end = x0 + 3 * (5 * 27 + 17)
    f.text(0, 52, "after the shuffle: byte 0 of every value, then byte 1, and so on", t["ink"], 13, weight="bold")
    f.text(end + 67, 66, "sign and exponent:\nthe same five times", t["accent_text"], 12, "middle", "top")
    return f


def linear(values, fixed):
    """MS-Numpress Linear: each value scaled and rounded, and what the two before it predict."""
    x = [int(v * fixed + 0.5) for v in values]
    return x, [None, None] + [x[i] - (2 * x[i - 1] - x[i - 2]) for i in range(2, len(x))]


# Neighbouring m/z values of small.pwiz.1.1.mzML: a profile spectrum (scan 1) and a centroid one (scan 3).
def numpress_linear(t):
    profile, _ = spectrum("small.pwiz.1.1.mzML", "controllerType=0 controllerNumber=1 scan=1")
    centroid, _ = spectrum("small.pwiz.1.1.mzML", "controllerType=0 controllerNumber=1 scan=3")
    at = min(range(len(profile)), key=lambda i: abs(profile[i] - 810.4155))
    f = Figure(t, width=760, height=270, xlim=(0, 760), ylim=(0, 270))
    fixed = 10_000

    def gaps(i):
        run = centroid[i:i + 7]
        return min(b - a for a, b in zip(run, run[1:])) / (run[-1] - run[0])

    start = max(range(150, 330), key=gaps)
    for title, values, base in (("profile m/z: evenly spaced", profile[at - 3:at + 4], 186),
                                ("centroid m/z: spaced by chemistry", centroid[start:start + 7], 56)):
        x, r = linear(values, fixed)
        lo, hi = x[0], x[-1]
        px = lambda v: 60 + (v - lo) / (hi - lo) * 560
        f.text(0, base + 52, title, t["ink"], 13, weight="bold")
        f.hline(40, 660, base, t["grid"], 1.4)
        for i, v in enumerate(x):
            if i >= 2:
                guess = 2 * x[i - 1] - x[i - 2]
                gx = max(40, min(690, px(guess)))
                f.dot(gx, base, t["bg"], 7.5, t["accent"], 1.8)
                if abs(gx - px(v)) > 14:
                    f.line(gx, base + 13 + 7 * (i % 2), px(v), base + 13 + 7 * (i % 2), t["accent"], 2.0)
            f.dot(px(v), base, t["primary"], 4.4)
            f.text(px(v), base - 16, "stored" if i < 2 else f"{r[i]:+,}" if r[i] else "0", t["ink2"] if i < 2 else t["ink"], 12, "middle", "top",
                   mono=i >= 2)
    f.dot(480, 238, t["primary"], 4.4)
    f.text(490, 238, "value", t["ink"], 12)
    f.dot(560, 238, t["bg"], 7.5, t["accent"], 1.8)
    f.text(573, 238, "predicted by the two before", t["ink"], 12)
    for base in (186, 56):
        f.text(690, base - 16, "residuals", t["ink2"], 12, "start", "top")
    return f


# MS-Numpress SLOF on the 485 intensities of scan 3 in small.pwiz.1.1.mzML: the error of every value.
def numpress_error(t):
    _, intensity = spectrum("small.pwiz.1.1.mzML", "controllerType=0 controllerNumber=1 scan=3")
    fixed = math.floor(65535 / max(1.0, max(math.log(1 + v) for v in intensity)))
    f = Figure(t, width=740, height=300, xlim=(1.0, 5.4), ylim=(-1.35, 1.35), margin=(74, 14, 16, 44))
    bound = 1 / (2 * fixed)
    f.band(1.0, 5.4, y0=-1, y1=1)
    f.frame(yticks=(), xticks=(1, 2, 3, 4, 5), xlabels=("10", "100", "1,000", "10,000", "100,000"))
    for y, label in ((1, f"+{bound * 100:.4f}%"), (0, "0"), (-1, f"-{bound * 100:.4f}%")):
        f.hline(1.0, 5.4, y, t["accent"] if y else t["grid"], 1.6 if y else 1.0, "5 4" if y else None)
        f.text(0.97, y, label, t["accent_text"] if y else t["ink2"], 11, "end", mono=True)
    for v in intensity:
        code = int(math.log(v + 1) * fixed + 0.5)
        back = math.exp(code / fixed) - 1
        f.dot(math.log10(v), math.log((1 + back) / (1 + v)) / bound, t["good"], 2.1)
    f.text(3.2, -1.62, "intensity", t["ink2"], 12, "middle", "top")
    f.text(1.04, 1.08, "relative error of each value", t["ink"], 12, "start", "bottom")
    f.text(5.38, 1.08, f"the bound, 1 / (2 x {fixed:,})", t["accent_text"], 12, "end", "bottom")
    return f


# What stays valid across the calls of one reading loop.
def lifetimes(t):
    f = Figure(t, width=760, height=330, xlim=(0, 760), ylim=(0, 330))
    calls = ("readHeader", "next", "next", "next: null", "deinit")
    xs = (170, 275, 425, 575, 690)
    top, bottom = 296, 34
    for x, name in zip(xs, calls):
        f.vline(x, bottom, top - 8, t["grid"], 1.2, "3 3")
        f.text(x, top, name, t["ink"], 12, "middle", "bottom", mono=True)

    def row(y, label, x0, x1, fill, note, mono=True, more=False):
        f.text(0, y, label, t["ink"], 12, mono=mono)
        label_box(f, x0, x1, y - 14, y + 14, fill, note, 12)
        if more:
            f.arrow(x1, y, x1 + 26, y, fill, 3.0, 11)

    row(262, "header", xs[0], xs[4], t["violet"], "borrowed until deinit")
    row(222, "record 1", xs[1], xs[2], t["primary"], "gone at the next call")
    row(182, "record 2", xs[2], xs[3], t["primary"], "gone even at the end")
    row(142, "arrays.get(i)", xs[1], xs[2], t["good"], "record 1's numbers")
    label_box(f, xs[2], xs[3], 128, 156, t["good"], "record 2's numbers", 12)
    row(102, "owned.Record", xs[1] + 40, 724, t["accent"], "your copy: until its own deinit", more=True)
    row(62, "diagnostic()", xs[2] + 60, 724, t["cell"], "a plain value: as long as you like", more=True)
    f.text(0, 18, "arrays is a DecodedArrays passed to nextDecodedRecord; its numbers live until its next use.", t["ink2"], 12)
    return f


# Example_Continuous, the storage of both modes at the pair's own sizes.
def imzml_pair(t):
    size = (DATA / "Example_Continuous.ibd").stat().st_size
    array = 8399 * 4
    f = Figure(t, width=760, height=320, xlim=(0, 760), ylim=(0, 320))
    f.text(0, 306, "image.imzML, the document", t["ink"], 13, weight="bold")
    f.text(0, 98, "image.ibd, continuous: one m/z array for every pixel", t["ink"], 13, weight="bold")
    f.text(0, 8, "image.ibd, processed: an m/z array for each pixel", t["ink"], 13, weight="bold")
    label_box(f, 0, 108, 250, 290, t["violet"], "header\nUUID", 12)
    for i in range(3):
        x = 122 + i * 190
        f.box(x, x + 176, 250, 290, t["cell"], stroke=None)
        f.text(x + 10, 279, f"spectrum at x={i + 1}, y=1", f.ink_on(t["cell"]), 12)
        f.text(x + 10, 262, "m/z", f.ink_on(t["cell"]), 12)
        f.dot(x + 40, 262, t["primary"], 4.6, t["bg"], 1.0)
        f.text(x + 62, 262, "intensity", f.ink_on(t["cell"]), 12)
        f.dot(x + 122, 262, t["good"], 4.6, t["bg"], 1.0)
    f.text(702, 270, "...", t["ink2"], 16)
    label_box(f, 0, 40, 132, 172, t["violet"], "UUID", 11)
    label_box(f, 42, 162, 132, 172, t["primary"], "m/z", 12)
    for i in range(3):
        x = 164 + i * 122
        label_box(f, x, x + 120, 132, 172, t["good"], f"intensity {i + 1}", 12)
        f.arrow(122 + i * 190 + 122, 256, x + 60, 174, t["good"], 1.6, 9)
        f.arrow(122 + i * 190 + 40, 256, 102 + i * 6, 174, t["primary"], 1.6, 9)
    f.text(540, 152, "...", t["ink2"], 16)
    for n, x in ((0, 0), (16, 42), (16 + array, 164), (16 + 2 * array, 286)):
        f.text(x, 128, short(n), t["ink2"], 11, "start", "top", mono=True)
    f.text(760, 152, f"9 pixels: {short(size)} bytes", t["ink2"], 12, "end")
    label_box(f, 0, 40, 22, 62, t["violet"], "UUID", 11)
    for i in range(3):
        x = 42 + i * 166
        label_box(f, x, x + 82, 22, 62, t["primary"], f"m/z {i + 1}", 12)
        label_box(f, x + 83, x + 165, 22, 62, t["good"], f"intensity {i + 1}", 12)
    f.text(548, 42, "...", t["ink2"], 16)
    f.text(760, 42, f"9 pixels: {short(16 + 18 * array)} bytes", t["ink2"], 12, "end")
    return f


# The image Example_Continuous gives at one m/z: nine pixels.
def ion_image(t):
    document = (DATA / "Example_Continuous.imzML").read_text(encoding="latin-1")
    binary = (DATA / "Example_Continuous.ibd").read_bytes()
    values = {}
    wanted = 328.2
    for body in re.findall(r"<spectrum .*?</spectrum>", document, re.S):
        term = lambda number: [int(v) for v in re.findall(rf'IMS:{number}"[^>]*value="(\d+)"', body)]
        x, y = term(1000050)[0], term(1000051)[0]
        (count, _), (mz_at, in_at) = term(1000103), term(1000102)
        mz = struct.unpack_from(f"<{count}f", binary, mz_at)
        nearest = min(range(count), key=lambda i: abs(mz[i] - wanted))
        values[x, y] = struct.unpack_from("<f", binary, in_at + 4 * nearest)[0]
    f = Figure(t, width=600, height=250, xlim=(0, 600), ylim=(0, 250))
    top = max(values.values())
    side = 66
    mix = lambda a, b, k: "#" + "".join(f"{round(int(a[i:i + 2], 16) * (1 - k) + int(b[i:i + 2], 16) * k):02x}" for i in (1, 3, 5))
    for (x, y), v in values.items():
        px, py = 60 + (x - 1) * side, 206 - (y - 1) * side
        fill = mix(t["cell"], t["good"], v / top)
        label_box(f, px, px + side, py - side, py, fill, f"{v:.3f}", 12, mono=True)
    for i in range(1, 4):
        f.text(60 + (i - 0.5) * side, 212, f"x={i}", t["ink2"], 12, "middle", "bottom", mono=True)
        f.text(52, 206 - (i - 0.5) * side, f"y={i}", t["ink2"], 12, "end", mono=True)
    f.box(60 + 2 * side, 60 + 3 * side, 206 - 3 * side, 206 - 2 * side, None, stroke=t["accent"], width=3)
    f.line(60 + 3 * side, 206 - 2.5 * side, 290, 206 - 2.5 * side, t["accent"], 1.6)
    f.text(298, 84, "find(.{ .x = 3, .y = 3 })", t["accent_text"], 13, mono=True)
    f.text(298, 64, "the spectrum's ordinal", t["ink2"], 12)
    f.text(298, 36, "read(at, &arrays)", t["accent_text"], 13, mono=True)
    f.text(298, 16, "its arrays, from the binary file alone", t["ink2"], 12)
    return f


# One MGF block, with what the reader takes each line for.
def mgf_block(t):
    f = Figure(t, width=760, height=290, xlim=(0, 760), ylim=(0, 290))
    rows = (("# exported 12 May", "comment", "kept, never interpreted", None),
            ("BEGIN IONS", "begin", "", None),
            ("TITLE=run7.1034.1034.2", "param", "title()", "violet"),
            ("PEPMASS=445.12 120000", "param", "precursors(): m/z, intensity", "violet"),
            ("CHARGE=2+", "param", "charges(&buffer)", "violet"),
            ("RTINSECONDS=1834.12", "param", "retentionTime()", "violet"),
            ("120.08 3400", "peak", "", "good"),
            ("175.11 9100 1+", "peak", "readPeaks(.{ ... })", "good"),
            ("END IONS", "end", "", None))
    f.text(0, 276, "the line, kept as written", t["ink"], 13, weight="bold")
    f.text(330, 276, "its kind", t["ink"], 13, weight="bold")
    f.text(440, 276, "what reads its value", t["ink"], 13, weight="bold")
    for i, (line, kind, call, role) in enumerate(rows):
        y = 246 - i * 28
        f.box(0, 300, y - 13, y + 13, t["panel"], stroke=t["grid"], width=0.8)
        f.text(10, y, line, t["ink"], 13, mono=True)
        fill = t[role] if role else t["cell"]
        label_box(f, 330, 410, y - 11, y + 11, fill, kind, 12)
        if call:
            f.text(440, y, call, t["ink"], 12, mono="(" in call)
    y = 246 - 6 * 28
    f.line(424, y + 11, 424, y - 28 - 11, t["good"], 2.0)
    return f


# The scan start time of scan=20 in tiny.pwiz.1.1.mzML, field by field.
def parameter(t):
    f = Figure(t, width=760, height=176, xlim=(0, 760), ylim=(0, 176))
    parts = (("<cvParam ", None), ('accession="MS:1000016"', "accent"), (" ", None), ('name="scan start time"', "cell"), (" ", None),
             ('value="5.9904999999999999"', "good"))
    second = (("  ", None), ('unitAccession="UO:0000031"', "accent"), (" ", None), ('unitName="minute"', "cell"), (" />", None))
    char = 8.62

    def write(items, y, notes):
        x = 6
        for text, role in items:
            width = len(text) * char
            if role:
                f.box(x - 3, x + width + 3, y - 13, y + 13, t[role], rx=3)
                note = notes.pop(0)
                f.text(x + width / 2, y + 34 if y > 90 else y - 34, note, t["ink"], 12, "middle")
                f.line(x + width / 2, y + 14 if y > 90 else y - 14, x + width / 2, y + 25 if y > 90 else y - 25, t["muted"], 1.0)
            if text.strip():
                f.text(x + (len(text) - len(text.lstrip())) * char, y, text.strip(), f.ink_on(t[role]) if role else t["ink2"], 14, mono=True)
            x += width

    write(parts, 114, ["the term: what this is", "its label, for people", "the value, as text"])
    write(second, 66, ["the unit's term", "its label"])
    return f


# The report of tiny.pwiz.1.1.mzML cut to its first 12,000 bytes, as `{f}` prints it, field by field.
def report(t):
    f = Figure(t, width=760, height=274, xlim=(0, 760), ylim=(0, 274))
    char, gap = 8.0, 5
    rows = ((216, (("[", None, ""), ("ZMZ0011", "accent", "a stable ID"), ("] ", None, ""), ("read_record", "cell", "what was running"), (": ", None, ""),
                   ("XML cannot be processed", "cell", "the ID in words"), (" (", None, ""), ("InvalidXml", "bad", "the Zig error"), (");", None, ""))),
            (126, (("stage=xml", "cell", "which layer"), ("; ", None, ""), ("input_event=12000", "accent", "the byte in the file"), ("; ", None, ""),
                   ("element=scan", "violet", "the open element"), (";", None, ""))),
            (36, (("spectrum_ordinal=1", "accent", "which record, from 0"), ("; ", None, ""), ("xml_rule=unexpected_end", "violet", "the detail: here, the broken rule"))))
    for y, parts in rows:
        x = 10
        for text, role, note in parts:
            width = len(text) * char
            if role:
                x += gap
                fill = t["panel"] if role == "bad" else t[role]
                f.box(x - 4, x + width + 4, y - 13, y + 13, fill, stroke=t["bad"] if role == "bad" else None, width=2, rx=3)
                f.line(x + width / 2, y + 14, x + width / 2, y + 23, t["muted"], 1.0)
                f.text(x + width / 2, y + 33, note, t["ink"], 12, "middle")
                f.text(x, y, text, t["ink"] if role == "bad" else f.ink_on(fill), 13, mono=True)
                x += width + gap
            else:
                f.text(x, y, text.strip(), t["ink2"], 13, mono=True)
                x += width
    return f


# Milliseconds for one pass over a 94 MB mzML file of 9,003 records with zlib arrays, ReleaseFast, one core of a
# Ryzen 9 3950X, file in memory: the median of 15 runs.
def pass_cost(t):
    rows = (("every array", 180, "good"), ("m/z of MS1 spectra", 78, "good"), ("Base64 text, kept", 63, "cell"), ("metadata only", 60, "violet"),
            ("XML events", 55, "violet"), ("one record, by its index", 4, "accent"))
    f = Figure(t, width=760, height=228, xlim=(0, 760), ylim=(0, 228))
    left, scale = 196, 2.75
    for i, (label, value, role) in enumerate(rows):
        y = 206 - i * 37
        f.text(left - 12, y, label, t["ink"], 13, "end")
        f.box(left, left + max(value * scale, 3), y - 12, y + 12, t[role], rx=2)
        f.text(left + max(value * scale, 3) + 10, y, f"{value} ms", t["ink"], 13, mono=True)
    return f


FIGURES = [("run-spectra", run_spectra), ("file-layout", file_layout), ("isolation-window", isolation_window), ("byte-shuffle", byte_shuffle),
           ("numpress-linear", numpress_linear), ("numpress-error", numpress_error), ("lifetimes", lifetimes), ("imzml-pair", imzml_pair),
           ("ion-image", ion_image), ("mgf-block", mgf_block), ("parameter", parameter), ("report", report), ("pass-cost", pass_cost)]

if __name__ == "__main__":
    chosen = [p for p in FIGURES if p[0] in sys.argv[4:]] or FIGURES
    for path in build(chosen, png_dir=HERE, svg_dir=sys.argv[3]):
        print(path.name)
