# Implementation & Architecture Notes

Notes on the trickier parts of the pipeline, mostly the places where synthesis, pipeline timing, and simulation have to agree.

## 1. 128-bit Sliding Window in `moldudp64_deframer.sv`

MoldUDP64 packets pack multiple messages sequentially with 2-byte length prefixes, so message #2 rarely starts on an 8-byte AXI beat boundary.

The deframer keeps a 16-byte (`128`-bit) accumulator `acc_data` where byte 0 always sits at the top (`acc_data[127:120]`). Every state consumes at most 8 bytes per clock (`8 + 2` for the 10-byte Session, `8` for SequenceNumber, `2` for MessageCount, `2` for MsgLen, and `min(rem_len, 8)` for message beats). `s_axis_tready` stays high whenever `!acc_eof && (acc_bytes <= 8)`, which guarantees incoming 1..8 bytes always fit in the 16-byte window even on a cycle where downstream stalls `m_msg_ready`.

One subtle Verilog detail in `shifted_data & clean_mask`: when `rem_bytes == 0`, `(16 - rem_bytes) * 8` equals `128`, and shifting a 128-bit vector left by 128 in Verilog can wrap/keep bits depending on the simulator. Guarding `if (rem_bytes == 5'd0) clean_mask = 128'd0;` avoids stale tail bytes corrupting the next message.

## 2. Getting Xilinx `RAMB36E1` Inference on `order_table_ht.sv`

If you put a reset loop (`for (i = 0; i < 256; i++) mem[i] <= '0`) on a memory array in SystemVerilog, Yosys/Vivado immediately drops it into flip-flops or LUTRAM instead of Block RAM, and 1,024 entries x 131 bits in FFs would blow up area (~134k FFs).

To get clean `RAMB36E1` inference across all 4 ways:
1. `mem_w0..mem_w3` have **no reset clause** and exactly one synchronous read (`rdata_wX <= mem_wX[raddr]`) + one synchronous write (`if (we_wX) mem_wX[waddr] <= wdata`) inside `always_ff @(posedge clk)`.
2. Valid flags live separately in 4 flip-flop vectors (`logic [255:0] valid_w0..3`), which reset or clear in 1 clock cycle.
3. Yosys `read_verilog -sv` only allows 1 unpacked array dimension, so keeping the 4 ways as explicit `mem_w0..mem_w3` arrays avoided multi-dimensional array issues while matching 4 parallel BRAM banks (`8` `RAMB36E1` total, 2 per 131-bit way).

## 3. 1-Cycle RAW Hazard Forwarding & Two-Step `OP_REPLACE` (`'U'`)

Because `mem_wX` has 1-cycle synchronous read latency (`S0` issues `raddr`, `S1` inspects `rdata_wX`), two back-to-back messages inside the same UDP packet targeting the same hash set (for example, `Add ref=100` immediately followed by `Execute ref=100`) create a classic pipeline Read-After-Write hazard: when `Exec` samples `mem_wX` at the end of `S0`, `Add` in `S1` hasn't committed its write into BRAM until that exact clock edge, so `rdata_wX` returns stale pre-write data.

`order_table_ht.sv` avoids stalling normal traffic by latching a 1-entry forwarding buffer (`fwd_valid`, `fwd_set`, `fwd_way`, `fwd_entry`) whenever `S1` writes a BRAM entry. When `S1` runs on the next cycle and `fwd_valid && (fwd_set == s1_set)`, it bypasses `rdata_wX` with `fwd_entry`. `valid_wX` doesn't need forwarding because it is a flip-flop vector read directly in `S1`.

For `OP_REPLACE` (`'U'`), which must delete `orig_ref` and insert `new_ref` (which usually hashes to a completely different set), `order_table_ht.sv` stalls `s_dec_ready` via `rep_phase`:
1. `REP_WAIT_A`: `S1` deletes `orig_ref`, emits `-old_qty` to the book, and captures `(old_sym, old_buy)`.
2. `REP_INS_S0`: `S0` hashes `new_ref`, reads `new_ref`'s set from BRAM (now safely 1 cycle after Step A committed), and re-enables `s_dec_ready` for the following cycle while `OP_REP_INS` writes `new_ref` and emits `+new_qty`.

## 4. Formal Verification Notes

- `risk_gate.sby` passes k-induction (`mode prove`, depth 14) even with unconstrained AXI4-Lite writes happening on any clock cycle. Because CSR updates and order emission both latch on the same `posedge clk`, the formal check compares newly emitted orders against `f_past_*` shadow registers holding the CSR values active on the cycle the gate evaluated `risk_pass`.
- `skid.sby` initially returned `UNKNOWN` in k-induction because a purely external 2-slot reference FIFO couldn't link `ref_slot1` to the unobservable internal `skid_data_q` register when induction started at occupancy `2`. Keeping the 2-slot ghost state check inside `axis_skid_buffer.sv` under `` `ifdef FORMAL `` locked all internal state bits to the ghost FIFO and closed k-induction cleanly.
