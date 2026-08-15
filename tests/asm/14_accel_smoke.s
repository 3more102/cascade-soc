# 14_accel_smoke -- a real program reaches the systolic-tile accelerator
#
# COSIM: no
#
# tools/iss.py knows RV32IM+Zicsr, nothing about tile_mmio's registers --
# to it these stores/loads are just RAM accesses to an address it never
# initialised, so trace co-simulation cannot apply here (same reason
# 11_perf.s excludes itself). tb/tb_tile_mmio.sv already exhaustively
# checks the register map and the numeric path against golden.py; this
# program exists to prove the one thing that testbench cannot: that the
# real pipeline's address decode (addr[31] for is_io, addr[8] for
# is_accel, ahead of everything else already resident at 0x8000_0000)
# actually reaches tile_mmio when driven by fetched, decoded, executed
# `sw`/`lw` instead of a bus-functional harness poking the port directly.
#
# The case is chosen to be checkable by inspection rather than generated:
# W is the 8x8 identity matrix, mult=1, shift=0, bias=0 (left at its
# post-reset default -- reset already zeroes bias_r, see tile_mmio.v), so
# the tile computes y = clamp(A + 0) = A exactly. One pass, M=1, the
# shortest legal stream. Whatever comes back out must be bit-identical to
# what went in.
#
# Weight beats: docs/architecture.md's "load order gotcha" -- array row
# ROWS-1 must be pushed first, row 0 last. Row r of the identity matrix is
# a one-hot beat with lane r set, so beat 0 pushed (row 7) sets only
# lane 7, and so on down to the last beat pushed (row 0) setting only
# lane 0. Each lane is a byte at bit [lane*8 +: 8] of the 64-bit beat,
# split LO/HI at bit 32 (tile_mmio.v's register map comment); the
# constants below are that placement worked out by hand for each row.
#
# Activation beat (the only one, M=1): lane k = k+1, i.e. A = {1..8}.
#   LO = lane3<<24|lane2<<16|lane1<<8|lane0 = 0x04030201
#   HI = lane7<<24|lane6<<16|lane5<<8|lane4 = 0x08070605
# Expected result: identical to the activation beat, for the reason above.

    .text
_start:
    li   s0, 0x80000100      # accelerator register block base (tile_mmio.v)

    #---------------- one-time config: M_LEN=1, MULT=1, SHIFT=0 --------
    li   a0, 1
    li   t1, 1
    sw   t1, 0x08(s0)         # CFG_M_LEN
    sw   t1, 0x0C(s0)         # CFG_MULT
    li   t1, 0
    sw   t1, 0x10(s0)         # CFG_SHIFT
    # CFG_BIAS0..7 left at their post-reset default of zero.

    #---------------- CTRL: start=1 first_pass=1 last_pass=1 relu=0 ----
    li   a0, 2
    li   t1, 0x7              # bit0 start, bit1 first_pass, bit2 last_pass
    sw   t1, 0x00(s0)

    #---------------- push weight beats, row 7 (first) down to row 0 ---
    li   a0, 3
wait_w7:
    lw   t2, 0x04(s0)
    andi t2, t2, 0x4
    beqz t2, wait_w7
    li   t1, 0x00000000
    sw   t1, 0x34(s0)         # W_DATA_LO
    li   t1, 0x01000000       # lane7 = 1
    sw   t1, 0x38(s0)         # W_DATA_HI -- commits the beat

    li   a0, 4
wait_w6:
    lw   t2, 0x04(s0)
    andi t2, t2, 0x4
    beqz t2, wait_w6
    li   t1, 0x00000000
    sw   t1, 0x34(s0)
    li   t1, 0x00010000       # lane6 = 1
    sw   t1, 0x38(s0)

    li   a0, 5
wait_w5:
    lw   t2, 0x04(s0)
    andi t2, t2, 0x4
    beqz t2, wait_w5
    li   t1, 0x00000000
    sw   t1, 0x34(s0)
    li   t1, 0x00000100       # lane5 = 1
    sw   t1, 0x38(s0)

    li   a0, 6
wait_w4:
    lw   t2, 0x04(s0)
    andi t2, t2, 0x4
    beqz t2, wait_w4
    li   t1, 0x00000000
    sw   t1, 0x34(s0)
    li   t1, 0x00000001       # lane4 = 1
    sw   t1, 0x38(s0)

    li   a0, 7
wait_w3:
    lw   t2, 0x04(s0)
    andi t2, t2, 0x4
    beqz t2, wait_w3
    li   t1, 0x01000000       # lane3 = 1
    sw   t1, 0x34(s0)
    li   t1, 0x00000000
    sw   t1, 0x38(s0)

    li   a0, 8
wait_w2:
    lw   t2, 0x04(s0)
    andi t2, t2, 0x4
    beqz t2, wait_w2
    li   t1, 0x00010000       # lane2 = 1
    sw   t1, 0x34(s0)
    li   t1, 0x00000000
    sw   t1, 0x38(s0)

    li   a0, 9
wait_w1:
    lw   t2, 0x04(s0)
    andi t2, t2, 0x4
    beqz t2, wait_w1
    li   t1, 0x00000100       # lane1 = 1
    sw   t1, 0x34(s0)
    li   t1, 0x00000000
    sw   t1, 0x38(s0)

    li   a0, 10
wait_w0:
    lw   t2, 0x04(s0)
    andi t2, t2, 0x4
    beqz t2, wait_w0
    li   t1, 0x00000001       # lane0 = 1
    sw   t1, 0x34(s0)
    li   t1, 0x00000000
    sw   t1, 0x38(s0)

    #---------------- push the one activation beat ---------------------
    li   a0, 11
wait_a0:
    lw   t2, 0x04(s0)
    andi t2, t2, 0x8
    beqz t2, wait_a0
    li   t1, 0x04030201
    sw   t1, 0x3C(s0)         # A_DATA_LO
    li   t1, 0x08070605
    sw   t1, 0x40(s0)         # A_DATA_HI -- commits the beat

    #---------------- pop and check the one result beat ----------------
    li   a0, 12
wait_y:
    lw   t2, 0x04(s0)
    andi t2, t2, 0x10
    beqz t2, wait_y

    li   a0, 13
    lw   t3, 0x04(s0)         # re-read STATUS for y_last, same beat
    andi t3, t3, 0x20
    beqz t3, fail             # M=1: this is the only beat, must be last

    li   a0, 14
    lw   t2, 0x44(s0)         # Y_DATA_LO -- pure peek
    li   t3, 0x04030201
    bne  t2, t3, fail

    li   a0, 15
    lw   t2, 0x48(s0)         # Y_DATA_HI -- this read pops the beat
    li   t3, 0x08070605
    bne  t2, t3, fail

    li   a0, 0
    ecall

fail:
    ecall
