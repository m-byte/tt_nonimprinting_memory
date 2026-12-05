.PHONY: test clean
test:
	iverilog -g2012 -DRTL_SIM -s tb -o rtl.vvp ../src/project.v tb.sv
	vvp rtl.vvp

clean:
	rm -rf obj_dir rtl.vvp gate.vvp

# The GF180 specify arcs supply unit gate delays for the pulse generators.
GF180_CELLS = $(PDK_ROOT)/gf180mcuD/libs.ref/gf180mcu_fd_sc_mcu7t5v0/verilog
.PHONY: gate
gate:
	iverilog -g2012 -gspecify -DUSE_POWER_PINS -s gate_tb -o gate.vvp gate_tb.sv "$(NETLIST)" "$(GF180_CELLS)/primitives.v" "$(GF180_CELLS)/gf180mcu_fd_sc_mcu7t5v0.v"
	vvp gate.vvp
