"""Synthesize itch_tick_to_trade_top for Xilinx 7-Series (xc7) using Yosys."""

import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def find_oss_cad_env() -> dict:
    env = os.environ.copy()
    if shutil.which("yosys", path=env.get("PATH")):
        return env

    candidates = []
    if env.get("OSS_CAD_SUITE"):
        candidates.append(Path(env["OSS_CAD_SUITE"]))
    candidates.extend([ROOT.parent / "tools" / "oss-cad-suite", Path.home() / "oss-cad-suite"])

    for base in candidates:
        bin_dir = base / "bin"
        lib_dir = base / "lib"
        if (bin_dir / "yosys.exe").exists() or (bin_dir / "yosys").exists():
            sep = os.pathsep
            extra = [str(bin_dir)] + ([str(lib_dir)] if lib_dir.exists() else [])
            env["YOSYSHQ_ROOT"] = str(base)
            env["PATH"] = sep.join(extra) + sep + env.get("PATH", "")
            return env

    raise RuntimeError("yosys not found in PATH or OSS_CAD_SUITE.")


def main() -> int:
    env = find_oss_cad_env()
    yosys = shutil.which("yosys", path=env["PATH"])
    assert yosys is not None

    rtl_files = [
        "rtl/axis_skid_buffer.sv",
        "rtl/sync_fifo_fwft.sv",
        "rtl/moldudp64_deframer.sv",
        "rtl/itch50_decoder.sv",
        "rtl/order_table_ht.sv",
        "rtl/tob_symbol_book.sv",
        "rtl/top_of_book_engine.sv",
        "rtl/risk_gate_and_csr.sv",
        "rtl/itch_tick_to_trade_top.sv",
    ]
    script = (
        f"read_verilog -sv {' '.join(rtl_files)}; "
        "synth_xilinx -family xc7 -noiopad -top itch_tick_to_trade_top; "
        "check; "
        "stat"
    )

    build_dir = ROOT / "sim_build"
    build_dir.mkdir(exist_ok=True)
    res = subprocess.run([yosys, "-p", script], cwd=ROOT, env=env, capture_output=True, text=True)
    (build_dir / "synth_summary.txt").write_text(res.stdout + "\n" + res.stderr)

    if res.returncode != 0:
        print(res.stdout[-2000:])
        print(res.stderr[-2000:])
        return 1

    # Extract final total design hierarchy stat block (avoiding double-counting submodules)
    idx = res.stdout.rfind("=== design hierarchy ===")
    stat_tail = res.stdout[idx:] if idx >= 0 else res.stdout[-1500:]
    # Slice from the total cell count block inside design hierarchy
    cell_idx = stat_tail.rfind("cells")
    totals_block = stat_tail[cell_idx:] if cell_idx >= 0 else stat_tail
    print(stat_tail)

    ramb18 = sum(int(m) for m in re.findall(r"(\d+)\s+RAMB18E1", totals_block))
    ramb36 = sum(int(m) for m in re.findall(r"(\d+)\s+RAMB36E1", totals_block))
    total_ramb = ramb18 + ramb36
    if total_ramb < 4:
        print(f"ERROR: Expected >= 4 Block RAM primitives (RAMB18E1/RAMB36E1), found {total_ramb}.")
        return 1
    if "Found and reported 0 problems." not in res.stdout:
        print("ERROR: Yosys CHECK pass reported warnings/problems.")
        return 1

    print(f"Synthesis OK: inferred {ramb36} RAMB36E1 + {ramb18} RAMB18E1 Block RAMs.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
