# openFPGA e-Reader Manager

An [Analogue Pocket](https://www.analogue.co/pocket) openFPGA core that writes Nintendo
e-Reader dotcode applications into the save flash of a **real e-Reader inserted in the
Pocket's cartridge slot**. Afterwards, start the application from the e-Reader's
saved-data option, with no card scanning.

The FPGA does all of the work. It reads the e-Reader over the GBA cartridge bus, decodes
raw dotcode strips itself (de-interleave, Reed-Solomon check, header checksums), builds
the e-Reader's save record, and programs it into flash.

[![Build](https://github.com/TylerJaacks/openFPGA-eReaderManager/actions/workflows/build.yml/badge.svg)](https://github.com/TylerJaacks/openFPGA-eReaderManager/actions/workflows/build.yml)

> **Status: early, first hardware write works.** The core builds, passes simulation, and
> has written a working application to a real USA e-Reader
> ([results](docs/hardware-testing.md#results-so-far)). Hardware testing is still limited,
> so follow [docs/hardware-testing.md](docs/hardware-testing.md) before you point it at an
> e-Reader you care about.

## Features

- Loads `.raw` or `.bin` dotcode strips (all in one file, or one file per strip in any
  order) or an e-Reader `.sav`.
- **Never touches the scanner calibration.** Only bank 1, the saved application, is
  written; bank 0 is never erased or programmed.
- Keeps a full 128 KiB backup of the e-Reader's flash on the SD card.
- Verifies every byte it writes. Unsupported cartridges are detected and left alone:
  Game Boy carts, other GBA games, the original Japanese e-Reader, unknown flash chips.
- Supports the USA e-Reader (`PSAE`, tested) and the Japanese e-Reader+ (`PSAJ`, not yet
  tested).

## Quick start

1. **Get a build:**
   - download the `eReaderInjector-*` artifact from the latest
     [Build workflow run](https://github.com/TylerJaacks/openFPGA-eReaderManager/actions/workflows/build.yml),
     or a [release](https://github.com/TylerJaacks/openFPGA-eReaderManager/releases);
   - or build it yourself with `make docker-build`.
2. Unzip the `eReaderManager.eReaderInjector_*.zip` onto the Pocket's SD card root.
3. Put card files (`.raw`, `.bin`, `.sav`) in `/Assets/ereader/common/`.
4. With the Pocket off, insert the e-Reader. Launch *e-Reader Injector*, load a card
   from the menu, then press A and hold A for 2 seconds.

## Documentation

| Document | Covers |
|---|---|
| [docs/using.md](docs/using.md) | Installing, loading cards, writing, controls, messages, the backup |
| [docs/hardware-testing.md](docs/hardware-testing.md) | Testing a build safely on a real Pocket and e-Reader |
| [docs/building.md](docs/building.md) | GitHub Actions, Docker (including Apple silicon), local Quartus, releases |
| [docs/simulation.md](docs/simulation.md) | Testbenches, what they check, verification status |
| [docs/design.md](docs/design.md) | e-Reader flash and save format, dotcode decoding, RTL structure, APF integration |

## Development

```bash
make help            # list the tasks
make test            # Python self-test + simulations (needs Icarus Verilog)
make docker-build    # compile + package in Docker -> build/*.zip
```

## Repository layout

```
src/fpga/               Quartus project: Analogue's core template + the core
  core/core_top.v       top level: cartridge pins, bridge, video
  core/ereader/         the e-Reader Injector RTL
dist/                   SD-card tree: core definition JSON, icon, platform entry
sim/                    Icarus Verilog testbenches, cartridge model, test vectors
tools/                  Python: card decoder/reference model, generators, packaging
scripts/                build_bitstream.sh (Quartus), docker_build.sh
docker/                 builder image; optional self-built Quartus image
.github/workflows/      CI: simulation, bitstream, release
docs/                   documentation
```

## Credits and legal

The FPGA project is based on Analogue's openFPGA core template. Files from it (notably
`src/fpga/apf/`) carry Analogue's license terms. The design draws on GBATEK, nedclib,
mGBA, Lesserkuma's e-Reader toolkit, The-Revvy e-Reader-manager, FlashGBX, sanni's
cartreader and PocketFlash ([design.md](docs/design.md#sources) has details).

This project is not affiliated with or endorsed by Nintendo or Analogue. Use only card
data you have the right to use.
