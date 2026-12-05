# The phase clamp and asynchronous bank preset/clear must settle in order.
read_liberty $::env(MODEL)
read_verilog $::env(NETLIST)
link_design $::env(TOP)
read_spef $::env(PARASITICS)
set pin [get_ports "ui_in\[$::env(PIN)\]"]
set other [expr {7 - $::env(PIN)}]
set bank [get_cells -filter {ref_name =~ *sdff*nq*} *]
set reset [get_pins -of_objects $bank -filter {name == RN || name == SETN}]
set clocks [get_pins -of_objects $bank -filter {name == CLK}]
if {[llength $reset] != 128 || [llength $clocks] != 128} {error "Incomplete bank"}
# Inspect the physical fan-in before applying static pin values. No controller
# flip-flop or project reset can initialize a storage bit on power-up.
foreach {sinks expected} [list $reset {{ui_in[3]} {ui_in[4]}} \
                                $clocks {clk {ui_in[3]} {ui_in[4]}}] {
    set sources {}
    set drivers [get_pins -of_objects [get_nets -of_objects $sinks] -filter {direction == output}]
    foreach pin_source [get_fanin -to $drivers -flat -startpoints_only] {
        lappend sources [get_property $pin_source full_name]
    }
    if {[lsort -unique $sources] ne [lsort $expected]} {
        error "Unexpected storage control sources: $sources"
    }
}
set_case_analysis 0 [get_ports "ui_in\[$other\]"]
set_case_analysis 1 [get_ports rst_n]
set_case_analysis 1 [get_ports clk]
set stages [get_cells {erase_stretch*.stage}]
set count [llength $stages]
if {$count < 2} {error "Missing erase release delay"}
set final [get_pins [format {erase_stretch[%d].stage/Z} $count]]
create_clock -name reference -period 1000
proc measure {label direction source edge endpoints delay} {
    puts "Bound $label"
    report_checks -${direction}_from $source -${edge}_to $endpoints -path_delay $delay -digits 5
}
if {$::env(EVENT) eq "assert"} {
    # All A1 inputs see assertion simultaneously apart from distribution skew.
    foreach cell $stages {set_disable_timing -from A2 -to Z $cell}
    set_input_transition 3 $pin
    set_input_delay 0 -clock reference $pin
    set outputs [get_pins -of_objects $stages -filter {name == Z}]
    set_output_delay 0 -clock reference [concat $outputs $clocks $reset]
    measure charged rise $pin rise $outputs max
    measure strobe_fall rise $pin fall $clocks max
    measure strobe_rise rise $pin rise $clocks max
    measure asserted rise $pin fall $reset max
} elseif {$::env(EVENT) eq "release"} {
    # An OR can fall only after its preceding stage falls.
    foreach cell $stages {set_disable_timing -from A1 -to Z $cell}
    set_input_transition 3 $pin
    set_input_delay 0 -clock reference $pin
    set_output_delay 0 -clock reference $reset
    puts "Bound earliest_release"
    report_checks -fall_from $pin -through $final -rise_to $reset -path_delay min -digits 5
} else {
    # With refresh high, releasing the clamp creates the earliest new strobe.
    set_input_delay 0 -clock reference $final
    set_output_delay 0 -clock reference [concat $reset $clocks]
    measure released fall $final rise $reset max
    measure next_strobe fall $final rise $clocks min
}
