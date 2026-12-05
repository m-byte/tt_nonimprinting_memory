# Standalone OpenSTA check for the rising strobe generated on each refresh edge.
read_liberty $::env(MODEL)
read_verilog $::env(NETLIST)
link_design $::env(TOP)
read_spef $::env(PARASITICS)

create_clock -name phase -period 2000 [get_pins clock_filter.majority/ZN]
set_clock_transition $::env(SOURCE_SLEW) [get_clocks phase]
set_clock_uncertainty $::env(UNCERTAINTY) [get_clocks phase]
set_propagated_clock [get_clocks phase]

# Freeze the late XOR input at its pre-edge value to select the leading edge
# of the strobe. The two runs select opposite transitions of the same clock.
set late_net [get_nets -of_objects [get_pins {delay_chain[32].delay_cell/ZN}]]
set late_input {}
foreach pin [get_pins -of_objects $late_net -filter {direction == input}] {
    set cell [lindex [get_cells -of_objects $pin] 0]
    if {[string match "*__xor2_*" [get_property $cell ref_name]]} {
        lappend late_input $pin
    }
}
if {[llength $late_input] != 1} { error "Cannot identify the strobe XOR" }
set_case_analysis $::env(OLD_PHASE) $late_input

set bank [get_cells -filter {ref_name =~ *sdff*nq*} *]
if {![llength $bank] || [llength $bank] % 8} { error "Expected complete storage rows" }
set data [get_pins -of_objects $bank -filter {name == D || name == SI || name == SE}]
set write_drivers [get_pins -of_objects [get_cells -hierarchical *write_driver] -filter {name == Z}]
if {![llength $write_drivers]} { error "Missing live write-phase buffers" }
set si [get_pins -of_objects $bank -filter {name == SI}]
foreach edge {rise fall} {
    set_multicycle_path 0 -setup -${edge}_from [get_clocks phase] -through $write_drivers -through $si -${edge}_to [get_clocks phase]
}
foreach delay {min max} {
    report_checks -to $data -path_delay $delay -digits 4
}
# Reset releases the refresh-side FIFO synchronizers on the delayed low phase.
set release [get_cells -of_objects [get_pins -of_objects [get_nets interface_reset_n] -filter {direction == output}]]
set_case_analysis 1 [get_pins -of_objects $release -filter {name == RN}]
set fifo_q [get_pins -of_objects [get_nets {offered_meta*}] -filter {name == Q}]
set fifo_rn [get_pins -of_objects [get_cells -of_objects $fifo_q] -filter {name == RN}]
if {[llength $fifo_rn] != 2} {error "Expected two FIFO request synchronizers"}
foreach delay {min max} {
    report_checks -rise_to $fifo_rn -path_delay $delay -digits 4
}

# The sampled byte, guard and equality result must settle within four SCKs.
create_clock -name sample -period $::env(SCK_PERIOD) [get_ports {ui_in[1]}]
set sample_regs {}
foreach net [get_nets {prefetched* first_unguarded prefetch_hit}] {
    set q [get_pins -of_objects $net -filter {direction == output}]
    lappend sample_regs {*}[get_cells -of_objects $q]
}
if {[llength $sample_regs] != 10} { error "Expected eight sample bits, guard and comparison" }
set samples [get_pins -of_objects $sample_regs -filter {name == D}]
set_max_delay [expr {4 * $::env(SCK_PERIOD)}] -from [get_clocks phase] -to $samples
report_checks -from [get_clocks phase] -to $samples -path_delay max -digits 4

# Write data uses the live filtered clock. Model the selected source edge
# as a data launch and require SI setup at the strobe from that same edge.
set phase_pin [get_pins clock_filter.majority/ZN]
create_clock -name phase_data -period 2000
if {$::env(OLD_PHASE)} {
    set_input_delay -clock phase_data -clock_fall -fall 0 $phase_pin
} else {
    set_input_delay -clock phase_data -rise 0 $phase_pin
}
set_multicycle_path 0 -setup -from [get_clocks phase_data] -to [get_clocks phase]
set si [get_pins -of_objects $bank -filter {name == SI}]
foreach transition {-rise_to -fall_to} {
    report_checks -from [get_clocks phase_data] $transition $si -path_delay max -digits 4
}
