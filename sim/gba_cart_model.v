//
// gba_cart_model.v -- behavioural model of an e-Reader cartridge for simulation.
//
// * ROM: /CS falling edge latches the halfword address {A[23:16], AD[15:0]},
//   /RD low drives AD with the word, /RD rising increments the address.
//   Header bytes 0xA0..0xAF read "CARDE READER" + game code PSAE.
// * FLASH: 128K, two 64K banks, Macronix-style command set
//   (ID, B0 bank switch, 4K sector erase, byte program), with busy periods
//   during which reads return DQ7 data-polling status.
//
// Pin conventions match gba_cart_bus: the testbench resolves the shared lines
// (FPGA drives when its dir bit is 1, the model drives otherwise).
//
// Runtime knobs the testbench sets hierarchically (then rescans with Y):
//   gb_mode      behave as a Game Boy cartridge: drive D[7:0] (pins 22-29) whenever
//                /RD is low and A15 is low, whatever /CS and /CS2 do; no GBA ROM/flash
//   game_code    GBA header bytes 0xAC..0xAF (default "PSAE")
//   mfr, dev     flash ID bytes
//   stuck_en     byte programs at stuck_addr have no effect (byte stays erased)
//   erase_hang   a sector erase never finishes (busy until the testbench clears busy)
//

`timescale 1ns/1ps
`default_nettype none

module gba_cart_model #(
    parameter [7:0]  FLASH_MFR      = 8'hC2,
    parameter [7:0]  FLASH_DEV      = 8'h09,
    parameter integer ERASE_BUSY_NS = 200000,   // shortened for simulation
    parameter integer PROG_BUSY_NS  = 2000,
    parameter        IS_EREADER     = 1
)(
    input  wire [15:0] ad_from_fpga,
    output reg  [15:0] ad_to_fpga,
    input  wire [7:0]  hi_from_fpga,
    output reg  [7:0]  hi_to_fpga,
    input  wire        cs_n,
    input  wire        cs2_n,
    input  wire        rd_n,
    input  wire        wr_n
);

// ------------------------------------------------------------------ ROM
reg [23:0] rom_addr;

reg        gb_mode   = 1'b0;
reg [31:0] game_code = "PSAE";
reg [7:0]  mfr       = FLASH_MFR;
reg [7:0]  dev       = FLASH_DEV;
reg        stuck_en  = 1'b0;
reg [16:0] stuck_addr = 17'd0;
reg        erase_hang = 1'b0;

function [15:0] rom_word;
    input [23:0] a;               // halfword address
    reg   [7:0]  lo, hi;
    reg   [23:0] b;               // byte address
    begin
        b = {a[22:0], 1'b0};
        lo = b[7:0] ^ b[15:8];
        hi = (b[7:0] + 8'd1) ^ b[15:8];
        if (IS_EREADER) begin
            case (b)
            24'hA0: begin lo = "C"; hi = "A"; end
            24'hA2: begin lo = "R"; hi = "D"; end
            24'hA4: begin lo = "E"; hi = " "; end
            24'hA6: begin lo = "R"; hi = "E"; end
            24'hA8: begin lo = "A"; hi = "D"; end
            24'hAA: begin lo = "E"; hi = "R"; end
            24'hAC: begin lo = game_code[31:24]; hi = game_code[23:16]; end
            24'hAE: begin lo = game_code[15:8];  hi = game_code[7:0];   end
            24'hB2: begin lo = 8'h96; hi = 8'h00; end    // fixed header value
            default: ;
            endcase
        end
        rom_word = {hi, lo};
    end
endfunction

// Game Boy ROM: Nintendo logo start at 0x0104, zeros elsewhere
function [7:0] gb_byte;
    input [15:0] a;
    begin
        case (a)
        16'h0104: gb_byte = 8'hCE; 16'h0105: gb_byte = 8'hED;
        16'h0106: gb_byte = 8'h66; 16'h0107: gb_byte = 8'h66;
        16'h0108: gb_byte = 8'hCC; 16'h0109: gb_byte = 8'h0D;
        16'h010A: gb_byte = 8'h00; 16'h010B: gb_byte = 8'h0B;
        default:  gb_byte = 8'h00;
        endcase
    end
endfunction

always @(negedge cs_n) rom_addr = {hi_from_fpga, ad_from_fpga};
always @(posedge rd_n) if (!cs_n) rom_addr = rom_addr + 24'd1;

// ------------------------------------------------------------------ FLASH
reg [7:0]  flash [0:131071];
reg        bank;
reg [3:0]  cmd_state;
reg        id_mode;
reg        busy;
reg        busy_is_erase;
reg [16:0] busy_addr;
reg [7:0]  busy_data;
reg        toggle;
integer    busy_dur;
event      start_busy;

always @(start_busy) begin
    busy = 1;
    if (busy_is_erase && erase_hang)
        wait (!busy);                       // released by the testbench
    else
        #(busy_dur) busy = 0;
end

localparam C_READ = 4'd0, C_U1 = 4'd1, C_U2 = 4'd2, C_ERASE_PRE = 4'd3,
           C_EU1 = 4'd4, C_EU2 = 4'd5, C_PROG = 4'd6, C_BANK = 4'd7;

integer i;
initial begin
    for (i = 0; i < 131072; i = i + 1) flash[i] = 8'hFF;
    bank = 0; cmd_state = C_READ; id_mode = 0; busy = 0; toggle = 0;
    ad_to_fpga = 16'hFFFF;
    hi_to_fpga = 8'hFF;
end

// error counters the testbench can inspect
integer writes_while_busy = 0;
integer program_without_erase = 0;

wire [16:0] phys = {bank, ad_from_fpga};

// Array read through a function so the read block below is not sensitive to all
// 131072 words (slow to compile). Flash contents only change while /RD is high.
function [7:0] flash_byte;
    input [16:0] a;
    flash_byte = flash[a];
endfunction

// reads
always @(*) begin
    if (gb_mode) begin
        hi_to_fpga = (!rd_n && !ad_from_fpga[15]) ? gb_byte(ad_from_fpga) : 8'hFF;
        ad_to_fpga = 16'hFFFF;
    end else begin
        if (!cs2_n && !rd_n) begin
            if (busy) begin
                if (busy_is_erase) hi_to_fpga = {1'b0, toggle, 6'h00};
                else               hi_to_fpga = {~busy_data[7], toggle, 6'h00};
            end else if (id_mode && ad_from_fpga == 16'h0000) hi_to_fpga = mfr;
            else if (id_mode && ad_from_fpga == 16'h0001)     hi_to_fpga = dev;
            else hi_to_fpga = flash_byte(phys);
        end else begin
            hi_to_fpga = 8'hFF;
        end
        if (!cs_n && !rd_n) ad_to_fpga = rom_word(rom_addr);
        else                ad_to_fpga = 16'hFFFF;
    end
end

always @(posedge rd_n) if (!cs2_n && busy) toggle = ~toggle;

// writes: latch on rising /WR while /CS2 is low
always @(posedge wr_n) begin
    if (!cs2_n && !gb_mode) begin
        if (busy) begin
            writes_while_busy = writes_while_busy + 1;
        end else begin
            case (cmd_state)
            C_READ, C_ERASE_PRE: begin
                if (ad_from_fpga == 16'h5555 && hi_from_fpga == 8'hAA)
                    cmd_state = (cmd_state == C_ERASE_PRE) ? C_EU1 : C_U1;
                else if (hi_from_fpga == 8'hF0) begin
                    id_mode = 0; cmd_state = C_READ;
                end else
                    cmd_state = C_READ;
            end
            C_U1: cmd_state = (ad_from_fpga == 16'h2AAA && hi_from_fpga == 8'h55) ? C_U2 : C_READ;
            C_U2: begin
                cmd_state = C_READ;
                if (ad_from_fpga == 16'h5555) begin
                    case (hi_from_fpga)
                    8'h90: id_mode = 1;
                    8'hF0: id_mode = 0;
                    8'h80: cmd_state = C_ERASE_PRE;
                    8'hA0: cmd_state = C_PROG;
                    8'hB0: cmd_state = C_BANK;
                    default: ;
                    endcase
                end
            end
            C_EU1: cmd_state = (ad_from_fpga == 16'h2AAA && hi_from_fpga == 8'h55) ? C_EU2 : C_READ;
            C_EU2: begin
                cmd_state = C_READ;
                if (hi_from_fpga == 8'h30) begin
                    for (i = 0; i < 4096; i = i + 1)
                        flash[{bank, ad_from_fpga[15:12], 12'h000} + i] = 8'hFF;
                    busy_is_erase = 1;
                    busy_dur = ERASE_BUSY_NS;
                    busy = 1;
                    -> start_busy;
                end else if (ad_from_fpga == 16'h5555 && hi_from_fpga == 8'h10) begin
                    for (i = 0; i < 131072; i = i + 1) flash[i] = 8'hFF;
                    busy_is_erase = 1;
                    busy_dur = ERASE_BUSY_NS;
                    busy = 1;
                    -> start_busy;
                end
            end
            C_PROG: begin
                cmd_state = C_READ;
                if ((flash[phys] & hi_from_fpga) != hi_from_fpga)
                    program_without_erase = program_without_erase + 1;
                busy_addr = phys;
                busy_data = hi_from_fpga;
                if (!(stuck_en && phys == stuck_addr))
                    flash[phys] = flash[phys] & hi_from_fpga;
                busy_is_erase = 0;
                busy_dur = PROG_BUSY_NS;
                busy = 1;
                -> start_busy;
            end
            C_BANK: begin
                cmd_state = C_READ;
                if (ad_from_fpga == 16'h0000) bank = hi_from_fpga[0];
            end
            default: cmd_state = C_READ;
            endcase
        end
    end
end

endmodule

`default_nettype wire
