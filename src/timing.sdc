# Use a 100 kHz refresh clock in STA to retain sub-nanosecond precision.
create_clock -name refresh_input -period 10000 [get_ports clk]
create_clock -name refresh -period 10000 [get_pins clock_filter.majority/ZN]
create_clock -name spi -period $::env(CLOCK_PERIOD) [get_ports {ui_in[1]}]
set_clock_groups -asynchronous -group [get_clocks {refresh_input refresh}] -group [get_clocks spi]

set io_delay [expr {$::env(CLOCK_PERIOD) * $::env(IO_DELAY_CONSTRAINT) / 100.0}]
set_input_delay $io_delay -clock [get_clocks spi] [get_ports {ui_in[0] ui_in[2]}]
set_output_delay $io_delay -clock [get_clocks spi] [get_ports {uo_out[3]}]

set_max_fanout $::env(MAX_FANOUT_CONSTRAINT) [current_design]
if {[info exists ::env(MAX_TRANSITION_CONSTRAINT)]} {
    set_max_transition $::env(MAX_TRANSITION_CONSTRAINT) [current_design]
}
if {[info exists ::env(MAX_CAPACITANCE_CONSTRAINT)]} {
    set_max_capacitance $::env(MAX_CAPACITANCE_CONSTRAINT) [current_design]
}
set_load [expr {$::env(OUTPUT_CAP_LOAD) / 1000.0}] [all_outputs]
set_clock_uncertainty $::env(CLOCK_UNCERTAINTY_CONSTRAINT) [all_clocks]
set_clock_transition $::env(CLOCK_TRANSITION_CONSTRAINT) [all_clocks]

if {![info exists ::env(OPENLANE_SDC_IDEAL_CLOCKS)] || !$::env(OPENLANE_SDC_IDEAL_CLOCKS)} {
    set_propagated_clock [all_clocks]
}

# The live phase must reach the bank write input before the strobe from the same edge.
set write_drivers [get_pins -of_objects [get_cells -hierarchical *write_driver] -filter {name == Z}]
if {![llength $write_drivers]} { error "Missing live write-phase buffers" }
set bank_si [get_pins -of_objects [get_cells -filter {ref_name =~ *sdff*nq*} *] -filter {name == SI}]
foreach edge {rise fall} {
    set_multicycle_path 0 -setup -${edge}_from [get_clocks refresh] -through $write_drivers -through $bank_si -${edge}_to [get_clocks refresh]
}

# Preserve the deliberate refresh delay chain during clock-tree synthesis.
if {[info exists ::env(STEP_ID)] && $::env(STEP_ID) eq "OpenROAD.CTS"} {
    delete_clock [get_clocks {refresh refresh_input}]
    # Build a balanced tree from the shared strobe to all storage bits.
    set bank_driver [get_pins -of_objects [get_nets refresh_pulse] -filter "direction == output"]
    create_clock -name bank_cts -period 1000 $bank_driver
}
