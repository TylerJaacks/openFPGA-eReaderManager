//
// gba_flash_ctrl.v
//
// GBA cartridge backup-FLASH command layer (64K/128K Macronix / Sanyo / Panasonic /
// SST style parts; the e-Reader uses a 128K part with two 64K banks).
//
// Commands are executed as a small micro-program of bus cycles (see uop()):
//
//   CMD_READ    rd_data <= [addr]
//   CMD_PROGRAM AA@5555 55@2AAA A0@5555 data@addr, then poll [addr] == data
//   CMD_ERASE   AA@5555 55@2AAA 80@5555 AA@5555 55@2AAA 30@addr(4K sector), poll [addr] == FF
//   CMD_BANK    AA@5555 55@2AAA B0@5555 data@0000            (128K parts only)
//   CMD_ID      AA@5555 55@2AAA 90@5555, wait, id <= {[0000],[0001]}, AA 55 F0, wait
//   CMD_RESET   F0@5555
//
// Polling needs two consecutive matching reads. On a poll timeout the chip is sent a
// reset (F0) and cmd_err is raised together with cmd_done.
//

`default_nettype none

module gba_flash_ctrl #(
    parameter integer DELAY_LOG2        = 21,   // ID-mode settle delay: 2^21 clk ~ 28 ms
    parameter integer POLL_SHORT_LOG2   = 20,   // byte program timeout ~ 14 ms
    parameter integer POLL_LONG_LOG2    = 28    // sector erase timeout ~ 3.6 s
)(
    input  wire         clk,
    input  wire         reset,

    input  wire         cmd_req,        // accepted when !cmd_busy
    input  wire  [2:0]  cmd,
    input  wire  [15:0] cmd_addr,
    input  wire  [7:0]  cmd_data,
    output wire         cmd_busy,
    output reg          cmd_done,       // 1-cycle pulse
    output reg          cmd_err,        // valid with cmd_done
    output reg   [7:0]  rd_data,
    output reg   [15:0] id,             // {manufacturer, device}

    // to gba_cart_bus
    output reg          bus_req,
    output reg   [1:0]  bus_op,
    output reg   [23:0] bus_addr,
    output reg   [7:0]  bus_wdata,
    input  wire  [15:0] bus_rdata,
    input  wire         bus_ready,
    input  wire         bus_done
);

localparam [2:0] CMD_READ    = 3'd0;
localparam [2:0] CMD_PROGRAM = 3'd1;
localparam [2:0] CMD_ERASE   = 3'd2;
localparam [2:0] CMD_BANK    = 3'd3;
localparam [2:0] CMD_ID      = 3'd4;
localparam [2:0] CMD_RESET   = 3'd5;

localparam [1:0] BUS_ROM_RD  = 2'd0;
localparam [1:0] BUS_SRAM_RD = 2'd1;
localparam [1:0] BUS_SRAM_WR = 2'd2;

// micro-op encoding: {type[2:0], asel[2:0], dsel, tsel, const[7:0]} = 16 bits
localparam [2:0] U_END   = 3'd0;
localparam [2:0] U_WR    = 3'd1;
localparam [2:0] U_RD    = 3'd2;   // rd_data <= [a]
localparam [2:0] U_RDHI  = 3'd3;   // id[15:8] <= [a]
localparam [2:0] U_RDLO  = 3'd4;   // id[7:0]  <= [a]
localparam [2:0] U_POLL  = 3'd5;   // until [a] == d twice
localparam [2:0] U_DELAY = 3'd6;

localparam [2:0] A_5555 = 3'd0;
localparam [2:0] A_2AAA = 3'd1;
localparam [2:0] A_0000 = 3'd2;
localparam [2:0] A_0001 = 3'd3;
localparam [2:0] A_CMD  = 3'd4;

// d: 0 = constant, 1 = cmd_data ; t: 0 = short poll timeout, 1 = long
function [15:0] U;
    input [2:0] typ;
    input [2:0] asel;
    input       dsel;
    input       tsel;
    input [7:0] k;
    U = {typ, asel, dsel, tsel, k};
endfunction

function [15:0] uop;
    input [2:0] c;
    input [3:0] step;
    begin
        uop = U(U_END, A_5555, 1'b0, 1'b0, 8'h00);
        case (c)
        CMD_READ: case (step)
            4'd0: uop = U(U_RD,   A_CMD,  1'b0, 1'b0, 8'h00);
            default: ;
        endcase
        CMD_PROGRAM: case (step)
            4'd0: uop = U(U_WR,   A_5555, 1'b0, 1'b0, 8'hAA);
            4'd1: uop = U(U_WR,   A_2AAA, 1'b0, 1'b0, 8'h55);
            4'd2: uop = U(U_WR,   A_5555, 1'b0, 1'b0, 8'hA0);
            4'd3: uop = U(U_WR,   A_CMD,  1'b1, 1'b0, 8'h00);
            4'd4: uop = U(U_POLL, A_CMD,  1'b1, 1'b0, 8'h00);
            default: ;
        endcase
        CMD_ERASE: case (step)
            4'd0: uop = U(U_WR,   A_5555, 1'b0, 1'b0, 8'hAA);
            4'd1: uop = U(U_WR,   A_2AAA, 1'b0, 1'b0, 8'h55);
            4'd2: uop = U(U_WR,   A_5555, 1'b0, 1'b0, 8'h80);
            4'd3: uop = U(U_WR,   A_5555, 1'b0, 1'b0, 8'hAA);
            4'd4: uop = U(U_WR,   A_2AAA, 1'b0, 1'b0, 8'h55);
            4'd5: uop = U(U_WR,   A_CMD,  1'b0, 1'b0, 8'h30);
            4'd6: uop = U(U_POLL, A_CMD,  1'b0, 1'b1, 8'hFF);
            default: ;
        endcase
        CMD_BANK: case (step)
            4'd0: uop = U(U_WR,   A_5555, 1'b0, 1'b0, 8'hAA);
            4'd1: uop = U(U_WR,   A_2AAA, 1'b0, 1'b0, 8'h55);
            4'd2: uop = U(U_WR,   A_5555, 1'b0, 1'b0, 8'hB0);
            4'd3: uop = U(U_WR,   A_0000, 1'b1, 1'b0, 8'h00);
            default: ;
        endcase
        CMD_ID: case (step)
            4'd0: uop = U(U_WR,   A_5555, 1'b0, 1'b0, 8'hAA);
            4'd1: uop = U(U_WR,   A_2AAA, 1'b0, 1'b0, 8'h55);
            4'd2: uop = U(U_WR,   A_5555, 1'b0, 1'b0, 8'h90);
            4'd3: uop = U(U_DELAY,A_5555, 1'b0, 1'b0, 8'h00);
            4'd4: uop = U(U_RDHI, A_0000, 1'b0, 1'b0, 8'h00);
            4'd5: uop = U(U_RDLO, A_0001, 1'b0, 1'b0, 8'h00);
            4'd6: uop = U(U_WR,   A_5555, 1'b0, 1'b0, 8'hAA);
            4'd7: uop = U(U_WR,   A_2AAA, 1'b0, 1'b0, 8'h55);
            4'd8: uop = U(U_WR,   A_5555, 1'b0, 1'b0, 8'hF0);
            4'd9: uop = U(U_DELAY,A_5555, 1'b0, 1'b0, 8'h00);
            default: ;
        endcase
        CMD_RESET: case (step)
            4'd0: uop = U(U_WR,   A_5555, 1'b0, 1'b0, 8'hF0);
            4'd1: uop = U(U_DELAY,A_5555, 1'b0, 1'b0, 8'h00);
            default: ;
        endcase
        default: ;
        endcase
    end
endfunction

localparam [2:0]
    F_IDLE    = 3'd0,
    F_FETCH   = 3'd1,
    F_ISSUE   = 3'd2,
    F_WAIT    = 3'd3,
    F_DELAY   = 3'd4,
    F_RECOVER = 3'd5,
    F_RECWAIT = 3'd6,
    F_FINISH  = 3'd7;

reg  [2:0]  fstate;
reg  [2:0]  c_cmd;
reg  [15:0] c_addr;
reg  [7:0]  c_data;
reg  [3:0]  step;
reg  [15:0] cur;
reg  [28:0] timer;
reg         poll_ok_once;
reg         timed_out;

assign cmd_busy = (fstate != F_IDLE);

wire [2:0]  cur_typ  = cur[15:13];
wire [2:0]  cur_asel = cur[12:10];
wire        cur_dsel = cur[9];
wire        cur_tsel = cur[8];
wire [7:0]  cur_k    = cur[7:0];

reg  [15:0] cur_a;
always @(*) begin
    case (cur_asel)
    A_5555:  cur_a = 16'h5555;
    A_2AAA:  cur_a = 16'h2AAA;
    A_0000:  cur_a = 16'h0000;
    A_0001:  cur_a = 16'h0001;
    default: cur_a = c_addr;
    endcase
end
wire [7:0] cur_d = cur_dsel ? c_data : cur_k;

always @(posedge clk) begin
    cmd_done <= 1'b0;
    bus_req  <= 1'b0;

    if (reset) begin
        fstate    <= F_IDLE;
        cmd_err   <= 1'b0;
        rd_data   <= 8'h00;
        id        <= 16'h0000;
        step      <= 4'd0;
        timer     <= 29'd0;
        timed_out <= 1'b0;
        bus_op    <= BUS_SRAM_RD;
        bus_addr  <= 24'd0;
        bus_wdata <= 8'h00;
    end else begin
        case (fstate)
        F_IDLE: begin
            if (cmd_req) begin
                c_cmd     <= cmd;
                c_addr    <= cmd_addr;
                c_data    <= cmd_data;
                step      <= 4'd0;
                cmd_err   <= 1'b0;
                timed_out <= 1'b0;
                fstate    <= F_FETCH;
            end
        end

        F_FETCH: begin
            cur          <= uop(c_cmd, step);
            poll_ok_once <= 1'b0;
            timer        <= 29'd0;
            fstate       <= F_ISSUE;
        end

        F_ISSUE: begin
            case (cur_typ)
            U_END: fstate <= F_FINISH;
            U_DELAY: begin
                timer  <= 29'd0;
                fstate <= F_DELAY;
            end
            default: if (bus_ready) begin
                bus_req   <= 1'b1;
                bus_op    <= (cur_typ == U_WR) ? BUS_SRAM_WR : BUS_SRAM_RD;
                bus_addr  <= {8'h00, cur_a};
                bus_wdata <= cur_d;
                fstate    <= F_WAIT;
            end
            endcase
        end

        F_WAIT: begin
            // poll timeout counts total time spent in this micro-op
            timer <= timer + 29'd1;
            if (bus_done) begin
                case (cur_typ)
                U_RD:   begin rd_data  <= bus_rdata[7:0]; step <= step + 4'd1; fstate <= F_FETCH; end
                U_RDHI: begin id[15:8] <= bus_rdata[7:0]; step <= step + 4'd1; fstate <= F_FETCH; end
                U_RDLO: begin id[7:0]  <= bus_rdata[7:0]; step <= step + 4'd1; fstate <= F_FETCH; end
                U_POLL: begin
                    rd_data <= bus_rdata[7:0];
                    if (bus_rdata[7:0] == cur_d) begin
                        if (poll_ok_once) begin
                            step   <= step + 4'd1;
                            fstate <= F_FETCH;
                        end else begin
                            poll_ok_once <= 1'b1;
                            fstate       <= F_ISSUE;      // read again to confirm
                        end
                    end else begin
                        poll_ok_once <= 1'b0;
                        if ((cur_tsel  && timer[POLL_LONG_LOG2]) ||
                            (!cur_tsel && timer[POLL_SHORT_LOG2])) begin
                            timed_out <= 1'b1;
                            fstate    <= F_RECOVER;
                        end else begin
                            fstate <= F_ISSUE;
                        end
                    end
                end
                default: begin step <= step + 4'd1; fstate <= F_FETCH; end   // U_WR
                endcase
            end
        end

        F_DELAY: begin
            timer <= timer + 29'd1;
            if (timer[DELAY_LOG2]) begin
                step   <= step + 4'd1;
                fstate <= F_FETCH;
            end
        end

        // timeout: put the chip back in read-array mode
        F_RECOVER: if (bus_ready) begin
            bus_req   <= 1'b1;
            bus_op    <= BUS_SRAM_WR;
            bus_addr  <= 24'h005555;
            bus_wdata <= 8'hF0;
            fstate    <= F_RECWAIT;
        end
        F_RECWAIT: if (bus_done) begin
            fstate <= F_FINISH;
        end

        F_FINISH: begin
            cmd_done <= 1'b1;
            cmd_err  <= timed_out;
            fstate   <= F_IDLE;
        end

        default: fstate <= F_IDLE;
        endcase
    end
end

endmodule

`default_nettype wire
