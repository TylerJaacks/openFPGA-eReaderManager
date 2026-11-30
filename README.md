# e-Reader Injector — an Analogue Pocket openFPGA core

Writes Nintendo e-Reader dotcode applications into the save flash of a **real
e-Reader inserted in the Pocket's cartridge slot**. Afterwards, put the e-Reader in a
GBA (or play it on the Pocket) and start the application from the e-Reader's saved-data
option, with no card scanning.

The FPGA does all the work. It reads the e-Reader over the GBA cartridge bus and
decodes raw dotcode strips itself (de-interleave, Reed-Solomon check, header
checksums). It then builds the e-Reader's save record and programs it into flash.

> **Status: simulated, not yet built or run on hardware.** The RTL passes its testbenches in
> Icarus Verilog, but it has not been compiled in Quartus or tried on a Pocket and a real
> e-Reader. Read [Verification status](#verification-status) before you point this at an
> e-Reader you care about.

---

## How it works

The e-Reader has a 128 KiB flash chip in two 64 KiB banks:

| Region | Contents | What the core does |
|---|---|---|
| Bank 0 `0xD000–0xEFFF` | Scanner calibration (unique to each unit), two copies | Backs it up. **Never erases or writes it.** |
| Bank 0, other | Spill-over for very large apps | Backs it up only |
| Bank 1 `0x0000–0xEFFF` | The saved application record | Erases and programs only the sectors the new record needs |
| Each bank `0xFF80–0xFFFF` | The e-Reader's scanner registers, *not flash* | Never reads or writes them (they back up as `0xFF`) |

The saved record has this layout (all fields little-endian):

```
0x00  CRC-32 (poly 0xEDB88320 reflected, init 0xAA478422, no final xor) over 0x04..end
0x04  title (NUL-terminated, 0x24 bytes)
0x28  dispatch (0x04 Z80 / 0x06 GBA / 0x0C NES) | card header byte << 8 | region << 16
0x2C  program size        0x30  extra size (0)
0x34  the card's encoded stream, still VPK-compressed
```

### On the Pocket

1. **Detection.** When the core starts, it waits for the Pocket to report cart power
   (APF command `0x00B1`). It then runs a probe bus cycle that is safe for both cart
   types; a Game Boy cartridge is refused before any GBA bus cycle could fight it.
2. **Model check.** It reads the GBA ROM header and accepts only the models whose save
   layout is documented: `CARDE READER` / `PSAE` (USA) and `CARDEREADER+` / `PSAJ`
   (Japan e-Reader+).
3. **Flash check.** It reads the flash chip ID and accepts Macronix `C2 09` or
   Sanyo `62 13`.
4. **Backup.** It copies all 128 KiB into the **Flash Backup** slot. The Pocket writes it
   to `/Saves/ereader/common/ereader_backup.sav` when you quit the core.
5. **Card data.** You load card data from the core menu (details below).
6. **Write.** Hold **A** for 2 seconds. The core selects bank 1, then erases and programs
   each 4 KiB sector. It skips bytes that are already `0xFF`, verifies every byte, and
   reselects bank 0.

---

## Install

1. Build the bitstream ([Building](#building)) and run `python3 tools/package.py`.
2. Unzip `build/eReaderManager.eReaderInjector_*.zip` onto the SD card root, merging
   folders. You get:
   ```
   Cores/eReaderManager.eReaderInjector/   bitstream, JSON definitions, icon
   Platforms/ereader.json, Platforms/_images/ereader.bin
   Assets/ereader/common/                  put card files here
   ```
3. Copy your dotcode files (`.raw` / `.bin`) or e-Reader `.sav` files into
   `/Assets/ereader/common/`.

## Use

1. **Insert the e-Reader with the Pocket powered off**, then launch *e-Reader Injector*
   from openFPGA. The cartridge section should say `e-Reader ready`. Don't swap
   cartridges while the core is running.
2. Open the Pocket menu and load card data:
   - **Dotcode**: `.raw` (`0xB60` long / `0x750` short per strip) or full-header `.bin`
     (`0x840` / `0x540` per strip).
     - A file can contain several concatenated strips.
     - Multi-strip cards can be loaded one file at a time, in any order. The `Strips`
       row fills in as they arrive.
     - Strips that fail the Reed-Solomon check are rejected and shown on the `Error` row.
   - **Save File**: a 128 KiB e-Reader `.sav`, for example from mGBA, from
     `tools/ereader_card.py sav`, or your own backup. Only its bank-1 record is used,
     and only if its CRC is valid.
3. When the card state reads `Ready: press A to write`, press **A**, release it, then
   **hold A for 2 seconds**. **B** cancels, and so does loading another file from the
   menu.
4. Wait for `Done!` before quitting or powering off.

| Button | Action |
|---|---|
| A (hold 2 s) | Write the loaded application to the e-Reader |
| B | Cancel the write prompt |
| Y | Rescan the cartridge |
| SELECT | Clear the loaded card data |

### Messages

| Message | Meaning |
|---|---|
| `Slot not powered (FW 1.2+?)` | The Pocket never reported cart power. Requires openFPGA framework 1.2 or later. |
| `Game Boy cart: not supported` / `Not an e-Reader` / `Original JP e-Reader: no` | Refused. Nothing was written. |
| `Unknown flash chip, no write` | The ID wasn't Macronix `C209` or Sanyo `6213`. The core reads nothing more and writes nothing. |
| `Load the remaining strips` | Some strips of the card set are still missing |
| `FAILED: ...` | Erase or program timed out, or verify mismatched. Bank 0 is still untouched. Retry, or restore from the backup `.sav`. |

---

## Building

Quartus Prime **Lite 18.1 or newer** (Linux or Windows; Quartus does not run on macOS). The
target is the Pocket's Cyclone V `5CEBA4F23C8`.

1. Open `src/fpga/ap_core.qpf` and run **Compile Design**.
   - The project is the official Analogue core template, with the e-Reader sources added
     under `src/fpga/core/ereader/`.
2. Run `python3 tools/package.py` to bit-reverse the `.rbf` into `bitstream.rbf_r` and zip
   the SD-card tree.

On a Mac, you can run Quartus inside an x86 Linux container or VM; community openFPGA
cores commonly use a containerised Quartus 21.1.

Generated sources (re-run these after editing their inputs):

| Command | Regenerates |
|---|---|
| `python3 tools/gen_font_rom.py` | `font_rom.v` (5×7 font) |
| `python3 tools/gen_ui_strings.py` | `ui_strings.v` and the string IDs in `ereader_ui.v` |
| `python3 tools/make_assets.py` | platform image and icon |

## Simulation

`sim/` holds the testbenches. They need Icarus Verilog 11 or newer
(`brew install icarus-verilog` on a Mac).

```bash
cd sim && make all
```

| Command | Runs | Time |
|---|---|---|
| `make` | Controller testbench (below) | ~4 min |
| `make video` | Renders every glyph through `text_display.v` and compares the frame with the font table pixel by pixel (`frame_glyphs.png`) | seconds |
| `make screens` | Controller testbench, printing each checked screen as text, then renders three real UI screens to `screen_ready.png`, `screen_hold.png`, `screen_done.png` | ~4 min |
| `make real` | Controller main flow with the core's real bus and flash timing and realistic chip busy times | ~7 min |
| `make all` | `make`, `make video` and `make screens` | ~8 min |

`tb_ereader_core.v` plays the Pocket (APF target reads, slot notifications, backup
read-back, keys). `gba_cart_model.v` plays the cartridge: an e-Reader ROM header, and
128 KiB flash with ID mode, banking and busy polling. The model can switch at run time
to a Game Boy cart, another GBA game, other flash IDs, or a faulty chip. The controller
testbench checks:

- **Bus safety throughout:**
  - no drive fight on AD or D[7:0];
  - `/WR` only in save space;
  - no command while the flash is busy;
  - nothing driven while the bus isn't owned.
- **Backup:** equals the flash, with the scanner registers as `0xFF`. The data table is
  set to 128 KiB.
- **Card decode:** `.raw` strips (out of order, in one file or one strip per file) and
  `.bin` strips decode to exactly the record `tools/ereader_card.py` builds.
- **Write:** changes only bank 1's record sectors, verifies, and reselects bank 0.
- **Write prompt:**
  - it needs a 2-second hold of A;
  - B cancels it;
  - loading a new file cancels it, so the old card is never written.
- **Import and rejection:**
  - `.sav` import works;
  - a `.sav` with a bad CRC is refused;
  - a corrupted strip fails the Reed-Solomon check;
  - a garbage file is rejected.
- **Write failures:** program timeout, erase timeout and verify mismatch each end with
  bank 0 untouched. Bank 0 is reselected wherever the chip still responds, and a later
  write succeeds.
- **Refusals:**
  - Game Boy cart: no GBA chip select, no `/WR`, no drive fight;
  - other GBA game and original Japanese e-Reader: no save-space access;
  - unknown flash: nothing but the ID sequence;
  - unpowered slot: nothing at all.
- **Screen:** the right message at each step, with no stale results.

The testbench itself was checked by planting 14 bugs in the RTL, one at a time, and
confirming that each makes it fail.

## Tools

`tools/ereader_card.py` is the executable specification the RTL mirrors.

| Command | Does |
|---|---|
| `inspect card.raw` | Strips, header fields, RS and checksum status |
| `record card.raw -o rec.bin` | Builds the bank-1 record |
| `sav card.raw -o out.sav --template ereader_backup.sav` | Builds a full `.sav`, keeping bank 0 from your backup (calibration preserved). Useful in mGBA, or with the **Save File** slot. |
| `selftest` | RS / CRC / round-trip checks |
| `vectors sim/vectors` | Regenerates the testbench vectors |

---

## Verification status

**Done**

- **Python model and self-test pass.** The RS syndrome convention reproduces the
  block-header parity bytes taken from real cards. Encode/decode round trips pass for
  long and short strips, out-of-order strips, and both CRC forms.
- **All simulations pass** in Icarus Verilog 13 (see [Simulation](#simulation)):
  - the controller testbench with fast timing;
  - its main flow with the core's real timing;
  - a pixel-exact video frame check.
- **The testbench catches planted bugs.** All 14 were caught, including:
  - writing bank 0;
  - reading the scanner registers;
  - a bus drive fight;
  - a skipped Game Boy check;
  - accepting any flash chip;
  - a skipped verify;
  - a short A hold;
  - no bank-0 reselect after a failure;
  - a write prompt that ignores a newly loaded file;
  - a wrong CRC.
- **`core_top.v` elaborates** in Icarus with the Altera PLL and data-table IP stubbed. Port
  widths and connections are checked, but the template's use-before-declare style needs
  declarations hoisted first.

The first simulation found no bugs in the decode, record or write logic. It did find
three UI and usability problems, now fixed:
- a full progress bar left over from the backup;
- a stale `Done!` after rescanning a different cartridge;
- a write prompt that would still write the previous card after a new file was loaded
  from the menu.

**Not done**

- **Synthesis and timing.** Never compiled in Quartus, so resource use (the RAMs should
  map to M10K blocks) and timing closure at 74.25 MHz are unknown.
- **Hardware.** Never run on a Pocket or a real e-Reader. The simulations test the core
  against a model written from the same documentation as the core, so they cannot
  catch a misreading shared by both.

**Assumptions to confirm on hardware**

- The Pocket powers the slot and sends `0x00B1` bit 16 with `"cartridge_adapter": 0`.
  PocketFlash relies on the same behaviour.
- The bus timing works with real carts: about 430 ns strobes, slower than the BIOS's own
  8-waitstate accesses.
- The Sanyo flash part behaves like the Macronix command set the model implements.
- The e-Reader BIOS accepts the record as built. The layout matches a hardware-tested
  injector (The-Revvy e-Reader-manager) and Lesserkuma's toolkit.
- The dispatch bytes for GBA (`0x06`) and NES (`0x0C`) apps. These come from a single
  source; Z80 (`0x04`) is corroborated.

**Limitations**

- Japanese cards with 1-byte titles are stored with the raw title bytes. They are not
  converted to Shift-JIS, so the title may display wrongly.
- No support for the original Japanese e-Reader (`PEAJ`, 64 KiB flash), the reduced-header
  `.bin` format, or dotcode error *correction* (corrupted strips are rejected, not repaired).
- One backup file. It is overwritten each session in which an e-Reader is detected, so
  copy it off if you want to keep several.

## Sources

- GBATEK, e-Reader chapters and Backup Flash ROM
- nedclib `binraw.cpp` (raw ↔ bin layout and header checksums)
- mGBA `ereader.c` (Reed-Solomon)
- Lesserkuma e-Reader Web Toolkit (save record)
- The-Revvy e-Reader-manager (hardware-tested injector)
- FlashGBX and sanni cartreader (PGA register window, calibration handling)
- Analogue openFPGA docs and core template
- PocketFlash and openfpga-carttools (Pocket cart-slot practice)
