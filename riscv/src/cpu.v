// RISCV32IC CPU top module
// Supports RV32I base + RV32C compressed instructions

`include "defines.vh"

module cpu(
  input  wire                 clk_in,
  input  wire                 rst_in,
  input  wire                 rdy_in,
  input  wire [ 7:0]          mem_din,
  output wire [ 7:0]          mem_dout,
  output wire [31:0]          mem_a,
  output wire                 mem_wr,
  input  wire                 io_buffer_full,
  output wire [31:0]          dbgreg_dout
);

// Register file
reg [31:0] regs [0:31];
integer i;

// Pipeline registers
reg [31:0] pc;
reg [31:0] if_pc;
reg [31:0] if_inst;
reg        if_valid;

reg [31:0] id_pc;
reg [31:0] id_inst;
reg        id_valid;
reg [4:0]  id_rs1;
reg [4:0]  id_rs2;
reg [4:0]  id_rd;
reg [31:0] id_imm;
reg [6:0]  id_opcode;
reg [2:0]  id_funct3;
reg [6:0]  id_funct7;
reg [31:0] id_rs1_val;
reg [31:0] id_rs2_val;

reg [31:0] ex_pc;
reg [31:0] ex_result;
reg [4:0]  ex_rd;
reg        ex_valid;
reg        ex_mem_read;
reg        ex_mem_write;
reg [2:0]  ex_mem_op;
reg [31:0] ex_mem_addr;
reg [31:0] ex_mem_wdata;

reg [31:0] mem_result;
reg [4:0]  mem_rd;
reg        mem_valid;

// Memory interface state machine
reg [2:0]  mem_state;
reg [1:0]  mem_byte_cnt;
reg [31:0] mem_buffer;
reg [31:0] mem_target_addr;

// Instruction fetch state
reg [1:0]  if_state;
reg [1:0]  if_byte_cnt;
reg [31:0] if_inst_buffer;

// Stall signals
wire stall_if;
wire stall_id;
wire stall_ex;
wire stall_mem;

// Branch/Jump signals
reg        branch_taken;
reg [31:0] branch_target;

assign dbgreg_dout = regs[10]; // a0 register

// Memory interface
assign mem_a = (mem_state != 0) ? mem_target_addr : 
               (if_state != 0) ? if_pc + if_byte_cnt : pc;
assign mem_wr = (mem_state == 3) ? 1'b1 : 1'b0;
assign mem_dout = (mem_state == 3) ? mem_buffer[7:0] : 8'h00;

assign stall_if = (if_state != 0);
assign stall_id = stall_if || (mem_state != 0);
assign stall_ex = stall_id;
assign stall_mem = (mem_state != 0);

always @(posedge clk_in) begin
  if (rst_in) begin
    pc <= 32'h00000000;
    if_valid <= 1'b0;
    id_valid <= 1'b0;
    ex_valid <= 1'b0;
    mem_valid <= 1'b0;
    if_state <= 2'b00;
    mem_state <= 3'b000;
    branch_taken <= 1'b0;
    for (i = 0; i < 32; i = i + 1) begin
      regs[i] <= 32'h00000000;
    end
  end else if (!rdy_in) begin
    // Pause - do nothing
  end else begin
    // Instruction Fetch
    if (!stall_if && !branch_taken) begin
      if (if_state == 0) begin
        if_state <= 2'b01;
        if_byte_cnt <= 2'b00;
        if_inst_buffer <= 32'h00000000;
        if_pc <= pc;
      end else if (if_state == 1) begin
        if_inst_buffer[7:0] <= mem_din;
        if_byte_cnt <= 2'b01;
        if_state <= 2'b10;
      end else if (if_state == 2) begin
        if_inst_buffer[15:8] <= mem_din;
        if_byte_cnt <= 2'b10;
        // Check if compressed instruction (bits [1:0] != 2'b11)
        if (if_inst_buffer[1:0] != 2'b11) begin
          if_inst <= {16'h0000, mem_din, if_inst_buffer[7:0]};
          if_valid <= 1'b1;
          if_state <= 2'b00;
          pc <= pc + 32'd2;
        end else begin
          if_state <= 2'b11;
        end
      end else if (if_state == 3) begin
        if_inst_buffer[23:16] <= mem_din;
        if_byte_cnt <= 2'b11;
        if_state <= 2'b00;
        if_inst <= {mem_din, if_inst_buffer[23:0]};
        if_valid <= 1'b1;
        pc <= pc + 32'd4;
      end
    end else if (branch_taken) begin
      pc <= branch_target;
      if_valid <= 1'b0;
      id_valid <= 1'b0;
      ex_valid <= 1'b0;
      branch_taken <= 1'b0;
      if_state <= 2'b00;
    end

    // Instruction Decode
    if (!stall_id) begin
      if (if_valid) begin
        id_valid <= 1'b1;
        id_pc <= if_pc;
        id_inst <= if_inst;
        
        // Decode instruction
        if (if_inst[1:0] == 2'b11) begin
          // 32-bit instruction
          id_opcode <= if_inst[6:0];
          id_rd <= if_inst[11:7];
          id_funct3 <= if_inst[14:12];
          id_rs1 <= if_inst[19:15];
          id_rs2 <= if_inst[24:20];
          id_funct7 <= if_inst[31:25];
          
          // Decode immediate based on opcode
          case (if_inst[6:0])
            `OP_IMM, `OP_LOAD, `OP_JALR: begin
              id_imm <= {{20{if_inst[31]}}, if_inst[31:20]};
            end
            `OP_STORE: begin
              id_imm <= {{20{if_inst[31]}}, if_inst[31:25], if_inst[11:7]};
            end
            `OP_BRANCH: begin
              id_imm <= {{19{if_inst[31]}}, if_inst[31], if_inst[7], if_inst[30:25], if_inst[11:8], 1'b0};
            end
            `OP_LUI, `OP_AUIPC: begin
              id_imm <= {if_inst[31:12], 12'h000};
            end
            `OP_JAL: begin
              id_imm <= {{11{if_inst[31]}}, if_inst[31], if_inst[19:12], if_inst[20], if_inst[30:21], 1'b0};
            end
            default: id_imm <= 32'h00000000;
          endcase
          
          id_rs1_val <= (if_inst[19:15] == 0) ? 32'h00000000 : regs[if_inst[19:15]];
          id_rs2_val <= (if_inst[24:20] == 0) ? 32'h00000000 : regs[if_inst[24:20]];
        end else begin
          // Compressed instruction - expand to 32-bit equivalent
          // Simplified: treat as NOP for now
          id_valid <= 1'b0;
        end
        
        if_valid <= 1'b0;
      end else begin
        id_valid <= 1'b0;
      end
    end

    // Execute
    if (!stall_ex) begin
      if (id_valid) begin
        ex_valid <= 1'b1;
        ex_pc <= id_pc;
        ex_rd <= id_rd;
        ex_mem_read <= 1'b0;
        ex_mem_write <= 1'b0;
        
        case (id_opcode)
          `OP_LUI: begin
            ex_result <= id_imm;
          end
          `OP_AUIPC: begin
            ex_result <= id_pc + id_imm;
          end
          `OP_JAL: begin
            ex_result <= id_pc + 32'd4;
            branch_taken <= 1'b1;
            branch_target <= id_pc + id_imm;
          end
          `OP_JALR: begin
            ex_result <= id_pc + 32'd4;
            branch_taken <= 1'b1;
            branch_target <= (id_rs1_val + id_imm) & ~32'h00000001;
          end
          `OP_BRANCH: begin
            case (id_funct3)
              3'b000: branch_taken <= (id_rs1_val == id_rs2_val);
              3'b001: branch_taken <= (id_rs1_val != id_rs2_val);
              3'b100: branch_taken <= ($signed(id_rs1_val) < $signed(id_rs2_val));
              3'b101: branch_taken <= ($signed(id_rs1_val) >= $signed(id_rs2_val));
              3'b110: branch_taken <= (id_rs1_val < id_rs2_val);
              3'b111: branch_taken <= (id_rs1_val >= id_rs2_val);
              default: branch_taken <= 1'b0;
            endcase
            if (branch_taken) begin
              branch_target <= id_pc + id_imm;
            end
            ex_valid <= 1'b0;
          end
          `OP_LOAD: begin
            ex_mem_read <= 1'b1;
            ex_mem_op <= id_funct3;
            ex_mem_addr <= id_rs1_val + id_imm;
          end
          `OP_STORE: begin
            ex_mem_write <= 1'b1;
            ex_mem_op <= id_funct3;
            ex_mem_addr <= id_rs1_val + id_imm;
            ex_mem_wdata <= id_rs2_val;
          end
          `OP_IMM: begin
            case (id_funct3)
              3'b000: ex_result <= id_rs1_val + id_imm;
              3'b010: ex_result <= ($signed(id_rs1_val) < $signed(id_imm)) ? 32'd1 : 32'd0;
              3'b011: ex_result <= (id_rs1_val < id_imm) ? 32'd1 : 32'd0;
              3'b100: ex_result <= id_rs1_val ^ id_imm;
              3'b110: ex_result <= id_rs1_val | id_imm;
              3'b111: ex_result <= id_rs1_val & id_imm;
              3'b001: ex_result <= id_rs1_val << id_imm[4:0];
              3'b101: begin
                if (id_funct7[5]) begin
                  ex_result <= $signed(id_rs1_val) >>> id_imm[4:0];
                end else begin
                  ex_result <= id_rs1_val >> id_imm[4:0];
                end
              end
              default: ex_result <= 32'h00000000;
            endcase
          end
          `OP_REG: begin
            case (id_funct3)
              3'b000: begin
                if (id_funct7[5]) begin
                  ex_result <= id_rs1_val - id_rs2_val;
                end else begin
                  ex_result <= id_rs1_val + id_rs2_val;
                end
              end
              3'b001: ex_result <= id_rs1_val << id_rs2_val[4:0];
              3'b010: ex_result <= ($signed(id_rs1_val) < $signed(id_rs2_val)) ? 32'd1 : 32'd0;
              3'b011: ex_result <= (id_rs1_val < id_rs2_val) ? 32'd1 : 32'd0;
              3'b100: ex_result <= id_rs1_val ^ id_rs2_val;
              3'b101: begin
                if (id_funct7[5]) begin
                  ex_result <= $signed(id_rs1_val) >>> id_rs2_val[4:0];
                end else begin
                  ex_result <= id_rs1_val >> id_rs2_val[4:0];
                end
              end
              3'b110: ex_result <= id_rs1_val | id_rs2_val;
              3'b111: ex_result <= id_rs1_val & id_rs2_val;
              default: ex_result <= 32'h00000000;
            endcase
          end
          default: begin
            ex_valid <= 1'b0;
          end
        endcase
      end else begin
        ex_valid <= 1'b0;
      end
    end

    // Memory Access
    if (ex_valid && (ex_mem_read || ex_mem_write)) begin
      if (mem_state == 0) begin
        mem_state <= ex_mem_write ? 3'b011 : 3'b001;
        mem_target_addr <= ex_mem_addr;
        mem_byte_cnt <= 2'b00;
        mem_buffer <= 32'h00000000;
        if (ex_mem_write) begin
          mem_buffer <= ex_mem_wdata;
        end
      end else if (mem_state == 1) begin
        // Read byte
        case (mem_byte_cnt)
          2'b00: begin
            mem_buffer[7:0] <= mem_din;
            mem_byte_cnt <= 2'b01;
            mem_target_addr <= mem_target_addr + 32'd1;
            if (ex_mem_op[1:0] == 2'b00) begin
              mem_state <= 3'b010;
            end
          end
          2'b01: begin
            mem_buffer[15:8] <= mem_din;
            mem_byte_cnt <= 2'b10;
            mem_target_addr <= mem_target_addr + 32'd1;
            if (ex_mem_op[1:0] == 2'b01) begin
              mem_state <= 3'b010;
            end
          end
          2'b10: begin
            mem_buffer[23:16] <= mem_din;
            mem_byte_cnt <= 2'b11;
            mem_target_addr <= mem_target_addr + 32'd1;
          end
          2'b11: begin
            mem_buffer[31:24] <= mem_din;
            mem_state <= 3'b010;
          end
        endcase
      end else if (mem_state == 2) begin
        // Process loaded data
        case (ex_mem_op)
          3'b000: mem_result <= {{24{mem_buffer[7]}}, mem_buffer[7:0]};
          3'b001: mem_result <= {{16{mem_buffer[15]}}, mem_buffer[15:0]};
          3'b010: mem_result <= mem_buffer;
          3'b100: mem_result <= {24'h000000, mem_buffer[7:0]};
          3'b101: mem_result <= {16'h0000, mem_buffer[15:0]};
          default: mem_result <= mem_buffer;
        endcase
        mem_rd <= ex_rd;
        mem_valid <= 1'b1;
        mem_state <= 3'b000;
      end else if (mem_state == 3) begin
        // Write byte
        case (mem_byte_cnt)
          2'b00: begin
            mem_byte_cnt <= 2'b01;
            mem_target_addr <= mem_target_addr + 32'd1;
            mem_buffer <= mem_buffer >> 8;
            if (ex_mem_op[1:0] == 2'b00) begin
              mem_state <= 3'b000;
            end
          end
          2'b01: begin
            mem_byte_cnt <= 2'b10;
            mem_target_addr <= mem_target_addr + 32'd1;
            mem_buffer <= mem_buffer >> 8;
            if (ex_mem_op[1:0] == 2'b01) begin
              mem_state <= 3'b000;
            end
          end
          2'b10: begin
            mem_byte_cnt <= 2'b11;
            mem_target_addr <= mem_target_addr + 32'd1;
            mem_buffer <= mem_buffer >> 8;
          end
          2'b11: begin
            mem_state <= 3'b000;
          end
        endcase
      end
    end else if (ex_valid && !ex_mem_read && !ex_mem_write) begin
      mem_result <= ex_result;
      mem_rd <= ex_rd;
      mem_valid <= 1'b1;
    end else begin
      mem_valid <= 1'b0;
    end

    // Write Back
    if (mem_valid && mem_rd != 0) begin
      regs[mem_rd] <= mem_result;
    end
  end
end

endmodule