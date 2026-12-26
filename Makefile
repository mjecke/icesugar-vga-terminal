# make            build build/muselab.bin (MuseLab PMOD-VGA)
# make prog       build and program with icesprog
# Options: PMOD=muselab|digilent
#          TEST=1    add a border, colour bars and a status report on the serial port
# Baud rates and colour themes are tables in rtl/top.v, chosen by the DIP switches.
PMOD    ?= muselab
TEST    ?= 0
RTL  := rtl/top.v rtl/serial_terminal.v rtl/vt_core.v rtl/vga_text.v rtl/uart_rx.v rtl/health.v
OUT  := build/$(PMOD)

all: $(OUT).bin

build/top.json: $(RTL) $(wildcard rtl/mem/*.hex) FORCE
	@mkdir -p build
	yosys -q -l build/yosys.log -p "read_verilog $(RTL); \
	  chparam -set DIAG $(TEST) -set TELEMETRY $(TEST) top; \
	  synth_ice40 -device u -top top -json $@"

$(OUT).asc: build/top.json constraints/$(PMOD).pcf
	@for s in 3 4 1 2 5 6 7 8 9; do echo "place and route, seed $$s"; \
	  nextpnr-ice40 --up5k --package sg48 --freq 12 --seed $$s --json $< \
	    --pcf constraints/$(PMOD).pcf --asc $@ --log $(OUT)_pnr.log --quiet && exit 0; done; exit 1

$(OUT).bin: $(OUT).asc
	icepack $< $@
	@grep -A22 'Device utilisation' $(OUT)_pnr.log | grep -E 'LC:|RAM:|PLL'
	@grep 'Max frequency' $(OUT)_pnr.log | tail -1

prog: $(OUT).bin
	icesprog $<

clean:
	rm -rf build

FORCE:
.PHONY: all prog clean FORCE
