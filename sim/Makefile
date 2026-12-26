# make shot IN=file OUT=screen.ppm SW=0   show what the terminal displays for a file of bytes
# SW: DIP switches, 0-15, bit 0 = switch 1
SW  ?= 0
OUT ?= screen.ppm
RTL := rtl/top.v rtl/serial_terminal.v rtl/vt_core.v rtl/vga_text.v rtl/uart_rx.v rtl/health.v
shot: obj_dir/Vtop
	cd .. && sim/$< $(abspath $(IN)) $(abspath $(OUT)) $(SW)
obj_dir/Vtop: $(addprefix ../,$(RTL)) tb.cpp ice40_models.v $(wildcard ../rtl/mem/*.hex)
	cd .. && verilator --cc --exe --build -O3 -Wno-fatal -Wno-lint -Wno-style --no-timing --x-initial unique \
	  -CFLAGS -O2 --top-module top \
	  -Mdir sim/obj_dir $(RTL) sim/ice40_models.v $(CURDIR)/tb.cpp > sim/build.log 2>&1 || (cat sim/build.log; false)
clean:
	rm -rf obj_dir build.log *.ppm
.PHONY: shot clean
