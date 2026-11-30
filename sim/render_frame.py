#!/usr/bin/env python3
"""
Check a frame captured by tb_text_display.v against the font table and save it as PNG.

  python3 render_frame.py [text_ram.hex] [frame.hex] [frame.png]

Every pixel must equal what the text RAM and tools/gen_font_rom.py say it should be
(background, normal or highlight colour). The PNG is scaled 2x for viewing.
"""
import os
import struct
import sys
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, '..', 'tools'))
from gen_font_rom import glyph_bytes  # noqa: E402

C_BG, C_FG, C_HI = 0x141C2C, 0xD8DEE8, 0xFFC040


def read_hex(path):
    with open(path) as f:
        return [int(t, 16) for t in f.read().split()]


def expected_frame(ram):
    out = []
    for y in range(240):
        for x in range(320):
            ch = ram[((y >> 3) << 6) | (x >> 3)]
            bits = glyph_bytes(ch & 0x7F)[y & 7]
            on = (bits >> (7 - (x & 7))) & 1
            out.append((C_HI if ch & 0x80 else C_FG) if on else C_BG)
    return out


def write_png(path, pix, w, h, scale=2):
    raw = bytearray()
    for y in range(h * scale):
        raw.append(0)
        row = pix[(y // scale) * w:(y // scale + 1) * w]
        for p in row:
            raw += bytes(((p >> 16) & 0xFF, (p >> 8) & 0xFF, p & 0xFF)) * scale

    def chunk(t, d):
        c = t + d
        return struct.pack('>I', len(d)) + c + struct.pack('>I', zlib.crc32(c) & 0xFFFFFFFF)

    png = b'\x89PNG\r\n\x1a\n'
    png += chunk(b'IHDR', struct.pack('>IIBBBBB', w * scale, h * scale, 8, 2, 0, 0, 0))
    png += chunk(b'IDAT', zlib.compress(bytes(raw), 9))
    png += chunk(b'IEND', b'')
    with open(path, 'wb') as f:
        f.write(png)


def main():
    ram_path = sys.argv[1] if len(sys.argv) > 1 else 'text_ram.hex'
    frame_path = sys.argv[2] if len(sys.argv) > 2 else 'frame.hex'
    png_path = sys.argv[3] if len(sys.argv) > 3 else 'frame.png'
    ram = read_hex(ram_path)
    got = read_hex(frame_path)
    if len(got) != 320 * 240:
        sys.exit('FAIL: frame has %d pixels, expected %d' % (len(got), 320 * 240))
    want = expected_frame(ram)
    bad = [i for i in range(len(want)) if got[i] != want[i]]
    write_png(png_path, got, 320, 240)
    if bad:
        i = bad[0]
        sys.exit('FAIL: %d pixels differ from the font table, first at x=%d y=%d '
                 '(got %06X, expected %06X); see %s' % (len(bad), i % 320, i // 320,
                                                         got[i], want[i], png_path))
    print('PASS: frame matches the font table pixel for pixel -> %s' % png_path)


if __name__ == '__main__':
    main()
