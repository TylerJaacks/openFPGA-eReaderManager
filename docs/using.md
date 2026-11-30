# Using the e-Reader Injector

The core writes an e-Reader application (a dotcode card's program) into the save flash
of a real Nintendo e-Reader inserted in the Pocket's cartridge slot. Afterwards you start
the application from the e-Reader's saved-data option, with no card scanning.

> The core has written a working application to a real USA e-Reader, but hardware testing
> is still limited ([results so far](hardware-testing.md#results-so-far)). Before using it
> on an e-Reader you care about, follow [hardware-testing.md](hardware-testing.md).

## Requirements

- An Analogue Pocket with current firmware. The core needs openFPGA framework 1.2 or
  later, which lets a core power the cartridge slot.
- A Nintendo e-Reader: USA (`PSAE`, tested) or Japanese e-Reader+ (`PSAJ`, not yet
  tested). The original Japanese e-Reader (`PEAJ`) isn't supported.
- Card data: `.raw` or `.bin` dotcode strips, or a 128 KiB e-Reader `.sav`. Use cards from
  your e-Reader's region: a Japanese application on a USA e-Reader starts, but its text
  is garbled.

## Install

1. Get a build: the `eReaderInjector-*` artifact of a GitHub Actions run, a GitHub
   release, or your own build ([building.md](building.md)). Each contains
   `eReaderManager.eReaderInjector_<version>_<date>.zip`.
2. Unzip it onto the SD card root, merging folders:
   ```
   Cores/eReaderManager.eReaderInjector/   bitstream, JSON definitions, icon
   Platforms/ereader.json                  platform entry ("Tools" category)
   Platforms/_images/ereader.bin           platform image
   Assets/ereader/common/                  put card files here
   ```
3. Copy your `.raw`, `.bin` or `.sav` files into `/Assets/ereader/common/`.

## Writing an application

1. **Insert the e-Reader with the Pocket powered off**, power on, and launch
   *e-Reader Injector* from openFPGA. Don't swap cartridges while the core is running.
2. The **CARTRIDGE** section should read `e-Reader ready`. While it starts, the core
   reads the whole flash into a backup (see [The backup](#the-backup)).
3. Open the Pocket menu and load card data into one of the core's two slots:
   - **Dotcode**: `.raw` strips (`0xB60` bytes per long strip, `0x750` per short strip)
     or full-header `.bin` strips (`0x840` / `0x540`).
     - A file can hold several strips back to back.
     - Strips of one card can be loaded one file at a time, in any order. The `Strips`
       row fills in as they arrive.
     - A strip that fails the Reed-Solomon check is rejected and named on the `Error`
       row. Load that strip again from a better scan.
   - **Save File**: a 128 KiB e-Reader `.sav`, for example from mGBA,
     `tools/ereader_card.py sav`, or a backup made by this core. Only its saved
     application (bank 1) is used, and only if its checksum is valid.
4. When the **CARD DATA** state reads `Ready: press A to write`, press **A**, release it,
   then **hold A for 2 seconds**. **B** cancels, and so does loading another file.
5. Wait for `Done! Open it via e-Reader saved data` before quitting or powering off.
6. Put the e-Reader in a Game Boy Advance (or run it on the Pocket), and start the
   application from the e-Reader's saved-data option. It's listed under its card's
   title, or as `Untitled` if the card has none (common on Japanese cards).

| Button | Action |
|---|---|
| A, then hold A 2 s | Write the loaded application to the e-Reader |
| B | Cancel the write prompt |
| Y | Rescan the cartridge |
| SELECT | Clear the loaded card data |

## Messages

| Message | Meaning |
|---|---|
| `Slot not powered (FW 1.2+?)` | The Pocket never reported cartridge power. Update the Pocket's firmware. |
| `Game Boy cart: not supported` | A Game Boy cartridge was detected and left alone. |
| `Not an e-Reader` / `No GBA cartridge found` | The cartridge isn't an e-Reader. Nothing was written. |
| `Original JP e-Reader: no` | The original Japanese e-Reader isn't supported. Nothing was written. |
| `Unknown flash chip, no write` | The flash ID wasn't Macronix `C2 09` or Sanyo `62 13`. The core reads nothing more and writes nothing. |
| `Load the remaining strips` | Some strips of the card are still missing. |
| `Strip rejected (see Error)` | A strip failed its checks; the `Error` row says which. |
| `No valid application in .sav` | The `.sav`'s bank 1 has no application, or its checksum is wrong. |
| `FAILED: ...` | An erase or program step timed out, or the read-back didn't match. Bank 0 is untouched. Try again, or restore from the backup. |
| `Needs an e-Reader + complete card data` | A was pressed before both a working e-Reader and a complete card were present. |

## The backup

Each time the core finds a supported e-Reader, it copies all 128 KiB of its flash into the
**Flash Backup** slot. The Pocket saves that to
`/Saves/ereader/common/ereader_backup.sav` when you quit the core.

- The next session with an e-Reader overwrites it. Copy it off the SD card if you want
  to keep several.
- The scanner-register window (`0xFF80–0xFFFF` of each bank) isn't flash and is never
  read, so it is stored as `0xFF`.
- To put back the application that was saved before, load the backup through the
  **Save File** slot and write it. Only bank 1 is ever written, so the scanner
  calibration in bank 0 never needs restoring.

## What gets written

The e-Reader's flash has two 64 KiB banks:

- **Bank 0** holds the scanner calibration, unique to each unit. The core never erases
  or programs it.
- **Bank 1** holds the saved application. The core erases and programs only the 4 KiB
  sectors the new application needs, reads every byte back to check it, then selects
  bank 0 again.

[design.md](design.md) has the details.

## Card tools on a computer

`tools/ereader_card.py` (Python 3, no dependencies) works with the same files:

| Command | Does |
|---|---|
| `python3 tools/ereader_card.py inspect card.raw` | Lists strips, header fields, RS and checksum status |
| `python3 tools/ereader_card.py record card.raw -o rec.bin` | Builds the bank-1 record the core would write |
| `python3 tools/ereader_card.py sav card.raw -o out.sav --template ereader_backup.sav` | Builds a full `.sav` that keeps bank 0 from your backup. Try it in mGBA first, or load it through the **Save File** slot. |
