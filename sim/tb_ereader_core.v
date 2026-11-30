//
// tb_ereader_core.v -- end-to-end simulation of the e-Reader Injector controller.
//
// The testbench plays the Pocket: it reports cart power, sends deferload slot
// notifications, services APF target reads by streaming file bytes over the bridge,
// and reads the backup slot back. gba_cart_model plays the e-Reader.
//
// Checks:
//   * bus safety: no drive fight on AD / A[23:16] while the cartridge drives them,
//     /WR only in save space, no command written while the flash is busy
//   * the 128 KiB backup equals the flash, with 0xFF80-0xFFFF of each bank as 0xFF
//   * .raw strips (out of order, one file) decode to the record built by
//     tools/ereader_card.py; the same card as .bin strips does too
//   * writing changes bank 1 [0, record) only; bank 0 and bank 1 0xF000+ untouched
//   * a .sav import validates; a corrupted strip is rejected by the RS check
//   * strips loaded one file at a time; a .sav with a bad CRC is refused
//   * write failures (program timeout, erase timeout, verify mismatch) end with
//     bank 0 untouched and bank 0 reselected; a later write still succeeds
//   * refused cartridges (Game Boy, other GBA game, original JP e-Reader, unknown
//     flash, no slot power) get no save-space write at all
//   * the UI text screen shows the matching message at each step
//     (vvp -n tb.vvp +screens prints the screens)
//
// Built with -DREAL_TIMING (make real), the core keeps its own bus and flash timing and
// the model uses realistic busy times; that run stops before the fault scenarios.
//
// Run (from this directory):  make        (or see Makefile for the iverilog line)
//

`timescale 1ns/1ps
`default_nettype none

module tb_ereader_core;

`include "vectors/vectors.vh"

// ---------------------------------------------------------------- clock / reset
reg clk = 1'b0;
always #6.734 clk = ~clk;          // 74.25 MHz

reg         reset = 1'b1;
reg  [15:0] keys = 16'h0000;
reg         cart_powered = 1'b1;

// ---------------------------------------------------------------- bridge
reg  [31:0] bridge_addr = 32'h0;
reg         bridge_wr = 1'b0;
reg  [31:0] bridge_wr_data = 32'h0;
reg         bridge_rd = 1'b0;
wire [31:0] bridge_rd_data;

reg         ds_update = 1'b0;
reg  [15:0] ds_update_id = 16'h0;
reg  [31:0] ds_update_size = 32'h0;

wire        t_read;
wire [15:0] t_id;
wire [31:0] t_offset, t_bridgeaddr, t_length;
reg         t_done = 1'b0;
reg  [2:0]  t_err = 3'd0;

wire [9:0]  dt_addr;
wire        dt_wren;
wire [31:0] dt_data;

// ---------------------------------------------------------------- cartridge pins
wire [15:0] ad_out;
wire        ad_dir;
wire [7:0]  hi_out;
wire        hi_dir;
wire        cs_n, cs2_n, rd_n, wr_n, phi, bus_owned;
wire [15:0] cart_ad;
wire [7:0]  cart_hi;
wire [15:0] ad_in = ad_dir ? ad_out : cart_ad;
wire [7:0]  hi_in = hi_dir ? hi_out : cart_hi;

wire        tw_we;
wire [10:0] tw_addr;
wire [7:0]  tw_data;

`ifdef REAL_TIMING
// the core's own bus and flash timing (only the power-up settle and the A hold shortened)
localparam integer HOLD = 32000;
ereader_core #(
    .SETTLE_CYCLES    ( 2000 ),
    .HOLD_CYCLES      ( HOLD ),
    .TCMD_TIMEOUT     ( 5000000 )
) dut (
`else
localparam integer HOLD = 3200;
ereader_core #(
    .SETTLE_CYCLES    ( 200 ),
    .HOLD_CYCLES      ( HOLD ),
    .TCMD_TIMEOUT     ( 5000000 ),
    .FLASH_DELAY_LOG2 ( 6 ),
    .FLASH_SHORT_LOG2 ( 14 ),
    .FLASH_LONG_LOG2  ( 20 ),
    .BUS_T_SETUP      ( 2 ),
    .BUS_T_LATCH      ( 2 ),
    .BUS_T_STROBE     ( 4 ),
    .BUS_T_HOLD       ( 2 )
) dut (
`endif
    .clk            ( clk ),
    .reset          ( reset ),
    .cart_powered   ( cart_powered ),
    .keys           ( keys ),
    .bridge_addr    ( bridge_addr ),
    .bridge_wr      ( bridge_wr ),
    .bridge_wr_data ( bridge_wr_data ),
    .bridge_rd      ( bridge_rd ),
    .bridge_rd_data ( bridge_rd_data ),
    .ds_update      ( ds_update ),
    .ds_update_id   ( ds_update_id ),
    .ds_update_size ( ds_update_size ),
    .t_read         ( t_read ),
    .t_id           ( t_id ),
    .t_offset       ( t_offset ),
    .t_bridgeaddr   ( t_bridgeaddr ),
    .t_length       ( t_length ),
    .t_done         ( t_done ),
    .t_err          ( t_err ),
    .dt_addr        ( dt_addr ),
    .dt_wren        ( dt_wren ),
    .dt_data        ( dt_data ),
    .ad_out         ( ad_out ),
    .ad_in          ( ad_in ),
    .ad_dir         ( ad_dir ),
    .hi_out         ( hi_out ),
    .hi_in          ( hi_in ),
    .hi_dir         ( hi_dir ),
    .cs_n           ( cs_n ),
    .cs2_n          ( cs2_n ),
    .rd_n           ( rd_n ),
    .wr_n           ( wr_n ),
    .phi            ( phi ),
    .bus_owned      ( bus_owned ),
    .tw_we          ( tw_we ),
    .tw_addr        ( tw_addr ),
    .tw_data        ( tw_data )
);

gba_cart_model #(
    .FLASH_MFR     ( 8'hC2 ),
    .FLASH_DEV     ( 8'h09 ),
`ifdef REAL_TIMING
    .ERASE_BUSY_NS ( 20000000 ),        // 20 ms sector erase
    .PROG_BUSY_NS  ( 20000 )            // 20 us byte program
`else
    .ERASE_BUSY_NS ( 200000 ),
    .PROG_BUSY_NS  ( 2000 )
`endif
) cart (
    .ad_from_fpga ( ad_out ),
    .ad_to_fpga   ( cart_ad ),
    .hi_from_fpga ( hi_out ),
    .hi_to_fpga   ( cart_hi ),
    .cs_n         ( cs_n ),
    .cs2_n        ( cs2_n ),
    .rd_n         ( rd_n ),
    .wr_n         ( wr_n )
);

// ---------------------------------------------------------------- bookkeeping
integer errors = 0;
integer i;

task fail;
    input [8*80-1:0] msg;
    begin
        errors = errors + 1;
        $display("[%0t] FAIL: %0s", $time, msg);
    end
endtask

// bus safety monitors
always @(posedge clk) begin
    if (!rd_n && !cs_n && ad_dir)
        fail("FPGA drives AD during a ROM read strobe");
    if (!rd_n && hi_dir && cs_n)
        fail("FPGA drives D[7:0] (pins 22-29) during a save/probe read strobe");
    if (!wr_n && cs2_n)
        fail("/WR asserted outside save space");
    if (!cs_n && !cs2_n)
        fail("/CS and /CS2 asserted together");
    if (!bus_owned && (ad_dir || hi_dir))
        fail("bus driven while not owned");
    if (cart.gb_mode && !rd_n && hi_dir && !ad_out[15])
        fail("drive fight on D[7:0] with a Game Boy cartridge");
    if (cart.gb_mode && !wr_n)
        fail("/WR asserted on a Game Boy cartridge");
end

// APF data table writes (the backup slot's size must become 128 KiB)
reg  [9:0]  dt_last_addr = 10'h3FF;
reg  [31:0] dt_last_data = 32'h0;
always @(posedge clk) if (dt_wren) begin dt_last_addr <= dt_addr; dt_last_data <= dt_data; end

// strobe counters (reset by the test sequence)
integer n_wr = 0, n_cs = 0, n_cs2 = 0;
always @(negedge wr_n)  n_wr  = n_wr + 1;
always @(negedge cs_n)  n_cs  = n_cs + 1;
always @(negedge cs2_n) n_cs2 = n_cs2 + 1;

// ---------------------------------------------------------------- UI text screen
reg [7:0] screen [0:2047];
integer   si;
initial for (si = 0; si < 2048; si = si + 1) screen[si] = 8'h20;   // cols 40..63 never written
always @(posedge clk) if (tw_we) screen[tw_addr] <= tw_data;

task show_screen;
    input [8*32-1:0] label;
    integer r, c;
    reg [7:0] ch;
    begin
        $display("+-- %0s", label);
        for (r = 0; r < 30; r = r + 1) begin
            $write("|");
            for (c = 0; c < 40; c = c + 1) begin
                ch = screen[{r[4:0], c[5:0]}] & 8'h7F;
                if (ch == 8'h7F)      ch = "#";
                else if (ch == 8'h1E) ch = ".";
                else if (ch < 8'h20)  ch = "?";
                $write("%c", ch);
            end
            $write("|\n");
        end
    end
endtask

// 1 when the screen contains the text (no NUL characters inside it)
function screen_has;
    input [8*40-1:0] needle;
    integer len, r, c, k;
    reg ok;
    begin
        len = 0;
        for (k = 0; k < 40; k = k + 1)
            if (needle[k*8 +: 8] != 8'h00) len = k + 1;
        screen_has = 1'b0;
        for (r = 0; r < 30; r = r + 1)
            for (c = 0; c + len <= 40; c = c + 1) begin
                ok = 1'b1;
                for (k = 0; k < len; k = k + 1)
                    if ((screen[{r[4:0], 6'd0} + c + k] & 8'h7F) != needle[(len - 1 - k)*8 +: 8])
                        ok = 1'b0;
                if (ok) screen_has = 1'b1;
            end
    end
endfunction

// with +screens, also save the text RAM for tb_text_display (make frames)
task dump_screen;
    input [8*32-1:0] file;
    begin
        if ($test$plusargs("screens")) $writememh(file, screen);
    end
endtask

task expect_no_screen;
    input [8*40-1:0] needle;
    input [8*32-1:0] label;
    begin
        repeat (2600) @(posedge clk);
        if (screen_has(needle)) begin
            fail("stale or wrong screen text");
            $display("   unexpected \"%0s\" (%0s)", needle, label);
            show_screen(label);
        end
    end
endtask

task expect_screen;
    input [8*40-1:0] needle;
    input [8*32-1:0] label;
    begin
        repeat (2600) @(posedge clk);          // two full UI sweeps
        if (!screen_has(needle)) begin
            fail("screen text missing");
            $display("   wanted \"%0s\" (%0s)", needle, label);
            show_screen(label);
        end else if ($test$plusargs("screens")) begin
            show_screen(label);
        end
    end
endtask

// ---------------------------------------------------------------- files served by "APF"
reg  [7:0]  raw_file  [0:65535];
reg  [7:0]  bin_file  [0:65535];
reg  [7:0]  dot_file  [0:65535];
reg  [7:0]  sav_file  [0:131071];
reg  [7:0]  expected  [0:65535];
reg  [7:0]  flash0    [0:131071];
integer     dot_size;

function [7:0] file_byte;
    input [15:0] id;
    input [31:0] off;
    begin
        if (id == 16'd1)
            file_byte = (off < dot_size) ? dot_file[off] : 8'h00;
        else
            file_byte = (off < 32'h20000) ? sav_file[off] : 8'h00;
    end
endfunction

// target read: stream [offset, offset+length) to the bridge address, big-endian words
reg t_read_q = 1'b0;
always @(posedge clk) t_read_q <= t_read;

always @(posedge clk) begin
    if (t_read && !t_read_q) service_read;
end

task service_read;
    integer k;
    reg [31:0] off, len, baddr;
    reg [15:0] id;
    begin
        id = t_id; off = t_offset; len = t_length; baddr = t_bridgeaddr;
        repeat (3) @(posedge clk);
        t_done <= 1'b0;
        repeat (20) @(posedge clk);
        for (k = 0; k < len; k = k + 4) begin
            @(posedge clk);
            bridge_addr    <= baddr + k;
            bridge_wr_data <= {file_byte(id, off + k), file_byte(id, off + k + 1),
                               file_byte(id, off + k + 2), file_byte(id, off + k + 3)};
            bridge_wr      <= 1'b1;
            @(posedge clk);
            bridge_wr      <= 1'b0;
            repeat (6) @(posedge clk);
        end
        repeat (10) @(posedge clk);
        t_err  <= 3'd0;
        t_done <= 1'b1;
    end
endtask

task notify;
    input [15:0] id;
    input [31:0] size;
    begin
        @(posedge clk);
        ds_update_id   <= id;
        ds_update_size <= size;
        ds_update      <= 1'b1;
        @(posedge clk);
        @(posedge clk);
        ds_update      <= 1'b0;
    end
endtask

task bridge_read;
    input  [31:0] addr;
    output [31:0] data;
    begin
        @(posedge clk);
        bridge_addr <= addr;
        repeat (4) @(posedge clk);
        bridge_rd <= 1'b1;
        @(posedge clk);
        bridge_rd <= 1'b0;
        @(posedge clk);
        data = bridge_rd_data;
    end
endtask

task wait_idle;
    input integer max_cycles;
    integer n;
    begin
        n = 0;
        // let the request reach the state machine, then wait for it to settle in M_IDLE
        repeat (50) @(posedge clk);
        while (dut.ms != 6'd16 && n < max_cycles) begin
            @(posedge clk);
            n = n + 1;
        end
        if (n >= max_cycles) fail("timeout waiting for idle");
    end
endtask

task press;
    input integer bit_index;
    begin
        @(posedge clk); keys[bit_index] <= 1'b1;
        repeat (10) @(posedge clk);
        keys[bit_index] <= 1'b0;
        repeat (10) @(posedge clk);
    end
endtask

task count_reset;
    begin
        n_wr = 0; n_cs = 0; n_cs2 = 0;
    end
endtask

task rescan;
    begin
        count_reset;
        press(7);                                          // Y
        wait_idle(20000000);
    end
endtask

// press A, release, hold A until the write starts, then wait for the result
task do_write;
    begin
        press(4);
        if (dut.op_state != 4'd1) fail("confirm prompt not shown");
        @(posedge clk); keys[4] <= 1'b1;
        while (dut.op_state == 4'd1) @(posedge clk);
        keys[4] <= 1'b0;
        wait_idle(40000000);
    end
endtask

// bank 0 must always equal the original contents
task check_bank0;
    integer k;
    begin
        for (k = 0; k < 65536; k = k + 1)
            if (cart.flash[k] !== flash0[k]) begin
                fail("bank 0 changed");
                $display("   flash offset %h: got %h expected %h", k, cart.flash[k], flash0[k]);
                k = 65536;
            end
    end
endtask

// whole flash after a successful write of the expected record
task check_written;
    integer k;
    reg [7:0] wv;
    begin
        for (k = 0; k < 131072; k = k + 1) begin
            if (k >= 17'h10000 && k < 17'h10000 + EXPECTED_RECORD_SIZE)
                wv = expected[k - 17'h10000];
            else if (k >= 17'h10000 + EXPECTED_RECORD_SIZE && k < 17'h12000)
                wv = 8'hFF;                                // rest of the erased sectors
            else
                wv = flash0[k];
            if (cart.flash[k] !== wv) begin
                fail("flash content after write");
                $display("   flash offset %h: got %h expected %h", k, cart.flash[k], wv);
                k = 131072;
            end
        end
        if (cart.bank !== 1'b0) fail("bank 0 not reselected after write");
    end
endtask

// backup RAM equals the current flash (scanner registers as 0xFF)
task check_backup;
    integer k;
    reg [31:0] bw;
    reg [7:0]  bg, bv;
    begin
        for (k = 0; k < 131072; k = k + 1) begin
            bw = dut.bk_mem[k >> 2];
            bg = bw[(3 - (k & 3)) * 8 +: 8];
            bv = ((k & 16'hFFFF) >= 16'hFF80) ? 8'hFF : cart.flash[k];
            if (bg !== bv) begin
                fail("backup content mismatch");
                $display("   offset %h: got %h expected %h", k, bg, bv);
                k = 131072;
            end
        end
    end
endtask

task load_dot;
    input integer from;        // byte offset in raw_file
    input integer len;
    integer k;
    begin
        for (k = 0; k < len; k = k + 1) dot_file[k] = raw_file[from + k];
        dot_size = len;
        notify(16'd1, len);
        wait_idle(5000000);
    end
endtask

// ---------------------------------------------------------------- test sequence
reg [31:0] w;
reg [7:0]  got, want;
integer    wr_before;

initial begin
    $readmemh("vectors/card_raw.hex", raw_file);
    $readmemh("vectors/card_bin.hex", bin_file);
    $readmemh("vectors/expected_record.hex", expected);

    // e-Reader flash contents before the test
    for (i = 0; i < 131072; i = i + 1)
        cart.flash[i] = 8'hFF;
    for (i = 16'hD000; i < 16'hF000; i = i + 1)
        cart.flash[i] = (i * 7) ^ (i >> 8);                // stand-in calibration (bank 0)
    for (i = 0; i < 128; i = i + 1) begin
        cart.flash[16'hFF80 + i]  = 8'h5A;                 // PGA shadow: must never be read
        cart.flash[17'h1FF80 + i] = 8'hA5;
    end
    for (i = 0; i < 16'h3000; i = i + 1)
        cart.flash[17'h10000 + i] = i ^ (i >> 7);          // an older, larger saved app
    cart.flash[17'h10004] = "O"; cart.flash[17'h10005] = "L"; cart.flash[17'h10006] = "D";
    cart.flash[17'h10007] = 8'h00;
    for (i = 0; i < 131072; i = i + 1)
        flash0[i] = cart.flash[i];

    // a .sav holding the expected record in bank 1
    for (i = 0; i < 131072; i = i + 1) sav_file[i] = 8'hFF;
    for (i = 0; i < EXPECTED_RECORD_SIZE; i = i + 1) sav_file[17'h10000 + i] = expected[i];

    repeat (20) @(posedge clk);
    reset = 1'b0;

    // ---------------------------------------------------- boot: probe, header, ID, dump
    wait_idle(20000000);
    if (dut.cart_state != 4'd9) fail("cartridge not reported ready");
    if (dut.cur_state != 2'd2)  fail("current saved title not detected");
    $display("boot done: cart_state=%0d flash id=%h", dut.cart_state, dut.fl_id);
    expect_screen("e-Reader ready", "boot");
    expect_screen("Macronix 128K", "boot");
    expect_screen("copy kept, saved to SD on quit", "boot");
    expect_no_screen("[", "boot: no progress bar while idle");
    if (dt_last_addr != 10'd5 || dt_last_data != 32'h00020000)
        fail("backup slot size not set to 128 KiB in the data table");

    for (i = 0; i < 131072; i = i + 1) begin
        w   = dut.bk_mem[i >> 2];
        got = w[(3 - (i & 3)) * 8 +: 8];
        want = ((i & 16'hFFFF) >= 16'hFF80) ? 8'hFF : flash0[i];
        if (got !== want) begin
            fail("backup content mismatch");
            $display("   offset %h: got %h expected %h", i, got, want);
            i = 131072;
        end
    end
    bridge_read(32'h4000D000, w);
    if (w !== {flash0[16'hD000], flash0[16'hD001], flash0[16'hD002], flash0[16'hD003]})
        fail("bridge read of backup slot");

    // ---------------------------------------------------- .raw strips, out of order
    for (i = 0; i < CARD_RAW_SIZE; i = i + 1) dot_file[i] = raw_file[i];
    dot_size = CARD_RAW_SIZE;
    notify(16'd1, CARD_RAW_SIZE);
    wait_idle(5000000);
    if (dut.card_state != 4'd4) begin
        fail("raw card not ready");
        $display("   card_state=%0d last_err=%0d", dut.card_state, dut.last_err);
    end
    if (dut.rec_len != EXPECTED_RECORD_SIZE) fail("record length");
    for (i = 0; i < EXPECTED_RECORD_SIZE; i = i + 1)
        if (dut.img_mem[i] !== expected[i]) begin
            fail("record image differs from tools/ereader_card.py");
            $display("   offset %h: got %h expected %h", i, dut.img_mem[i], expected[i]);
            i = EXPECTED_RECORD_SIZE;
        end
    expect_screen("Ready: press A to write", "raw card loaded");
    expect_screen("SIM TEST CARD", "raw card loaded");
    dump_screen("screen_ready.hex");

    // ---------------------------------------------------- write: press A, release, hold A
    count_reset;
    press(4);
    if (dut.op_state != 4'd1) fail("confirm prompt not shown");
    expect_screen("Hold A 2 seconds to write. B cancels", "confirm");
    @(posedge clk); keys[4] <= 1'b1;
    repeat (HOLD * 5 / 16) @(posedge clk);
    if (dut.prog_cells == 6'd0) fail("hold progress bar does not move");
    repeat (1300) @(posedge clk);                      // one UI sweep; still < HOLD
    dump_screen("screen_hold.hex");
    if (dut.op_state != 4'd1)  fail("write started before the hold time");
    if (n_wr != 0)             fail("/WR before the hold completed");
    while (dut.op_state == 4'd1) @(posedge clk);
    keys[4] <= 1'b0;
    wait_idle(40000000);
    if (dut.op_state != 4'd5) begin
        fail("write did not complete");
        $display("   op_state=%0d", dut.op_state);
    end
    check_written;
    if (cart.writes_while_busy != 0)       fail("command written while flash busy");
    if (cart.program_without_erase != 0)   fail("programmed a byte that was not erased");
    expect_screen("Done! Open it via e-Reader saved data", "write done");
    dump_screen("screen_done.hex");

    // B cancels the prompt
    press(4);
    press(5);
    if (dut.op_state != 4'd9) fail("B did not cancel");

    // a file loaded while the prompt is up cancels it (the old card is never written)
    count_reset;
    press(4);
    if (dut.op_state != 4'd1) fail("confirm prompt not shown");
    for (i = 0; i < CARD_BIN_SIZE; i = i + 1) dot_file[i] = bin_file[i];
    dot_size = CARD_BIN_SIZE;
    notify(16'd1, CARD_BIN_SIZE);
    wait_idle(5000000);
    // the prompt is cancelled, the new card loads, and the write status returns to idle
    if (dut.op_state != 4'd0 || n_wr != 0) begin
        fail("loading a file did not cancel the write prompt");
        $display("   op_state=%0d /WR strobes=%0d", dut.op_state, n_wr);
    end
    if (dut.card_state != 4'd4)            fail("file loaded during the prompt was not processed");

    // ---------------------------------------------------- same card as .bin strips
    press(14);                                             // SELECT: clear card data
    for (i = 0; i < CARD_BIN_SIZE; i = i + 1) dot_file[i] = bin_file[i];
    dot_size = CARD_BIN_SIZE;
    notify(16'd1, CARD_BIN_SIZE);
    wait_idle(5000000);
    if (dut.card_state != 4'd4) fail("bin card not ready");
    for (i = 0; i < EXPECTED_RECORD_SIZE; i = i + 1)
        if (dut.img_mem[i] !== expected[i]) begin
            fail("bin record image differs");
            i = EXPECTED_RECORD_SIZE;
        end

    // ---------------------------------------------------- .sav import
    notify(16'd2, 32'h20000);
    wait_idle(5000000);
    if (dut.card_state != 4'd4 || dut.src != 2'd2) fail(".sav import not accepted");
    if (dut.rec_len != EXPECTED_RECORD_SIZE)       fail(".sav record length");

    // ---------------------------------------------------- corrupted strip
    press(14);
    for (i = 0; i < CARD_RAW_SIZE; i = i + 1) dot_file[i] = raw_file[i];
    dot_file[16'h0B60 + 16'h0300] = dot_file[16'h0B60 + 16'h0300] ^ 8'h10;   // strip at file offset 0xB60
    dot_size = CARD_RAW_SIZE;
    notify(16'd1, CARD_RAW_SIZE);
    wait_idle(5000000);
    if (dut.last_err != 4'd2)   fail("corrupted strip not rejected by RS check");
    if (dut.card_state != 4'd7) fail("corrupted set reported as usable");
    expect_screen("Reed-Solomon check failed", "corrupted strip");

    // ---------------------------------------------------- not a dotcode file
    press(14);
    dot_file[0] = 8'h12; dot_file[1] = 8'h34;
    notify(16'd1, CARD_RAW_SIZE);
    wait_idle(5000000);
    if (dut.card_state != 4'd5) fail("garbage file not rejected");
    expect_screen("Not a .raw/.bin dotcode file", "garbage file");

    // ---------------------------------------------------- one strip per file
    press(14);
    load_dot(0, 16'h0B60);
    if (dut.card_state != 4'd3) fail("first single strip: not partial");
    expect_screen("Load the remaining strips", "1 of 3 strips");
    load_dot(2 * 16'h0B60, 16'h0B60);
    if (dut.card_state != 4'd3) fail("second single strip: not partial");
    load_dot(16'h0B60, 16'h0B60);
    if (dut.card_state != 4'd4) fail("strips from three files: not ready");
    for (i = 0; i < EXPECTED_RECORD_SIZE; i = i + 1)
        if (dut.img_mem[i] !== expected[i]) begin
            fail("record from single-strip files differs");
            i = EXPECTED_RECORD_SIZE;
        end

    // ---------------------------------------------------- .sav with a bad CRC
    sav_file[17'h10100] = sav_file[17'h10100] ^ 8'h01;
    notify(16'd2, 32'h20000);
    wait_idle(5000000);
    if (dut.card_state != 4'd9 || dut.card_ready) fail(".sav with bad CRC accepted");
    expect_screen("No valid application in .sav", "bad .sav");
    sav_file[17'h10100] = sav_file[17'h10100] ^ 8'h01;
    notify(16'd2, 32'h20000);
    wait_idle(5000000);
    if (dut.card_state != 4'd4) fail(".sav import after bad one");

    // ---------------------------------------------------- write failure: byte never programs
    for (i = 16'h0200; expected[i] == 8'hFF; i = i + 1) ;
    cart.stuck_addr = 17'h10000 + i;
    cart.stuck_en   = 1'b1;
    do_write;
    cart.stuck_en   = 1'b0;
    if (dut.op_state != 4'd7) begin
        fail("stuck byte: expected program failure");
        $display("   op_state=%0d", dut.op_state);
    end
    if (cart.bank !== 1'b0) fail("bank 0 not reselected after program failure");
    check_bank0;
    expect_screen("FAILED: byte program timed out", "program failure");

`ifdef REAL_TIMING
    // the remaining scenarios wait for real poll timeouts (seconds) and full rescans
    if (errors == 0) $display("PASS: e-Reader Injector checks passed (core timing, main flow)");
    else             $display("FAILED: %0d check(s)", errors);
    $finish;
`endif

    // ---------------------------------------------------- write failure: erase hangs
    wr_before = cart.writes_while_busy;
    cart.erase_hang = 1'b1;
    do_write;
    if (dut.op_state != 4'd6) begin
        fail("hung erase: expected erase failure");
        $display("   op_state=%0d", dut.op_state);
    end
    check_bank0;
    expect_screen("FAILED: sector erase timed out", "erase failure");
    cart.erase_hang = 1'b0;
    cart.busy       = 1'b0;                                // chip recovers (power cycle)
    cart.bank       = 1'b0;
    cart.cmd_state  = 4'd0;

    // ---------------------------------------------------- write failure: verify mismatch
    fork : corrupt_during_verify
        begin
            wait (dut.op_state == 4'd4);
            cart.flash[17'h10000 + EXPECTED_RECORD_SIZE - 3] =
                cart.flash[17'h10000 + EXPECTED_RECORD_SIZE - 3] ^ 8'h40;
        end
        begin
            do_write;
            disable corrupt_during_verify;
        end
    join
    if (dut.op_state != 4'd8) begin
        fail("corrupted byte: expected verify failure");
        $display("   op_state=%0d", dut.op_state);
    end
    if (cart.bank !== 1'b0) fail("bank 0 not reselected after verify failure");
    check_bank0;
    expect_screen("FAILED: verify mismatch", "verify failure");

    // ---------------------------------------------------- a clean write still works
    do_write;
    if (dut.op_state != 4'd5) fail("write after failures did not complete");
    check_written;

    // ---------------------------------------------------- Sanyo flash
    cart.mfr = 8'h62; cart.dev = 8'h13;
    rescan;
    if (dut.cart_state != 4'd9 || dut.fl_id != 16'h6213) fail("Sanyo flash not accepted");
    check_backup;
    expect_screen("Sanyo 128K", "Sanyo flash");

    // ---------------------------------------------------- unknown flash: ID only
    cart.mfr = 8'hBF; cart.dev = 8'hD4;
    rescan;
    if (dut.cart_state != 4'd7) fail("unknown flash not refused");
    if (n_wr != 6 || n_cs2 != 8) begin
        fail("unknown flash: save-space access beyond the ID sequence");
        $display("   /WR strobes %0d, /CS2 strobes %0d", n_wr, n_cs2);
    end
    if (bus_owned) fail("bus still owned after refusing the cartridge");
    expect_screen("Unknown flash chip, no write", "unknown flash");
    expect_no_screen("Done!", "unknown flash: old write result cleared");
    count_reset;
    press(4);
    if (dut.op_state != 4'd10 || n_wr != 0) fail("A on a refused cart did not report not-ready");
    expect_screen("Needs an e-Reader + complete card data", "A on refused cart");
    cart.mfr = 8'hC2; cart.dev = 8'h09;

    // ---------------------------------------------------- original Japanese e-Reader
    cart.game_code = "PEAJ";
    rescan;
    if (dut.cart_state != 4'd6 || n_cs2 != 0) fail("PEAJ not refused before save access");
    expect_screen("Original JP e-Reader: no", "PEAJ");

    // ---------------------------------------------------- some other GBA game
    cart.game_code = "AXVE";
    rescan;
    if (dut.cart_state != 4'd5 || n_cs2 != 0) fail("other GBA game not refused before save access");
    expect_screen("Not an e-Reader", "other GBA game");
    cart.game_code = "PSAE";

    // ---------------------------------------------------- Game Boy cartridge
    cart.gb_mode = 1'b1;
    rescan;
    if (dut.cart_state != 4'd3) fail("Game Boy cart not detected");
    if (n_cs != 0 || n_cs2 != 0 || n_wr != 0) begin
        fail("Game Boy cart: GBA chip select or /WR used");
        $display("   /CS %0d /CS2 %0d /WR %0d", n_cs, n_cs2, n_wr);
    end
    expect_screen("Game Boy cart: not supported", "Game Boy cart");
    cart.gb_mode = 1'b0;

    // ---------------------------------------------------- slot not powered
    cart_powered = 1'b0;
    count_reset;
    @(posedge clk); reset = 1'b1;
    repeat (20) @(posedge clk);
    reset = 1'b0;
    wait_idle(1000000);
    if (dut.cart_state != 4'd1 || bus_owned || n_cs != 0 || n_cs2 != 0 || n_wr != 0)
        fail("unpowered slot touched");
    expect_screen("Slot not powered (FW 1.2+?)", "no slot power");
    cart_powered = 1'b1;
    rescan;
    if (dut.cart_state != 4'd9) fail("rescan after power did not find the e-Reader");
    check_backup;
    check_bank0;

    if (errors == 0) $display("PASS: all e-Reader Injector checks passed");
    else             $display("FAILED: %0d check(s)", errors);
    $finish;
end

initial begin
    if ($test$plusargs("vcd")) begin
        $dumpfile("tb.vcd");
        $dumpvars(0, tb_ereader_core);
    end
end

// global watchdog
initial begin
    #20000000000;
    $display("FAIL: global timeout");
    $finish;
end

endmodule

`default_nettype wire
