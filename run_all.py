"""End-to-end verification & synthesis runner for itch50-tick-to-trade."""

import os
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent


def find_oss_cad_env() -> dict:
    env = os.environ.copy()
    if all(shutil.which(cmd, path=env.get("PATH")) for cmd in ("iverilog", "vvp", "sby", "yosys")):
        return env

    candidates = []
    if env.get("OSS_CAD_SUITE"):
        candidates.append(Path(env["OSS_CAD_SUITE"]))
    candidates.extend([ROOT.parent / "tools" / "oss-cad-suite", Path.home() / "oss-cad-suite"])

    for base in candidates:
        bin_dir = base / "bin"
        lib_dir = base / "lib"
        if (bin_dir / "iverilog.exe").exists() or (bin_dir / "iverilog").exists():
            sep = os.pathsep
            extra = [str(bin_dir)] + ([str(lib_dir)] if lib_dir.exists() else [])
            env["YOSYSHQ_ROOT"] = str(base)
            env["PATH"] = sep.join(extra) + sep + env.get("PATH", "")
            return env

    raise RuntimeError("OSS CAD Suite tools not found in PATH or OSS_CAD_SUITE.")


def tool(cmd: str, env: dict) -> str:
    resolved = shutil.which(cmd, path=env.get("PATH"))
    if not resolved:
        raise RuntimeError(f"Missing required tool: {cmd}")
    return resolved


def main() -> int:
    env = find_oss_cad_env()
    build_dir = ROOT / "sim_build"
    build_dir.mkdir(exist_ok=True)

    print("=== [1/4] Generating Golden MoldUDP64 / ITCH-5.0 Traffic ===")
    r1 = subprocess.run([sys.executable, str(ROOT / "sim" / "exchange_golden.py")], cwd=ROOT, env=env)
    if r1.returncode != 0:
        return 1

    print("\n=== [2/4] Compiling & Running SystemVerilog Pipeline Simulation ===")
    vvp_out = build_dir / "tb_tick_to_trade.vvp"
    rtl = [
        str(ROOT / "rtl" / f)
        for f in (
            "axis_skid_buffer.sv",
            "sync_fifo_fwft.sv",
            "moldudp64_deframer.sv",
            "itch50_decoder.sv",
            "order_table_ht.sv",
            "tob_symbol_book.sv",
            "top_of_book_engine.sv",
            "risk_gate_and_csr.sv",
            "itch_tick_to_trade_top.sv",
        )
    ]
    comp = subprocess.run(
        [tool("iverilog", env), "-g2012", "-Wall", "-o", str(vvp_out), *rtl, str(ROOT / "tb" / "tb_tick_to_trade.sv")],
        cwd=ROOT,
        env=env,
    )
    if comp.returncode != 0:
        return 1
    sim = subprocess.run([tool("vvp", env), str(vvp_out)], cwd=ROOT, env=env)
    if sim.returncode != 0:
        return 1

    print("\n=== [3/4] Running SymbiYosys Formal Proofs (skid.sby & risk_gate.sby) ===")
    formal_dir = ROOT / "formal"
    for sby_file in ("skid.sby", "risk_gate.sby"):
        r_sby = subprocess.run([tool("sby", env), "-f", sby_file], cwd=formal_dir, env=env)
        if r_sby.returncode != 0:
            print(f"Formal check {sby_file} failed.")
            return 1

    print("\n=== [4/4] Running Yosys Xilinx 7-Series (xc7) Synthesis ===")
    r_syn = subprocess.run([sys.executable, str(ROOT / "synth" / "run_synth.py")], cwd=ROOT, env=env)
    if r_syn.returncode != 0:
        return 1

    print("\nALL 4 STAGES PASSED (Golden Sim + 2 Formal Proofs + Xilinx 7-Series Synthesis).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
