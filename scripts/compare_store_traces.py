#!/usr/bin/env python3
"""Compare aligned RV32IM stores in a Spike commit log and a DV RTL log."""

import argparse
import re
import sys
from dataclasses import dataclass
from itertools import zip_longest
from pathlib import Path

from spike_log_to_trace_csv import INSTR_RE

SPIKE_COMMIT = re.compile(
    r"^core\s+0:\s+[0-3]\s+0x([0-9a-f]+)\s+\(0x([0-9a-f]+)\)(.*)$"
)
SPIKE_WRITE = re.compile(r"\bmem\s+0x([0-9a-f]+)\s+0x([0-9a-f]+)\b")
RTL_WRITE = re.compile(
    r"MEM_WRITE: pc=0x([0-9a-f]{8}) addr=0x([0-9a-f]{8}) "
    r"data=0x([0-9a-f]{8}) mask=([01]{4})"
)
STORE_BYTES = {0: 1, 1: 2, 2: 4}


@dataclass(frozen=True)
class Store:
    pc: int
    address: int
    writes: tuple

    def describe(self):
        changes = ", ".join(f"[0x{addr:08x}]=0x{value:02x}" for addr, value in self.writes)
        return f"pc=0x{self.pc:08x} addr=0x{self.address:08x} bytes={changes or '(none)'}"


@dataclass
class SpikeTrace:
    stores: list
    first_line: int
    last_line: int


def read_spike_stores(path, tohost, entry=None):
    stores = []
    first_line = 1 if entry is None else None
    with path.open() as log:
        for line_number, line in enumerate(log, 1):
            if first_line is None:
                instruction_line = INSTR_RE.match(line)
                if instruction_line and int(instruction_line.group("pc"), 16) == entry:
                    first_line = line_number
                continue

            commit = SPIKE_COMMIT.match(line)
            if commit is None:
                continue

            pc, instruction = (int(field, 16) for field in commit.group(1, 2))
            writes = SPIKE_WRITE.findall(commit.group(3))
            is_store = (instruction & 0x7f) == 0x23
            if not is_store and not writes:
                continue

            width = STORE_BYTES.get((instruction >> 12) & 7)
            if not is_store or width is None or len(writes) != 1:
                raise ValueError(f"{path}:{line_number}: expected one RV32IM store write")

            address, value = (int(field, 16) for field in writes[0])
            if address % width:
                raise ValueError(f"{path}:{line_number}: misaligned store at 0x{address:08x}")

            byte_writes = tuple(
                (address + offset, (value >> (8 * offset)) & 0xff)
                for offset in range(width)
            )
            stores.append(Store(pc, address, byte_writes))
            if address == tohost and width == 4 and value != 0:
                if value != 1:
                    raise ValueError(f"{path}:{line_number}: tohost reported 0x{value:08x}")
                return SpikeTrace(stores, first_line, line_number)

    if first_line is None:
        raise ValueError(f"{path}: missing entry point 0x{entry:08x}")
    raise ValueError(f"{path}: missing successful word store to tohost at 0x{tohost:08x}")


def read_rtl_stores(path):
    with path.open() as log:
        for line_number, line in enumerate(log, 1):
            line = line.strip()
            if not line.startswith("MEM_WRITE:"):
                continue

            write = RTL_WRITE.fullmatch(line)
            if write is None:
                raise ValueError(f"{path}:{line_number}: malformed or unknown MEM_WRITE fields")

            pc, address, data = (int(field, 16) for field in write.group(1, 2, 3))
            mask = int(write.group(4), 2)
            word_address = address & ~3
            byte_writes = tuple(
                (word_address + lane, (data >> (8 * lane)) & 0xff)
                for lane in range(4)
                if mask & (1 << lane)
            )
            yield Store(pc, address, byte_writes)


def compare_stores(expected_stores, rtl_log):
    for index, (expected, actual) in enumerate(
        zip_longest(expected_stores, read_rtl_stores(rtl_log)), 1
    ):
        if expected != actual:
            print(f"[STORE FAIL] Store #{index}", file=sys.stderr)
            print("  Spike: " + (expected.describe() if expected else "(no store)"),
                  file=sys.stderr)
            print("  RTL:   " + (actual.describe() if actual else "(no store)"),
                  file=sys.stderr)
            return False

    print(f"[STORE PASS] {len(expected_stores)} stores matched through tohost")
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("spike_log", type=Path, help="Spike output with --log-commits")
    parser.add_argument("rtl_log", type=Path, help="DV testbench rtl_trace.log")
    parser.add_argument("--tohost", required=True, type=lambda value: int(value, 16),
                        help="hex address passed to the DV testbench as +TOHOST")
    args = parser.parse_args()
    if not 0 <= args.tohost <= 0xffffffff or args.tohost % 4:
        parser.error("--tohost must be an aligned RV32 address")

    try:
        spike = read_spike_stores(args.spike_log, args.tohost)
        return 0 if compare_stores(spike.stores, args.rtl_log) else 1
    except (OSError, ValueError) as error:
        print(f"[STORE FAIL] {error}", file=sys.stderr)
        return 1

if __name__ == "__main__":
    sys.exit(main())
