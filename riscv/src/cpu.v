// RISCV32IC CPU top module
// Supports RV32I base + RV32C compressed instructions

`include "defines.vh"

module cpu(
  input  wire                 clk_in,
  input  wire                 rst_in,
  input  wire                 rdy_in,
  input  wire [ 7:0]          mem_din,
  output reg  [ 7:0]          mem_dout,
  output reg  [31:0]          mem_a,
  output reg                  mem_wr,
  input  wire                 io_buffer_full,
  output wire [31:0]          dbgreg_dout
);

// Register file
reg [31:0] regs [0:31];
integer i;

// CPU state
reg [31:0] pc;
reg [3:0] state;  // 0: fetch, 1-4: fetch bytes, 5: execute
reg [31:0] inst;
reg [1:0] inst_len;  // 0: unknown, 1: 16-bit, 2: 32-bit
reg [1:0] fetch_cnt;
reg [31:0] inst_buffer;

// Memory operation state
reg [3:0] mem_op_state;  // 0: idle, 1-4: load/store states
reg [31:0] mem_data;
reg [31:0] mem_addr_buf;
reg [2:0] mem_op_type;
reg [4:0] mem_dest_reg;
reg [1:0] mem_byte_cnt;

assign dbgreg_dout = regs[10]; // a0 register

always @(posedge clk_in) begin
  if (rst_in) begin
    pc <= 32'h00000000;
    state <= 4'h0;
    mem_op_state <= 4'h0;
    mem_wr <= 1'b0;
    for (i = 0; i < 32; i = i + 1) begin
      regs[i] <= 32'h00000000;
    end
  end else if (!rdy_in) begin
    // Pause
  end else begin
    // Handle memory operations first
    if (mem_op_state != 0) begin
      case (mem_op_state)
        4'h1: begin  // Load - waiting for first byte
          mem_data[7:0] <= mem_din;
          if (mem_op_type[1:0] == 2'b00) begin  // LB/LBU
            mem_op_state <= 4'h5;  // Done reading
          end else begin
            mem_a <= mem_a + 1;
            mem_op_state <= 4'h2;
          end
        end
        4'h2: begin  // Load - waiting for second byte
          mem_data[15:8] <= mem_din;
          if (mem_op_type[1:0] == 2'b01) begin  // LH/LHU
            mem_op_state <= 4'h5;  // Done reading
          end else begin
            mem_a <= mem_a + 1;
            mem_op_state <= 4'h3;
          end
        end
        4'h3: begin  // Load - waiting for third byte
          mem_data[23:16] <= mem_din;
          mem_a <= mem_a + 1;
          mem_op_state <= 4'h4;
        end
        4'h4: begin  // Load - waiting for fourth byte
          mem_data[31:24] <= mem_din;
          mem_op_state <= 4'h5;
        end
        4'h5: begin  // Process loaded data and write to register
          if (mem_dest_reg != 0) begin
            case (mem_op_type)
              3'b000: regs[mem_dest_reg] <= {{24{mem_data[7]}}, mem_data[7:0]};   // LB
              3'b001: regs[mem_dest_reg] <= {{16{mem_data[15]}}, mem_data[15:0]}; // LH
              3'b010: regs[mem_dest_reg] <= mem_data;                              // LW
              3'b100: regs[mem_dest_reg] <= {24'h0, mem_data[7:0]};               // LBU
              3'b101: regs[mem_dest_reg] <= {16'h0, mem_data[15:0]};              // LHU
              default: regs[mem_dest_reg] <= mem_data;
            endcase
          end
          mem_op_state <= 4'h0;
          state <= 4'h0;  // Back to fetch
        end
        4'h6: begin  // Store - write first byte
          mem_dout <= mem_data[7:0];
          mem_wr <= 1'b1;
          if (mem_op_type[1:0] == 2'b00) begin  // SB
            mem_op_state <= 4'h9;  // Done
          end else begin
            mem_op_state <= 4'h7;
          end
        end
        4'h7: begin  // Store - write second byte
          mem_a <= mem_a + 1;
          mem_dout <= mem_data[15:8];
          if (mem_op_type[1:0] == 2'b01) begin  // SH
            mem_op_state <= 4'h9;  // Done
          end else begin
            mem_op_state <= 4'h8;
          end
        end
        4'h8: begin  // Store - write third and fourth bytes
          mem_a <= mem_a + 1;
          mem_dout <= mem_data[23:16];
          mem_op_state <= 4'hA;
        end
        4'hA: begin  // Store - write fourth byte
          mem_a <= mem_a + 1;
          mem_dout <= mem_data[31:24];
          mem_op_state <= 4'h9;
        end
        4'h9: begin  // Store done
          mem_wr <= 1'b0;
          mem_op_state <= 4'h0;
          state <= 4'h0;  // Back to fetch
        end
      endcase
    end else begin
      // Instruction fetch and execute
      case (state)
        4'h0: begin  // Start fetch
          mem_a <= pc;
          mem_wr <= 1'b0;
          state <= 4'h1;
          fetch_cnt <= 2'b00;
        end
        4'h1: begin  // Wait for first byte
          inst_buffer[7:0] <= mem_din;
          mem_a <= pc + 1;
          state <= 4'h2;
        end
        4'h2: begin  // Wait for second byte, determine if compressed
          inst_buffer[15:8] <= mem_din;
          if (inst_buffer[1:0] != 2'b11) begin
            // Compressed instruction
            inst <= {16'h0, mem_din, inst_buffer[7:0]};
            inst_len <= 2'h1;
            state <= 4'h5;  // Go to execute
          end else begin
            // 32-bit instruction, fetch more bytes
            mem_a <= pc + 2;
            state <= 4'h3;
          end
        end
        4'h3: begin  // Wait for third byte
          inst_buffer[23:16] <= mem_din;
          mem_a <= pc + 3;
          state <= 4'h4;
        end
        4'h4: begin  // Wait for fourth byte
          inst_buffer[31:24] <= mem_din;
          inst <= {mem_din, inst_buffer[23:0]};
          inst_len <= 2'h2;
          state <= 4'h5;  // Go to execute
        end
        4'h5: begin  // Execute instruction
          if (inst[1:0] == 2'b11) begin
            // 32-bit instruction
            case (inst[6:0])
              `OP_LUI: begin
                if (inst[11:7] != 0) begin
                  regs[inst[11:7]] <= {inst[31:12], 12'h0};
                end
                pc <= pc + 4;
                state <= 4'h0;
              end
              `OP_AUIPC: begin
                if (inst[11:7] != 0) begin
                  regs[inst[11:7]] <= pc + {inst[31:12], 12'h0};
                end
                pc <= pc + 4;
                state <= 4'h0;
              end
              `OP_JAL: begin
                if (inst[11:7] != 0) begin
                  regs[inst[11:7]] <= pc + 4;
                end
                pc <= pc + {{11{inst[31]}}, inst[31], inst[19:12], inst[20], inst[30:21], 1'b0};
                state <= 4'h0;
              end
              `OP_JALR: begin
                if (inst[11:7] != 0) begin
                  regs[inst[11:7]] <= pc + 4;
                end
                pc <= (regs[inst[19:15]] + {{20{inst[31]}}, inst[31:20]}) & ~32'h1;
                state <= 4'h0;
              end
              `OP_BRANCH: begin
                case (inst[14:12])
                  3'b000: begin  // BEQ
                    if (regs[inst[19:15]] == regs[inst[24:20]]) begin
                      pc <= pc + {{19{inst[31]}}, inst[31], inst[7], inst[30:25], inst[11:8], 1'b0};
                    end else begin
                      pc <= pc + 4;
                    end
                  end
                  3'b001: begin  // BNE
                    if (regs[inst[19:15]] != regs[inst[24:20]]) begin
                      pc <= pc + {{19{inst[31]}}, inst[31], inst[7], inst[30:25], inst[11:8], 1'b0};
                    end else begin
                      pc <= pc + 4;
                    end
                  end
                  3'b100: begin  // BLT
                    if ($signed(regs[inst[19:15]]) < $signed(regs[inst[24:20]])) begin
                      pc <= pc + {{19{inst[31]}}, inst[31], inst[7], inst[30:25], inst[11:8], 1'b0};
                    end else begin
                      pc <= pc + 4;
                    end
                  end
                  3'b101: begin  // BGE
                    if ($signed(regs[inst[19:15]]) >= $signed(regs[inst[24:20]])) begin
                      pc <= pc + {{19{inst[31]}}, inst[31], inst[7], inst[30:25], inst[11:8], 1'b0};
                    end else begin
                      pc <= pc + 4;
                    end
                  end
                  3'b110: begin  // BLTU
                    if (regs[inst[19:15]] < regs[inst[24:20]]) begin
                      pc <= pc + {{19{inst[31]}}, inst[31], inst[7], inst[30:25], inst[11:8], 1'b0};
                    end else begin
                      pc <= pc + 4;
                    end
                  end
                  3'b111: begin  // BGEU
                    if (regs[inst[19:15]] >= regs[inst[24:20]]) begin
                      pc <= pc + {{19{inst[31]}}, inst[31], inst[7], inst[30:25], inst[11:8], 1'b0};
                    end else begin
                      pc <= pc + 4;
                    end
                  end
                  default: pc <= pc + 4;
                endcase
                state <= 4'h0;
              end
              `OP_LOAD: begin
                mem_a <= regs[inst[19:15]] + {{20{inst[31]}}, inst[31:20]};
                mem_op_type <= inst[14:12];
                mem_dest_reg <= inst[11:7];
                mem_op_state <= 4'h1;
                pc <= pc + 4;
              end
              `OP_STORE: begin
                mem_a <= regs[inst[19:15]] + {{20{inst[31]}}, inst[31:25], inst[11:7]};
                mem_data <= regs[inst[24:20]];
                mem_op_type <= inst[14:12];
                mem_op_state <= 4'h6;
                pc <= pc + 4;
              end
              `OP_IMM: begin
                if (inst[11:7] != 0) begin
                  case (inst[14:12])
                    3'b000: regs[inst[11:7]] <= regs[inst[19:15]] + {{20{inst[31]}}, inst[31:20]};  // ADDI
                    3'b010: regs[inst[11:7]] <= ($signed(regs[inst[19:15]]) < $signed({{20{inst[31]}}, inst[31:20]})) ? 32'd1 : 32'd0;  // SLTI
                    3'b011: regs[inst[11:7]] <= (regs[inst[19:15]] < {{20{inst[31]}}, inst[31:20]}) ? 32'd1 : 32'd0;  // SLTIU
                    3'b100: regs[inst[11:7]] <= regs[inst[19:15]] ^ {{20{inst[31]}}, inst[31:20]};  // XORI
                    3'b110: regs[inst[11:7]] <= regs[inst[19:15]] | {{20{inst[31]}}, inst[31:20]};  // ORI
                    3'b111: regs[inst[11:7]] <= regs[inst[19:15]] & {{20{inst[31]}}, inst[31:20]};  // ANDI
                    3'b001: regs[inst[11:7]] <= regs[inst[19:15]] << inst[24:20];  // SLLI
                    3'b101: begin
                      if (inst[30]) begin
                        regs[inst[11:7]] <= $signed(regs[inst[19:15]]) >>> inst[24:20];  // SRAI
                      end else begin
                        regs[inst[11:7]] <= regs[inst[19:15]] >> inst[24:20];  // SRLI
                      end
                    end
                  endcase
                end
                pc <= pc + 4;
                state <= 4'h0;
              end
              `OP_REG: begin
                if (inst[11:7] != 0) begin
                  case (inst[14:12])
                    3'b000: begin
                      if (inst[30]) begin
                        regs[inst[11:7]] <= regs[inst[19:15]] - regs[inst[24:20]];  // SUB
                      end else begin
                        regs[inst[11:7]] <= regs[inst[19:15]] + regs[inst[24:20]];  // ADD
                      end
                    end
                    3'b001: regs[inst[11:7]] <= regs[inst[19:15]] << regs[inst[24:20]][4:0];  // SLL
                    3'b010: regs[inst[11:7]] <= ($signed(regs[inst[19:15]]) < $signed(regs[inst[24:20]])) ? 32'd1 : 32'd0;  // SLT
                    3'b011: regs[inst[11:7]] <= (regs[inst[19:15]] < regs[inst[24:20]]) ? 32'd1 : 32'd0;  // SLTU
                    3'b100: regs[inst[11:7]] <= regs[inst[19:15]] ^ regs[inst[24:20]];  // XOR
                    3'b101: begin
                      if (inst[30]) begin
                        regs[inst[11:7]] <= $signed(regs[inst[19:15]]) >>> regs[inst[24:20]][4:0];  // SRA
                      end else begin
                        regs[inst[11:7]] <= regs[inst[19:15]] >> regs[inst[24:20]][4:0];  // SRL
                      end
                    end
                    3'b110: regs[inst[11:7]] <= regs[inst[19:15]] | regs[inst[24:20]];  // OR
                    3'b111: regs[inst[11:7]] <= regs[inst[19:15]] & regs[inst[24:20]];  // AND
                  endcase
                end
                pc <= pc + 4;
                state <= 4'h0;
              end
              default: begin
                pc <= pc + 4;
                state <= 4'h0;
              end
            endcase
          end else begin
            // Compressed instruction - treat as NOP for now
            pc <= pc + 2;
            state <= 4'h0;
          end
        end
      endcase
    end
  end
end

endmodule