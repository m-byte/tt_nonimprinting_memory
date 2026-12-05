sta::set_preset_clr_arcs_enabled 1
read_liberty $::env(MODEL)
read_verilog $::env(NETLIST)
link_design $::env(TOP)
read_spef $::env(PARASITICS)
set tpin [get_ports "ui_in\[$::env(PIN)\]"]
set other [expr {7 - $::env(PIN)}]
set_case_analysis 0 [get_ports "ui_in\[$other\]"]
set_case_analysis 1 [get_ports rst_n]
set_case_analysis 0 [get_ports {ui_in[0]}]
# Measure only asynchronous erasure. Leave clock levels unspecified so
# both high- and low-clock Liberty preset/clear arcs contribute.
foreach cell [get_cells -filter {ref_name =~ *dff*} *] {
    set clk_pin [get_pins -of_objects $cell -filter {name == CLK || name == CLKN}]
    set_disable_timing -from [get_property $clk_pin name] -to Q $cell
}
# On assertion each OR stage is driven directly through A1.
foreach cell [get_cells {erase_stretch*.stage}] {
    set_disable_timing -from A2 -to Z $cell
}
set_input_transition 3.0 $tpin
set bank [get_cells -filter {ref_name =~ *sdff*nq*} *]
set bank_bits [get_pins -of_objects $bank -filter {name == Q}]
proc named_bits {patterns} {
    set cells {}
    foreach n [get_nets -quiet $patterns] {
        foreach p [get_pins -quiet -of_objects $n -filter {name == Q && direction == output}] {
            dict set cells [get_property $p full_name] $p
        }
    }
    return [dict values $cells]
}
set fifo [named_bits {write_fifo*payload*}]
set spi [named_bits {prefetched* shift_out* shift_in* incoming*}]
# Two FIFO slots hold the 8-bit payload and 5-bit address. SPI retains
# eight prefetched bits, eight transmit bits and seven incoming bits.
if {[llength $bank_bits] != 128 || [llength $fifo] != 26 || [llength $spi] != 23} {
    error "Unexpected number of data-bearing flip-flops"
}
create_clock -name reference -period 200
set_input_delay 0 -clock reference $tpin
set_output_delay 0 -clock reference [concat $bank_bits $fifo $spi]
foreach {group pins} [list bank $bank_bits fifo $fifo spi $spi] {
    set paths [find_timing_paths -rise_from $tpin -to $pins -path_delay max -group_path_count 256 -endpoint_path_count 1]
    if {[llength $paths] != [llength $pins]} {
        error "Incomplete asynchronous erase path coverage for $group"
    }
    puts "Erase $group"
    report_checks -rise_from $tpin -to $pins -path_delay max -digits 5
}

# Both asynchronous capture flops must see a full active-low reset pulse.
# Use the actual input waveform and the extracted paths for both edges.
create_clock -name clear_pulse -period 100 -waveform {0 10} $tpin
set_clock_transition 3 [get_clocks clear_pulse]
set_propagated_clock [get_clocks clear_pulse]
foreach name {release_meta release_armed} {
    set q [get_pins -of_objects [get_nets $name] -filter {name == Q && direction == output}]
    set rn [get_pins -of_objects [get_cells -of_objects $q] -filter {name == RN}]
    if {[llength $rn] != 1} { error "Missing asynchronous clear on $name" }
    puts "Capture width $name"
    report_pulse_width_checks -verbose -digits 5 $rn
}
