# Testing on a real Pocket and e-Reader

The core passes its simulations ([simulation.md](simulation.md)) and has written a working
application to a real e-Reader ([Results so far](#results-so-far)). Hardware coverage is
still thin: one e-Reader and one card. The simulations test the core against a cartridge
model written from the same documentation as the core, so they can't catch a misreading
the two share. Test in stages: confirm that reading works before letting the core write
anything.

Writing only ever touches bank 1 (the saved application). The scanner calibration in
bank 0 is never erased or programmed, and the core keeps a full backup of the flash.

## Results so far

| Date | Hardware | Card | Result |
|---|---|---|---|
| 2026-11-30 | Analogue Pocket, USA e-Reader | *Pokémon Battle Card-e+ 08-N007* (Japan): one strip, Z80 application, 1,820-byte program | **Works.** The e-Reader's *Access saved data* lists the application as `Untitled`, and it launches and draws its graphics. Its text is garbled, most likely because a USA e-Reader has no font for a Japanese application's text. |

That first write confirmed:
- the Pocket powers the slot for the core (`"cartridge_adapter": 0`, host command `0x00B1`);
- the bus timing for reads, the flash ID check, sector erase and byte program;
- the switch to bank 1: the e-Reader found the application where the core wrote it;
- the save-record format: the CRC, the title field and the Z80 dispatch byte `0x04`;
- a USA e-Reader starts a Japanese application from saved data (with garbled text).

Still to test:
- that the scanner still reads cards after a write, and that bank 0 is unchanged
  (steps 4 and 5 of [the write test](#3-write-test));
- an application from the same region as the e-Reader, to confirm the garbled text comes
  from the region mismatch;
- a multi-strip application, and GBA (`0x06`) and NES (`0x0C`) applications;
- both flash parts (which one the tested e-Reader has wasn't noted), and the Japanese
  e-Reader+ (`PSAJ`).

## 0. Get a build

Use the zip from a GitHub Actions run (the `eReaderInjector-<sha>` artifact) or from
`make docker-build` ([building.md](building.md)). Update the Pocket to its latest
firmware, then unzip onto the SD card root, merging folders.

## 1. Read-only test

Nothing can be written in this stage: the core only writes after A is held for 2 seconds.

1. With the Pocket **off**, insert the e-Reader. Power on and launch
   *e-Reader Injector* from openFPGA.
2. Check the **CARTRIDGE** section:
   ```
   State : e-Reader ready
   Model : CARDE READER PSAE          (or CARDEREADER+ PSAJ)
   Flash : C2 09 Macronix 128K        (or 62 13 Sanyo 128K)
   Backup: copy kept, saved to SD on quit
   ```
   Anything else: stop here and note the exact text.
3. Quit the core. Copy `/Saves/ereader/common/ereader_backup.sav` to your computer as
   `ereader_backup_1.sav`.
4. Check it. It should be 131072 bytes, and the calibration area shouldn't be blank:
   ```bash
   python3 -c "d=open('ereader_backup_1.sav','rb').read(); print(len(d), 'bytes,', sum(b!=0xFF for b in d[0xD000:0xF000]), 'non-FF calibration bytes')"
   ```
5. Launch the core again, quit, and save the new backup as `ereader_backup_2.sav`. Two
   reads should be identical, which shows the cartridge bus reads reliably:
   ```bash
   cmp ereader_backup_1.sav ereader_backup_2.sav && echo identical
   ```
6. Load a card through the **Dotcode** slot. The `Title`, `Strips` and `Size` rows should
   fill in and the state should read `Ready: press A to write`. Quit without pressing A.

## 2. Optional: emulator check

This checks that the e-Reader's software accepts the record the core builds, before
anything is written to the real cartridge. Build a `.sav` from your backup, then run it
in mGBA with a dump of your own e-Reader and open the saved application:

```bash
python3 tools/ereader_card.py sav card.raw -o test.sav --template ereader_backup_1.sav
```

## 3. Write test

For the first write, use a small single-strip application from the same region as your
e-Reader (US cards for a USA e-Reader). Check the file first; it should show
`rs=ok  checks ok`:

```bash
python3 tools/ereader_card.py inspect card.raw
```

1. Launch the core, load the card, press A, release it, and hold A for 2 seconds.
2. Wait for `Done! Open it via e-Reader saved data`, then quit.
3. Put the e-Reader in a GBA (or run it on the Pocket) and open the application from the
   e-Reader's saved-data option.
4. Scan any real card with the e-Reader. If it reads, the scanner and its calibration
   are unaffected.
5. Launch the core once more, quit, and copy the new backup off as
   `ereader_backup_after.sav`. Bank 0 (the first 64 KiB, which holds the calibration)
   must match the backup from before the write:
   ```bash
   cmp -n 65536 ereader_backup_1.sav ereader_backup_after.sav && echo "bank 0 unchanged"
   ```

**If something goes wrong:** the calibration is never written, so the scanner stays
safe. To put the previous application back, load `ereader_backup_1.sav` through the
**Save File** slot and write it. If the e-Reader had no saved application before, there
is nothing to restore.

## What a failure most likely means

| You see | Likely cause |
|---|---|
| `Slot not powered (FW 1.2+?)` | Pocket firmware too old, or the slot isn't powered with `"cartridge_adapter": 0` |
| `No GBA cartridge found`, or a garbled model name | Cartridge bus timing or pin mapping |
| Backups differ between runs | Bus timing too tight |
| `Unknown flash chip, no write` with an e-Reader | Flash ID read sequence, or an unlisted flash part |
| `FAILED: ...` while writing | Flash timing, or a chip command quirk |
| `Done!`, but the application won't start | Save-record format or dispatch byte |
| The application runs but its text is garbled | A card from another region, e.g. a Japanese card on a USA e-Reader. Try a card from your e-Reader's region. |

## What to report

- A photo of the screen (all sections).
- `ereader_backup_1.sav` and `ereader_backup_2.sav`, and `ereader_backup_after.sav` if you
  wrote something.
- The card file you loaded, and whether it works in mGBA.
- The build: version in the zip name, or the Actions run.
