# Timing constraints for cascade_soc on sky130hd.
#
# 10 ns (100 MHz) is a starting point, not a measured target: this is the
# first time this design has gone through an ASIC flow, so there is no
# prior sky130 timing data for it to constrain against. cascade-rv32i's
# FPGA target (DE10-Standard, 50 MHz) doesn't transfer -- different
# process, different cell library, not a like-for-like comparison. The
# right way to pick this number is to run the flow and read what OpenSTA
# actually reports (WNS/TNS in reports/), then tighten or relax from
# there -- not to assert a number up front and leave it unverified.
current_design cascade_soc

set clk_name core_clock
set clk_port_name clk
set clk_period 10.0
set clk_io_pct 0.2

set clk_port [get_ports $clk_port_name]

create_clock -name $clk_name -period $clk_period $clk_port
set clk_io_name vclk_$clk_name
create_clock -name $clk_io_name -period $clk_period
set_clock_latency 0.290 [get_clocks $clk_name]
set_clock_latency 0.290 [get_clocks $clk_io_name]

set non_clock_inputs [all_inputs -no_clocks]

set_input_delay  [expr $clk_period * $clk_io_pct] -clock $clk_io_name $non_clock_inputs
set_output_delay [expr $clk_period * $clk_io_pct] -clock $clk_io_name [all_outputs]

# rst_n is asynchronous by construction (every register in this design
# resets on `negedge rst_n`, not synchronously to `clk`) -- constraining
# it as a normal data input would ask the tool to close timing on a path
# that was never meant to be synchronous in the first place.
set_false_path -from [get_ports rst_n]
