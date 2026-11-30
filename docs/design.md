# Design

How the core works: the e-Reader's flash and save format, how dotcode strips are decoded,
and how the RTL is organised. `tools/ereader_card.py` is the executable specification:
the RTL mirrors it, and the testbench compares the two byte for byte.

## Overview

```
 SD card ──APF──► bridge ──► ereader_core (controller, clk_74a) ──► gba_flash_ctrl ──► gba_cart_bus ──► cartridge pins
                               │    │                                (flash commands)     (bus cycles)
                               │    ├─► ereader_strip_decoder (strips → record image)
                               │    └─► ereader_record (build / check the record, CRC)
                               └─► ereader_ui ──► text_display ──► video (320×240 text screen)
```

Everything runs on the Pocket's 74.25 MHz `clk_74a`, except the video side of
`text_display`. The core decodes dotcode strips itself; no computer-side converter is
needed.

## The e-Reader's flash

The e-Reader has a 128 KiB flash chip in two 64 KiB banks:

| Region | Contents | What the core does |
|---|---|---|
| Bank 0 `0xD000–0xEFFF` | Scanner calibration (unique to each unit), two copies | Backs it up. **Never erases or writes it.** |
| Bank 0, other | Spill-over for very large applications | Backs it up only |
| Bank 1 `0x0000–0xEFFF` | The saved application record | Erases and programs only the 4 KiB sectors the new record needs |
| Each bank `0xFF80–0xFFFF` | Scanner registers, not flash | Never reads or writes them (backed up as `0xFF`) |

Supported flash parts: Macronix `C2 09` and Sanyo `62 13` (128 KiB, two banks). The
command set is the standard GBA 128K flash one:

- unlock: `AA` to `5555`, then `55` to `2AAA`;
- ID mode: `90` (exit with the unlock plus `F0`);
- bank select: `B0`, then the bank number to `0000`;
- sector erase: `80`, unlock again, `30` to the sector;
- byte program: `A0`, then the data.

Completion is detected by reading the target until it returns the expected value twice
in a row. On a timeout the core sends `F0` and reports the failure.

## The saved-application record

Bank 1 offset 0 holds one record, all fields little-endian:

```
0x00  CRC-32 (poly 0xEDB88320 reflected, init 0xAA478422, no final xor) over 0x04..end
0x04  title (NUL-terminated, 0x24 bytes)
0x28  dispatch (0x04 Z80 / 0x06 GBA / 0x0C NES) | card header byte 0x0D << 8 | region << 16
0x2C  program size        0x30  extra size (0)
0x34  the card's encoded stream, still VPK-compressed
```

An empty title becomes `Untitled`. A `.sav` import is accepted only if its bank-1 record
has a title, a size of at most `0xEFCC`, and a matching CRC.

## Dotcode strips

A card carries one to twelve strips. The core accepts two file formats:

| Format | Long strip | Short strip | Layout |
|---|---|---|---|
| `.raw` | `0xB60` bytes (28 blocks of `0x68`) | `0x750` | Each block: 2 header bytes + `0x66` stream bytes |
| full-header `.bin` | `0x840` | `0x540` | De-interleaved data, 48 bytes per codeword |

Decoding one strip (`ereader_strip_decoder.v`):

1. **De-interleave** (`.raw` only). Block-header byte 1 is the strip type (3 long,
   2 short); raw offset `0x139` holds the interleave count *I* (`0x2C` long, `0x1C`
   short). Stream byte *s* goes to codeword `s mod I`, position `s div I`: 64 bytes per
   codeword, 48 data and 16 Reed-Solomon.
2. **Reed-Solomon check** (`.raw` only). GF(2⁸) with polynomial `0x187`; the syndromes
   use roots α^(0x78+j), j = 0..15. Bytes are coefficients of x⁶³..x⁰, with the 16 parity
   bytes inverted. Any non-zero syndrome rejects the strip: errors are detected, not
   corrected.
3. **Header.** The first 48 data bytes:
   - signature `NINTENDO` at `0x1A`;
   - size info (LE32 at `0x26`): strip index, strip count, total size;
   - flags at `0x2A`: no subtitles, NES;
   - card type at `0x0C`: only applications (low nibble 2, 3, 4, 5 or E) are accepted.

   Three header checksums are verified. A mismatch is fatal for `.bin` input but only a
   warning for `.raw`, where Reed-Solomon has already verified the bytes.
4. **Payload.** After the title and subtitles, each strip carries one chunk of the
   program. Chunk *k* of strip *i* goes to record offset `0x34 + (i−1)·chunk + k`.
   Strip 1 also supplies the title.

Strips of one card can arrive in any order and from several files. A set is identified
by strip count, total size, strip length, card type and region byte; a strip that doesn't
match starts a new set. When every strip has arrived, `ereader_record.v` writes the
header fields and CRC.

Error codes on the `Error` row: 1 block header, 2 Reed-Solomon, 3 no signature, 4 header
checksum, 5 strip index/count, 6 not an application, 7 size fields.

## Controller sequence

`ereader_core.v` is one state machine:

1. **Power.** Waits 250 ms, then for the Pocket to report cartridge power (APF host
   command `0x00B1`, bit 16).
2. **Game Boy check.** A probe read of `0x0104–0x010B` with no chip select and the data
   pins as inputs, which is safe for both cartridge types. If the Nintendo logo bytes
   come back, it's a Game Boy cartridge: the core releases the bus and stops.
3. **Model check.** Reads GBA ROM header `0xA0–0xBF`. Byte `0xB2` must be `0x96`, and
   title/code must be `CARDE READER`/`PSAE` or `CARDEREADER+`/`PSAJ`. `PEAJ` is
   refused.
4. **Flash ID.** Macronix `C2 09` or Sanyo `62 13`; anything else stops the core before
   any other flash access.
5. **Backup.** Reads both banks (skipping the scanner registers) into the backup RAM and
   sets the backup slot's size to 128 KiB in the APF data table. It also reads the
   current application's title.
6. **Idle.** Handles slot loads, SELECT (clear), Y (rescan) and A.
7. **Load.** Requests each strip from APF into the strip buffer and decodes it, or
   requests bank 1 of a `.sav` straight into the record image.
8. **Confirm.** A, release, then hold A for `HOLD_CYCLES` (2 s). B, or a new file load,
   cancels.
9. **Write.** Selects bank 1, erases each needed 4 KiB sector, programs every byte that
   isn't `0xFF`, verifies every byte, and selects bank 0 again, including after a
   failure where the chip still responds.

## Pocket (APF) integration

**Data slots** (`dist/Cores/.../data.json`):

| Slot | ID | Type | Bridge address | Use |
|---|---|---|---|---|
| Dotcode | 1 | deferload, `.raw`/`.bin`, ≤ `0x2D800` | `0x1000_0000` | Read strip by strip with APF target reads |
| Save File | 2 | deferload, `.sav`, ≤ 128 KiB | `0x2000_0000` | Bank 1 read straight into the record image |
| Flash Backup | 3 | nonvolatile, `ereader_backup.sav`, 128 KiB | `0x4000_0000` | Loaded at boot, saved by APF on quit |

**Bridge memory map** (in `ereader_core.v`):

| Address | Memory | Size |
|---|---|---|
| `0x1000_0000` | Strip buffer | 4 KiB (1024 × 32) |
| `0x2000_0000` | Record image | 60 KiB (61440 × 8, via a byte serializer) |
| `0x4000_0000` | Flash backup | 128 KiB (32768 × 32, true dual-port) |

**Cartridge pins** (`core_top.v`):
- AD[15:0] is `cart_tran_bank2`/`bank3`.
- A[23:16]/D[7:0] is `cart_tran_bank1`.
- `/CS`, `/RD`, `/WR` and PHI are `cart_tran_bank0`.
- `/CS2` is `cart_tran_pin30`, with `cart_pin30_pwroff_reset` released while the core
  owns the bus.

`core.json` sets `"cartridge_adapter": 0` so the Pocket powers the slot. When the core
doesn't own the bus, all pins return to the template's safe idle state.

**Keys:** A write, B cancel, Y rescan, SELECT clear (`input.json`).

## Bus timing

`gba_cart_bus.v` runs one cycle at a time:
- **Setup** (10 clocks): address out.
- **Latch** (8): `/CS` or `/CS2` falls.
- **Strobe** (32, about 430 ns): `/RD` or `/WR` low.
- **Hold** (8).

That's slower than the GBA BIOS's own 8-waitstate accesses. For ROM reads, the FPGA
releases AD on the same edge that `/RD` falls, so the cartridge can drive it.

## Source files

| File | Role |
|---|---|
| `src/fpga/core/core_top.v` | Template top level: cart pins, bridge mux, keys, video, audio, PLL |
| `src/fpga/core/core_bridge_cmd.v` | Template APF command handler, plus the `0x00B1` cart-power notification |
| `src/fpga/core/ereader/ereader_core.v` | Controller state machine, memories, bridge map |
| `src/fpga/core/ereader/gba_cart_bus.v` | Pin-level GBA bus cycles |
| `src/fpga/core/ereader/gba_flash_ctrl.v` | Flash command sequences, polling, timeouts |
| `src/fpga/core/ereader/ereader_strip_decoder.v` | De-interleave, Reed-Solomon, header checks, payload assembly |
| `src/fpga/core/ereader/ereader_record.v` | Builds or validates the bank-1 record (CRC) |
| `src/fpga/core/ereader/ereader_ui.v` | Composes the 40×30 text screen from status |
| `src/fpga/core/ereader/text_display.v` | Text-mode video (320×240, 8×8 font) |
| `src/fpga/core/ereader/ui_strings.v`, `font_rom.v` | Generated by `tools/gen_ui_strings.py` and `tools/gen_font_rom.py` |
| `src/fpga/apf/`, `ap_core.qpf/.qsf` | Analogue's core template (framework, constraints, project) |

## Hardware status

Confirmed by the first write to a USA e-Reader (2026-11-30, a single-strip Japanese Z80
application; see [hardware-testing.md](hardware-testing.md#results-so-far)):
- The Pocket powers the slot and sends `0x00B1` bit 16 with `"cartridge_adapter": 0`.
- The bus timing works for reads, the flash ID check, sector erase and byte program.
- The bank-1 switch works: the e-Reader found the record where the core wrote it.
- The e-Reader BIOS accepts the record as built: the CRC, the title field and the Z80
  dispatch byte (`0x04`). The layout also matches a hardware-tested injector (The-Revvy
  e-Reader-manager) and Lesserkuma's toolkit.
- A USA e-Reader starts a Japanese application from saved data, but its text is garbled.

Still to confirm:
- The scanner calibration is untouched after a write. By design bank 0 is never erased
  or programmed; scanning a card and comparing backups will confirm it.
- Both flash parts. Which one the tested e-Reader has wasn't noted, and the Sanyo part
  is assumed to follow the Macronix command set.
- The dispatch bytes for GBA (`0x06`) and NES (`0x0C`) applications, which come from a
  single source.
- Multi-strip applications on hardware, and the Japanese e-Reader+.

## Limitations

- Japanese cards with 1-byte titles are stored with the raw title bytes, not converted
  to Shift-JIS, so the title may display wrongly.
- No support for the original Japanese e-Reader (`PEAJ`, 64 KiB flash), the
  reduced-header `.bin` format, or Reed-Solomon error correction.
- One backup file, overwritten each session in which an e-Reader is detected.

## Sources

- GBATEK: e-Reader chapters and Backup Flash ROM
- nedclib `binraw.cpp`: raw ↔ bin layout and header checksums
- mGBA `ereader.c`: Reed-Solomon
- Lesserkuma's e-Reader Web Toolkit: the save record
- The-Revvy e-Reader-manager: a hardware-tested injector
- FlashGBX and sanni's cartreader: scanner-register window, calibration handling
- Analogue openFPGA documentation and core template
- PocketFlash and openfpga-carttools: Pocket cartridge-slot practice
