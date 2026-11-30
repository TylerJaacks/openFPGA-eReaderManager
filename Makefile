# e-Reader Injector: common tasks. `make` (or `make help`) lists them.
# docs/building.md and docs/simulation.md explain each one.

PYTHON       ?= python3
# Extra arguments for tools/package.py, e.g. PACKAGE_ARGS="--version 0.2.0 --date 2026-12-01"
PACKAGE_ARGS ?=

GENERATED := src/fpga/core/ereader/font_rom.v src/fpga/core/ereader/ui_strings.v \
             src/fpga/core/ereader/ereader_ui.v dist sim/vectors

.DEFAULT_GOAL := help
.PHONY: help test selftest sim sim-real generate check-generated bitstream docker-build package clean

help: ## List the targets
	@awk 'BEGIN {FS = ":.*## "} /^[a-zA-Z_-]+:.*## / {printf "  make %-16s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

test: selftest sim ## Python self-test plus all simulations (~8 min, needs Icarus Verilog)

selftest: ## Reference-model self-test: RS, CRC, encode/decode round trips (seconds)
	$(PYTHON) tools/ereader_card.py selftest

sim: ## Controller testbench and video checks; renders sim/*.png (~5 min)
	$(MAKE) -C sim all

sim-real: ## Main flow with the core's real bus and flash timing (~7 min)
	$(MAKE) -C sim real

generate: ## Regenerate the font ROM, UI strings, images and test vectors
	$(PYTHON) tools/gen_font_rom.py
	$(PYTHON) tools/gen_ui_strings.py
	$(PYTHON) tools/make_assets.py
	$(PYTHON) tools/ereader_card.py vectors sim/vectors

check-generated: generate ## Fail if the generated files differ from the committed ones
	git diff --exit-code -- $(GENERATED)

bitstream: ## Compile with a local Quartus install -> build/quartus/output_files/ap_core.rbf
	scripts/build_bitstream.sh

docker-build: ## Compile and package in Docker -> build/*.zip and build/sdcard/
	scripts/docker_build.sh $(PACKAGE_ARGS)

package: ## Package the last compiled bitstream -> build/*.zip and build/sdcard/
	$(PYTHON) tools/package.py $(PACKAGE_ARGS)

clean: ## Delete build/ and the simulation outputs
	rm -rf build
	$(MAKE) -C sim clean
