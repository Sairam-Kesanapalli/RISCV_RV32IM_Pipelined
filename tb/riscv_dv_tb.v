/*******************************************************************************
 * riscv_dv_tb.v — RISC-V DV Trace-Based Verification Testbench
 * =============================================================================
 * Purpose:   Run riscv-dv generated programs on the RV32IM pipelined core,
 *            produce a cycle-accurate retirement trace log for comparison
 *            against the Spike ISA simulator using instr_trace_compare.py.
 *
 * Key Differences from svt_tb.v:
 *   1. Large IMEM/DMEM (65536 words = 256 KB each) for riscv-dv programs
 *   2. No expected_regs/mem/pc checks — verification is trace-based
 *   3. Terminates on 'tohost' write (gp=1) like Spike, not a fixed timeout
 *   4. Configurable max cycle count as safety watchdog (default: 2M cycles)
 *   5. Full ELF image in word hex, loaded into both memories via +PROGRAM_HEX
 *   6. Logical reset address 0x80000000, matching the linked ELF
 *
 * Usage (VCS):
 *   vcs -sverilog -full64 +v2k \
 *     +define+VERIFICATION +define+CPI \
 *     -o riscv_dv_sim \
 *     tb/riscv_dv_tb.v \
 *     src/core/rv32im_pipelined.v \
 *     src/core/control_unit.v \
 *     src/core/alu_control.v \
 *     src/core/imm_gen.v \
 *     src/core/register_file.v \
 *     src/alu/ALU_n_bit.v \
 *     src/alu/full_adder_n_bit.v \
 *     src/alu/mul_div.v \
 *     src/memory/instruction_memory.v \
 *     src/memory/data_mem.v
 *
 *   ./riscv_dv_sim +PROGRAM_HEX=program.hex +TOHOST=<ELF symbol address>
 *
 * Output:
 *   rtl_trace.log — SVT-style retirement trace plus MEM_WRITE records
 ******************************************************************************/

`timescale 1ns/1ps
`define VERIFICATION
`define CPI

module riscv_dv_tb;

    // =========================================================================
    // Configuration Parameters
    // =========================================================================
    parameter IMEM_DEPTH = 65536;  // 256 KB instruction memory (enough for 10K+ instructions)
    parameter DMEM_DEPTH = 65536;  // 256 KB data memory
    parameter MAX_CYCLES = 2000000; // 2M cycle watchdog (safety timeout)
    localparam [31:0] RESET_PC = 32'h8000_0000;

    reg clk;
    reg rst_n;

    // Program hex file path (loaded via plusarg)
    reg [4095:0] program_hex;

    // =========================================================================
    // Processor Instantiation — overriding IMEM/DMEM depth
    // =========================================================================
    rv32im_pipelined #(
        .RESET_PC(RESET_PC),
        .IMEM_DEPTH(IMEM_DEPTH),
        .DMEM_DEPTH(DMEM_DEPTH)
    ) rv (
        .clk(clk),
        .rst_n(rst_n)
    );

    // =========================================================================
    // Clock Generation (100 MHz → 10ns period)
    // =========================================================================
    always #5 clk = ~clk;

    // =========================================================================
    // Simulation Control
    // =========================================================================
    integer rtl_trace_file;
    integer image_file;
    integer max_cycles;
    reg [63:0] sim_cycle;
    reg test_done;
    reg [31:0] tohost_addr;
    reg [31:0] tohost_value;
    wire tohost_retiring = rv.mem_wb_valid && rv.mem_wb_is_store &&
                           rv.mem_wb_alu_result == tohost_addr &&
                           rv.mem_wb_byte_en == 4'b1111 &&
                           rv.mem_wb_write_data_in !== 32'd0;

    initial begin
        // ---- Parse plusargs ----
        if (!$value$plusargs("PROGRAM_HEX=%s", program_hex))
            $fatal(1, "Specify +PROGRAM_HEX=<path_to_hex>");
        if (!$value$plusargs("TOHOST=%h", tohost_addr) || $isunknown(tohost_addr) ||
            tohost_addr[1:0] != 0 || tohost_addr < RESET_PC ||
            ((tohost_addr - RESET_PC) >> 2) >= DMEM_DEPTH)
            $fatal(1, "Specify +TOHOST=<aligned ELF symbol address in data memory>");
        if (!$value$plusargs("MAX_CYCLES=%d", max_cycles))
            max_cycles = MAX_CYCLES;
        if (max_cycles <= 0)
            $fatal(1, "MAX_CYCLES must be positive");

        image_file = $fopen(program_hex, "r");
        if (image_file == 0)
            $fatal(1, "Could not open program image %0s", program_hex);
        $fclose(image_file);

        // ---- Open trace log ----
        rtl_trace_file = $fopen("rtl_trace.log", "w");
        if (rtl_trace_file == 0)
            $fatal(1, "Could not open rtl_trace.log for writing");

        // ---- Initialize ----
        sim_cycle = 0;
        test_done = 0;
        clk = 0;
        rst_n = 0;

        // Wait for the memory modules' time-zero initialization before loading the image.
        #1;
        for (integer i = 0; i < IMEM_DEPTH; i = i + 1)
            rv.imem.instr_memory[i] = 32'hxxxxxxxx;

        // Image word 0 represents logical address 0x80000000 in both memories.
        $display("[riscv_dv_tb] Loading program: %0s", program_hex);
        $readmemh(program_hex, rv.imem.instr_memory);
        $readmemh(program_hex, rv.dm.memory);

        // ---- Release reset ----
        @(negedge clk);
        rst_n = 1;
        $display("[riscv_dv_tb] Reset PC: 0x%08h, tohost: 0x%08h", RESET_PC, tohost_addr);
        $display("[riscv_dv_tb] Max cycles: %0d", max_cycles);

        wait (test_done == 1);
        if (tohost_value !== 32'd1)
            $fatal(1, "tohost reported failure: 0x%08h", tohost_value);
        $display("[DV PASS] Reached tohost after %0d cycles", sim_cycle);

        // ---- Print summary ----
        $display("");
        $display("=======================================================");
        $display("         RISCV-DV TRACE VERIFICATION TESTBENCH         ");
        $display("=======================================================");
        $display("  Simulation Cycles : %0d", sim_cycle);

        `ifdef CPI
        begin : perf_report
            real overall_cpi;
            overall_cpi = (rv.total_instr > 0) ? ($itor(rv.total_cycles) / $itor(rv.total_instr)) : 0.0;

            $display("  Instructions Retired : %0d", rv.total_instr);
            $display("  Overall CPI          : %0.3f", overall_cpi);
            $display("");
            $display("  [Instruction Mix]");
            $display("    ALU     : %0d", rv.cnt_alu);
            $display("    Mul/Div : %0d", rv.cnt_mul_div);
            $display("    Load    : %0d", rv.cnt_load);
            $display("    Store   : %0d", rv.cnt_store);
            $display("    Branch  : %0d", rv.cnt_branch);
            $display("    Jump    : %0d", rv.cnt_jump);
            $display("");
            $display("  [Pipeline Stalls]");
            $display("    Load-Use Stalls    : %0d cycles", rv.cnt_load_use_stalls);
            $display("    Mul/Div  Stalls    : %0d cycles", rv.cnt_mul_div_stalls);
            $display("    Control Flushes    : %0d cycles", rv.cnt_flush_cycles);
        end
        `endif

        $display("=======================================================");
        $display("  Trace log written to: rtl_trace.log");
        $display("=======================================================");

        // ---- Dump final register state ----
        begin : dump_regs
            integer sig_file, idx;
            sig_file = $fopen("rtl.signature", "w");
            for (idx = 0; idx < 32; idx = idx + 1) begin
                $fdisplay(sig_file, "x%0d: 0x%08h", idx, rv.rf.regs[idx]);
            end
            $fclose(sig_file);
        end

        $fclose(rtl_trace_file);
        $finish;
    end

    // =========================================================================
    // Cycle Counter + Termination Logic
    // =========================================================================
    always @(posedge clk) begin
        if (rst_n) begin
            sim_cycle <= sim_cycle + 1;

            // Wait for retirement so the terminating store appears in the trace.
            if (tohost_retiring) begin
                tohost_value <= rv.mem_wb_write_data_in;
                test_done <= 1;
            end else if (sim_cycle + 1 >= max_cycles)
                $fatal(1, "Watchdog expired after %0d cycles without a tohost result", max_cycles);
        end
    end

    // Sample the same ports on the same edge as the data-memory write.
    // The tohost write was sampled in MEM on the previous edge. Any MEM
    // write during its retirement is younger and outside the trace.
    always @(posedge clk) begin
        if (rst_n && !test_done && !tohost_retiring && rv.dm.MemWrite)
            $fdisplay(rtl_trace_file, "MEM_WRITE: pc=0x%08h addr=0x%08h data=0x%08h mask=%04b",
                rv.ex_mem_pc, rv.dm.addr, rv.dm.write_data, rv.dm.byte_en);
    end

    // =========================================================================
    // Retirement Trace Logger — Same format as svt_tb.v
    // =========================================================================
    // This produces the trace that rtl_log_to_trace_csv.py parses.
    // Format per retired instruction:
    //   CYCLE: <N>
    //     ALWAYS: pc=0x<PC> instr=0x<INSTR> rd_addr=x<RD> rd_wdata=0x<WDATA> rf_wen=<0|1> pc_next=0x<NEXT>
    //
    always @(posedge clk) begin
        if (rst_n && rv.mem_wb_valid && !test_done) begin
            $fdisplay(rtl_trace_file, "CYCLE: %0d", sim_cycle);
            $fdisplay(rtl_trace_file, "  ALWAYS: pc=0x%08h instr=0x%08h rd_addr=x%0d rd_wdata=0x%08h rf_wen=%0b pc_next=0x%08h",
                rv.mem_wb_pc, rv.mem_wb_instr, rv.mem_wb_rd, rv.wb_write_data, rv.mem_wb_RegWrite, rv.mem_wb_pc_next);

            if (rv.mem_wb_is_branch || rv.mem_wb_is_jump) begin
                $fdisplay(rtl_trace_file, "  BRANCH/JUMP: taken=%0b target=0x%08h",
                    rv.mem_wb_is_jump ? 1'b1 : rv.mem_wb_branch_taken, rv.mem_wb_pc_next);
            end

            if (rv.mem_wb_is_load) begin
                $fdisplay(rtl_trace_file, "  LOAD: addr=0x%08h rdata=0x%08h rmask=0x%01h",
                    rv.mem_wb_alu_result, rv.mem_wb_read_data, rv.mem_wb_funct3);
            end

            if (rv.mem_wb_is_store) begin
                $fdisplay(rtl_trace_file, "  STORE: addr=0x%08h wdata=0x%08h wmask=4'b%04b",
                    rv.mem_wb_alu_result, rv.mem_wb_write_data_in, rv.mem_wb_byte_en);
            end

            if (rv.mem_wb_is_mul_div) begin
                $fdisplay(rtl_trace_file, "  MUL/DIV: result=0x%08h", rv.mem_wb_alu_result);
            end

            $fdisplay(rtl_trace_file, "  OPTIONAL: rs1_addr=x%0d rs1_rdata=0x%08h rs2_addr=x%0d rs2_rdata=0x%08h",
                rv.mem_wb_rs1, rv.mem_wb_rs1_data, rv.mem_wb_rs2, rv.mem_wb_rs2_data);

            $fdisplay(rtl_trace_file, ""); // New line separator
        end
    end

endmodule
