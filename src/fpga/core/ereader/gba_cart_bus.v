//
// gba_cart_bus.v
//
// Low-level GBA cartridge bus engine for the Analogue Pocket cartridge slot.
// Performs single, fully handshaked bus cycles:
//
//   OP_ROM_RD   16-bit ROM read (/CS space). addr = halfword address A[24:1].
//   OP_SRAM_RD  8-bit save read  (/CS2 space, 0x0E000000). addr[15:0] = offset.
//   OP_SRAM_WR  8-bit save write (/CS2 space).
//   OP_PROBE_RD /RD pulse with NO chip select, address on AD, pins 22-29 as input.
//               Safe for both cartridge types: a GBA cart drives nothing, a Game Boy
//               cart (A0-A15 on AD, D0-D7 on pins 22-29) returns its ROM byte. Used to
//               detect a Game Boy cart before any GBA cycle drives pins 22-29.
//
// Pin conventions (core_top.v): AD[15:0] = {bank2, bank3}, A[23:16] = bank1 (also the
// 8-bit save data bus), bank0 = {PHI, /WR, /RD, /CS}, pin 30 = /CS2. Direction 1 = FPGA
// drives the cartridge, 0 = FPGA listens. Between cycles every bank is an input and
// every strobe is high, matching the template's safe idle state.
//
// ROM cycle (as implemented by working Pocket GBA cart cores): AD stays driven while /CS
// is low and /RD is high, because retail carts latch the address in that phase; AD is
// released on the same edge that /RD goes low. A[23:16] stays driven for the whole cycle.
//
// Timing is in clk cycles (74.25 MHz, 13.47 ns). Defaults are slow on purpose: the
// e-Reader BIOS itself uses 8 SRAM waitstates (~480 ns per access).
//

`default_nettype none

module gba_cart_bus #(
    parameter integer T_SETUP  = 10,   // address valid before chip select (~135 ns)
    parameter integer T_LATCH  = 8,    // chip select low before /RD or /WR (~108 ns)
    parameter integer T_STROBE = 32,   // /RD or /WR low time (~431 ns)
    parameter integer T_HOLD   = 8     // hold after the strobe and after chip select (~108 ns)
)(
    input  wire         clk,
    input  wire         reset,
    input  wire         enable,         // bus may only be used while the slot is powered

    // command interface
    input  wire         req,            // start an operation; sampled only while ready=1
    input  wire  [1:0]  op,
    input  wire  [23:0] addr,
    input  wire  [7:0]  wdata,
    output reg   [15:0] rdata,
    output wire         ready,
    output reg          done,           // one-cycle pulse when the operation finished

    // pin-level interface (mapped onto cart_tran_* in core_top)
    output reg   [15:0] ad_out,
    input  wire  [15:0] ad_in,
    output reg          ad_dir,         // cart_tran_bank2_dir and cart_tran_bank3_dir
    output reg   [7:0]  hi_out,
    input  wire  [7:0]  hi_in,
    output reg          hi_dir,         // cart_tran_bank1_dir
    output reg          cs_n,
    output reg          cs2_n,
    output reg          rd_n,
    output reg          wr_n,
    output wire         phi
);

localparam [1:0] OP_ROM_RD   = 2'd0;
localparam [1:0] OP_SRAM_RD  = 2'd1;
localparam [1:0] OP_SRAM_WR  = 2'd2;
localparam [1:0] OP_PROBE_RD = 2'd3;

assign phi = 1'b0;      // PHI held low, as a GBA does with PHI output disabled

localparam [2:0]
    S_IDLE   = 3'd0,
    S_SETUP  = 3'd1,    // address (and write data) driven, all strobes high
    S_LATCH  = 3'd2,    // chip select low, /RD and /WR high
    S_STROBE = 3'd3,    // /RD or /WR low
    S_HOLD   = 3'd4,    // strobe high, chip select still low
    S_DESEL  = 3'd5;    // chip select high, then release the bus

reg  [2:0]  state;
reg  [7:0]  tmr;
reg  [1:0]  cur_op;

assign ready = (state == S_IDLE) && enable && !reset;

// registered input sampling; the data is consumed at the end of a long strobe
reg [15:0] ad_in_r;
reg [7:0]  hi_in_r;
always @(posedge clk) begin
    ad_in_r <= ad_in;
    hi_in_r <= hi_in;
end

always @(posedge clk) begin
    done <= 1'b0;

    if (reset || !enable) begin
        state  <= S_IDLE;
        tmr    <= 8'd0;
        ad_out <= 16'h0000;
        ad_dir <= 1'b0;
        hi_out <= 8'h00;
        hi_dir <= 1'b0;
        cs_n   <= 1'b1;
        cs2_n  <= 1'b1;
        rd_n   <= 1'b1;
        wr_n   <= 1'b1;
        cur_op <= 2'd0;
    end else begin
        if (tmr != 8'd0)
            tmr <= tmr - 8'd1;

        case (state)
        S_IDLE: begin
            if (req) begin
                cur_op <= op;
                ad_out <= addr[15:0];
                ad_dir <= 1'b1;
                case (op)
                OP_ROM_RD:  begin hi_out <= addr[23:16]; hi_dir <= 1'b1; end
                OP_SRAM_WR: begin hi_out <= wdata;       hi_dir <= 1'b1; end
                default:    begin hi_out <= 8'h00;       hi_dir <= 1'b0; end
                endcase
                tmr   <= T_SETUP[7:0];
                state <= S_SETUP;
            end
        end

        S_SETUP: if (tmr == 8'd0) begin
            case (cur_op)
            OP_ROM_RD:   cs_n  <= 1'b0;     // falling edge latches the address
            OP_PROBE_RD: ;                  // no chip select at all
            default:     cs2_n <= 1'b0;
            endcase
            tmr   <= T_LATCH[7:0];
            state <= S_LATCH;
        end

        S_LATCH: if (tmr == 8'd0) begin
            if (cur_op == OP_SRAM_WR) begin
                wr_n <= 1'b0;
            end else begin
                rd_n <= 1'b0;
                if (cur_op == OP_ROM_RD)
                    ad_dir <= 1'b0;         // cartridge drives AD while /RD is low
            end
            tmr   <= T_STROBE[7:0];
            state <= S_STROBE;
        end

        S_STROBE: if (tmr == 8'd0) begin
            case (cur_op)
            OP_ROM_RD:  rdata <= ad_in_r;
            OP_SRAM_WR: ;
            default:    rdata <= {8'h00, hi_in_r};
            endcase
            rd_n  <= 1'b1;
            wr_n  <= 1'b1;                  // FLASH latches write data on the rising edge
            tmr   <= T_HOLD[7:0];
            state <= S_HOLD;
        end

        S_HOLD: if (tmr == 8'd0) begin
            cs_n  <= 1'b1;
            cs2_n <= 1'b1;
            tmr   <= T_HOLD[7:0];
            state <= S_DESEL;
        end

        S_DESEL: if (tmr == 8'd0) begin
            ad_dir <= 1'b0;
            hi_dir <= 1'b0;
            done   <= 1'b1;
            state  <= S_IDLE;
        end

        default: state <= S_IDLE;
        endcase
    end
end

endmodule

`default_nettype wire
