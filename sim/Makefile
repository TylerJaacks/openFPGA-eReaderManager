# Simulation of the e-Reader Injector (needs Icarus Verilog >= 11).
#   make          regenerate vectors, build and run the controller testbench
#   make video    render a glyph-table frame through text_display.v, check it pixel by pixel
#   make screens  controller run that prints every checked screen, then renders three of
#                 them through text_display.v (screen_*.png)
#   make real     controller main flow with the core's real bus/flash timing (slow)
#   make all      video + screens (screens runs the full controller testbench)
#   make wave     controller run with a VCD dump (tb.vcd)

RTL     := $(wildcard ../src/fpga/core/ereader/*.v)
IVERILOG = iverilog -g2005 -Wall -Wno-timescale -I .
VIDEO   := ../src/fpga/core/ereader/text_display.v ../src/fpga/core/ereader/font_rom.v
SCREENS := ready hold done

.PHONY: run all video screens real wave clean
run: tb.vvp
	vvp -n tb.vvp

all: video screens

vectors/vectors.vh: ../tools/ereader_card.py
	python3 ../tools/ereader_card.py vectors vectors

tb.vvp: tb_ereader_core.v gba_cart_model.v $(RTL) vectors/vectors.vh
	$(IVERILOG) -s tb_ereader_core -o $@ tb_ereader_core.v gba_cart_model.v $(RTL)

tb_real.vvp: tb_ereader_core.v gba_cart_model.v $(RTL) vectors/vectors.vh
	$(IVERILOG) -DREAL_TIMING -s tb_ereader_core -o $@ tb_ereader_core.v gba_cart_model.v $(RTL)

tb_video.vvp: tb_text_display.v $(VIDEO)
	$(IVERILOG) -s tb_text_display -o $@ tb_text_display.v $(VIDEO)

video: tb_video.vvp
	vvp -n tb_video.vvp
	python3 render_frame.py text_ram.hex frame.hex frame_glyphs.png

screens: tb.vvp tb_video.vvp
	vvp -n tb.vvp +screens
	for s in $(SCREENS); do \
	    vvp -n tb_video.vvp +screen=screen_$$s.hex && \
	    python3 render_frame.py text_ram.hex frame.hex screen_$$s.png || exit 1; \
	done

real: tb_real.vvp
	vvp -n tb_real.vvp

wave: tb.vvp
	vvp -n tb.vvp +vcd

clean:
	rm -f *.vvp tb.vcd frame.hex text_ram.hex screen_*.hex *.png run.log
