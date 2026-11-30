//
// text_display.v
//
// 40x30 character text mode at 320x240, using the template's video timing
// (12.288 MHz pixel clock, 400 clocks per line, 512 lines per frame).
//
// Text RAM: 2048 bytes, address = {row[4:0], col[5:0]}. Written from the system
// clock domain (wclk) and read from the video clock domain (dual-clock BRAM, so
// no other clock-domain crossing is needed).
//
// Character byte: bit 7 = highlight colour, bits 6..0 = glyph (see font_rom.v).
//

`default_nettype none

module text_display (
    // write side (system clock)
    input  wire         wclk,
    input  wire         we,
    input  wire  [10:0] waddr,
    input  wire  [7:0]  wdata,

    // video side
    input  wire         vclk,
    input  wire         reset_n,
    output reg   [23:0] vid_rgb,
    output reg          vid_de,
    output reg          vid_vs,
    output reg          vid_hs
);

localparam [9:0] V_BPORCH = 10'd10;
localparam [9:0] V_ACTIVE = 10'd240;
localparam [9:0] V_TOTAL  = 10'd512;
localparam [9:0] H_BPORCH = 10'd10;
localparam [9:0] H_ACTIVE = 10'd320;
localparam [9:0] H_TOTAL  = 10'd400;

localparam [23:0] C_BG    = 24'h141C2C;
localparam [23:0] C_FG    = 24'hD8DEE8;
localparam [23:0] C_HI    = 24'hFFC040;

// ---------------------------------------------------------------- text RAM
reg [7:0] tram [0:2047];
reg [7:0] tram_q;
reg [10:0] tram_raddr;

always @(posedge wclk) begin
    if (we) tram[waddr] <= wdata;
end
always @(posedge vclk) begin
    tram_q <= tram[tram_raddr];
end

// ---------------------------------------------------------------- font ROM
reg  [9:0] font_addr;
wire [7:0] font_q;
font_rom ufont (
    .clk  ( vclk ),
    .addr ( font_addr ),
    .q    ( font_q )
);

// ---------------------------------------------------------------- timing
reg [9:0] x_count;
reg [9:0] y_count;

wire [9:0] vis_x = x_count - H_BPORCH;
wire [9:0] vis_y = y_count - V_BPORCH;
wire       active = (x_count >= H_BPORCH) && (x_count < H_ACTIVE + H_BPORCH) &&
                    (y_count >= V_BPORCH) && (y_count < V_ACTIVE + V_BPORCH);

// Pipeline (edges E0..E4 after the counter value X is present):
//   E0 tram_raddr <= addr(X)        E1 tram_q <= RAM[addr(X)]
//   E2 font_addr  <= {tram_q,row}   E3 font_q <= ROM[font_addr]
//   E4 vid_rgb    <= pixel
// so sync/enable/pixel-index travel through a 4-deep delay line.
reg  [3:0] de_d, vs_d, hs_d;
reg  [2:0] px_d0, px_d1, px_d2, px_d3;
reg  [2:0] row_d0, row_d1;
reg        hi_d3, hi_d3_r;

always @(posedge vclk or negedge reset_n) begin
    if (!reset_n) begin
        x_count <= 10'd0;
        y_count <= 10'd0;
        vid_de  <= 1'b0;
        vid_vs  <= 1'b0;
        vid_hs  <= 1'b0;
        vid_rgb <= 24'h0;
        de_d    <= 4'd0;
        vs_d    <= 4'd0;
        hs_d    <= 4'd0;
    end else begin
        // counters
        if (x_count == H_TOTAL - 1) begin
            x_count <= 10'd0;
            if (y_count == V_TOTAL - 1) y_count <= 10'd0;
            else                        y_count <= y_count + 10'd1;
        end else begin
            x_count <= x_count + 10'd1;
        end

        // E0
        tram_raddr <= {vis_y[7:3], vis_x[8:3]};
        de_d   <= {de_d[2:0], active};
        vs_d   <= {vs_d[2:0], (x_count == 10'd0) && (y_count == 10'd0)};
        hs_d   <= {hs_d[2:0], (x_count == 10'd3)};
        px_d0  <= vis_x[2:0];
        row_d0 <= vis_y[2:0];
        // E1
        px_d1  <= px_d0;
        row_d1 <= row_d0;
        // E2
        font_addr <= {tram_q[6:0], row_d1};
        hi_d3  <= tram_q[7];
        px_d2  <= px_d1;
        // E3
        px_d3  <= px_d2;
        // E4
        vid_de <= de_d[3];
        vid_vs <= vs_d[3];
        vid_hs <= hs_d[3];
        if (de_d[3])
            vid_rgb <= font_q[3'd7 - px_d3] ? (hi_d3_r ? C_HI : C_FG) : C_BG;
        else
            vid_rgb <= 24'h000000;
    end
end

// highlight bit is captured at E2 (same time as font_addr); delay one more to E3
always @(posedge vclk) hi_d3_r <= hi_d3;

endmodule

`default_nettype wire
