#!/usr/bin/env python3
"""
Generate the Pocket graphics for the core:
  dist/Platforms/_images/ereader.bin                       521x165 platform image
  dist/Cores/eReaderManager.eReaderInjector/icon.bin       36x36 core icon

Format (verified against the official core template's images): 16 bits per pixel,
bytes [value, 0x00]; the template draws ink as 0x00 on a 0xFF background. The image
is stored rotated 90 degrees counter-clockwise: pixel (x, y) of a WxH image lives at
pixel index (W-1-x)*H + y.
"""
import importlib.util
import os

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CORE_DIR = os.path.join(ROOT, 'dist', 'Cores', 'eReaderManager.eReaderInjector')

_spec = importlib.util.spec_from_file_location('font', os.path.join(ROOT, 'tools', 'gen_font_rom.py'))
font = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(font)


class Canvas:
    def __init__(self, w, h):
        self.w, self.h = w, h
        self.ink = [[False] * w for _ in range(h)]

    def set(self, x, y):
        if 0 <= x < self.w and 0 <= y < self.h:
            self.ink[y][x] = True

    def rect(self, x0, y0, w, h):
        for y in range(y0, y0 + h):
            for x in range(x0, x0 + w):
                self.set(x, y)

    def text(self, x, y, s, scale):
        for ch in s:
            rows = font.glyph_bytes(ord(ch))
            for ry, b in enumerate(rows):
                for rx in range(8):
                    if b & (0x80 >> rx):
                        self.rect(x + rx * scale, y + ry * scale, scale, scale)
            x += 6 * scale
        return x

    def dotcode(self, x0, y0, w, h, seed=5):
        """A stylised dotcode strip: framed blocks of pseudo-random dots."""
        r = seed
        bw = 2 * (h // 2)
        for x in range(x0, x0 + w, bw + 4):
            self.rect(x, y0, 2, h)                      # block divider / sync column
            for yy in range(y0 + 2, y0 + h - 2, 3):
                for xx in range(x + 4, min(x + bw + 2, x0 + w), 3):
                    r = (r * 1103515245 + 12345) & 0x7FFFFFFF
                    if (r >> 16) & 1:
                        self.rect(xx, yy, 2, 2)

    def to_bin(self):
        out = bytearray()
        for x in range(self.w - 1, -1, -1):             # rotated 90 degrees CCW
            for y in range(self.h):
                out += b'\x00\x00' if self.ink[y][x] else b'\xff\x00'
        return bytes(out)


def platform_image():
    c = Canvas(521, 165)
    x = c.text(14, 16, 'e-Reader', 7)
    c.text(18, 84, 'INJECTOR', 4)
    c.dotcode(14, 132, 493, 22)
    # a little card outline on the right
    c.rect(392, 18, 112, 3)
    c.rect(392, 18, 3, 96)
    c.rect(501, 18, 3, 96)
    c.rect(392, 111, 112, 3)
    c.dotcode(400, 26, 96, 16, seed=11)
    c.dotcode(400, 88, 96, 16, seed=13)
    return c.to_bin()


def icon():
    c = Canvas(36, 36)
    c.rect(2, 4, 32, 2)
    c.rect(2, 30, 32, 2)
    c.rect(2, 4, 2, 28)
    c.rect(32, 4, 2, 28)
    c.text(5, 11, 'eR', 2)
    c.dotcode(5, 25, 26, 4, seed=3)
    return c.to_bin()


def main():
    os.makedirs(os.path.join(ROOT, 'dist', 'Platforms', '_images'), exist_ok=True)
    os.makedirs(CORE_DIR, exist_ok=True)
    p = platform_image()
    assert len(p) == 521 * 165 * 2
    with open(os.path.join(ROOT, 'dist', 'Platforms', '_images', 'ereader.bin'), 'wb') as f:
        f.write(p)
    i = icon()
    assert len(i) == 36 * 36 * 2
    with open(os.path.join(CORE_DIR, 'icon.bin'), 'wb') as f:
        f.write(i)
    print('wrote platform image and icon')


if __name__ == '__main__':
    main()
