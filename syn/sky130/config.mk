# ORFS design config for cascade_soc on sky130hd.
#
# Lives inside this repo, not inside the OpenROAD-flow-scripts checkout --
# ORFS's DESIGN_CONFIG accepts an out-of-tree path, and keeping the flow
# config here means the repo is self-contained: cloning it fresh next to
# any ORFS checkout and pointing DESIGN_CONFIG at this file is enough,
# with no manual copying into flow/designs/.
#
# Run from the ORFS flow/ directory:
#   make DESIGN_CONFIG=/path/to/cascade-soc/syn/sky130/config.mk \
#        DESIGN_HOME=/path/to/cascade-soc <target>

export DESIGN_NAME = cascade_soc
export PLATFORM    = sky130hd

# CASCADE_TRACE is deliberately NOT defined here: the RVFI retirement
# trace port exists for co-simulation only (tb/tb_cascade.v), and
# synth.ys's own header comment already draws this line for cascade_core
# alone -- "the core as it would actually be taped out ... with the
# verification trace port compiled out". Same call, made for the whole
# SoC: what goes to GDSII is the interface a real chip would actually
# have, not the wider debug one the testbenches use.
#
# rtl/sky130_icg_sim.v is filtered back out: it is a SIMULATION-ONLY
# behavioural stand-in for the real sky130_fd_sc_hd__dlclkp_1 liberty
# cell (see that file's own header), kept in rtl/ so tools/runtests.py's
# glob-all-of-rtl/ picks it up for iverilog regressions. Its own header
# comment says it "can never reach the real synthesis flow by accident"
# because synth.ys / dft/synth_sky130.ys both name sources explicitly --
# but this file's VERILOG_FILES is a glob, not an explicit list, so
# without this filter it WOULD reach ORFS and collide with the liberty-
# driven blackbox ORFS generates for the same cell name.
export VERILOG_FILES = $(filter-out %/sky130_icg_sim.v, \
                           $(sort $(wildcard $(DESIGN_HOME)/rtl/*.v) \
                                  $(wildcard $(DESIGN_HOME)/rtl/*.sv)))
export VERILOG_INCLUDE_DIRS = $(DESIGN_HOME)/rtl

# imem/dmem (rtl/imem.v, rtl/dmem.v) are plain `reg [31:0] mem[0:WORDS-1]`
# arrays -- fine for FPGA block-RAM inference, but with no SRAM macro in
# this flow they synthesize to one flip-flop per bit. At the cascade_soc.v
# default (IMEM_WORDS=DMEM_WORDS=1024) that is 2*1024*32 = 65536 flops,
# vs. ~1847 for the entire cascade_core pipeline (dft/synth_stat.txt) --
# memory would dominate area/runtime and swamp any signal about the core
# or the accelerator, which is the opposite of what this design is meant
# to show off. Overriding to 512 words each (cascade_soc.v already
# exposes IMEM_WORDS/IMEM_AW/DMEM_WORDS/DMEM_AW as top-level parameters,
# forwarded straight to the instances -- no RTL change needed) halves
# that to 32768 flops while keeping 2x margin over every existing test
# program's real footprint: the largest, tests/asm/13_muldiv_hazard.s,
# measured at 262 words against a 256-word budget (tools/asm.py reports
# the overflow directly), and every other test in tests/asm/ measured
# well under 256. A real chip would use a memory compiler / SRAM macro
# here instead -- call this out as a known limitation in the PPA writeup
# rather than let the numbers imply otherwise.
export VERILOG_TOP_PARAMS = IMEM_WORDS 512 IMEM_AW 9 DMEM_WORDS 512 DMEM_AW 9

# slang, not Yosys's built-in read_verilog -sv: the design mixes classic
# Verilog (cascade-rv32i's core, unmodified) with SystemVerilog
# (systolic-tile's array, unmodified) in one synthesis run, and slang is
# the more complete/robust SV frontend for that mix. Already present in
# this ORFS install (tools/yosys/frontends/slang, a submodule).
export SYNTH_HDL_FRONTEND = slang

export SDC_FILE = $(DESIGN_HOME)/syn/sky130/constraint.sdc

export CORE_UTILIZATION = 35
export TNS_END_PERCENT  = 100
export SWAP_ARITH_OPERATORS = 1

# Both sky130hd reference RISC-V designs in this ORFS checkout
# (designs/sky130hd/riscv32i, designs/sky130hd/ibex) set this rather than
# a flat PLACE_DENSITY: it computes density from the tool's own measured
# lower bound for *this* netlist (util.tcl) plus a margin, instead of a
# guessed flat number that might sit below what placement actually needs
# to legalize. Unlike SWAP_ARITH_OPERATORS/ADDER_MAP_FILE below, this
# isn't a design-specific tradeoff to re-verify -- it's a strictly more
# robust way to pick the same knob, so there's no reason to wait for a
# failed `make place` before adopting it. 0.2 matches riscv32i (the
# closer analog of the two); neither reference's exact value is load-
# bearing here, both cluster in the same range.
export PLACE_DENSITY_LB_ADDON = 0.2

# mul_div's multiply/divide and the systolic tile's INT8 MACs are the
# arithmetic-heavy parts of this design; the adder-mapping optimisation
# that ibex disables via `ADDER_MAP_FILE :=` ("adders degrade ibex setup
# repair", per that config.mk's own comment) is left at ORFS's default
# here rather than pre-emptively copied -- worth re-measuring against
# this specific netlist before assuming the same trade-off holds.
