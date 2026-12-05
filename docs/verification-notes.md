# RV32IM Verification Notes

The RV32IM core has module tests and a software verification testbench (SVT) backed by a Python model. Two hand-written examples exercise the trace path against Spike. The first explains the legacy SVT format. The second verifies shared logical addresses and full ELF image loading in the DV testbench.

## Follow one program through both traces

```text
example.S → GCC → example.elf ┬→ Spike → spike.log → Spike converter → spike.csv
                             └→ .text → program.hex → Icarus/SVT → rtl_trace.log → RTL converter → rtl.csv
                                                                                    Both CSVs → riscv-dv compare
```

GCC built a 32-bit RV32IM ELF linked at `0x80000000`. Spike started there and ran six instructions. For the legacy SVT, objcopy extracted the ELF's `.text` and the bytes were grouped into little-endian 32-bit words for `$readmemh`. SVT loaded them starting at RTL PC zero. Its Python model also produced the expected final state for the SVT checks.

```asm
    auipc x5, 0x1       # x5 points 4 KiB above the first instruction
    addi  x1, x0, 10
    addi  x2, x0, 20
    add   x3, x1, x2
    sw    x3, 0(x5)
    lw    x4, 0(x5)
```

### Raw Spike log

Spike writes a disassembly line followed by a commit line. The `3` on a commit line is the machine-mode privilege level. Here are the first and last two instructions.

```text
core   0: 0x80000000 (0x00001297) auipc   t0, 0x1
core   0: 3 0x80000000 (0x00001297) x5  0x80001000
core   0: 0x80000010 (0x0032a023) sw      gp, 0(t0)
core   0: 3 0x80000010 (0x0032a023) mem 0x80001000 0x0000001e
core   0: 0x80000014 (0x0002a203) lw      tp, 0(t0)
core   0: 3 0x80000014 (0x0002a203) x4  0x0000001e mem 0x80001000
```

### Raw RTL log

The testbench writes an `ALWAYS:` record at writeback for each valid instruction. `CYCLE` tells us when it retired in this simulation. For the store, `rf_wen=0` says to read the actual store data from the `STORE:` line. Its four-bit mask `1111` means the store writes all four byte lanes. The load's `rmask=0x2` is the logged `funct3` for `lw`.

```text
CYCLE: 4
  ALWAYS: pc=0x00000000 instr=0x00001297 rd_addr=x5 rd_wdata=0x00001000 rf_wen=1 pc_next=0x00000004
CYCLE: 8
  ALWAYS: pc=0x00000010 instr=0x0032a023 rd_addr=x0 rd_wdata=0x00001000 rf_wen=0 pc_next=0x00000014
  STORE: addr=0x00001000 wdata=0x0000001e wmask=4'b1111
CYCLE: 9
  ALWAYS: pc=0x00000014 instr=0x0002a203 rd_addr=x4 rd_wdata=0x0000001e rf_wen=1 pc_next=0x00000018
  LOAD: addr=0x00001000 rdata=0x0000001e rmask=0x2
```

### Converted CSV and result

The two CSV files were identical in this run. The converters use ABI names such as `t0` for `x5` and `tp` for `x4`. The RTL converter reads the `ALWAYS:` records. It leaves the `gpr` cell empty when there is no register write, and leaves the disassembly and operand fields empty. Use the ELF disassembly or raw Spike log to connect the instruction bits back to assembly.

```csv
pc,instr,gpr,csr,binary,mode,instr_str,operand,pad
00000000,,t0:00001000,,00001297,3,,,
00000004,,ra:0000000a,,00a00093,3,,,
00000008,,sp:00000014,,01400113,3,,,
0000000c,,gp:0000001e,,002081b3,3,,,
00000010,,,,0032a023,3,,,
00000014,,tp:0000001e,,0002a203,3,,,
```

SVT printed `[SVT PASS]` and reported six retired instructions. The riscv-dv comparator printed `[PASSED]: 5 matched` because there were five register state changes.

## Why the program address changes register values

The local Spike converter subtracts `0x80000000` from every logged PC by default. It also subtracts the base from the destination values of three instructions. The arithmetic wraps to 32 bits.

| Instruction | Value written to the destination | Example with Spike PC `0x80000000` and RTL PC `0` |
| --- | --- | --- |
| `jal x1, 16` | `PC + 4` | Spike writes `0x80000004`. RTL writes `0x00000004`. The jump itself goes to `PC + 16`. |
| `jalr x1, 0(x5)` | `PC + 4` | The saved return address differs by the same amount. The target comes from the register plus immediate, with bit zero cleared. |
| `auipc x5, 0x1` | `PC + 0x1000` | Spike writes `0x80001000`. RTL writes `0x00001000`. Both legacy CSVs show `t0:00001000`. |

The converter adjusts the recorded result after execution. If a later `addi x6, x5, 4` consumes that `auipc` result, Spike still computes `0x80001004` and the RTL still computes `0x00001004`. The converter copies the `addi` value as recorded.

### Shared-address smoke test

The DV testbench now resets at `0x80000000` and loads the complete ELF-derived word image into both memories. The linker gives ELF sections their logical addresses. Objcopy puts those sections at the corresponding offsets in the binary. The testbench loads the resulting hex words by array index. The first word of a plain hex file goes in slot 0. A sparse file can use `@word_index` to position the next word. [DV image loading](../tb/riscv_dv_tb.v#L94)

Each DV memory has 65,536 words. With `addr[17:2]` as the index, the modules map `0x80000000` to slot 0, `0x80000004` to slot 1 and `0x80001000` to slot 1024. The core still uses the full PC and effective addresses in its arithmetic. The DV testbench rejects data accesses and retired instructions outside that window so aliased array slots cannot produce a passing result. It also rejects malformed, empty and oversized word images before releasing reset. [Core reset and fetch](../src/core/rv32im_pipelined.v#L200) · [DV testbench](../tb/riscv_dv_tb.v)

Spike and RTL produced identical CSVs with the local Spike converter set to `--base 0`. The first jump saved its return address, the target consumed it in an `addi`, and a later load read the ELF's initialized data.

| PC | Instruction | Writeback in both CSVs |
| --- | --- | --- |
| `80000000` | `jal x1, target` | `ra:80000004` |
| `80000008` | `addi x6, x1, 8` | `t1:8000000c` |
| `80000014` | `lw x7, 0(x5)` | `t2:1234abcd` |

The RTL retired nine instructions and reported success when it retired a word store of 1 to `tohost` at `0x80001040`. The comparator matched eight register updates. A second RTL run with a two-cycle limit failed the watchdog as expected. [DV completion logic](../tb/riscv_dv_tb.v#L188)

## What a trace comparison can prove about stores

The default comparator follows the ordered general-purpose register state changes. It skips entries with no change, including a repeated write of an already-held value. The CSV retains the PC and instruction bits for locating a mismatch. Testing store address, data and byte lanes directly requires a memory-effects check.

Here, `sw` stores decimal 30 (`0x1e`) and the following `lw` writes 30 to `x4`. An incorrect store that leaves 25 at the load address could surface as `tp:00000019` on the load. The mismatch would point to the load even if the bug started in the store. A store whose effects are never observed by a register update can escape this comparison. The legacy SVT separately checks the first 16 data words against the Python model. This example stores at word index 1024, so the load is what exposes the value in this trace.

Two edits to temporary CSV copies demonstrate the boundary. Changing the store row's PC and instruction word still produced `[PASSED]: 5 matched`. Changing the load's value from `tp:0000001e` to `tp:00000019` produced `[FAILED]: 4 matched, 1 mismatch`, with the mismatch at PC `00000014`. These edits exercise the comparator using the same simulation output.

### Direct store comparison

The DV testbench writes a `MEM_WRITE:` record on the same clock edge that data memory samples its write enable, address, write data and byte enables. Spike's built-in `--log-commits` option prints `mem <address> <value>` for a store. The checker uses Spike's instruction bits to get the store width and the RTL mask to get the enabled lanes. Both become a list of byte addresses and values, which the checker compares in store order along with the PC and effective address.

```text
Spike  core   0: 3 0x80000010 (0x006280a3) mem 0x80001001 0xcd
RTL    MEM_WRITE: pc=0x80000010 addr=0x80001001 data=0xcdcdcdcd mask=0010
Both   [0x80001001]=0xcd
```

The store-only smoke test runs `sb`, `sh` and `sw`, then jumps over a wrong-path store. The matching run reports four writes including the completion store. In a temporary RTL copy, changing the byte enable for the first store from `0010` to `0001` moved the write from `0x80001001` to `0x80001000`. The register comparator still matched all six updates. The store checker failed at PC `0x80000010`, the `sb` itself.

After running the ELF in Spike and completing the DV simulation successfully, pass the same hex `tohost` address to the store checker that you passed to `+TOHOST`. Use the shared-address DV logs.

```bash
spike --isa=rv32im -l --log-commits test.elf > spike.log 2>&1
python3 scripts/compare_store_traces.py spike.log rtl_trace.log --tohost 80001040
```

The checker includes the successful `tohost` write as the final store. In RTL, its write reaches MEM one edge before it retires in WB. When it retires, a younger store can already be in MEM. The monitor excludes writes on that retirement edge so both traces end at the same instruction. The boundary smoke test places another `sw` immediately after the `tohost` store and still matches four writes.

The checker returns a nonzero status for the first mismatch, extra or missing write, or invalid trace record. The check observes the write interface. Checking the RAM contents themselves would require a readback or memory signature. [Write monitor](../tb/riscv_dv_tb.v#L203) · [Store checker](../scripts/compare_store_traces.py)

For a full comparison, run both checks with one command:

```bash
python3 scripts/compare_dv_traces.py spike.log rtl_trace.log \
    --tohost 80001040 --riscv-dv ../../riscv-dv --output-dir compare
```

The command writes both CSVs for inspection. It starts the Spike register trace at the RTL reset address and ends at the same successful `tohost` store used by the store checker. Spike can execute more instructions before its host processes the completion. The comparison excludes that tail and exits nonzero if either check fails, including when the upstream register comparator prints `[FAILED]` with exit status zero. [Combined checker](../scripts/compare_dv_traces.py)

## Decisions already in the core and verification flow

| Decision | Reason and code to revisit |
| --- | --- |
| Use the same ELF on both sides | One build supplies the instruction bits. The legacy SVT takes `.text` only. Generated programs also need the initialized data from the ELF. [Legacy flow](../README.md#compile--co-simulate-custom-assembly) |
| Record valid instructions at writeback | One record carries the retired instruction and its selected register result. Valid bits keep bubbles and flushed slots out of the trace. Stores carry their details through to the logger after writing memory in MEM. [SVT logger](../tb/svt_tb.v#L156) |
| Prefer the newer forwarding result | When two older instructions target the same source register, EX/MEM has the newer value. The other path uses MEM/WB's selected writeback data. [Forwarding](../src/core/rv32im_pipelined.v#L146) |
| Insert a load-use bubble | Freeze fetch and decode while the load advances, so the consumer can use the forwarded load result. A dependent load-to-branch test can exercise this path. [Hazard detection](../src/core/rv32im_pipelined.v#L140) · [Bubble insertion](../src/core/rv32im_pipelined.v#L374) |
| Fetch sequentially and flush on redirects | A taken branch or jump discards younger instructions on the old path. A test can put a visible register write or store on that path and check that it never takes effect. [Fetch and flush](../src/core/rv32im_pipelined.v#L195) |
| Use iterative multiplication and division | The units take multiple cycles, so EX waits for completion and suppresses repeated launches. Division by zero and signed overflow have dedicated result handling. [Pipeline handshake](../src/core/rv32im_pipelined.v#L180) · [M unit](../src/alu/mul_div.v) |
| Use byte enables for subword stores | A byte or halfword store updates selected lanes of a 32-bit word. An aligned word load afterward can expose both the updated bytes and any accidental changes to adjacent lanes. [Byte enable logic](../src/core/rv32im_pipelined.v#L530) · [Data memory](../src/memory/data_mem.v#L26) |
| Keep ISA results and pipeline measurements distinct | Register comparisons can use the same reference for cores with different latencies. RTL counters show where this pipeline spends cycles on load-use stalls, M operations and flushes. [Counters](../src/core/rv32im_pipelined.v#L779) |
| Layer module tests, final-state checks and instruction traces | Module tests isolate failures. SVT checks final PC, registers and selected memory. A retirement trace helps locate a wrong value earlier, even if a later instruction overwrites the register. [Makefile](../Makefile#L66) · [SVT assertions](../tb/svt_tb.v#L50) |

## Decisions in the riscv-dv integration plan

- **Separate DV testbench.** The legacy SVT still runs at PC zero. The [DV testbench](../tb/riscv_dv_tb.v) selects its own reset address and memory depths.
- **Full memory image.** Both memories receive the ELF-derived image so a load can read initialized program data. The duplicated image assumes the program leaves its code unchanged.
- **Explicit end of test.** The DV testbench uses the ELF's `tohost` symbol to identify the completion store. A cycle watchdog catches a hang. This ties the comparison to a run that reached its completion condition.
- **Target settings that match implemented instructions.** Start with aligned RV32IM and a bare program. Enable CSR, trap and other system tests as the corresponding RTL support becomes available.
- **Directed test before random seeds.** Prove the ELF loading, reset address, store/load path and test completion on a program we can inspect instruction by instruction. Then use generated programs to broaden coverage.
- **Replayable regressions.** Record the generator revision, test, seed and options. Retain failing programs that become regression tests so a fix can be checked without regenerating stimulus.
- **ISA coverage and pipeline coverage.** Use instruction and operand coverage to see which architectural cases ran. Use RTL events to see whether specific forwarding paths, stalls and flushes were exercised.

## Where to read the code in order

1. [README](../README.md#compile--co-simulate-custom-assembly) shows the legacy commands from assembly to comparison.
2. [SVT logger](../tb/svt_tb.v#L156) shows where `ALWAYS:`, `STORE:` and `LOAD:` come from. Follow `mem_wb_valid` and `wb_write_data` back to [writeback in the core](../src/core/rv32im_pipelined.v#L700).
3. [RTL converter](../scripts/rtl_log_to_trace_csv.py#L32) and [local Spike converter](../scripts/spike_log_to_trace_csv.py#L69) show which raw fields become CSV cells.
4. In the sibling `riscv-dv` checkout, open `scripts/riscv_trace_csv.py` for the CSV schema and `scripts/instr_trace_compare.py` for the default in-order register comparison. Follow `check_update_gpr` to see when a write counts as a state change.
5. [The DV testbench](../tb/riscv_dv_tb.v) is where the generated-program flow connects to the core. Compare its image loading, stop condition and logger with the SVT.
