/*********************************************************************************
 * RV32IM 5-STAGE PIPELINED PROCESSOR
 * -------------------------------------------------------------------------------
 * This is the pipelined core, implemented as a
 * classic 5-stage pipeline: Fetch (IF), Decode (ID), Execute (EX), Memory (MEM),
 * and Write-Back (WB).
 *********************************************************************************/
module rv32im_pipelined #(
    parameter XLEN = 32,
    parameter INIT_FILE = "",
    parameter [XLEN-1:0] RESET_PC = 0,
    parameter IMEM_DEPTH = 2048,
    parameter DMEM_DEPTH = 2048
)(
    input clk,
    input rst_n
);

    // =========================================================================
    // PIPELINE REGISTER AND WIRE DECLARATIONS (Declared at top for safe scoping)
    // =========================================================================
    
    // Forward declarations of critical signals for safe scoping
    wire take_branch_or_jump;
    wire [XLEN-1:0] wb_write_data;
    wire [6:0] opcode;
    wire [4:0] rs1;
    wire [4:0] rs2;


    // IF/ID Pipeline Register
    reg [XLEN-1:0] if_id_pc;
    reg [XLEN-1:0] if_id_instr;

    // ID/EX Pipeline Register
    reg [XLEN-1:0] id_ex_pc;
    reg [XLEN-1:0] id_ex_read_data1;
    reg [XLEN-1:0] id_ex_read_data2;
    reg [XLEN-1:0] id_ex_imm;
    reg [6:0]      id_ex_funct7;
    reg [4:0]      id_ex_rs1;
    reg [4:0]      id_ex_rs2;
    reg [4:0]      id_ex_rd;
    reg [2:0]      id_ex_funct3;
    reg [2:0]      id_ex_ALU_OP;
    reg [1:0]      id_ex_ALUSrcA_ctrl;
    reg [1:0]      id_ex_ALUSrcB_ctrl;  
    reg            id_ex_RegWrite;
    reg            id_ex_MemRead;
    reg            id_ex_MemWrite;
    reg            id_ex_MemToReg;
    reg            id_ex_Branch;
    reg            id_ex_Jump;
`ifdef VERIFICATION
    reg [XLEN-1:0] id_ex_instr;
`endif

    // EX/MEM Pipeline Register
    reg [XLEN-1:0] ex_mem_alu_result;
    reg [XLEN-1:0] ex_mem_write_data;
    reg [4:0]      ex_mem_rd;
    reg [3:0]      ex_mem_byte_en;
    reg [2:0]      ex_mem_funct3;
    reg            ex_mem_MemRead;
    reg            ex_mem_MemWrite;
    reg            ex_mem_MemToReg;
    reg            ex_mem_RegWrite;
`ifdef VERIFICATION
    reg [XLEN-1:0] ex_mem_pc;
    reg [XLEN-1:0] ex_mem_instr;
    reg [XLEN-1:0] ex_mem_pc_next;
    reg [4:0]      ex_mem_rs1;
    reg [4:0]      ex_mem_rs2;
    reg [XLEN-1:0] ex_mem_rs1_data;
    reg [XLEN-1:0] ex_mem_rs2_data;
`endif

    // MEM/WB Pipeline Register
    reg [XLEN-1:0] mem_wb_read_data;
    reg [XLEN-1:0] mem_wb_alu_result;
    reg [4:0]      mem_wb_rd;
    /* verilator lint_off UNUSEDSIGNAL */
    reg [2:0]      mem_wb_funct3;
    /* verilator lint_on UNUSEDSIGNAL */
    reg            mem_wb_MemToReg;
    reg            mem_wb_RegWrite;
`ifdef VERIFICATION
    reg [XLEN-1:0] mem_wb_pc;
    reg [XLEN-1:0] mem_wb_instr;
    reg [XLEN-1:0] mem_wb_pc_next;
    reg [4:0]      mem_wb_rs1;
    reg [4:0]      mem_wb_rs2;
    reg [XLEN-1:0] mem_wb_rs1_data;
    reg [XLEN-1:0] mem_wb_rs2_data;
    reg [XLEN-1:0] mem_wb_write_data_in;
    reg [3:0]      mem_wb_byte_en;
`endif

`ifdef CPI
    // IF/ID Stage Validity
    reg            if_id_valid;

    // ID/EX Stage Classification & Validity
    reg            id_ex_is_alu;
    reg            id_ex_is_mul_div;
    reg            id_ex_is_load;
    reg            id_ex_is_store;
    reg            id_ex_is_branch;
    reg            id_ex_is_jump;
    reg            id_ex_valid;
`endif
    reg            id_ex_is_jalr;

`ifdef CPI
    // EX/MEM Stage Classification & Validity
    reg            ex_mem_is_alu;
    reg            ex_mem_is_mul_div;
    reg            ex_mem_is_load;
    reg            ex_mem_is_store;
    reg            ex_mem_is_branch;
    reg            ex_mem_is_jump;
    reg            ex_mem_valid;
    reg            ex_mem_branch_taken;

    // MEM/WB Stage Classification & Validity
    reg            mem_wb_is_alu;
    reg            mem_wb_is_mul_div;
    reg            mem_wb_is_load;
    reg            mem_wb_is_store;
    reg            mem_wb_is_branch;
    reg            mem_wb_is_jump;
    reg            mem_wb_valid;
    reg            mem_wb_branch_taken;
`endif

    // =========================================================================
    // HAZARD DETECTION & FORWARDING UNIT
    // =========================================================================
    wire is_mul_div;
    wire done;
    wire stall = is_mul_div & ~done;

    // Load-use stall detection
    wire load_use_stall = id_ex_MemRead && (id_ex_rd != 0) &&
                          ((id_ex_rd == rs1) || (id_ex_rd == rs2));
    wire pipeline_stall = stall | load_use_stall;
    wire flush = take_branch_or_jump;

    // Forwarding logic to resolve data hazards
    reg [1:0] forwardA;
    reg [1:0] forwardB;
    wire [XLEN-1:0] forwarded_read_data1;
    wire [XLEN-1:0] forwarded_read_data2;

    always @(*) begin
        if (ex_mem_RegWrite && (ex_mem_rd != 0) && (ex_mem_rd == id_ex_rs1))
            forwardA = 2'b10;
        else if (mem_wb_RegWrite && (mem_wb_rd != 0) && (mem_wb_rd == id_ex_rs1))
            forwardA = 2'b01;
        else
            forwardA = 2'b00;
    end

    always @(*) begin
        if (ex_mem_RegWrite && (ex_mem_rd != 0) && (ex_mem_rd == id_ex_rs2))
            forwardB = 2'b10;
        else if (mem_wb_RegWrite && (mem_wb_rd != 0) && (mem_wb_rd == id_ex_rs2))
            forwardB = 2'b01;
        else
            forwardB = 2'b00;
    end

    assign forwarded_read_data1 =
        (forwardA == 2'b10) ? ex_mem_alu_result :
        (forwardA == 2'b01) ? wb_write_data :
        id_ex_read_data1;

    assign forwarded_read_data2 =
        (forwardB == 2'b10) ? ex_mem_alu_result :
        (forwardB == 2'b01) ? wb_write_data :
        id_ex_read_data2;

    // Helper register to prevent start from asserting continuously during stall
    reg ex_stage_md_active;
    always @(posedge clk) begin
        if (!rst_n)
            ex_stage_md_active <= 1'b0;
        else if (is_mul_div & ~done)
            ex_stage_md_active <= 1'b1;
        else
            ex_stage_md_active <= 1'b0;
    end
    wire start = is_mul_div & ~ex_stage_md_active;

    // =========================================================================
    // 1. INSTRUCTION FETCH (IF) STAGE
    // =========================================================================
    reg [XLEN-1:0] PC;
    wire [XLEN-1:0] PC_next;
    wire [XLEN-1:0] PC_plus_4 = PC + 4;
    wire [XLEN-1:0] mem_instr;

    instruction_memory #(
        .XLEN(XLEN),
        .DEPTH(IMEM_DEPTH),
        .INIT_FILE(INIT_FILE)
    ) imem (
        .addr(PC),
        .instr(mem_instr)
    );

    // End-of-program detection: freeze PC when reading uninitialized instruction memory (32'hx)
    // to match the golden model's halt behavior.
    wire halt = (mem_instr === 32'hxxxxxxxx);

    // A resolved redirect takes priority over a halt on the younger fetch.
    always @(posedge clk) begin
        if (!rst_n)
            PC <= RESET_PC;
        else if (flush || (!pipeline_stall && !halt))
            PC <= PC_next;
    end

    // IF/ID Pipeline Register sequential update with stall and flush (control hazards)
    always @(posedge clk) begin
        if (!rst_n) begin
            if_id_pc    <= 0;
            if_id_instr <= 32'h00000013; // NOP (addi x0, x0, 0)
`ifdef CPI
            if_id_valid <= 1'b0;
`endif
        end else if (flush) begin
            if_id_pc    <= 0;
            if_id_instr <= 32'h00000013; // NOP (addi x0, x0, 0)
`ifdef CPI
            if_id_valid <= 1'b0;
`endif
        end else if (!pipeline_stall) begin
            if_id_pc    <= PC;
            if_id_instr <= mem_instr;
`ifdef CPI
            if_id_valid <= !halt;
`endif
        end
    end

    // =========================================================================
    // 2. INSTRUCTION DECODE (ID) STAGE
    // =========================================================================
    assign opcode       = if_id_instr[6:0];
    wire [4:0] rd       = if_id_instr[11:7];      // Destination register
    wire [2:0] funct3   = if_id_instr[14:12];     // Function identifier
    assign rs1          = if_id_instr[19:15];     // Source register 1
    assign rs2          = if_id_instr[24:20];     // Source register 2
    wire [6:0] funct7   = if_id_instr[31:25];     // Secondary function identifier

    // Instruction classification for performance counters
`ifdef CPI
    wire id_is_alu      = (opcode == 7'b0110011 && funct7 != 7'b0000001) || // R-Type
                          (opcode == 7'b0010011) ||                         // I-Type
                          (opcode == 7'b0110111) ||                         // LUI
                          (opcode == 7'b0010111);                           // AUIPC
    wire id_is_mul_div  = (opcode == 7'b0110011 && funct7 == 7'b0000001);   // M-Extension
    wire id_is_load     = (opcode == 7'b0000011);                           // LW
    wire id_is_store    = (opcode == 7'b0100011);                           // SW
    wire id_is_branch   = (opcode == 7'b1100011);                           // B-Type
    wire id_is_jump     = (opcode == 7'b1101111) || (opcode == 7'b1100111);   // JAL, JALR
`endif
    wire id_is_jalr     = (opcode == 7'b1100111);                             // JALR only

    // Control Unit outputs
    wire [1:0] ALUSrcA_ctrl;
    wire [1:0] ALUSrcB_ctrl;
    wire [2:0] ALU_OP;
    wire MemRead, MemWrite, Branch, Jump, RegWrite, MemToReg;

    control_unit cu(
        .op_code(opcode),
        .ALUSrcA_ctrl(ALUSrcA_ctrl),
        .ALUSrcB_ctrl(ALUSrcB_ctrl),
        .ALU_OP(ALU_OP),
        .MemRead(MemRead),
        .MemWrite(MemWrite),
        .Branch(Branch),
        .Jump(Jump),
        .RegWrite(RegWrite),
        .MemToReg(MemToReg)
    );

    // Register File outputs and write-back interface
    wire [XLEN-1:0] read_data1;
    wire [XLEN-1:0] read_data2;

    register_file rf(
        .clk(clk),
        .rst_n(rst_n),
        .reg_write(mem_wb_RegWrite),
        .rd(mem_wb_rd),
        .write_data(wb_write_data),
        .rs1(rs1),
        .rs2(rs2),
        .read_data1(read_data1),
        .read_data2(read_data2)
    );

    // Sign-extend immediate generator
    wire [XLEN-1:0] imm_out;
    imm_gen ig (
        .instr(if_id_instr),
        .imm_out(imm_out)
    );

    // ID/EX Pipeline Register sequential update with stall and flush (control hazards)
    always @(posedge clk) begin
        if (!rst_n) begin
            id_ex_pc            <= 0;
            id_ex_read_data1    <= 0;
            id_ex_read_data2    <= 0;
            id_ex_imm           <= 0;
            id_ex_funct7        <= 0;
            id_ex_rs1           <= 0;
            id_ex_rs2           <= 0;
            id_ex_rd            <= 0;
            id_ex_funct3        <= 0;
            id_ex_ALU_OP        <= 0;
            id_ex_ALUSrcA_ctrl  <= 0;
            id_ex_ALUSrcB_ctrl  <= 0;
            id_ex_RegWrite      <= 0;
            id_ex_MemRead       <= 0;
            id_ex_MemWrite      <= 0;
            id_ex_MemToReg      <= 0;
            id_ex_Branch        <= 0;
            id_ex_Jump          <= 0;
            id_ex_is_jalr       <= 0;
`ifdef CPI
            id_ex_is_alu        <= 0;
            id_ex_is_mul_div    <= 0;
            id_ex_is_load       <= 0;
            id_ex_is_store      <= 0;
            id_ex_is_branch     <= 0;
            id_ex_is_jump       <= 0;
            id_ex_valid         <= 0;
`endif
`ifdef VERIFICATION
            id_ex_instr         <= 32'h00000013;
`endif
        end else if (flush) begin
            id_ex_pc            <= 0;
            id_ex_read_data1    <= 0;
            id_ex_read_data2    <= 0;
            id_ex_imm           <= 0;
            id_ex_funct7        <= 0;
            id_ex_rs1           <= 0;
            id_ex_rs2           <= 0;
            id_ex_rd            <= 0;
            id_ex_funct3        <= 0;
            id_ex_ALU_OP        <= 0;
            id_ex_ALUSrcA_ctrl  <= 0;
            id_ex_ALUSrcB_ctrl  <= 0;
            id_ex_RegWrite      <= 0;
            id_ex_MemRead       <= 0;
            id_ex_MemWrite      <= 0;
            id_ex_MemToReg      <= 0;
            id_ex_Branch        <= 0;
            id_ex_Jump          <= 0;
            id_ex_is_jalr       <= 0;
`ifdef CPI
            id_ex_is_alu        <= 0;
            id_ex_is_mul_div    <= 0;
            id_ex_is_load       <= 0;
            id_ex_is_store      <= 0;
            id_ex_is_branch     <= 0;
            id_ex_is_jump       <= 0;
            id_ex_valid         <= 0;
`endif
`ifdef VERIFICATION
            id_ex_instr         <= 32'h00000013;
`endif
        end else if (stall) begin
            // Multiplier stall: hold state stable
        end else if (load_use_stall) begin
            // Load-use stall: inject a bubble (clear control signals, but keep source regs to avoid forwarding issues)
            id_ex_pc            <= 0;
            id_ex_read_data1    <= 0;
            id_ex_read_data2    <= 0;
            id_ex_imm           <= 0;
            id_ex_funct7        <= 0;
            id_ex_rs1           <= 0;
            id_ex_rs2           <= 0;
            id_ex_rd            <= 0;
            id_ex_funct3        <= 0;
            id_ex_ALU_OP        <= 0;
            id_ex_ALUSrcA_ctrl  <= 0;
            id_ex_ALUSrcB_ctrl  <= 0;
            id_ex_RegWrite      <= 0;
            id_ex_MemRead       <= 0;
            id_ex_MemWrite      <= 0;
            id_ex_MemToReg      <= 0;
            id_ex_Branch        <= 0;
            id_ex_Jump          <= 0;
            id_ex_is_jalr       <= 0;
`ifdef CPI
            id_ex_is_alu        <= 0;
            id_ex_is_mul_div    <= 0;
            id_ex_is_load       <= 0;
            id_ex_is_store      <= 0;
            id_ex_is_branch     <= 0;
            id_ex_is_jump       <= 0;
            id_ex_valid         <= 0;
`endif
`ifdef VERIFICATION
            id_ex_instr         <= 32'h00000013;
`endif
        end else begin
            id_ex_pc            <= if_id_pc;
            id_ex_read_data1    <= read_data1;
            id_ex_read_data2    <= read_data2;
            id_ex_imm           <= imm_out;
            id_ex_funct7        <= funct7;
            id_ex_rs1           <= rs1;
            id_ex_rs2           <= rs2;
            id_ex_rd            <= rd;
            id_ex_funct3        <= funct3;
            id_ex_ALU_OP        <= ALU_OP;
            id_ex_ALUSrcA_ctrl  <= ALUSrcA_ctrl;
            id_ex_ALUSrcB_ctrl  <= ALUSrcB_ctrl;
            id_ex_RegWrite      <= RegWrite;
            id_ex_MemRead       <= MemRead;
            id_ex_MemWrite      <= MemWrite;
            id_ex_MemToReg      <= MemToReg;
            id_ex_Branch        <= Branch;
            id_ex_Jump          <= Jump;
            id_ex_is_jalr       <= id_is_jalr;
`ifdef CPI
            id_ex_is_alu        <= id_is_alu;
            id_ex_is_mul_div    <= id_is_mul_div;
            id_ex_is_load       <= id_is_load;
            id_ex_is_store      <= id_is_store;
            id_ex_is_branch     <= id_is_branch;
            id_ex_is_jump       <= id_is_jump;
            id_ex_valid         <= if_id_valid;
`endif
`ifdef VERIFICATION
            id_ex_instr         <= if_id_instr;
`endif
        end
    end

    // =========================================================================
    // 3. EXECUTE (EX) STAGE
    // =========================================================================
    wire [2:0] md_op;   // Uses funct3
    wire [3:0] alu_op;
    alu_control ac(
        .ALU_OP(id_ex_ALU_OP),
        .funct3(id_ex_funct3),
        .funct7(id_ex_funct7),
        .alu_op(alu_op),
        .is_mul_div(is_mul_div),
        .md_op(md_op)
    );

    wire [XLEN-1:0] alu_input_a;
    wire [XLEN-1:0] alu_input_b;
    wire zero_flag, carry_out, negative, overflow;
    wire [XLEN-1:0] alu_result;
    wire [31:0] mul_div_result;

    mul_div md(
        .clk(clk),
        .rst_n(rst_n),
        .start(start),
        .md_op(md_op),
        .A(alu_input_a),
        .B(alu_input_b),
        .Result(mul_div_result),
        /* verilator lint_off PINCONNECTEMPTY */
        .busy(),
        /* verilator lint_on PINCONNECTEMPTY */
        .done(done)
    );

    // Dedicated target adder for branch and jump offset calculation
    // JAL/BRANCH use PC + imm. JALR uses rs1 + imm (with LSB set to 0).
    wire [31:0] target_address = (id_ex_is_jalr) ? ((forwarded_read_data1 + id_ex_imm) & 32'hFFFFFFFE) : (id_ex_pc + id_ex_imm);

    // ALU input multiplexers pulling from ID/EX pipeline stage registers
    assign alu_input_a =
            (id_ex_ALUSrcA_ctrl == 2'b00) ? id_ex_pc :
            (id_ex_ALUSrcA_ctrl == 2'b01) ? forwarded_read_data1 :
            (id_ex_ALUSrcA_ctrl == 2'b10) ? 32'b0 :
            forwarded_read_data1;

    assign alu_input_b =
            (id_ex_ALUSrcB_ctrl == 2'b00) ? forwarded_read_data2 :
            (id_ex_ALUSrcB_ctrl == 2'b01) ? 32'd4 :
            (id_ex_ALUSrcB_ctrl == 2'b10) ? id_ex_imm :
            forwarded_read_data2;

    ALU_n_bit #(
        .WIDTH(32)
    ) alu (
        .op_code(alu_op),
        .a(alu_input_a),
        .b(alu_input_b),
        .c_in(1'b0),
        .answer(alu_result),
        .c_out(carry_out),
        .zero(zero_flag),
        .negative(negative),
        .overflow(overflow)
    );

    // Evaluate branch conditions combinationaly in Execute stage
    reg id_ex_branch_taken;
    always @(*) begin
        case(id_ex_funct3)
            3'b000 : id_ex_branch_taken = zero_flag;                      // BEQ
            3'b001 : id_ex_branch_taken = ~zero_flag;                     // BNE
            3'b100 : id_ex_branch_taken = negative ^ overflow;            // BLT  (Signed)
            3'b101 : id_ex_branch_taken = ~(negative ^ overflow);         // BGE  (Signed)
            3'b110 : id_ex_branch_taken = ~carry_out;                     // BLTU (Unsigned)
            3'b111 : id_ex_branch_taken = carry_out;                      // BGEU (Unsigned)
            default: id_ex_branch_taken = 0;
        endcase
    end

    // Next PC Selection is determined immediately by branch resolution in the EX stage
    assign take_branch_or_jump = (id_ex_Branch & id_ex_branch_taken) | id_ex_Jump;
    assign PC_next = (take_branch_or_jump) ? target_address : PC_plus_4;

    // Output of the stage is either the ALU calculation or the Multiplier result
    wire [XLEN-1:0] ex_stage_result = (is_mul_div) ? mul_div_result : alu_result;

    reg [3:0] byte_en;
    reg [XLEN-1:0] aligned_write_data;

    always @(*) begin
        byte_en = 4'b0000;
        aligned_write_data = forwarded_read_data2;
        if (id_ex_MemWrite) begin
            case(id_ex_funct3)
                3'b000: begin // SB
                    byte_en = 4'b0001 << alu_result[1:0];
                    aligned_write_data = {4{forwarded_read_data2[7:0]}};
                end
                3'b001: begin // SH
                    byte_en = 4'b0011 << {alu_result[1], 1'b0};
                    aligned_write_data = {2{forwarded_read_data2[15:0]}};
                end
                3'b010: begin // SW
                    byte_en = 4'b1111;
                    aligned_write_data = forwarded_read_data2;
                end
                default: byte_en = 4'b0000;
            endcase
        end else if (id_ex_MemRead) begin
            byte_en = 4'b0000;
        end
    end

    // EX/MEM Pipeline Register sequential update
    always @(posedge clk) begin
        if(!rst_n) begin
            ex_mem_alu_result       <= 0;
            ex_mem_write_data       <= 0;
            ex_mem_rd               <= 0;
            ex_mem_MemRead          <= 0;
            ex_mem_MemWrite         <= 0;
            ex_mem_MemToReg         <= 0;
            ex_mem_RegWrite         <= 0;
            ex_mem_funct3           <= 0;
            ex_mem_byte_en          <= 0;
`ifdef CPI
            ex_mem_is_alu           <= 0;
            ex_mem_is_mul_div       <= 0;
            ex_mem_is_load          <= 0;
            ex_mem_is_store         <= 0;
            ex_mem_is_branch        <= 0;
            ex_mem_is_jump          <= 0;
            ex_mem_valid            <= 0;
            ex_mem_branch_taken     <= 0;
`endif
`ifdef VERIFICATION
            ex_mem_pc               <= 0;
            ex_mem_instr            <= 32'h00000013;
            ex_mem_pc_next          <= 0;
            ex_mem_rs1              <= 0;
            ex_mem_rs2              <= 0;
            ex_mem_rs1_data         <= 0;
            ex_mem_rs2_data         <= 0;
`endif
        end else if (stall) begin
            // Bubble injection on stall: deactivate side-effects (writes)
            ex_mem_MemRead          <= 0;
            ex_mem_MemWrite         <= 0;
            ex_mem_RegWrite         <= 0;
            ex_mem_funct3           <= 0;
            ex_mem_byte_en          <= 0;
`ifdef CPI
            ex_mem_is_alu           <= 0;
            ex_mem_is_mul_div       <= 0;
            ex_mem_is_load          <= 0;
            ex_mem_is_store         <= 0;
            ex_mem_is_branch        <= 0;
            ex_mem_is_jump          <= 0;
            ex_mem_valid            <= 0;
            ex_mem_branch_taken     <= 0;
`endif
`ifdef VERIFICATION
            ex_mem_pc               <= 0;
            ex_mem_instr            <= 32'h00000013;
            ex_mem_pc_next          <= 0;
            ex_mem_rs1              <= 0;
            ex_mem_rs2              <= 0;
            ex_mem_rs1_data         <= 0;
            ex_mem_rs2_data         <= 0;
`endif
        end else begin
            ex_mem_alu_result       <= ex_stage_result;
            ex_mem_write_data       <= aligned_write_data;
            ex_mem_rd               <= id_ex_rd;
            ex_mem_MemRead          <= id_ex_MemRead;
            ex_mem_MemWrite         <= id_ex_MemWrite;
            ex_mem_MemToReg         <= id_ex_MemToReg;
            ex_mem_RegWrite         <= id_ex_RegWrite;
            ex_mem_funct3           <= id_ex_funct3;
            ex_mem_byte_en          <= byte_en;
`ifdef CPI
            ex_mem_is_alu           <= id_ex_is_alu;
            ex_mem_is_mul_div       <= id_ex_is_mul_div;
            ex_mem_is_load          <= id_ex_is_load;
            ex_mem_is_store         <= id_ex_is_store;
            ex_mem_is_branch        <= id_ex_is_branch;
            ex_mem_is_jump          <= id_ex_is_jump;
            ex_mem_valid            <= id_ex_valid;
            ex_mem_branch_taken     <= id_ex_Branch & id_ex_branch_taken;
`endif
`ifdef VERIFICATION
            ex_mem_pc               <= id_ex_pc;
            ex_mem_instr            <= id_ex_instr;
            ex_mem_pc_next          <= take_branch_or_jump ? target_address : id_ex_pc + 4;
            ex_mem_rs1              <= id_ex_rs1;
            ex_mem_rs2              <= id_ex_rs2;
            ex_mem_rs1_data         <= forwarded_read_data1;
            ex_mem_rs2_data         <= forwarded_read_data2;
`endif
        end
    end

    // =========================================================================
    // 4. MEMORY ACCESS (MEM) STAGE
    // =========================================================================
    wire [XLEN-1:0] mem_data;

    data_mem #(
        .XLEN(XLEN),
        .DEPTH(DMEM_DEPTH)
    ) dm (
        .clk(clk),
        .MemRead(ex_mem_MemRead),
        .MemWrite(ex_mem_MemWrite),
        .write_data(ex_mem_write_data),
        .addr(ex_mem_alu_result),
        .read_data(mem_data),
        .byte_en(ex_mem_byte_en)
    );

    reg [XLEN-1:0] aligned_read_data;
    wire [1:0] byte_offset = ex_mem_alu_result[1:0];
    always @(*) begin
        aligned_read_data = mem_data;
        if (ex_mem_MemRead) begin
            case(ex_mem_funct3)
                3'b000: begin // LB
                    case(byte_offset)
                        2'b00: aligned_read_data = {{24{mem_data[7]}}, mem_data[7:0]};
                        2'b01: aligned_read_data = {{24{mem_data[15]}}, mem_data[15:8]};
                        2'b10: aligned_read_data = {{24{mem_data[23]}}, mem_data[23:16]};
                        2'b11: aligned_read_data = {{24{mem_data[31]}}, mem_data[31:24]};
                    endcase
                end
                3'b001: begin // LH
                    case(byte_offset[1])
                        1'b0: aligned_read_data = {{16{mem_data[15]}}, mem_data[15:0]};
                        1'b1: aligned_read_data = {{16{mem_data[31]}}, mem_data[31:16]};
                    endcase
                end
                3'b010: aligned_read_data = mem_data; // LW
                3'b100: begin // LBU
                    case(byte_offset)
                        2'b00: aligned_read_data = {24'd0, mem_data[7:0]};
                        2'b01: aligned_read_data = {24'd0, mem_data[15:8]};
                        2'b10: aligned_read_data = {24'd0, mem_data[23:16]};
                        2'b11: aligned_read_data = {24'd0, mem_data[31:24]};
                    endcase
                end
                3'b101: begin // LHU
                    case(byte_offset[1])
                        1'b0: aligned_read_data = {16'd0, mem_data[15:0]};
                        1'b1: aligned_read_data = {16'd0, mem_data[31:16]};
                    endcase
                end
                default: ;
            endcase
        end
    end

    // MEM/WB Pipeline Register sequential update
    always @(posedge clk) begin
        if(!rst_n) begin
            mem_wb_read_data     <= 0;
            mem_wb_alu_result    <= 0;
            mem_wb_rd            <= 0;
            mem_wb_MemToReg      <= 0;
            mem_wb_RegWrite      <= 0;
            mem_wb_funct3        <= 0;
`ifdef CPI
            mem_wb_is_alu        <= 0;
            mem_wb_is_mul_div    <= 0;
            mem_wb_is_load       <= 0;
            mem_wb_is_store      <= 0;
            mem_wb_is_branch     <= 0;
            mem_wb_is_jump       <= 0;
            mem_wb_valid         <= 0;
            mem_wb_branch_taken  <= 0;
`endif
`ifdef VERIFICATION
            mem_wb_pc            <= 0;
            mem_wb_instr         <= 32'h00000013;
            mem_wb_pc_next       <= 0;
            mem_wb_rs1           <= 0;
            mem_wb_rs2           <= 0;
            mem_wb_rs1_data      <= 0;
            mem_wb_rs2_data      <= 0;
            mem_wb_write_data_in <= 0;
            mem_wb_byte_en       <= 0;
`endif
        end else begin
            mem_wb_read_data     <= aligned_read_data;
            mem_wb_alu_result    <= ex_mem_alu_result;
            mem_wb_rd            <= ex_mem_rd;
            mem_wb_MemToReg      <= ex_mem_MemToReg;
            mem_wb_RegWrite      <= ex_mem_RegWrite;
            mem_wb_funct3        <= ex_mem_funct3;
`ifdef CPI
            mem_wb_is_alu        <= ex_mem_is_alu;
            mem_wb_is_mul_div    <= ex_mem_is_mul_div;
            mem_wb_is_load       <= ex_mem_is_load;
            mem_wb_is_store      <= ex_mem_is_store;
            mem_wb_is_branch     <= ex_mem_is_branch;
            mem_wb_is_jump       <= ex_mem_is_jump;
            mem_wb_valid         <= ex_mem_valid;
            mem_wb_branch_taken  <= ex_mem_branch_taken;
`endif
`ifdef VERIFICATION
            mem_wb_pc            <= ex_mem_pc;
            mem_wb_instr         <= ex_mem_instr;
            mem_wb_pc_next       <= ex_mem_pc_next;
            mem_wb_rs1           <= ex_mem_rs1;
            mem_wb_rs2           <= ex_mem_rs2;
            mem_wb_rs1_data      <= ex_mem_rs1_data;
            mem_wb_rs2_data      <= ex_mem_rs2_data;
            mem_wb_write_data_in <= ex_mem_write_data;
            mem_wb_byte_en       <= ex_mem_byte_en;
`endif
        end
    end

    // =========================================================================
    // 5. WRITE-BACK (WB) STAGE
    // =========================================================================
    assign wb_write_data = (mem_wb_MemToReg) ? mem_wb_read_data : mem_wb_alu_result;

`ifdef CPI
    // =========================================================================
    // PERFORMANCE COUNTER ACCUMULATION BLOCKS
    // =========================================================================
    reg [63:0] total_cycles;
    reg [63:0] total_instr;
    
    // Instruction type counters
    reg [63:0] cnt_alu;
    reg [63:0] cnt_mul_div;
    reg [63:0] cnt_load;
    reg [63:0] cnt_store;
    reg [63:0] cnt_branch;
    reg [63:0] cnt_jump;
    
    // Branch execution metrics
    reg [63:0] cnt_branch_taken;
    reg [63:0] cnt_branch_not_taken;

    // Hazard overhead counters
    reg [63:0] cnt_load_use_stalls;
    reg [63:0] cnt_mul_div_stalls;
    reg [63:0] cnt_flush_cycles;

    always @(posedge clk) begin
        if (!rst_n) begin
            total_cycles         <= 64'd0;
            total_instr          <= 64'd0;
            cnt_alu              <= 64'd0;
            cnt_mul_div          <= 64'd0;
            cnt_load             <= 64'd0;
            cnt_store            <= 64'd0;
            cnt_branch           <= 64'd0;
            cnt_jump             <= 64'd0;
            cnt_branch_taken     <= 64'd0;
            cnt_branch_not_taken <= 64'd0;
            cnt_load_use_stalls  <= 64'd0;
            cnt_mul_div_stalls   <= 64'd0;
            cnt_flush_cycles     <= 64'd0;
        end else begin
            // 1. Clock cycle counting (stops when processor is halted and pipeline is drained)
            if (!halt || if_id_valid || id_ex_valid || ex_mem_valid || mem_wb_valid)
                total_cycles <= total_cycles + 1;

            // 2. Instruction Retirement Counting at WB stage
            if (mem_wb_valid) begin
                total_instr <= total_instr + 1;
                
                if (mem_wb_is_alu)     cnt_alu     <= cnt_alu + 1;
                if (mem_wb_is_mul_div) cnt_mul_div <= cnt_mul_div + 1;
                if (mem_wb_is_load)    cnt_load    <= cnt_load + 1;
                if (mem_wb_is_store)   cnt_store   <= cnt_store + 1;
                if (mem_wb_is_jump)    cnt_jump    <= cnt_jump + 1;
                
                if (mem_wb_is_branch) begin
                    cnt_branch <= cnt_branch + 1;
                    if (mem_wb_branch_taken)
                        cnt_branch_taken <= cnt_branch_taken + 1;
                    else
                        cnt_branch_not_taken <= cnt_branch_not_taken + 1;
                end
            end

            // 3. Hazard and overhead monitoring
            if (load_use_stall)
                cnt_load_use_stalls <= cnt_load_use_stalls + 1;
            if (stall) // Multiplier iterative busy stall
                cnt_mul_div_stalls <= cnt_mul_div_stalls + 1;
            if (flush) // Control hazard flush
                cnt_flush_cycles <= cnt_flush_cycles + 1;
        end
    end
`endif

endmodule
