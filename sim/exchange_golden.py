"""Deterministic MoldUDP64 + ITCH-5.0 packet generator & golden reference engine.

Generates packed binary network frames (64-bit AXI4-Stream beats) and simulates
the exact order hash table, 8-level per-symbol price book, imbalance detector,
and 5-gate pre-trade risk engine to produce golden test vectors.
"""

from __future__ import annotations

import random
import struct
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BUILD = ROOT / "sim_build"

SYMBOLS = [b"AAPL    ", b"NVDA    ", b"MSFT    ", b"AMD     "]
UNWATCHED = [b"TSLA    ", b"GOOG    "]

# Matches default reset CSRs in rtl/risk_gate_and_csr.sv
CFG = {
    "imbalance_shift": 2,          # 4:1 ratio
    "order_qty": 100,
    "max_order_qty": 500,
    "min_price": 100_0000,         # $100.0000
    "max_price": 300_0000,         # $300.0000
    "max_spread": 10_0000,         # $10.0000
    "max_pos_shares": 10000,
}


def enc_add(ts: int, ref: int, side: bytes, shares: int, stock: bytes, price: int) -> bytes:
    ts_hi = (ts >> 32) & 0xFFFF
    ts_lo = ts & 0xFFFFFFFF
    return struct.pack(">BHHHIQ1sI8sI", ord("A"), 1, 0, ts_hi, ts_lo, ref, side, shares, stock, price)


def enc_exec(ts: int, ref: int, shares: int, match_num: int = 99) -> bytes:
    ts_hi = (ts >> 32) & 0xFFFF
    ts_lo = ts & 0xFFFFFFFF
    return struct.pack(">BHHHIQIQ", ord("E"), 1, 0, ts_hi, ts_lo, ref, shares, match_num)


def enc_cancel(ts: int, ref: int, shares: int) -> bytes:
    ts_hi = (ts >> 32) & 0xFFFF
    ts_lo = ts & 0xFFFFFFFF
    return struct.pack(">BHHHIQI", ord("X"), 1, 0, ts_hi, ts_lo, ref, shares)


def enc_delete(ts: int, ref: int) -> bytes:
    ts_hi = (ts >> 32) & 0xFFFF
    ts_lo = ts & 0xFFFFFFFF
    return struct.pack(">BHHHIQ", ord("D"), 1, 0, ts_hi, ts_lo, ref)


def enc_replace(ts: int, orig_ref: int, new_ref: int, shares: int, price: int) -> bytes:
    ts_hi = (ts >> 32) & 0xFFFF
    ts_lo = ts & 0xFFFFFFFF
    return struct.pack(">BHHHIQQII", ord("U"), 1, 0, ts_hi, ts_lo, orig_ref, new_ref, shares, price)


def enc_system(ts: int, event_code: bytes = b"S") -> bytes:
    ts_hi = (ts >> 32) & 0xFFFF
    ts_lo = ts & 0xFFFFFFFF
    return struct.pack(">BHHHI1s", ord("S"), 0, 0, ts_hi, ts_lo, event_code)


def enc_moldudp64(session: bytes, seq: int, msgs: list[bytes]) -> bytes:
    hdr = struct.pack(">10sQH", session, seq, len(msgs))
    body = b"".join(struct.pack(">H", len(m)) + m for m in msgs)
    return hdr + body


def packet_to_axis_beats(pkt: bytes) -> list[tuple[int, int, int]]:
    """Convert raw bytes into big-endian 64-bit AXI4-Stream beats (tdata, tkeep, tlast)."""
    beats = []
    n = len(pkt)
    for off in range(0, n, 8):
        chunk = pkt[off : off + 8]
        valid_len = len(chunk)
        padded = chunk + b"\x00" * (8 - valid_len)
        tdata = int.from_bytes(padded, "big")
        tkeep = ((0xFF << (8 - valid_len)) & 0xFF)
        tlast = 1 if (off + 8 >= n) else 0
        beats.append((tdata, tkeep, tlast))
    return beats


def hash8(ref: int) -> int:
    h = 0
    for shift in range(0, 64, 8):
        h ^= (ref >> shift) & 0xFF
    return h


class GoldenEngine:
    def __init__(self) -> None:
        self.sets: list[list[dict | None]] = [[None, None, None, None] for _ in range(256)]
        self.bids: list[list[list[int] | None]] = [[None] * 8 for _ in range(4)]
        self.asks: list[list[list[int] | None]] = [[None] * 8 for _ in range(4)]
        self.last_trig: list[tuple[int, int] | None] = [None] * 4
        self.exposure = 0
        self.orders: list[tuple[int, int, int, int]] = []  # (sym, is_buy, qty, price)

        self.expected_seq = None
        self.stat_packets = 0
        self.stat_seq_gaps = 0
        self.stat_decoded = 0
        self.stat_ignored = 0
        self.stat_orders_sent = 0
        self.stat_risk_rejects = 0

    def _find_order(self, ref: int) -> tuple[int, int, dict] | None:
        s = hash8(ref)
        for w, entry in enumerate(self.sets[s]):
            if entry is not None and entry["ref"] == ref:
                return s, w, entry
        return None

    def _update_book(self, sym: int, is_buy: int, is_add: bool, price: int, delta: int, kill_switch: bool) -> None:
        if delta == 0:
            return
        levels = self.bids[sym] if is_buy else self.asks[sym]

        hit_idx = None
        free_idx = None
        worst_idx = 0
        worst_px = 0xFFFFFFFF if is_buy else 0

        for idx in range(7, -1, -1):
            lv = levels[idx]
            if lv is not None and lv[0] == price:
                hit_idx = idx
            if lv is None:
                free_idx = idx
            if lv is not None:
                if (is_buy and lv[0] <= worst_px) or (not is_buy and lv[0] >= worst_px):
                    worst_px = lv[0]
                    worst_idx = idx

        if is_add:
            if hit_idx is not None:
                levels[hit_idx][1] += delta
            elif free_idx is not None:
                levels[free_idx] = [price, delta]
            elif (is_buy and price > worst_px) or (not is_buy and price < worst_px):
                levels[worst_idx] = [price, delta]
        else:
            if hit_idx is not None:
                if levels[hit_idx][1] <= delta:
                    levels[hit_idx] = None
                else:
                    levels[hit_idx][1] -= delta

        self._eval_risk(sym, kill_switch)

    def bbo(self, sym: int) -> tuple[tuple[int, int] | None, tuple[int, int] | None]:
        best_b = None
        for lv in self.bids[sym]:
            if lv is not None and (best_b is None or lv[0] > best_b[0]):
                best_b = (lv[0], lv[1])
        best_a = None
        for lv in self.asks[sym]:
            if lv is not None and (best_a is None or lv[0] < best_a[0]):
                best_a = (lv[0], lv[1])
        return best_b, best_a

    def _eval_risk(self, sym: int, kill_switch: bool) -> None:
        best_b, best_a = self.bbo(sym)
        if best_b is None or best_a is None:
            return
        bid_px, bid_qty = best_b
        ask_px, ask_qty = best_a
        if not (bid_px < ask_px and (ask_px - bid_px) <= CFG["max_spread"]):
            return

        shift = CFG["imbalance_shift"]
        buy_imb = ask_qty > 0 and (bid_qty >> shift) >= ask_qty
        sell_imb = bid_qty > 0 and (ask_qty >> shift) >= bid_qty
        if not (buy_imb or sell_imb):
            return

        is_buy = 1 if buy_imb else 0
        px = ask_px if buy_imb else bid_px
        raw_qty = ask_qty if buy_imb else bid_qty
        qty = min(raw_qty, CFG["order_qty"])

        if self.last_trig[sym] == (is_buy, px):
            return

        chk_ok = (
            (not kill_switch)
            and (0 < qty <= CFG["max_order_qty"])
            and (CFG["min_price"] <= px <= CFG["max_price"])
            and ((self.exposure + qty) <= CFG["max_pos_shares"])
        )
        if chk_ok:
            self.orders.append((sym, is_buy, qty, px))
            self.exposure += qty
            self.last_trig[sym] = (is_buy, px)
            self.stat_orders_sent += 1
        else:
            self.stat_risk_rejects += 1

    def process_packet(self, seq: int, msgs: list[bytes], kill_switch: bool) -> None:
        self.stat_packets += 1
        if self.expected_seq is not None and seq != self.expected_seq:
            self.stat_seq_gaps += 1
        self.expected_seq = seq + len(msgs)

        for raw in msgs:
            mtype = chr(raw[0])
            if mtype == "A" and len(raw) == 36:
                _, _, _, _, _, ref, side, shares, stock, price = struct.unpack(">BHHHIQ1sI8sI", raw)
                if stock in SYMBOLS and side in (b"B", b"S"):
                    self.stat_decoded += 1
                    sym = SYMBOLS.index(stock)
                    is_buy = 1 if side == b"B" else 0
                    s = hash8(ref)
                    free_w = next((w for w, e in enumerate(self.sets[s]) if e is None), None)
                    if free_w is not None:
                        self.sets[s][free_w] = {
                            "ref": ref,
                            "price": price,
                            "qty": shares,
                            "sym": sym,
                            "is_buy": is_buy,
                        }
                        self._update_book(sym, is_buy, True, price, shares, kill_switch)
                else:
                    self.stat_ignored += 1
            elif mtype == "E" and len(raw) == 31:
                self.stat_decoded += 1
                _, _, _, _, _, ref, shares, _ = struct.unpack(">BHHHIQIQ", raw)
                found = self._find_order(ref)
                if found is not None:
                    s, w, entry = found
                    sub = min(entry["qty"], shares)
                    sym, is_buy, px = entry["sym"], entry["is_buy"], entry["price"]
                    if shares >= entry["qty"]:
                        self.sets[s][w] = None
                    else:
                        entry["qty"] -= sub
                    self._update_book(sym, is_buy, False, px, sub, kill_switch)
            elif mtype == "X" and len(raw) == 23:
                self.stat_decoded += 1
                _, _, _, _, _, ref, shares = struct.unpack(">BHHHIQI", raw)
                found = self._find_order(ref)
                if found is not None:
                    s, w, entry = found
                    sub = min(entry["qty"], shares)
                    sym, is_buy, px = entry["sym"], entry["is_buy"], entry["price"]
                    if shares >= entry["qty"]:
                        self.sets[s][w] = None
                    else:
                        entry["qty"] -= sub
                    self._update_book(sym, is_buy, False, px, sub, kill_switch)
            elif mtype == "D" and len(raw) == 19:
                self.stat_decoded += 1
                _, _, _, _, _, ref = struct.unpack(">BHHHIQ", raw)
                found = self._find_order(ref)
                if found is not None:
                    s, w, entry = found
                    sym, is_buy, px, qty = entry["sym"], entry["is_buy"], entry["price"], entry["qty"]
                    self.sets[s][w] = None
                    self._update_book(sym, is_buy, False, px, qty, kill_switch)
            elif mtype == "U" and len(raw) == 35:
                self.stat_decoded += 1
                _, _, _, _, _, orig_ref, new_ref, new_shares, new_price = struct.unpack(">BHHHIQQII", raw)
                found = self._find_order(orig_ref)
                if found is not None:
                    s, w, entry = found
                    sym, is_buy, old_px, old_qty = entry["sym"], entry["is_buy"], entry["price"], entry["qty"]
                    self.sets[s][w] = None
                    self._update_book(sym, is_buy, False, old_px, old_qty, kill_switch)

                    s_new = hash8(new_ref)
                    free_w = next((ww for ww, ee in enumerate(self.sets[s_new]) if ee is None), None)
                    if free_w is not None:
                        self.sets[s_new][free_w] = {
                            "ref": new_ref,
                            "price": new_price,
                            "qty": new_shares,
                            "sym": sym,
                            "is_buy": is_buy,
                        }
                        self._update_book(sym, is_buy, True, new_price, new_shares, kill_switch)
            else:
                self.stat_ignored += 1


def generate() -> None:
    BUILD.mkdir(parents=True, exist_ok=True)
    rng = random.Random(20261218)
    session = b"IITJ_ITCH1"

    packets_meta: list[tuple[int, list[bytes], bool]] = []
    seq = 1
    ts = 1_000_000
    next_ref = 1000
    active_refs: list[tuple[int, int, int, int]] = []  # (ref, sym, side_idx, price)

    def add_pkt(msgs: list[bytes], kill_sw: bool = False, custom_seq: int | None = None) -> None:
        nonlocal seq
        pkt_seq = seq if custom_seq is None else custom_seq
        packets_meta.append((pkt_seq, msgs, kill_sw))
        seq = pkt_seq + len(msgs)

    # 1. System event message (ignored by book)
    add_pkt([enc_system(ts)])
    ts += 100

    # 2. Directed RAW hazard & multi-message unaligned packed frame
    r1, r2, r3 = 100, 101, 102
    add_pkt([
        enc_add(ts, r1, b"B", 500, SYMBOLS[0], 150_0000),
        enc_exec(ts + 1, r1, 100),                  # consecutive RAW Add -> Exec on same ref
        enc_add(ts + 2, r2, b"S", 100, SYMBOLS[0], 150_1000),  # triggers AAPL Buy imbalance!
    ])
    ts += 500

    # 3. Directed Add -> Replace RAW hazard + Level 1 wipeout promotion
    add_pkt([
        enc_add(ts, r3, b"S", 600, SYMBOLS[1], 200_5000),
        enc_replace(ts + 1, r3, 103, 550, 200_2000),  # immediate Replace on r3
        enc_add(ts + 2, 104, b"B", 120, SYMBOLS[1], 200_0000), # NVDA Sell imbalance!
    ])
    ts += 500

    # 4. Unwatched symbol + collar rejection tests (below $100 and above $300)
    add_pkt([
        enc_add(ts, 105, b"B", 500, UNWATCHED[0], 250_0000),
        enc_add(ts + 1, 106, b"B", 800, SYMBOLS[2], 75_0000),
        enc_add(ts + 2, 107, b"S", 100, SYMBOLS[2], 75_2000),  # fails min_price collar ($75 < $100)
        enc_add(ts + 3, 108, b"B", 800, SYMBOLS[3], 340_0000),
        enc_add(ts + 4, 109, b"S", 100, SYMBOLS[3], 340_5000), # fails max_price collar ($340 > $300)
    ])
    ts += 500

    # 5. Seeded random stream up to packet 99 (including 1 intentional seq gap at packet 40)
    base_prices = [150_0000, 200_0000, 180_0000, 120_0000]
    for pkt_idx in range(4, 100):
        n_msgs = rng.randint(1, 4)
        msgs = []
        for _ in range(n_msgs):
            ts += rng.randint(10, 80)
            choice = rng.random()
            if choice < 0.55 or len(active_refs) < 8:
                sym = rng.randint(0, 3)
                is_buy = rng.randint(0, 1)
                side = b"B" if is_buy else b"S"
                tick_off = (rng.randint(1, 4)) * 1000
                px = base_prices[sym] + (-tick_off if is_buy else tick_off)
                shares = rng.choice([50, 100, 200, 450, 600])
                stock = SYMBOLS[sym] if rng.random() > 0.1 else rng.choice(UNWATCHED)
                ref = next_ref
                next_ref += 1
                msgs.append(enc_add(ts, ref, side, shares, stock, px))
                if stock in SYMBOLS:
                    active_refs.append((ref, sym, is_buy, px))
            elif choice < 0.72:
                idx = rng.randrange(len(active_refs))
                ref, _, _, _ = active_refs[idx]
                msgs.append(enc_exec(ts, ref, rng.choice([50, 100])))
            elif choice < 0.85:
                idx = rng.randrange(len(active_refs))
                ref, _, _, _ = active_refs[idx]
                msgs.append(enc_cancel(ts, ref, 50))
            elif choice < 0.93:
                idx = rng.randrange(len(active_refs))
                ref, _, _, _ = active_refs.pop(idx)
                msgs.append(enc_delete(ts, ref))
            else:
                idx = rng.randrange(len(active_refs))
                old_ref, sym, is_buy, old_px = active_refs[idx]
                new_ref = next_ref
                next_ref += 1
                step_px = rng.choice([-1000, 0, 1000])
                new_px = old_px + step_px
                if is_buy and new_px >= base_prices[sym]:
                    new_px = base_prices[sym] - 1000
                elif (not is_buy) and new_px <= base_prices[sym]:
                    new_px = base_prices[sym] + 1000
                new_sh = rng.choice([100, 300, 600])
                msgs.append(enc_replace(ts, old_ref, new_ref, new_sh, new_px))
                active_refs[idx] = (new_ref, sym, is_buy, new_px)

        custom = (seq + 5) if pkt_idx == 40 else None
        add_pkt(msgs, kill_sw=False, custom_seq=custom)

    # 6. Kill-switch window: packets 100..115 (hardware blocks all triggers)
    for k_idx in range(16):
        ts += 100
        sym = k_idx % 4
        px_b = base_prices[sym] - 500
        px_a = base_prices[sym] + 500
        ref_b = next_ref
        ref_a = next_ref + 1
        next_ref += 2
        add_pkt([
            enc_add(ts, ref_b, b"B", 1200, SYMBOLS[sym], px_b),
            enc_add(ts + 1, ref_a, b"S", 80, SYMBOLS[sym], px_a),
        ], kill_sw=True)

    # 7. Post-kill-switch recovery packets 116..159 (incl. single-msg latency probe at pkt 155)
    for r_idx in range(116, 160):
        ts += 100
        if r_idx == 154:
            # Prime AAPL top bid cleanly inside the spread before packet 155
            ref_b = next_ref
            next_ref += 1
            add_pkt([enc_add(ts, ref_b, b"B", 2000, SYMBOLS[0], 150_0000)], kill_sw=False)
        elif r_idx == 155:
            # Single-message packet that narrows spread and triggers an AAPL Buy order
            ref_a = next_ref
            next_ref += 1
            add_pkt([enc_add(ts, ref_a, b"S", 75, SYMBOLS[0], 150_0200)], kill_sw=False)
        else:
            sym = r_idx % 4
            ref_b = next_ref
            ref_a = next_ref + 1
            next_ref += 2
            px_b = base_prices[sym] - 400 + (r_idx % 3) * 100
            px_a = base_prices[sym] + 400 - (r_idx % 3) * 100
            if sym == 0:
                # Keep AAPL away from 150_0000/150_0200 so packet 155 always improves BBO
                px_b = base_prices[0] - 800 + (r_idx % 3) * 100
                px_a = base_prices[0] + 800 - (r_idx % 3) * 100
            add_pkt([
                enc_add(ts, ref_b, b"B", 900, SYMBOLS[sym], px_b),
                enc_add(ts + 1, ref_a, b"S", 90, SYMBOLS[sym], px_a),
            ], kill_sw=False)

    engine = GoldenEngine()
    pkt_lines: list[str] = []
    for pkt_idx, (pkt_seq, msgs, kill_sw) in enumerate(packets_meta):
        engine.process_packet(pkt_seq, msgs, kill_sw)
        raw_pkt = enc_moldudp64(session, pkt_seq, msgs)
        for tdata, tkeep, tlast in packet_to_axis_beats(raw_pkt):
            # Space-separated fields (underscores are ignored by Verilog %x)
            pkt_lines.append(f"{pkt_idx:03x} {1 if kill_sw else 0} {tkeep:02x} {tlast} {tdata:016x}")

    order_lines = [
        f"{sym:01x} {is_buy:01x} {qty:08x} {px:08x}"
        for sym, is_buy, qty, px in engine.orders
    ]

    sym0_bid, sym0_ask = engine.bbo(0)
    sym0_bid_px = sym0_bid[0] if sym0_bid else 0
    sym0_ask_px = sym0_ask[0] if sym0_ask else 0

    (BUILD / "packets.hex").write_text("\n".join(pkt_lines) + "\n")
    (BUILD / "expected_orders.hex").write_text("\n".join(order_lines) + "\n")
    (BUILD / "expected_stats.txt").write_text(
        f"packets={engine.stat_packets}\n"
        f"seq_gaps={engine.stat_seq_gaps}\n"
        f"decoded={engine.stat_decoded}\n"
        f"ignored={engine.stat_ignored}\n"
        f"orders_sent={engine.stat_orders_sent}\n"
        f"risk_rejects={engine.stat_risk_rejects}\n"
        f"exposure={engine.exposure}\n"
        f"sym0_best_bid={sym0_bid_px}\n"
        f"sym0_best_ask={sym0_ask_px}\n"
    )
    print(
        f"Generated {len(packets_meta)} packets ({len(pkt_lines)} AXI beats) | "
        f"decoded={engine.stat_decoded} ignored={engine.stat_ignored} "
        f"orders={engine.stat_orders_sent} rejects={engine.stat_risk_rejects} "
        f"seq_gaps={engine.stat_seq_gaps}"
    )


if __name__ == "__main__":
    generate()
