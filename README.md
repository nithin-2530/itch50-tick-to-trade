# Cut-Through 64-Bit NASDAQ ITCH-5.0 Order Book & Risk-Gated Execution Engine

A streaming FPGA market-data and pre-trade risk pipeline written in pure SystemVerilog (`2,134` lines across 9 RTL modules). It parses 64-bit MoldUDP64 Ethernet payloads cut-through before packet end (`tlast`), decodes NASDAQ ITCH 5.0 messages, maintains a 1,024-entry 4-way set-associative BRAM order table with 1-cycle RAW forwarding, tracks an 8-level price book across 4 ticker symbols, and emits outbound OUCH order triggers behind a 5-check AXI4-Lite risk gate.

Everything runs, formally proves, and synthesizes locally using open-source tools (`iverilog`, `yosys`, `sby`, `yices-smt2`).

## Pipeline Modules

Packets enter `rtl/itch_tick_to_trade_top.sv` on a 64-bit AXI4-Stream slave bus (`s_axis_tdata` / `tkeep` / `tvalid` / `tready` / `tlast`) and step through the following stages:

- **`rtl/moldudp64_deframer.sv`** - Strips the 20-byte MoldUDP64 header, checks for sequence gaps, and runs a 128-bit sliding shifter so variable-length ITCH messages always align onto byte 0 of the downstream stream.
- **`rtl/axis_skid_buffer.sv`** - Two-entry registered skid buffers placed between the deframer, decoder, and hash table so `ready` backpressure has zero combinational feedthrough.
- **`rtl/itch50_decoder.sv`** - Decodes `'A'`, `'E'`, `'X'`, `'D'`, and `'U'` messages cut-through as beats arrive, filters tickers against four runtime-configurable watchlist symbols, and drains unhandled message types cleanly.
- **`rtl/order_table_ht.sv`** - 1,024-entry (4-way x 256-set) synchronous BRAM hash table mapping 64-bit `OrderRef` IDs to symbol, side, price, and open quantity, with a 1-entry forwarding register for back-to-back Read-After-Write hazards.
- **`rtl/top_of_book_engine.sv` & `rtl/tob_symbol_book.sv`** - Per-symbol 8-level bid/ask price books with single-cycle best-bid/best-offer (BBO) scan logic across the 4 watched tickers.
- **`rtl/risk_gate_and_csr.sv`** - Evaluates top-of-book volume imbalance and checks 5 pre-trade risk conditions in parallel (enable/kill-switch, clip cap, price collars, net share exposure, and cooldown timer), backed by an AXI4-Lite slave register file.
- **`rtl/sync_fifo_fwft.sv`** - First-word-fall-through output FIFO holding accepted 147-bit OUCH order triggers (`m_ouch_valid` / `m_ouch_ready`).

## MoldUDP64 & ITCH-5.0 Alignment

UDP market-data frames pack multiple variable-length ITCH messages (`[uint16 MsgLen][MsgBytes...]`) behind a 20-byte MoldUDP64 header (`10B Session + 8B SequenceNumber + 2B MessageCount`), so messages routinely cross 64-bit AXI4-Stream word boundaries at arbitrary byte offsets.

`moldudp64_deframer.sv` uses a 16-byte (`128`-bit) big-endian sliding window to consume header fields and realign every ITCH message cleanly onto beat `0` (`m_msg_first`) for `itch50_decoder.sv`:

| ITCH Message | Wire Length | Beats (64-bit) | Handled Action |
| :--- | :---: | :---: | :--- |
| `'A'` Add Order | 36 B | 5 | Watchlist check against `cfg_sym0..3`, insert order ref into hash table |
| `'E'` Order Executed | 31 B | 4 | Lookup `OrderRef` (with RAW bypass), subtract executed shares |
| `'X'` Order Cancel | 23 B | 3 | Lookup `OrderRef`, subtract cancelled shares |
| `'D'` Order Delete | 19 B | 3 | Lookup `OrderRef`, remove order and subtract remaining shares |
| `'U'` Order Replace | 35 B | 5 | 2-step lookup/delete `OrigRef` then insert `NewRef` |
| `'S'`, unwatched `'A'`, etc. | Variable | Drained | Drained cleanly to `m_msg_last` and counted in `stat_ignored` |

## Verification & Latency Results

Running `python run_all.py` executes all four verification stages end-to-end:

1. **Golden Reference Simulation (`sim/exchange_golden.py` + `tb/tb_tick_to_trade.sv`):**
   - **Traffic:** `160` MoldUDP64 packets (`2,075` 64-bit AXI4-Stream beats), `350` decoded ITCH messages, `21` ignored messages, `1` injected sequence gap, back-to-back RAW `Add -> Exec` and `Add -> Replace` sequences inside packed frames, price collar breaches (`< $100` and `> $300`), and a mid-run AXI4-Lite `kill_switch` window (packets `100..115`).
   - **Result:** `0` order mismatches, `0` CSR counter mismatches (`OrdersSent=4`, `RiskRejects=13`, `Exposure=375`, `SeqGaps=1`, `Sym0_BBO=1500000/1500200`).
   - **Measured Tick-to-Trade Latency (`s_axis_tlast` -> `m_ouch_valid` on probe packet 155):** **`10` clock cycles (`40 ns` at `250 MHz`)**.
     - `moldudp64_deframer` final payload consume + `u_skid_msg`: `2` cycles
     - `itch50_decoder` last-beat emit + `u_skid_dec`: `2` cycles
     - `order_table_ht` (`S0` BRAM read + `S1` hash match/write): `2` cycles
     - `top_of_book_engine` (book write + registered BBO sample): `2` cycles
     - `risk_gate_and_csr` evaluation + `u_ouch_fifo` FWFT presentation: `2` cycles
2. **SymbiYosys Unbounded Formal Proofs (`yices-smt2`):**
   - `formal/skid.sby` (`prove` depth 12 + `cover`): Proves `axis_skid_buffer` never drops, duplicates, or reorders beats across arbitrary downstream `m_ready` stalls and keeps `s_ready` independent of `m_ready`.
   - `formal/risk_gate.sby` (`prove` depth 14 + `cover`): Proves under arbitrary AXI4-Lite register writes and order-book inputs that no new OUCH order can ever commit when `kill_switch == 1`, `engine_enable == 0`, `qty == 0`, `qty > max_order_qty`, `price` is outside `[min_price, max_price]`, `exposure_shares > max_pos_shares`, or `cooldown_cnt != 0`.
3. **Xilinx 7-Series Synthesis (`yosys` `synth_xilinx -family xc7 -noiopad`):**
   - Ran `check` (`0 problems`) and mapped `itch_tick_to_trade_top` cleanly:

| Module | LUTs + INV | FFs | CARRY4 | BRAM (`RAMB36E1`) |
| :--- | :---: | :---: | :---: | :---: |
| `moldudp64_deframer` | 1,126 | 384 | 49 | 0 |
| `itch50_decoder` | 512 | 544 | 17 | 0 |
| `order_table_ht` | 3,383 | 1,689 | 22 | **8** |
| `top_of_book_engine` (4 symbols x 8 levels) | 14,308 | 4,392 | 532 | 0 |
| `risk_gate_and_csr` | 1,489 | 983 | 82 | 0 |
| `sync_fifo_fwft` + 2x `axis_skid_buffer` | 1,190 | 3,033 | 4 | 0 |
| **Total (`itch_tick_to_trade_top`)** | **22,008** | **11,025** | **706** | **8** |

*(Top-level total includes 69 `MUXF7`, 28 `MUXF8`, and 1 `BUFG` reported in `sim_build/synth_summary.txt`.)*

## AXI4-Lite CSR Map (`risk_gate_and_csr.sv`)

| Offset | Register | Access | Description |
| :--- | :--- | :---: | :--- |
| `0x00` | `CTRL` | RW | `[0]` engine_enable, `[1]` kill_switch, `[2]` self-clearing clear_book |
| `0x04` | `IMBALANCE_SHIFT` | RW | Right-shift ratio (`2` => 4:1 top-of-book imbalance trigger) |
| `0x08` | `ORDER_QTY` | RW | Target clip size (`100`) |
| `0x0C` | `MAX_ORDER_QTY` | RW | Max single-order share cap (`500`) |
| `0x10` / `0x14` | `MIN_PRICE` / `MAX_PRICE` | RW | Price collar bounds (1e-4 fixed-point ticks) |
| `0x18` | `MAX_SPREAD` | RW | Max bid-ask spread allowed to trigger (`10_0000`) |
| `0x1C` / `0x20` | `MAX_POS_SHARES` / `MIN_GAP_CYCLES` | RW | Cumulative share cap and rate-limit cooldown |
| `0x24..0x40` | `SYM0..SYM3` (`HI`/`LO`) | RW | Watchlist 64-bit ASCII tickers (default `AAPL`, `NVDA`, `MSFT`, `AMD`) |
| `0x44..0x58` | `STAT_*` | RO | `PKTS`, `SEQ_GAPS`, `DECODED`, `IGNORED`, `ORDERS_SENT`, `RISK_REJECTS` |
| `0x5C..0x68` | `LAST_REJECT_MASK`, `EXPOSURE`, `SYM0_BBO` | RO | Reject reason bitmask, exposure shares, live Sym0 best bid/ask |

## Running It

Requires `python` plus `iverilog`, `vvp`, `sby`, and `yosys` in `PATH` (or `OSS_CAD_SUITE` pointing to your OSS CAD Suite directory):

```bash
python run_all.py
```

More details on the sliding shifter, BRAM valid-bit split, and RAW bypass are in [NOTES.md](NOTES.md).
