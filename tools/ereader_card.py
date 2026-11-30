#!/usr/bin/env python3
"""
ereader_card.py -- reference model for the e-Reader Injector core.

This is the executable specification the FPGA decoder (src/fpga/core/ereader/)
mirrors step by step, plus a small CLI:

  ereader_card.py inspect  FILE...              show strips / header fields / checks
  ereader_card.py record   FILE... -o rec.bin   build the bank-1 save record
  ereader_card.py sav      FILE... -o out.sav [--template backup.sav]
                                                full 128 KiB .sav (bank 0 taken from the
                                                template, e.g. the core's own backup, so the
                                                unit's calibration is preserved)
  ereader_card.py selftest                      encode/decode round trip with RS checks
  ereader_card.py vectors  OUTDIR               test vectors for sim/tb_ereader_core.v

FILE may be .raw (0xB60 long / 0x750 short per strip) or full-header .bin
(0x840 / 0x540 per strip); a file may hold several concatenated strips, and
strips may be given in any order.

Format sources (cross-checked): GBATEK "GBA Cart e-Reader" chapters, nedclib
binraw.cpp (raw<->bin), mGBA ereader.c (Reed-Solomon), Lesserkuma e-Reader Web
Toolkit (save record layout), The-Revvy e-Reader-manager (hardware-tested injector).
"""
import argparse
import os
import struct
import sys
import zlib

# --------------------------------------------------------------------------- formats

LONG = dict(name='long', raw_size=0xB60, bin_size=0x840, I=0x2C, blocks=28, btype=3)
SHORT = dict(name='short', raw_size=0x750, bin_size=0x540, I=0x1C, blocks=18, btype=2)

# 24-byte dotcode block header (8 bytes + 16 RS parity); block k carries bytes [2k%24, 2k%24+1]
BLOCK_HDR = {
    3: bytes.fromhex('0003001940100 02C 0E88ED825067FBD143EE03C6C62B2C93'.replace(' ', '')),
    2: bytes.fromhex('000200014010001C106F40DA39258EE07BB598B65BCF7F72'),
}

FLASH_RECORD_HDR = 0x34
BANK1_LIMIT = 0xF000          # record must stay below the 0xF000 sector (0xFF80+ is the PGA)
# application card types by the low nibble of the card type (bit 4 lives in header byte 3,
# which nedclib-made strips set from the strip length, so it is ignored here)
APP_CARD_TYPES = {0x02, 0x03, 0x04, 0x05, 0x0E}

DISPATCH_Z80, DISPATCH_GBA, DISPATCH_NES = 0x04, 0x06, 0x0C

# --------------------------------------------------------------------------- GF(2^8), RS

GF_POLY = 0x187
EXP = [0] * 512
LOG = [0] * 256
_x = 1
for _i in range(255):
    EXP[_i] = _x
    LOG[_x] = _i
    _x <<= 1
    if _x & 0x100:
        _x ^= GF_POLY
for _i in range(255, 512):
    EXP[_i] = EXP[_i - 255]

RS_FIRST_ROOT = 0x78
RS_GEN_LOG = [0x00, 0x4B, 0xEB, 0xD5, 0xEF, 0x4C, 0x71, 0x00,
              0xF4, 0x00, 0x71, 0x4C, 0xEF, 0xD5, 0xEB, 0x4B]
# Horner multipliers used by the hardware syndrome checker: alpha^(0x78+j)
RS_ROOTS = [EXP[(RS_FIRST_ROOT + j) % 255] for j in range(16)]


def gf_mul(a, b):
    if a == 0 or b == 0:
        return 0
    return EXP[LOG[a] + LOG[b]]


def rs_parity(data):
    """16 parity bytes as stored after `data` (port of mGBA _eReaderReedSolomon)."""
    k = len(data)
    buf = [0] * (k + 16)
    for i in range(k):
        buf[k + 15 - i] = data[i]
    for i in range(k):
        z = LOG[buf[k + 15 - i] ^ buf[15]] if (buf[k + 15 - i] ^ buf[15]) else 0xFF
        for j in range(15, -1, -1):
            xx = buf[j - 1] if j else 0
            if z != 0xFF:
                y = RS_GEN_LOG[j] + z
                if y >= 0xFF:
                    y -= 0xFF
                xx ^= EXP[y]
            buf[j] = xx
    return bytes((~buf[15 - i]) & 0xFF for i in range(16))


def rs_syndromes(cw):
    """Syndromes exactly as the FPGA computes them: bytes in stored order are the
    coefficients of x^(n-1)..x^0, parity bytes (the last 16) are inverted."""
    n = len(cw)
    syn = [0] * 16
    for t, b in enumerate(cw):
        if t >= n - 16:
            b ^= 0xFF
        for j in range(16):
            syn[j] = gf_mul(syn[j], RS_ROOTS[j]) ^ b
    return syn


# --------------------------------------------------------------------------- CRC

def crc_ereader(data):
    """Reflected CRC-32 (0xEDB88320), init 0xAA478422, no final xor."""
    return (~zlib.crc32(bytes(data), 0x55B87BDD)) & 0xFFFFFFFF


def crc_ereader_bitwise(data):
    """Same CRC, bit-serial form, mirroring the RTL (8 bit steps per byte)."""
    crc = 0xAA478422
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = (crc >> 1) ^ (0xEDB88320 if crc & 1 else 0)
    return crc


# --------------------------------------------------------------------------- raw <-> codewords

def raw_to_codewords(raw):
    """De-interleave one .raw strip into I codewords of 64 bytes (48 data + 16 parity)."""
    btype = raw[1]
    fmt = LONG if btype == 3 else SHORT if btype == 2 else None
    if fmt is None or len(raw) != fmt['raw_size']:
        raise ValueError('not a raw strip (block type byte %02X, size %#x)' % (btype, len(raw)))
    I = raw[3 * 0x68 + 1]
    if I != fmt['I']:
        raise ValueError('block header interleave %#x does not match %s strip' % (I, fmt['name']))
    cw = [bytearray(64) for _ in range(I)]
    s = 0                                   # stream index
    for a in range(len(raw)):
        if a % 0x68 < 2:
            continue                        # block header bytes
        if s < 0x40 * I:
            r, c = divmod(s, I)             # stream[r*I + c] = codeword[c][r]
            cw[c][r] = raw[a]
        s += 1
    return fmt, cw


def codewords_to_raw(fmt, cw):
    I = fmt['I']
    stream = bytearray(0x66 * fmt['blocks'])
    for c in range(I):
        for r in range(64):
            stream[r * I + c] = cw[c][r]
    raw = bytearray()
    hdr = BLOCK_HDR[fmt['btype']]
    p = 0
    for k in range(fmt['blocks']):
        raw += hdr[(2 * k) % 24:(2 * k) % 24 + 2]
        for _ in range(0x66):
            if p < 0x40 * I:
                raw.append(stream[p])
            else:
                raw.append(len(raw) & 0xFF)     # nedclib pads with offset & 0xFF
            p += 1
    assert len(raw) == fmt['raw_size']
    return bytes(raw)


def codewords_to_bin(cw):
    return b''.join(bytes(c[:48]) for c in cw)


def bin_to_codewords(binstrip):
    """For .bin input: build codewords with computed RS parity (lets one decoder path serve both)."""
    I = len(binstrip) // 48
    return [bytearray(binstrip[c * 48:(c + 1) * 48]) + bytearray(rs_parity(binstrip[c * 48:(c + 1) * 48]))
            for c in range(I)]


# --------------------------------------------------------------------------- strip header

def header_checksums(binstrip):
    """Return (data_checksum16, xor_2E, global_2F) recomputed over a full-header .bin strip."""
    H = binstrip[:0x30]
    frags = binstrip[0x30:]
    s = 0
    for i in range(0, len(frags), 2):
        s += (frags[i] << 8) | frags[i + 1]
    data_ck = (~s) & 0xFFFF
    x = 0
    for i in (0x0C, 0x0D, 0x10, 0x11) + tuple(range(0x26, 0x2E)):
        x ^= H[i]
    g = sum(H[:0x2F])
    for f in range(0, len(frags), 0x30):
        fx = 0
        for b in frags[f:f + 0x30]:
            fx ^= b
        g += fx
    return data_ck, x, (~g) & 0xFF


def parse_strip(binstrip):
    H = binstrip[:0x30]
    if H[0x1A:0x22] != b'NINTENDO':
        raise ValueError('strip header has no NINTENDO signature')
    si = struct.unpack_from('<I', H, 0x26)[0]
    fl = struct.unpack_from('<I', H, 0x2A)[0]
    card_type = ((H[3] & 1) << 4) | (H[0x0C] >> 4)
    ext = (card_type & 0x0F) == 0x0E
    n = (si >> 5) & 0xF
    no_sub = (fl >> 1) & 1
    main_len = 33 if ext else 17
    sub_len = 0 if no_sub else (33 if ext else 21)
    st = dict(
        H=H,
        idx=(si >> 1) & 0xF,
        n=n,
        total=(si >> 9) & 0x7FFF,
        region=H[0x0D] & 0x0F,
        card_type=card_type,
        nes=(fl >> 2) & 1,
        no_sub=no_sub,
        strip_size=(H[6] << 8) | H[7],
        I=len(binstrip) // 0x30,
        main_len=main_len,
        sub_len=sub_len,
        data_start=0x30 + main_len + sub_len * n,
        title=bytes(binstrip[0x30:0x30 + main_len]),
    )
    st['chunk'] = bytes(binstrip[st['data_start']:])
    ck = header_checksums(binstrip)
    st['checks'] = dict(
        data=ck[0] == ((H[0x13] << 8) | H[0x14]),
        xor2e=ck[1] == H[0x2E],
        g2f=ck[2] == H[0x2F],
        size=st['strip_size'] == (st['I'] - 1) * 0x30,
        index=1 <= st['idx'] <= st['n'] <= 12,
        apptype=(card_type & 0x0F) in APP_CARD_TYPES,
    )
    return st


# --------------------------------------------------------------------------- file splitting

def split_file(data):
    """Yield (kind, fmt, strip_bytes) for every strip in a .raw/.bin file (same rule as the FPGA)."""
    if len(data) >= 8 and data[0] == 0x00 and data[1] == 0x30 and data[2] == 0x01:
        size = {0x0510: SHORT, 0x0810: LONG}.get((data[6] << 8) | data[7])
        if size is None:
            raise ValueError('unknown .bin strip size field')
        step, kind = size['bin_size'], 'bin'
    elif len(data) >= 2 and data[0] == 0x00 and data[1] in (2, 3):
        size = LONG if data[1] == 3 else SHORT
        step, kind = size['raw_size'], 'raw'
    else:
        raise ValueError('not an e-Reader .raw or .bin file')
    if len(data) % step:
        raise ValueError('file size %#x is not a multiple of the %s strip size %#x'
                         % (len(data), kind, step))
    for off in range(0, len(data), step):
        yield kind, size, data[off:off + step]


def decode_file(data):
    """Return list of (strip dict, rs_ok) for every strip in the file."""
    out = []
    for kind, fmt, chunk in split_file(data):
        if kind == 'raw':
            fmt, cw = raw_to_codewords(chunk)
            rs_ok = all(not any(rs_syndromes(c)) for c in cw)
            binstrip = codewords_to_bin(cw)
        else:
            rs_ok = True
            binstrip = chunk
        st = parse_strip(binstrip)
        st['rs_ok'] = rs_ok
        out.append(st)
    return out


# --------------------------------------------------------------------------- record

def build_record(strips):
    """Build the bank-1 FLASH record from the strips of one card set."""
    first = strips[0]
    n, total = first['n'], first['total']
    chunks = {}
    for st in strips:
        if (st['n'], st['total'], st['I'], st['card_type']) != (n, total, first['I'], first['card_type']):
            raise ValueError('strips belong to different card sets')
        chunks[st['idx']] = st
    missing = [i for i in range(1, n + 1) if i not in chunks]
    if missing:
        raise ValueError('missing strip(s) %s of %d' % (missing, n))
    chunk_len = len(first['chunk'])
    enc = bytearray(n * chunk_len)
    for i in range(1, n + 1):
        enc[(i - 1) * chunk_len:i * chunk_len] = chunks[i]['chunk']
    if total > len(enc):
        raise ValueError('encoded size %d exceeds strip capacity %d' % (total, len(enc)))
    enc = bytes(enc[:total])

    s1 = chunks[1]
    if s1['nes']:
        dispatch = DISPATCH_NES
    elif total >= 6 and struct.unpack_from('<I', enc, 0)[0] == total - 6 and enc[4] == 0 and enc[5] == 0:
        dispatch = DISPATCH_GBA
    else:
        dispatch = DISPATCH_Z80
    H = s1['H']
    card_hdr_byte = ((H[0x0D] >> 4) | ((H[0x0C] & 0x0F) << 4)) & 0xFF
    stored_region = 2 if s1['region'] == 2 else 0

    title = s1['title'].split(b'\0')[0][:35]
    if not title:
        title = b'Untitled'
    rec = bytearray(FLASH_RECORD_HDR + total)
    rec[4:4 + len(title)] = title
    struct.pack_into('<III', rec, 0x28, dispatch | (card_hdr_byte << 8) | (stored_region << 16), total, 0)
    rec[FLASH_RECORD_HDR:] = enc
    struct.pack_into('<I', rec, 0, crc_ereader(rec[4:]))
    return bytes(rec), dict(dispatch=dispatch, title=title, total=total, n=n)


def check_record(bank1):
    """Validate a record at the start of a bank-1 image; return its length or raise."""
    size, extra = struct.unpack_from('<II', bank1, 0x2C)
    if bank1[4] in (0x00, 0xFF):
        raise ValueError('no application saved (empty title)')
    length = FLASH_RECORD_HDR + size + extra
    if length > BANK1_LIMIT:
        raise ValueError('record length %#x too large' % length)
    crc = struct.unpack_from('<I', bank1, 0)[0]
    if crc != crc_ereader(bank1[4:length]):
        raise ValueError('record CRC mismatch')
    return length


# --------------------------------------------------------------------------- synthetic cards

def make_card(payload, title=b'TEST CARD', n=None, long=True, region=1, card_type=0x02,
              no_sub=True, nes=False):
    """Encode `payload` (the encoded stream incl. its 2/6-byte prefix) into dotcode strips.
    Returns list of full-header .bin strips. Used for self tests / simulation vectors."""
    fmt = LONG if long else SHORT
    I = fmt['I']
    ext = (card_type & 0x0F) == 0x0E
    main_len = 33 if ext else 17
    sub_len = 0 if no_sub else (33 if ext else 21)
    total = len(payload)

    def capacity(k):
        return (I - 1) * 0x30 - main_len - sub_len * k

    if n is None:
        n = 1
        while n * capacity(n) < total:
            n += 1
    if n > 12 or n * capacity(n) < total:
        raise ValueError('payload does not fit')
    cap = capacity(n)
    strips = []
    for idx in range(1, n + 1):
        H = bytearray(0x30)
        H[0:3] = b'\x00\x30\x01'
        H[3] = (1 if fmt is SHORT else 2) | ((card_type >> 4) & 1)
        H[4:6] = b'\x00\x01'
        H[6:8] = struct.pack('>H', (I - 1) * 0x30)
        H[8:12] = b'\x00\x00\x10\x12'
        H[0x0C] = (card_type & 0x0F) << 4
        H[0x0D] = 0x50 | region
        H[0x0E] = 2 if fmt is SHORT else 1
        H[0x12] = 0x10
        H[0x15:0x1A] = b'\x19\x00\x00\x00\x08'
        H[0x1A:0x22] = b'NINTENDO'
        H[0x22:0x26] = b'\x00\x22\x00\x09'
        struct.pack_into('<I', H, 0x26, (idx << 1) | (n << 5) | (total << 9) | (0x02 << 24))
        struct.pack_into('<I', H, 0x2A, 1 | (no_sub << 1) | (int(nes) << 2))   # bit0: permission to save
        body = bytearray(title[:main_len].ljust(main_len, b'\0'))
        body += bytes(sub_len * n)
        part = payload[(idx - 1) * cap: idx * cap]
        body += part + bytes(cap - len(part))
        strip = bytearray(H) + body
        assert len(strip) == I * 0x30
        dck, x, _ = header_checksums(strip)
        strip[0x13:0x15] = struct.pack('>H', dck)
        strip[0x2E] = x
        strip[0x2F] = header_checksums(strip)[2]
        strips.append(bytes(strip))
    return strips


def bin_to_raw(binstrip):
    I = len(binstrip) // 0x30
    fmt = LONG if I == LONG['I'] else SHORT
    return codewords_to_raw(fmt, bin_to_codewords(binstrip))


def fake_z80_payload(vpk_len, seed=1):
    """u16 VPK length prefix + 'vpk0' + pseudo-random body (never decompressed by the core)."""
    body = bytearray(b'vpk0')
    x = seed
    while len(body) < vpk_len:
        x = (x * 1103515245 + 12345) & 0x7FFFFFFF
        body.append((x >> 16) & 0xFF)
    return struct.pack('<H', vpk_len) + bytes(body)


# --------------------------------------------------------------------------- CLI

def load_strips(paths):
    strips = []
    for p in paths:
        with open(p, 'rb') as f:
            data = f.read()
        for st in decode_file(data):
            st['file'] = os.path.basename(p)
            strips.append(st)
    return strips


def cmd_inspect(args):
    for st in load_strips(args.files):
        ok = st['rs_ok'] and all(st['checks'].values())
        print('%s: strip %d/%d  type %02X  region %d  I=%#x  total=%d  nes=%d  rs=%s  %s'
              % (st['file'], st['idx'], st['n'], st['card_type'], st['region'], st['I'],
                 st['total'], st['nes'], 'ok' if st['rs_ok'] else 'BAD',
                 'checks ok' if ok else 'CHECKS %s' % st['checks']))
        if st['idx'] == 1:
            print('   title: %r' % st['title'].split(b'\0')[0])


def cmd_record(args):
    rec, info = build_record(load_strips(args.files))
    with open(args.o, 'wb') as f:
        f.write(rec)
    print('record %d bytes, dispatch %02X, title %r, crc %08X'
          % (len(rec), info['dispatch'], info['title'], struct.unpack_from('<I', rec)[0]))


def cmd_sav(args):
    rec, info = build_record(load_strips(args.files))
    if args.template:
        with open(args.template, 'rb') as f:
            sav = bytearray(f.read())
        if len(sav) != 0x20000:
            sys.exit('template must be a 128 KiB e-Reader save')
    else:
        sav = bytearray(b'\xFF' * 0x20000)
        print('warning: no --template given; bank 0 (scanner calibration) will be blank', file=sys.stderr)
    sav[0x10000:0x10000 + BANK1_LIMIT] = b'\xFF' * BANK1_LIMIT
    sav[0x10000:0x10000 + len(rec)] = rec
    with open(args.o, 'wb') as f:
        f.write(sav)
    print('wrote %s: %r, %d byte record' % (args.o, info['title'], len(rec)))


def selftest():
    # RS: the decoder's syndrome form must accept the encoder's codewords and the
    # known block-header parity (taken from real cards) must be reproduced.
    for t, hdr in BLOCK_HDR.items():
        assert rs_parity(hdr[:8]) == hdr[8:], 'block header parity (type %d)' % t
        assert not any(rs_syndromes(hdr)), 'block header syndromes'
    import random
    rnd = random.Random(7)
    for _ in range(50):
        d = bytes(rnd.randrange(256) for _ in range(48))
        cw = d + rs_parity(d)
        assert not any(rs_syndromes(cw))
        bad = bytearray(cw)
        bad[rnd.randrange(64)] ^= 1 << rnd.randrange(8)
        assert any(rs_syndromes(bad))
    # CRC forms agree
    d = bytes(rnd.randrange(256) for _ in range(777))
    assert crc_ereader(d) == crc_ereader_bitwise(d)
    # full round trips, long and short, single and multi strip, any strip order
    for long, vlen, title in ((True, 300, b'ONE STRIP'), (True, 5000, b'MULTI'), (False, 2500, b'SHORT SET')):
        payload = fake_z80_payload(vlen)
        bins = make_card(payload, title=title, long=long)
        raws = [bin_to_raw(b) for b in bins]
        for b, r in zip(bins, raws):
            assert codewords_to_bin(raw_to_codewords(r)[1]) == b
        sts = decode_file(b''.join(reversed(raws)))
        for st in sts:
            assert st['rs_ok'] and all(st['checks'].values()), st['checks']
        rec, info = build_record(sts)
        assert rec[0x34:] == payload and info['dispatch'] == DISPATCH_Z80
        assert check_record(rec + b'\xFF' * 16) == len(rec)
    # GBA payload detection
    gba = struct.pack('<IH', 1000, 0) + bytes(1000)
    rec, info = build_record(decode_file(b''.join(bin_to_raw(b) for b in make_card(gba))))
    assert info['dispatch'] == DISPATCH_GBA
    print('selftest ok')


def cmd_vectors(args):
    """Vectors for sim/tb_ereader_core.v: a 3-strip long card (strips stored 3,1,2 in one
    file) and the expected bank-1 record."""
    os.makedirs(args.outdir, exist_ok=True)
    payload = fake_z80_payload(5000, seed=3)
    bins = make_card(payload, title=b'SIM TEST CARD', long=True)
    raws = [bin_to_raw(b) for b in bins]
    rawfile = raws[2] + raws[0] + raws[1]
    rec, info = build_record(decode_file(rawfile))
    binfile = bins[1] + bins[2] + bins[0]                 # same card as full-header .bin strips
    assert build_record(decode_file(binfile))[0] == rec

    def hexlines(data):
        return '\n'.join('%02X' % b for b in data) + '\n'

    with open(os.path.join(args.outdir, 'card.raw'), 'wb') as f:
        f.write(rawfile)
    with open(os.path.join(args.outdir, 'card_raw.hex'), 'w') as f:
        f.write(hexlines(rawfile))
    with open(os.path.join(args.outdir, 'card.bin'), 'wb') as f:
        f.write(binfile)
    with open(os.path.join(args.outdir, 'card_bin.hex'), 'w') as f:
        f.write(hexlines(binfile))
    with open(os.path.join(args.outdir, 'expected_record.hex'), 'w') as f:
        f.write(hexlines(rec))
    with open(os.path.join(args.outdir, 'vectors.vh'), 'w') as f:
        f.write('// generated by tools/ereader_card.py vectors\n')
        f.write('localparam integer CARD_RAW_SIZE = %d;\n' % len(rawfile))
        f.write('localparam integer CARD_BIN_SIZE = %d;\n' % len(binfile))
        f.write('localparam integer EXPECTED_RECORD_SIZE = %d;\n' % len(rec))
        f.write("localparam [31:0] EXPECTED_CRC = 32'h%08X;\n" % struct.unpack_from('<I', rec)[0])
    print('vectors: %d strips, raw %d bytes, record %d bytes, crc %08X'
          % (len(raws), len(rawfile), len(rec), struct.unpack_from('<I', rec)[0]))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest='cmd', required=True)
    p = sub.add_parser('inspect'); p.add_argument('files', nargs='+')
    p = sub.add_parser('record'); p.add_argument('files', nargs='+'); p.add_argument('-o', required=True)
    p = sub.add_parser('sav'); p.add_argument('files', nargs='+'); p.add_argument('-o', required=True)
    p.add_argument('--template')
    sub.add_parser('selftest')
    p = sub.add_parser('vectors'); p.add_argument('outdir')
    args = ap.parse_args()
    try:
        {'inspect': cmd_inspect, 'record': cmd_record, 'sav': cmd_sav,
         'selftest': lambda a: selftest(), 'vectors': cmd_vectors}[args.cmd](args)
    except ValueError as e:
        sys.exit('error: %s' % e)


if __name__ == '__main__':
    main()
