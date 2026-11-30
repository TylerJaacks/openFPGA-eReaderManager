//
// tb_text_display.v -- renders one video frame of text_display.v.
//
// Loads a 2048-byte text RAM image (+screen=<hex file>, default: every glyph, with
// highlighted rows), writes it through the write port, then captures one frame of
// 320x240 pixels into frame.hex (one RGB value per line). render_frame.py compares
// that frame pixel by pixel with the font table and writes frame.png.
//
// Also checks the video timing: 240 active lines of 320 pixels after 10 back-porch
// lines, one hsync per line, no vsync inside the frame, and black whenever DE is low.
//

`timescale 1ns/1ps
`default_nettype none

module tb_text_display;

reg wclk = 1'b0, vclk = 1'b0, reset_n = 1'b0;
always #6.734  wclk = ~wclk;        // 74.25 MHz
always #40.690 vclk = ~vclk;        // 12.288 MHz

reg         we = 1'b0;
reg  [10:0] waddr = 11'd0;
reg  [7:0]  wdata = 8'd0;
wire [23:0] rgb;
wire        de, vs, hs;

text_display dut (
    .wclk    ( wclk ),
    .we      ( we ),
    .waddr   ( waddr ),
    .wdata   ( wdata ),
    .vclk    ( vclk ),
    .reset_n ( reset_n ),
    .vid_rgb ( rgb ),
    .vid_de  ( de ),
    .vid_vs  ( vs ),
    .vid_hs  ( hs )
);

reg  [7:0]    img [0:2047];
reg  [8*256-1:0] fname;
integer       i, f, errors, px, lines, line_px, hs_in_frame;
reg           de_q;

initial begin
    errors = 0;
    for (i = 0; i < 2048; i = i + 1)
        img[i] = 8'h20;
    if ($value$plusargs("screen=%s", fname)) begin
        $readmemh(fname, img);
    end else begin
        for (i = 0; i < 1200; i = i + 1)       // glyph table; rows 1, 4, 7 .. highlighted
            img[(i / 40) * 64 + (i % 40)] = ((i / 40) % 3 == 1) ? (8'h80 | (i & 8'h7F)) : (i & 8'h7F);
    end
    f = $fopen("text_ram.hex", "w");
    for (i = 0; i < 2048; i = i + 1) $fwrite(f, "%h\n", img[i]);
    $fclose(f);

    for (i = 0; i < 2048; i = i + 1) begin
        @(posedge wclk);
        we <= 1'b1; waddr <= i; wdata <= img[i];
    end
    @(posedge wclk) we <= 1'b0;
    repeat (4) @(posedge vclk);
    reset_n = 1'b1;

    // skip the first (partial) frame, capture the second
    @(posedge vs);
    @(posedge vs);
    @(negedge vs);
    f = $fopen("frame.hex", "w");
    px = 0; lines = 0; line_px = 0; hs_in_frame = 0; de_q = 1'b0;
    while (px < 320 * 240) begin
        @(negedge vclk);
        if (hs) hs_in_frame = hs_in_frame + 1;
        if (vs) begin
            $display("FAIL: vsync inside the active frame"); errors = errors + 1;
        end
        if (!de && rgb !== 24'h000000) begin
            $display("FAIL: RGB not black outside DE"); errors = errors + 1;
        end
        if (de) begin
            $fwrite(f, "%h\n", rgb);
            px = px + 1;
            line_px = line_px + 1;
        end
        if (de_q && !de) begin
            if (line_px != 320) begin
                $display("FAIL: line %0d has %0d pixels", lines, line_px); errors = errors + 1;
            end
            lines = lines + 1;
            line_px = 0;
        end
        de_q = de;
    end
    $fclose(f);
    if (lines != 239) begin                    // the last line ends after the capture
        $display("FAIL: %0d complete active lines", lines + 1); errors = errors + 1;
    end
    if (hs_in_frame != 250) begin              // 10 back-porch lines + 240 active lines
        $display("FAIL: %0d hsync pulses from vsync to the last active line", hs_in_frame);
        errors = errors + 1;
    end
    if (errors == 0) $display("PASS: video timing, frame written to frame.hex");
    else             $display("FAILED: %0d video check(s)", errors);
    $finish;
end

initial begin
    #100000000;
    $display("FAIL: timeout");
    $finish;
end

endmodule

`default_nettype wire
