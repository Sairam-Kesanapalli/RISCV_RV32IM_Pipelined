#!/usr/bin/env python3
"""Check register updates and stores for a completed shared-address DV run."""

import argparse
import subprocess
import sys
from pathlib import Path

from compare_store_traces import compare_stores, read_spike_stores
from rtl_log_to_trace_csv import parse_rtl_log
from spike_log_to_trace_csv import parse_spike_log


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("spike_log", type=Path)
    parser.add_argument("rtl_log", type=Path)
    parser.add_argument("--tohost", required=True, type=lambda value: int(value, 16),
                        help="hex address passed to the DV testbench as +TOHOST")
    parser.add_argument("--riscv-dv", required=True, type=Path, help="riscv-dv checkout")
    parser.add_argument("--output-dir", required=True, type=Path, help="write both CSVs here")
    args = parser.parse_args()
    if not 0 <= args.tohost <= 0xffffffff or args.tohost % 4:
        parser.error("--tohost must be an aligned RV32 address")

    try:
        spike = read_spike_stores(args.spike_log, args.tohost, entry=0x80000000)
        stores_match = compare_stores(spike.stores, args.rtl_log)
        args.output_dir.mkdir(parents=True, exist_ok=True)
        spike_csv = args.output_dir / "spike.csv"
        rtl_csv = args.output_dir / "rtl.csv"
        parse_spike_log(args.spike_log, spike_csv, base=0,
                        first_line=spike.first_line, last_line=spike.last_line)
        parse_rtl_log(args.rtl_log, rtl_csv)

        result = subprocess.run(
            [sys.executable, str(args.riscv_dv / "scripts" / "instr_trace_compare.py"),
             "--csv_file_1", str(spike_csv), "--csv_name_1", "Spike",
             "--csv_file_2", str(rtl_csv), "--csv_name_2", "RTL"],
            stdout=subprocess.PIPE, text=True,
        )
        print(result.stdout, end="")
        # The upstream CLI prints a verdict but can exit 0 on a mismatch.
        verdict = result.stdout.rstrip().rsplit("\n", 1)[-1]
        registers_match = result.returncode == 0 and verdict.startswith("[PASSED]:")
        return 0 if stores_match and registers_match else 1
    except (OSError, ValueError) as error:
        print(f"[DV COMPARE FAIL] {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
