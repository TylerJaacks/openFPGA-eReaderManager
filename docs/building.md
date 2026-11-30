# Building

A build compiles the Quartus project in `src/fpga/` into `ap_core.rbf` and packages it,
bit-reversed as `bitstream.rbf_r`, with the core definition from `dist/` into a zip for
the SD card:

```
build/
  quartus/output_files/ap_core.rbf                      Quartus output (+ reports)
  sdcard/                                               SD-card tree, ready to copy
  eReaderManager.eReaderInjector_<version>_<date>.zip   the same tree, zipped
```

There are three ways to build: **GitHub Actions** (no setup), **Docker** on your own
machine, or a **local Quartus install**. All three use the same scripts.

## GitHub Actions

`.github/workflows/build.yml` runs on every push to `main`, on pull requests, on `v*`
tags, and by hand (*Actions → Build → Run workflow*). Its jobs:

| Job | Does | Artifacts |
|---|---|---|
| **Model and simulation** | `make selftest`, `make check-generated`, `make sim` (and `make sim-real` on tags or when asked) | `simulation-screens` (rendered UI screens) |
| **Bitstream and SD-card zip** | Builds the Docker builder image, compiles, packages | `eReaderInjector-<sha>` (the zip), `quartus-reports-<sha>` |
| **GitHub release** | Tags `v*` only: publishes a release with the zip | |

To get a build onto the Pocket: open the workflow run, download the
`eReaderInjector-<sha>` artifact, and unzip the zip inside it onto the SD card.

**Releases.** Push a tag such as `v0.2.0`. The zip's `core.json` is stamped with
version `0.2.0` and the build date. The copy in `dist/` isn't changed, so also bump
`version` in `dist/Cores/eReaderManager.eReaderInjector/core.json` to keep them in step.

**Quartus image.** The bitstream job uses `docker/Dockerfile`, which by default builds on
the community image `raetro/quartus:pocket` (Intel Quartus Prime Lite 18.1.1), pinned by
digest. To use a different image (see [Your own Quartus image](#your-own-quartus-image)),
set a repository variable `QUARTUS_IMAGE` (*Settings → Secrets and variables → Actions →
Variables*). A private GHCR image works if the repository has read access to the package.

The image is about 18 GB unpacked, so the job deletes unused toolchains from the runner
first. Expect roughly 5 minutes to pull it and 5–10 minutes to compile.

## Docker on your own machine

```bash
make docker-build                 # = scripts/docker_build.sh
```

This builds the builder image (`docker/Dockerfile`), mounts the checkout at `/build`,
compiles, and packages into `build/`. The first run pulls the ~6.4 GB Quartus image.
Pass package options with `PACKAGE_ARGS`, e.g.
`make docker-build PACKAGE_ARGS="--version 0.2.0 --date 2026-12-01"`.

Quartus is x86-64 only. On Linux x86-64, any Docker install works.

### macOS (Apple silicon) with Colima

Colima runs a Linux VM, and Apple's Rosetta runs the x86-64 Quartus image inside it.
This took about 2 minutes per compile on an M-series Mac.

```bash
brew install colima docker        # once
colima start quartus --vm-type vz --vz-rosetta --cpu 8 --memory 16 --disk 80
DOCKER_CONTEXT=colima-quartus make docker-build
```

- `colima start` switches Docker's current context to `colima-quartus`. Switch back with
  `docker context use <previous>` if you also use Docker Desktop.
- When you're done: `colima stop quartus`. To delete the VM and its 18 GB image:
  `colima delete quartus`.
- Docker Desktop with *Use Rosetta for x86/amd64 emulation* enabled should work the same
  way. Only Colima has been tried.

### Your own Quartus image

`docker/Dockerfile` can build on any image with Quartus Prime Lite 18.1 or newer, Cyclone
V support, `bash` and `python3`. `docker/quartus-lite/Dockerfile` builds one from
Altera's own installers, if you'd rather not depend on the community image. Altera's
downloads need a free account, so you fetch the installers yourself. The steps are in
that file and in `docker/quartus-lite/installers/README.md`. Then:

```bash
docker build --platform linux/amd64 -t quartus-lite:24.1 docker/quartus-lite
QUARTUS_IMAGE=quartus-lite:24.1 make docker-build
```

That Dockerfile hasn't been built yet: without an Altera login the installers couldn't
be fetched. The community image is the tested path.

## Local Quartus install

On Linux or Windows with Quartus Prime Lite 18.1 or newer (Cyclone V support):

```bash
make bitstream      # scripts/build_bitstream.sh: compiles a copy in build/quartus/
make package        # tools/package.py -> build/*.zip and build/sdcard/
```

Or open `src/fpga/ap_core.qpf` in the Quartus GUI and run *Compile Design*, then
`make package`, which also finds `src/fpga/output_files/ap_core.rbf`.

Quartus versions newer than 18.1 upgrade the project files when they open them. Keep
those changes out of commits unless you mean to move the project to that version.

## Build results

With Quartus Prime Lite 18.1.1, on the Pocket's Cyclone V `5CEBA4F23C8`:

| Resource | Used |
|---|---|
| Logic (ALMs) | about 18 % |
| Block RAM (M10K) | 202 of 308 blocks (66 %). Most is the 128 KiB flash backup and the 60 KiB record image. |
| DSP blocks | none |
| Pins | 224 of 224 (the template assigns every pin) |
| Timing | Met at all four corners. Worst slack is +0.13 ns (a hold path); setup has more margin. |

`scripts/build_bitstream.sh` prints these after every build. It also checks the
timing-analysis summary and warns (in CI, as an annotation) if any path has negative
slack, because Quartus finishes the flow even when timing fails.

## Generated files

Some sources are generated by scripts in `tools/` and committed. Edit the script, then
regenerate:

| Command | Regenerates |
|---|---|
| `python3 tools/gen_font_rom.py` | `src/fpga/core/ereader/font_rom.v` (5×7 font) |
| `python3 tools/gen_ui_strings.py` | `ui_strings.v` and the string IDs in `ereader_ui.v` |
| `python3 tools/make_assets.py` | `dist/` platform image and core icon |
| `python3 tools/ereader_card.py vectors sim/vectors` | Simulation test vectors |

`make generate` runs all four. `make check-generated` (run in CI) fails if the committed
files are out of date.

## Troubleshooting

| Problem | Fix |
|---|---|
| `cannot reach the Docker daemon` | Start Docker or Colima, and set `DOCKER_CONTEXT` if it isn't the current context (`docker context ls`). |
| `no space left on device` | The Quartus image needs about 25 GB free during the first pull. With Colima, give the VM `--disk 80`. |
| Timing warning after a build | Open `build/quartus/output_files/ap_core.sta.rpt`; the failing clock and paths are listed under *Setup* or *Hold Summary*. |
| `quartus_sh not found` | `make bitstream` needs Quartus on `PATH`; use `make docker-build` instead. |
