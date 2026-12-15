"""PNG reading and writing and image comparison for the golden-image tests, with the Python standard library only.

Reads the 8-bit, non-interlaced PNGs the game writes (RGB or RGBA, any filter), and writes 8-bit RGB PNGs.
"""

import struct
import zlib
from dataclasses import dataclass

SIGNATURE = b"\x89PNG\r\n\x1a\n"


class ImageError(ValueError):
    pass


@dataclass
class Image:
    width: int
    height: int
    # Rows of RGB bytes, top to bottom.
    rows: list

    def pixel(self, x, y):
        row = self.rows[y]
        return row[3 * x], row[3 * x + 1], row[3 * x + 2]


def _paeth(a, b, c):
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    return b if pb <= pc else c


def _unfilter(kind, line, previous, bpp):
    if kind == 0:
        return line
    out = bytearray(line)
    n = len(out)
    if kind == 1:
        for i in range(bpp, n):
            out[i] = (out[i] + out[i - bpp]) & 0xFF
    elif kind == 2:
        for i in range(n):
            out[i] = (out[i] + previous[i]) & 0xFF
    elif kind == 3:
        for i in range(n):
            left = out[i - bpp] if i >= bpp else 0
            out[i] = (out[i] + ((left + previous[i]) >> 1)) & 0xFF
    elif kind == 4:
        for i in range(n):
            left = out[i - bpp] if i >= bpp else 0
            upLeft = previous[i - bpp] if i >= bpp else 0
            out[i] = (out[i] + _paeth(left, previous[i], upLeft)) & 0xFF
    else:
        raise ImageError(f"Unknown PNG filter {kind}")
    return bytes(out)


def read_png(path):
    data = open(path, "rb").read()
    if not data.startswith(SIGNATURE):
        raise ImageError(f"{path} is not a PNG file")
    position = len(SIGNATURE)
    header = None
    compressed = []
    while position < len(data):
        length, kind = struct.unpack(">I4s", data[position : position + 8])
        body = data[position + 8 : position + 8 + length]
        position += 12 + length
        if kind == b"IHDR":
            header = struct.unpack(">IIBBBBB", body)
        elif kind == b"IDAT":
            compressed.append(body)
        elif kind == b"IEND":
            break
    if header is None:
        raise ImageError(f"{path} has no PNG header")
    width, height, depth, color, _, _, interlace = header
    if depth != 8 or color not in (2, 6) or interlace != 0:
        raise ImageError(f"{path}: only 8-bit, non-interlaced RGB and RGBA PNGs are supported")
    bpp = 3 if color == 2 else 4
    raw = zlib.decompress(b"".join(compressed))
    stride = width * bpp
    rows = []
    previous = bytes(stride)
    for y in range(height):
        start = y * (stride + 1)
        line = _unfilter(raw[start], raw[start + 1 : start + 1 + stride], previous, bpp)
        previous = line
        if bpp == 4:
            # Drop alpha: the game's frames are opaque.
            line = bytes(b for i, b in enumerate(line) if i % 4 != 3)
        rows.append(bytes(line))
    return Image(width, height, rows)


def write_png(path, image):
    raw = b"".join(b"\x00" + row for row in image.rows)

    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body) & 0xFFFFFFFF)

    header = struct.pack(">IIBBBBB", image.width, image.height, 8, 2, 0, 0, 0)
    with open(path, "wb") as out:
        out.write(SIGNATURE + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(raw, 6)) + chunk(b"IEND", b""))


@dataclass
class Difference:
    width: int
    height: int
    # Pixels whose largest channel difference is above the tolerance.
    differing: int
    # The largest channel difference anywhere, 0 to 255.
    max_difference: int
    # Mean absolute channel difference over the whole image, 0 to 255.
    mean_difference: float
    # Per pixel, the largest channel difference, as rows of bytes; None when the images are identical.
    mask: list

    @property
    def fraction(self):
        return self.differing / (self.width * self.height)


def compare(reference, actual, tolerance):
    if (reference.width, reference.height) != (actual.width, actual.height):
        raise ImageError(
            f"Sizes differ: reference {reference.width}x{reference.height}, actual {actual.width}x{actual.height}"
        )
    differing = 0
    max_difference = 0
    total = 0
    mask = []
    any_change = False
    blank = bytes(reference.width)
    for a, b in zip(reference.rows, actual.rows):
        if a == b:
            mask.append(blank)
            continue
        any_change = True
        row = bytearray(reference.width)
        for x in range(reference.width):
            i = 3 * x
            d0, d1, d2 = abs(a[i] - b[i]), abs(a[i + 1] - b[i + 1]), abs(a[i + 2] - b[i + 2])
            total += d0 + d1 + d2
            d = max(d0, d1, d2)
            row[x] = d
            if d > tolerance:
                differing += 1
        max_difference = max(max_difference, max(row))
        mask.append(bytes(row))
    pixels = reference.width * reference.height
    return Difference(
        reference.width,
        reference.height,
        differing,
        max_difference,
        total / (3 * pixels),
        mask if any_change else None,
    )


def _half(image):
    """Every other pixel of every other row, for the side-by-side image."""
    rows = []
    for row in image.rows[::2]:
        rows.append(b"".join(row[i : i + 3] for i in range(0, len(row), 6)))
    return Image((image.width + 1) // 2, (image.height + 1) // 2, rows)


def diff_image(reference, difference, tolerance):
    """The reference, darkened and grey, with pixels above the tolerance in red (brighter for larger differences)
    and smaller differences in blue."""
    rows = []
    for y, row in enumerate(reference.rows):
        mask = difference.mask[y] if difference.mask else None
        out = bytearray(3 * reference.width)
        for x in range(reference.width):
            i = 3 * x
            grey = (row[i] * 30 + row[i + 1] * 59 + row[i + 2] * 11) // 400
            d = mask[x] if mask else 0
            if d > tolerance:
                out[i], out[i + 1], out[i + 2] = min(255, 128 + 2 * d), grey // 2, grey // 2
            elif d > 0:
                out[i], out[i + 1], out[i + 2] = grey, grey, min(255, grey + 64 + 8 * d)
            else:
                out[i] = out[i + 1] = out[i + 2] = grey
        rows.append(bytes(out))
    return Image(reference.width, reference.height, rows)


def side_by_side(images, gap=4):
    """The images at half size next to each other, separated by white columns."""
    halves = [_half(image) for image in images]
    height = max(image.height for image in halves)
    spacer = b"\xff" * (3 * gap)
    rows = []
    for y in range(height):
        parts = []
        for image in halves:
            parts.append(image.rows[y] if y < image.height else bytes(3 * image.width))
        rows.append(spacer.join(parts))
    width = sum(image.width for image in halves) + gap * (len(halves) - 1)
    return Image(width, height, rows)
