//
// ereader_core.v
//
// e-Reader Injector main controller (clk_74a domain).
//
//  1. Waits for APF to report cartridge power (host command 0x00B1 bit 16).
//  2. Probes for a Game Boy cartridge with a bus cycle that is safe for both cart types,
//     then reads the GBA ROM header and accepts only the e-Reader models whose save
//     layout is known: "CARDE READER"/PSAE (USA) and "CARDEREADER+"/PSAJ (Japan e+).
//  3. Reads the 128 KiB FLASH ID (Macronix C2/09 or Sanyo 62/13) and dumps both banks
//     into the backup RAM, which is the nonvolatile "Flash Backup" data slot (APF writes it
//     to SD when the core is quit). 0xFF80-0xFFFF of each bank are the e-Reader's scanner
//     registers, not FLASH: they are never read or written, and backed up as 0xFF.
//  4. Loads card data on request (APF host command 0x008A for a deferload slot):
//       slot 1: .raw / .bin dotcode strips -> ereader_strip_decoder -> ereader_record
//       slot 2: e-Reader .sav -> bank-1 half copied into the image -> ereader_record check
//  5. After a 2 s hold of A, writes the record to bank 1 only (4 KiB sector erase + byte
//     program, skipping 0xFF), verifies it, and selects bank 0 again. Bank 0 (scanner
//     calibration at 0xD000/0xE000) is never erased or programmed.
//
// Bridge memory map (all synchronous to clk):
//   0x1000_0000  strip buffer, 4 KiB   (written by APF target reads)
//   0x2000_0000  record image, 60 KiB  (written by APF target reads of a .sav)
//   0x4000_0000  flash backup, 128 KiB (nonvolatile slot: APF loads it at boot, reads it at quit)
//

`default_nettype none

module ereader_core #(
    parameter integer SETTLE_CYCLES   = 18562500,   // 250 ms after reset exit
    parameter integer HOLD_CYCLES     = 148500000,  // 2 s hold of A to confirm a write
    parameter integer TCMD_TIMEOUT    = 742500000,  // 10 s per APF target command
    parameter integer FLASH_DELAY_LOG2 = 21,
    parameter integer FLASH_SHORT_LOG2 = 20,
    parameter integer FLASH_LONG_LOG2  = 28,
    parameter integer BUS_T_SETUP     = 10,         // gba_cart_bus timing (clk cycles)
    parameter integer BUS_T_LATCH     = 8,
    parameter integer BUS_T_STROBE    = 32,
    parameter integer BUS_T_HOLD      = 8,
    parameter [15:0]  SLOT_DOTCODE    = 16'd1,
    parameter [15:0]  SLOT_SAV        = 16'd2,
    parameter [9:0]   BACKUP_TABLE_SIZE_WORD = 10'd5 // datatable word holding the backup slot size
)(
    input  wire         clk,
    input  wire         reset,              // core not running (reset_n low)
    input  wire         cart_powered,

    input  wire  [15:0] keys,

    // bridge
    input  wire  [31:0] bridge_addr,
    input  wire         bridge_wr,
    input  wire  [31:0] bridge_wr_data,
    input  wire         bridge_rd,
    output reg   [31:0] bridge_rd_data,

    // APF notifications / target commands
    input  wire         ds_update,
    input  wire  [15:0] ds_update_id,
    input  wire  [31:0] ds_update_size,

    output reg          t_read,
    output reg   [15:0] t_id,
    output reg   [31:0] t_offset,
    output reg   [31:0] t_bridgeaddr,
    output reg   [31:0] t_length,
    input  wire         t_done,
    input  wire  [2:0]  t_err,

    output reg   [9:0]  dt_addr,
    output reg          dt_wren,
    output reg   [31:0] dt_data,

    // cartridge pins
    output wire  [15:0] ad_out,
    input  wire  [15:0] ad_in,
    output wire         ad_dir,
    output wire  [7:0]  hi_out,
    input  wire  [7:0]  hi_in,
    output wire         hi_dir,
    output wire         cs_n,
    output wire         cs2_n,
    output wire         rd_n,
    output wire         wr_n,
    output wire         phi,
    output wire         bus_owned,

    // text display write port
    output wire         tw_we,
    output wire  [10:0] tw_addr,
    output wire  [7:0]  tw_data
);

// =====================================================================
// keys
// =====================================================================
wire key_a   = keys[4];
wire key_b   = keys[5];
wire key_y   = keys[7];
wire key_sel = keys[14];
reg  [15:0] keys_q;
always @(posedge clk) keys_q <= keys;
wire press_a   = key_a   && !keys_q[4];
wire press_b   = key_b   && !keys_q[5];
wire press_y   = key_y   && !keys_q[7];
wire press_sel = key_sel && !keys_q[14];

// =====================================================================
// memories
// =====================================================================

// ---- strip buffer: 1024 x 32 -----------------------------------------
reg  [31:0] rb_mem [0:1023];
reg  [9:0]  rb_raddr_main;
wire [9:0]  rb_raddr_dec;
reg  [31:0] rb_q;
wire        dec_busy;
always @(posedge clk) begin
    if (bridge_wr && bridge_addr[31:28] == 4'h1 && bridge_addr[27:12] == 16'd0)
        rb_mem[bridge_addr[11:2]] <= bridge_wr_data;
    rb_q <= rb_mem[dec_busy ? rb_raddr_dec : rb_raddr_main];
end

// ---- record image: 61440 x 8 -----------------------------------------
reg  [7:0]  img_mem [0:61439];
reg         img_we;
reg  [15:0] img_waddr;
reg  [7:0]  img_wdata;
reg  [15:0] img_raddr;
reg  [7:0]  img_q;
always @(posedge clk) begin
    if (img_we && img_waddr < 16'hF000) img_mem[img_waddr] <= img_wdata;
    img_q <= img_mem[img_raddr];
end

// bridge -> image byte serializer (APF writes big-endian 32-bit words)
reg  [31:0] ser_word;
reg  [13:0] ser_waddr;
reg  [2:0]  ser_cnt;
wire        ser_busy = (ser_cnt != 3'd0);
always @(posedge clk) begin
    if (bridge_wr && bridge_addr[31:28] == 4'h2 && bridge_addr[27:16] == 12'd0 &&
        bridge_addr[15:0] < 16'hF000) begin
        ser_word  <= bridge_wr_data;
        ser_waddr <= bridge_addr[15:2];
        ser_cnt   <= 3'd4;
    end else if (ser_cnt != 3'd0) begin
        ser_cnt  <= ser_cnt - 3'd1;
        ser_word <= {ser_word[23:0], 8'h00};
    end
end
wire [1:0] ser_lane = 2'd0 - ser_cnt[1:0];  // byte lane 0..3 while busy (ser_cnt 4..1)

// ---- flash backup: 32768 x 32, true dual port --------------------------
// no_rw_check: the two ports never touch the same word in the same cycle (APF loads the
// slot before the dump, and reads it back after), so read-during-write is "don't care".
// Without it Quartus cannot map this RAM to M10K blocks in true dual-port mode.
(* ramstyle = "no_rw_check" *) reg  [31:0] bk_mem [0:32767];
reg         bk_we_a;
reg  [14:0] bk_addr_a;
reg  [31:0] bk_data_a;
reg  [31:0] bk_q_a;
reg  [31:0] bk_q_b;
wire        bk_we_b = bridge_wr && bridge_addr[31:28] == 4'h4 && bridge_addr[27:17] == 11'd0;
// Quartus true-dual-port template: M10K blocks in true dual-port mode only support
// "new data" (write-through) for a read of the address being written on the same port,
// so each port returns the written word on a write. (Old-data reads made Quartus build
// this 1 Mbit RAM from registers.) Port A only writes (the dump); port B is the bridge:
// APF writes the saved backup in at boot and reads it out on quit.
always @(posedge clk) begin
    if (bk_we_a) begin
        bk_mem[bk_addr_a] <= bk_data_a;
        bk_q_a <= bk_data_a;
    end else begin
        bk_q_a <= bk_mem[bk_addr_a];
    end
end
always @(posedge clk) begin
    if (bk_we_b) begin
        bk_mem[bridge_addr[16:2]] <= bridge_wr_data;
        bk_q_b <= bridge_wr_data;
    end else begin
        bk_q_b <= bk_mem[bridge_addr[16:2]];
    end
end
// APF consumes read data from the previous read strobe (see io_bridge_peripheral)
always @(posedge clk) begin
    if (bridge_rd) bridge_rd_data <= bk_q_b;
end

// =====================================================================
// cartridge bus + flash command layer
// =====================================================================
reg         bus_enable;
reg         bus_req_m;
reg  [1:0]  bus_op_m;
reg  [23:0] bus_addr_m;
wire        fl_bus_req;
wire [1:0]  fl_bus_op;
wire [23:0] fl_bus_addr;
wire [7:0]  fl_bus_wdata;
wire [15:0] bus_rdata;
wire        bus_ready, bus_done;
wire        fl_busy;

assign bus_owned = bus_enable;

gba_cart_bus #(
    .T_SETUP  ( BUS_T_SETUP ),
    .T_LATCH  ( BUS_T_LATCH ),
    .T_STROBE ( BUS_T_STROBE ),
    .T_HOLD   ( BUS_T_HOLD )
) ubus (
    .clk    ( clk ),
    .reset  ( reset ),
    .enable ( bus_enable ),
    .req    ( bus_req_m | fl_bus_req ),
    .op     ( fl_busy ? fl_bus_op   : bus_op_m ),
    .addr   ( fl_busy ? fl_bus_addr : bus_addr_m ),
    .wdata  ( fl_bus_wdata ),
    .rdata  ( bus_rdata ),
    .ready  ( bus_ready ),
    .done   ( bus_done ),
    .ad_out ( ad_out ),
    .ad_in  ( ad_in ),
    .ad_dir ( ad_dir ),
    .hi_out ( hi_out ),
    .hi_in  ( hi_in ),
    .hi_dir ( hi_dir ),
    .cs_n   ( cs_n ),
    .cs2_n  ( cs2_n ),
    .rd_n   ( rd_n ),
    .wr_n   ( wr_n ),
    .phi    ( phi )
);

reg         fl_req;
reg  [2:0]  fl_cmd;
reg  [15:0] fl_addr;
reg  [7:0]  fl_data;
wire        fl_done, fl_err;
wire [7:0]  fl_rd;
wire [15:0] fl_id;

localparam [2:0] FC_READ = 3'd0, FC_PROGRAM = 3'd1, FC_ERASE = 3'd2,
                 FC_BANK = 3'd3, FC_ID = 3'd4, FC_RESET = 3'd5;

gba_flash_ctrl #(
    .DELAY_LOG2      ( FLASH_DELAY_LOG2 ),
    .POLL_SHORT_LOG2 ( FLASH_SHORT_LOG2 ),
    .POLL_LONG_LOG2  ( FLASH_LONG_LOG2 )
) uflash (
    .clk       ( clk ),
    .reset     ( reset ),
    .cmd_req   ( fl_req ),
    .cmd       ( fl_cmd ),
    .cmd_addr  ( fl_addr ),
    .cmd_data  ( fl_data ),
    .cmd_busy  ( fl_busy ),
    .cmd_done  ( fl_done ),
    .cmd_err   ( fl_err ),
    .rd_data   ( fl_rd ),
    .id        ( fl_id ),
    .bus_req   ( fl_bus_req ),
    .bus_op    ( fl_bus_op ),
    .bus_addr  ( fl_bus_addr ),
    .bus_wdata ( fl_bus_wdata ),
    .bus_rdata ( bus_rdata ),
    .bus_ready ( bus_ready ),
    .bus_done  ( bus_done )
);

// =====================================================================
// decoder + record
// =====================================================================
reg         dec_start;
reg         dec_is_raw, dec_is_long;
reg         dec_clear;
wire        dec_done;
wire [3:0]  dec_err;
wire        dec_warn;
wire [3:0]  dec_last_idx;
wire        set_valid, set_complete, set_nes;
wire [3:0]  set_n, set_ctype;
wire [14:0] set_total;
wire [12:0] set_mask;
wire [7:0]  set_h0c, set_h0d;
wire        dec_img_we;
wire [15:0] dec_img_addr;
wire [7:0]  dec_img_data;

ereader_strip_decoder udec (
    .clk          ( clk ),
    .reset        ( reset ),
    .start        ( dec_start ),
    .is_raw       ( dec_is_raw ),
    .is_long      ( dec_is_long ),
    .clear_set    ( dec_clear ),
    .rb_addr      ( rb_raddr_dec ),
    .rb_q         ( rb_q ),
    .img_we       ( dec_img_we ),
    .img_addr     ( dec_img_addr ),
    .img_data     ( dec_img_data ),
    .busy         ( dec_busy ),
    .done         ( dec_done ),
    .err          ( dec_err ),
    .warn_ck      ( dec_warn ),
    .last_idx     ( dec_last_idx ),
    .set_valid    ( set_valid ),
    .set_n        ( set_n ),
    .set_total    ( set_total ),
    .set_mask     ( set_mask ),
    .set_complete ( set_complete ),
    .set_nes      ( set_nes ),
    .set_h0c      ( set_h0c ),
    .set_h0d      ( set_h0d ),
    .set_ctype    ( set_ctype )
);

reg         rec_build, rec_check;
wire        rec_busy, rec_done, rec_ok;
wire [2:0]  rec_err;
wire [15:0] rec_len;
wire [7:0]  rec_dispatch;
wire [15:0] rec_rd_addr;
wire        rec_we;
wire [15:0] rec_waddr;
wire [7:0]  rec_wdata;
wire [4:0]  ui_tidx;
wire [7:0]  card_title_char;

ereader_record urec (
    .clk         ( clk ),
    .reset       ( reset ),
    .start_build ( rec_build ),
    .start_check ( rec_check ),
    .total       ( set_total ),
    .nes         ( set_nes ),
    .h0c         ( set_h0c ),
    .h0d         ( set_h0d ),
    .rd_addr     ( rec_rd_addr ),
    .rd_q        ( img_q ),
    .we          ( rec_we ),
    .waddr       ( rec_waddr ),
    .wdata       ( rec_wdata ),
    .busy        ( rec_busy ),
    .done        ( rec_done ),
    .ok          ( rec_ok ),
    .err         ( rec_err ),
    .rec_len     ( rec_len ),
    .dispatch    ( rec_dispatch ),
    .title_idx   ( ui_tidx ),
    .title_char  ( card_title_char )
);

// image port arbitration (owners never overlap in time)
reg  [15:0] img_raddr_main;
always @(*) begin
    if (ser_busy) begin
        img_we    = 1'b1;
        img_waddr = {ser_waddr, ser_lane};
        img_wdata = ser_word[31:24];
    end else if (dec_img_we) begin
        img_we    = 1'b1;
        img_waddr = dec_img_addr;
        img_wdata = dec_img_data;
    end else begin
        img_we    = rec_we;
        img_waddr = rec_waddr;
        img_wdata = rec_wdata;
    end
    img_raddr = rec_busy ? rec_rd_addr : img_raddr_main;
end

// =====================================================================
// main state machine
// =====================================================================
localparam [5:0]
    M_BOOT      = 6'd0,
    M_NOPWR     = 6'd1,
    M_PROBE     = 6'd2,
    M_PROBE_W   = 6'd3,
    M_HDR       = 6'd4,
    M_HDR_W     = 6'd5,
    M_HDR_EVAL  = 6'd6,
    M_FID       = 6'd7,
    M_FID_W     = 6'd8,
    M_DBANK     = 6'd9,
    M_DBANK_W   = 6'd10,
    M_DREAD     = 6'd11,
    M_DREAD_W   = 6'd12,
    M_DSTORE    = 6'd13,
    M_DEND      = 6'd14,
    M_DEND_W    = 6'd15,
    M_IDLE      = 6'd16,
    M_T_START   = 6'd17,
    M_T_ARM     = 6'd18,
    M_T_WAIT    = 6'd19,
    M_L_CLASS   = 6'd20,
    M_L_CLASS2  = 6'd21,
    M_L_DIV     = 6'd22,
    M_L_STRIP   = 6'd23,
    M_L_DEC     = 6'd24,
    M_L_DEC_W   = 6'd25,
    M_L_AFTER   = 6'd26,
    M_REC_W     = 6'd27,
    M_S_READ    = 6'd28,
    M_S_SETTLE  = 6'd29,
    M_CONFIRM   = 6'd30,
    M_W_BANK1   = 6'd31,
    M_W_ERASE   = 6'd32,
    M_W_RD      = 6'd33,
    M_W_RD2     = 6'd34,
    M_W_PROG    = 6'd35,
    M_W_NEXT    = 6'd36,
    M_V_RD      = 6'd37,
    M_V_CMP     = 6'd38,
    M_W_BANK0   = 6'd39,
    M_W_END     = 6'd40,
    M_FLW       = 6'd41;    // generic "wait for flash command" state

reg  [5:0]  ms;
reg  [5:0]  m_ret;          // return state for M_FLW / M_T_*
reg  [31:0] tmr;

// ---- status for the UI ----
localparam [3:0] CS_WAIT = 4'd0, CS_NOPWR = 4'd1, CS_PROBE = 4'd2, CS_GB = 4'd3,
                 CS_NOCART = 4'd4, CS_NOTER = 4'd5, CS_PEAJ = 4'd6, CS_BADFLASH = 4'd7,
                 CS_DUMP = 4'd8, CS_READY = 4'd9, CS_WRITING = 4'd10;
localparam [3:0] KS_NONE = 4'd0, KS_LOADING = 4'd1, KS_DECODING = 4'd2, KS_PARTIAL = 4'd3,
                 KS_READY = 4'd4, KS_BADFILE = 4'd5, KS_BADSIZE = 4'd6, KS_STRIPERR = 4'd7,
                 KS_SAVSIZE = 4'd8, KS_SAVNOAPP = 4'd9, KS_IOERR = 4'd10, KS_BUILDERR = 4'd11,
                 KS_BUSY = 4'd12;
localparam [3:0] OS_IDLE = 4'd0, OS_CONFIRM = 4'd1, OS_ERASE = 4'd2, OS_PROGRAM = 4'd3,
                 OS_VERIFY = 4'd4, OS_DONE = 4'd5, OS_FAIL_ERASE = 4'd6, OS_FAIL_PROG = 4'd7,
                 OS_FAIL_VERIFY = 4'd8, OS_CANCEL = 4'd9, OS_NOTREADY = 4'd10;

reg  [3:0]  cart_state;
reg  [3:0]  card_state;
reg  [3:0]  op_state;
reg  [1:0]  backup_state;   // 0 none, 1 reading, 2 done
reg  [1:0]  src;            // 0 none, 1 dotcode, 2 .sav
reg  [3:0]  last_err;
reg         last_warn;
reg  [5:0]  prog_cells;     // 0..32
reg  [15:0] prog_acc;
reg         card_ready;     // record image holds a valid record
reg         cart_ok;        // e-Reader with supported flash, dumped

// ROM header bytes 0xA0..0xAF (title 12 + game code 4)
reg  [7:0]  hdr [0:15];
reg         hdr_valid;
reg  [7:0]  hdr_b2;         // fixed value 0x96 in every GBA header
reg  [3:0]  hi_cnt;

// current saved application title (bank 1 at 0x04)
reg  [7:0]  cur_title [0:31];
reg  [1:0]  cur_state;      // 0 unknown, 1 none, 2 valid, 3 written by us (shows card title)

// pending loads
reg         dot_pending = 1'b0;
reg         sav_pending = 1'b0;
reg  [31:0] dot_size, sav_size;

// loading state
reg         l_is_raw, l_is_long;
reg  [11:0] l_strip_size;
reg  [31:0] l_rem;
reg  [6:0]  l_count;
reg  [6:0]  l_k;
reg  [31:0] l_off;
reg  [31:0] rb_w0;
reg  [31:0] hold_acc;

// writing state
reg  [15:0] wa;             // byte address within bank 1
reg  [7:0]  wbyte;
reg         a_released;

// dump state
reg         d_bank;
reg  [15:0] d_addr;
reg  [23:0] d_shift;

// target command bookkeeping
reg  [31:0] t_timer;
reg  [2:0]  t_result;       // 0 ok, else APF error code, 7 = timeout

// GB logo bytes at 0x0104..0x010B
function [7:0] gb_logo;
    input [2:0] i;
    begin
        case (i)
        3'd0: gb_logo = 8'hCE; 3'd1: gb_logo = 8'hED; 3'd2: gb_logo = 8'h66; 3'd3: gb_logo = 8'h66;
        3'd4: gb_logo = 8'hCC; 3'd5: gb_logo = 8'h0D; 3'd6: gb_logo = 8'h00; default: gb_logo = 8'h0B;
        endcase
    end
endfunction
reg  [3:0]  gb_match;

// expected headers
wire hdr_title_us = (hdr[0] == "C") && (hdr[1] == "A") && (hdr[2] == "R") && (hdr[3] == "D") &&
                    (hdr[4] == "E") && (hdr[5] == " ") && (hdr[6] == "R") && (hdr[7] == "E") &&
                    (hdr[8] == "A") && (hdr[9] == "D") && (hdr[10] == "E") && (hdr[11] == "R");
wire hdr_title_jp = (hdr[0] == "C") && (hdr[1] == "A") && (hdr[2] == "R") && (hdr[3] == "D") &&
                    (hdr[4] == "E") && (hdr[5] == "R") && (hdr[6] == "E") && (hdr[7] == "A") &&
                    (hdr[8] == "D") && (hdr[9] == "E") && (hdr[10] == "R") && (hdr[11] == "+");
wire hdr_psae = hdr_title_us && (hdr[12] == "P") && (hdr[13] == "S") && (hdr[14] == "A") && (hdr[15] == "E");
wire hdr_psaj = hdr_title_jp && (hdr[12] == "P") && (hdr[13] == "S") && (hdr[14] == "A") && (hdr[15] == "J");
wire hdr_peaj = hdr_title_us && (hdr[12] == "P") && (hdr[13] == "E") && (hdr[14] == "A") && (hdr[15] == "J");

wire flash_known = (fl_id == 16'hC209) || (fl_id == 16'h6213);
reg  flash_id_valid;

always @(posedge clk) begin
    fl_req    <= 1'b0;
    bus_req_m <= 1'b0;
    dec_start <= 1'b0;
    dec_clear <= 1'b0;
    rec_build <= 1'b0;
    rec_check <= 1'b0;
    bk_we_a   <= 1'b0;
    dt_wren   <= 1'b0;

    // capture deferload notifications in any state (also while in reset)
    if (ds_update) begin
        if (ds_update_id == SLOT_DOTCODE) begin dot_pending <= 1'b1; dot_size <= ds_update_size; end
        if (ds_update_id == SLOT_SAV)     begin sav_pending <= 1'b1; sav_size <= ds_update_size; end
    end

    if (reset) begin
        ms            <= M_BOOT;
        tmr           <= 32'd0;
        bus_enable    <= 1'b0;
        t_read        <= 1'b0;
        cart_state    <= CS_WAIT;
        card_state    <= KS_NONE;
        op_state      <= OS_IDLE;
        backup_state  <= 2'd0;
        src           <= 2'd0;
        last_err      <= 4'd0;
        last_warn     <= 1'b0;
        prog_cells    <= 6'd0;
        card_ready    <= 1'b0;
        cart_ok       <= 1'b0;
        hdr_valid     <= 1'b0;
        cur_state     <= 2'd0;
        flash_id_valid <= 1'b0;
        img_raddr_main <= 16'd0;
        rb_raddr_main <= 10'd0;
    end else begin
        case (ms)
        // ------------------------------------------------------ power-up
        M_BOOT: begin
            cart_state <= CS_WAIT;
            tmr <= tmr + 32'd1;
            if (tmr == SETTLE_CYCLES) begin
                tmr <= 32'd0;
                if (!cart_powered) begin
                    cart_state <= CS_NOPWR;
                    ms         <= M_NOPWR;
                end else begin
                    bus_enable <= 1'b1;
                    cart_state <= CS_PROBE;
                    hi_cnt     <= 4'd0;
                    gb_match   <= 4'd0;
                    hdr_valid  <= 1'b0;
                    flash_id_valid <= 1'b0;
                    cur_state  <= 2'd0;
                    cart_ok    <= 1'b0;
                    ms         <= M_PROBE;
                end
            end
        end
        M_NOPWR: begin
            bus_enable <= 1'b0;
            ms <= M_IDLE;
        end

        // ------------------------------------------------------ Game Boy probe
        M_PROBE: if (bus_ready) begin
            bus_req_m  <= 1'b1;
            bus_op_m   <= 2'd3;                         // OP_PROBE_RD
            bus_addr_m <= {8'h00, 16'h0104 + {12'd0, hi_cnt}};
            ms         <= M_PROBE_W;
        end
        M_PROBE_W: if (bus_done) begin
            if (bus_rdata[7:0] == gb_logo(hi_cnt[2:0])) gb_match <= gb_match + 4'd1;
            hi_cnt <= hi_cnt + 4'd1;
            if (hi_cnt == 4'd7) begin
                hi_cnt <= 4'd0;
                ms     <= M_HDR;
            end else begin
                ms <= M_PROBE;
            end
        end

        // ------------------------------------------------------ GBA ROM header 0xA0..0xBF
        M_HDR: begin
            if (gb_match == 4'd8) begin
                cart_state <= CS_GB;
                bus_enable <= 1'b0;
                ms         <= M_IDLE;
            end else if (bus_ready) begin
                bus_req_m  <= 1'b1;
                bus_op_m   <= 2'd0;                     // OP_ROM_RD
                bus_addr_m <= 24'h000050 + {20'd0, hi_cnt}; // halfword address of 0xA0 + 2*i
                ms         <= M_HDR_W;
            end
        end
        M_HDR_W: if (bus_done) begin
            if (hi_cnt < 4'd8) begin
                hdr[{hi_cnt[2:0], 1'b0}] <= bus_rdata[7:0];
                hdr[{hi_cnt[2:0], 1'b1}] <= bus_rdata[15:8];
            end
            if (hi_cnt == 4'd9) hdr_b2 <= bus_rdata[7:0];   // 0xB2
            hi_cnt <= hi_cnt + 4'd1;
            ms     <= (hi_cnt == 4'd15) ? M_HDR_EVAL : M_HDR;
        end
        M_HDR_EVAL: begin
            hdr_valid <= (hdr_b2 == 8'h96);
            if (hdr_b2 != 8'h96) begin
                cart_state <= CS_NOCART;
                bus_enable <= 1'b0;
                ms         <= M_IDLE;
            end else if (hdr_peaj) begin
                cart_state <= CS_PEAJ;
                bus_enable <= 1'b0;
                ms         <= M_IDLE;
            end else if (!(hdr_psae || hdr_psaj)) begin
                cart_state <= CS_NOTER;
                bus_enable <= 1'b0;
                ms         <= M_IDLE;
            end else begin
                ms <= M_FID;
            end
        end

        // ------------------------------------------------------ FLASH ID
        M_FID: begin
            fl_req <= 1'b1;
            fl_cmd <= FC_ID;
            m_ret  <= M_FID_W;
            ms     <= M_FLW;
        end
        M_FID_W: begin
            flash_id_valid <= 1'b1;
            if (!flash_known) begin
                cart_state <= CS_BADFLASH;
                bus_enable <= 1'b0;
                ms         <= M_IDLE;
            end else begin
                cart_state   <= CS_DUMP;
                backup_state <= 2'd1;
                d_bank       <= 1'b0;
                d_addr       <= 16'd0;
                prog_cells   <= 6'd0;
                ms           <= M_DBANK;
            end
        end

        // ------------------------------------------------------ dump both banks
        M_DBANK: begin
            fl_req  <= 1'b1;
            fl_cmd  <= FC_BANK;
            fl_data <= {7'd0, d_bank};
            m_ret   <= M_DREAD;
            ms      <= M_FLW;
        end
        M_DREAD: begin
            if (d_addr >= 16'hFF80) begin
                wbyte <= 8'hFF;                         // scanner registers: never touched
                ms    <= M_DSTORE;
            end else begin
                fl_req  <= 1'b1;
                fl_cmd  <= FC_READ;
                fl_addr <= d_addr;
                m_ret   <= M_DREAD_W;
                ms      <= M_FLW;
            end
        end
        M_DREAD_W: begin
            wbyte <= fl_rd;
            ms    <= M_DSTORE;
        end
        M_DSTORE: begin
            d_shift <= {d_shift[15:0], wbyte};
            if (d_addr[1:0] == 2'd3) begin
                bk_we_a   <= 1'b1;
                bk_addr_a <= {d_bank, d_addr[15:2]};
                bk_data_a <= {d_shift, wbyte};
            end
            if (d_bank && d_addr >= 16'h0004 && d_addr < 16'h0024)
                cur_title[d_addr[4:0] - 5'd4] <= wbyte;
            if (d_bank && d_addr == 16'h0004)
                cur_state <= (wbyte == 8'h00 || wbyte == 8'hFF) ? 2'd1 : 2'd2;
            prog_cells <= {1'b0, d_bank, d_addr[15:12]};
            d_addr <= d_addr + 16'd1;
            if (d_addr == 16'hFFFF) begin
                if (d_bank) begin
                    ms <= M_DEND;
                end else begin
                    d_bank <= 1'b1;
                    ms     <= M_DBANK;
                end
            end else begin
                ms <= M_DREAD;
            end
        end
        M_DEND: begin
            fl_req  <= 1'b1;
            fl_cmd  <= FC_BANK;
            fl_data <= 8'h00;
            m_ret   <= M_DEND_W;
            ms      <= M_FLW;
        end
        M_DEND_W: begin
            // make sure APF saves the full 128 KiB on quit
            dt_wren      <= 1'b1;
            dt_addr      <= BACKUP_TABLE_SIZE_WORD;
            dt_data      <= 32'h00020000;
            backup_state <= 2'd2;
            prog_cells   <= 6'd32;
            cart_state   <= CS_READY;
            cart_ok      <= 1'b1;
            ms           <= M_IDLE;
        end

        // ------------------------------------------------------ idle / events
        M_IDLE: begin
            if (dot_pending) begin
                dot_pending  <= 1'b0;
                src          <= 2'd1;
                card_state   <= KS_LOADING;
                last_err     <= 4'd0;
                last_warn    <= 1'b0;
                if (src != 2'd1) begin
                    dec_clear  <= 1'b1;                 // image held a .sav: start a fresh set
                    card_ready <= 1'b0;
                end
                t_id         <= SLOT_DOTCODE;
                t_offset     <= 32'd0;
                t_bridgeaddr <= 32'h10000000;
                t_length     <= 32'd8;
                m_ret        <= M_L_CLASS;
                ms           <= M_T_START;
            end else if (sav_pending) begin
                sav_pending <= 1'b0;
                src         <= 2'd2;
                card_ready  <= 1'b0;
                dec_clear   <= 1'b1;
                last_err    <= 4'd0;
                last_warn   <= 1'b0;
                if (sav_size != 32'h00020000) begin
                    card_state <= KS_SAVSIZE;
                end else begin
                    card_state   <= KS_LOADING;
                    t_id         <= SLOT_SAV;
                    t_offset     <= 32'h00010000;
                    t_bridgeaddr <= 32'h20000000;
                    t_length     <= 32'h0000F000;
                    m_ret        <= M_S_SETTLE;
                    ms           <= M_T_START;
                end
            end else if (press_sel) begin
                dec_clear  <= 1'b1;
                card_ready <= 1'b0;
                src        <= 2'd0;
                card_state <= KS_NONE;
                last_err   <= 4'd0;
                last_warn  <= 1'b0;
                op_state   <= OS_IDLE;
            end else if (press_y && cart_powered) begin
                tmr        <= 32'd0;
                op_state   <= OS_IDLE;                  // a result shown belongs to the old cart
                prog_cells <= 6'd0;
                ms         <= M_BOOT;
            end else if (press_a) begin
                if (cart_ok && card_ready) begin
                    op_state   <= OS_CONFIRM;
                    a_released <= 1'b0;
                    tmr        <= 32'd0;
                    prog_cells <= 6'd0;
                    ms         <= M_CONFIRM;
                end else begin
                    op_state <= OS_NOTREADY;
                end
            end
        end

        // ------------------------------------------------------ APF target read
        M_T_START: begin
            t_read  <= 1'b1;
            t_timer <= 32'd0;
            ms      <= M_T_ARM;
        end
        M_T_ARM: begin
            t_timer <= t_timer + 32'd1;
            if (t_timer >= 32'd8 && !t_done) begin
                t_read <= 1'b0;
                ms     <= M_T_WAIT;
            end else if (t_timer == TCMD_TIMEOUT) begin
                t_read   <= 1'b0;
                t_result <= 3'd7;
                ms       <= m_ret;
            end
        end
        M_T_WAIT: begin
            t_timer <= t_timer + 32'd1;
            if (t_done) begin
                t_result <= t_err;
                ms       <= m_ret;
            end else if (t_timer == TCMD_TIMEOUT) begin
                t_result <= 3'd7;
                ms       <= m_ret;
            end
        end

        // ------------------------------------------------------ dotcode file
        M_L_CLASS: begin
            if (t_result != 3'd0) begin
                card_state <= KS_IOERR;
                ms         <= M_IDLE;
            end else begin
                rb_raddr_main <= 10'd0;
                tmr <= 32'd0;
                ms  <= M_L_CLASS2;
            end
        end
        M_L_CLASS2: begin
            // two-cycle read of words 0 and 1 of the strip buffer
            // M_L_CLASS set address 0; RAM data appears one cycle after the address
            tmr <= tmr + 32'd1;
            if (tmr == 32'd0) rb_raddr_main <= 10'd1;
            if (tmr == 32'd1) rb_w0 <= rb_q;            // word 0 (address 0)
            if (tmr == 32'd2) begin
                // rb_q is word 1 (address 1) now
                // byte0..2 = 00 30 01 -> full-header .bin, size field in bytes 6..7
                if (rb_w0[31:8] == 24'h003001 && {rb_q[15:0]} == 16'h0810) begin
                    l_is_raw <= 1'b0; l_is_long <= 1'b1; l_strip_size <= 12'h840;
                    l_rem <= dot_size; l_count <= 7'd0; ms <= M_L_DIV;
                end else if (rb_w0[31:8] == 24'h003001 && {rb_q[15:0]} == 16'h0510) begin
                    l_is_raw <= 1'b0; l_is_long <= 1'b0; l_strip_size <= 12'h540;
                    l_rem <= dot_size; l_count <= 7'd0; ms <= M_L_DIV;
                end else if (rb_w0[31:16] == 16'h0003) begin
                    l_is_raw <= 1'b1; l_is_long <= 1'b1; l_strip_size <= 12'hB60;
                    l_rem <= dot_size; l_count <= 7'd0; ms <= M_L_DIV;
                end else if (rb_w0[31:16] == 16'h0002) begin
                    l_is_raw <= 1'b1; l_is_long <= 1'b0; l_strip_size <= 12'h750;
                    l_rem <= dot_size; l_count <= 7'd0; ms <= M_L_DIV;
                end else begin
                    card_state <= KS_BADFILE;
                    ms         <= M_IDLE;
                end
            end
        end
        M_L_DIV: begin
            if (l_rem >= {20'd0, l_strip_size}) begin
                l_rem   <= l_rem - {20'd0, l_strip_size};
                l_count <= l_count + 7'd1;
                if (l_count == 7'd64) begin
                    card_state <= KS_BADSIZE;
                    ms         <= M_IDLE;
                end
            end else if (l_rem != 32'd0 || l_count == 7'd0) begin
                card_state <= KS_BADSIZE;
                ms         <= M_IDLE;
            end else begin
                l_k   <= 7'd0;
                l_off <= 32'd0;
                ms    <= M_L_STRIP;
            end
        end
        M_L_STRIP: begin
            card_state   <= KS_DECODING;
            t_id         <= SLOT_DOTCODE;
            t_offset     <= l_off;
            t_bridgeaddr <= 32'h10000000;
            t_length     <= {20'd0, l_strip_size};
            m_ret        <= M_L_DEC;
            ms           <= M_T_START;
        end
        M_L_DEC: begin
            if (t_result != 3'd0) begin
                card_state <= KS_IOERR;
                ms         <= M_IDLE;
            end else begin
                dec_start   <= 1'b1;
                dec_is_raw  <= l_is_raw;
                dec_is_long <= l_is_long;
                ms          <= M_L_DEC_W;
            end
        end
        M_L_DEC_W: if (dec_done) begin
            if (dec_err != 4'd0) last_err <= dec_err;
            if (dec_warn) last_warn <= 1'b1;
            l_k   <= l_k + 7'd1;
            l_off <= l_off + {20'd0, l_strip_size};
            ms    <= (l_k + 7'd1 == l_count) ? M_L_AFTER : M_L_STRIP;
        end
        M_L_AFTER: begin
            if (set_complete) begin
                card_state <= KS_BUSY;
                rec_build  <= 1'b1;
                ms         <= M_REC_W;
            end else begin
                card_ready <= 1'b0;
                card_state <= (last_err != 4'd0) ? KS_STRIPERR : KS_PARTIAL;
                ms         <= M_IDLE;
            end
        end
        M_REC_W: if (rec_done) begin
            card_ready <= rec_ok;
            if (rec_ok)
                card_state <= KS_READY;
            else
                card_state <= (src == 2'd2) ? KS_SAVNOAPP : KS_BUILDERR;
            op_state <= OS_IDLE;
            ms       <= M_IDLE;
        end

        // ------------------------------------------------------ .sav import
        M_S_SETTLE: begin
            if (t_result != 3'd0) begin
                card_state <= KS_IOERR;
                ms         <= M_IDLE;
            end else if (!ser_busy) begin
                card_state <= KS_BUSY;
                rec_check  <= 1'b1;
                ms         <= M_REC_W;
            end
        end

        // ------------------------------------------------------ confirm (hold A)
        M_CONFIRM: begin
            if (dot_pending || sav_pending) begin
                // new card data was loaded from the menu: never write the old card
                op_state   <= OS_CANCEL;
                prog_cells <= 6'd0;
                ms         <= M_IDLE;
            end else if (!key_a) begin
                a_released <= 1'b1;
                tmr        <= 32'd0;
                hold_acc   <= 32'd0;
                prog_cells <= 6'd0;
            end else if (a_released) begin
                tmr      <= tmr + 32'd1;
                hold_acc <= hold_acc + 32'd1;
                if (hold_acc == (HOLD_CYCLES / 32)) begin
                    hold_acc <= 32'd0;
                    if (prog_cells != 6'd32) prog_cells <= prog_cells + 6'd1;
                end
                if (tmr == HOLD_CYCLES) begin
                    op_state   <= OS_ERASE;
                    cart_state <= CS_WRITING;
                    prog_cells <= 6'd0;
                    prog_acc   <= 16'd0;
                    wa         <= 16'd0;
                    ms         <= M_W_BANK1;
                end
            end
            if (press_b) begin
                op_state <= OS_CANCEL;
                ms       <= M_IDLE;
            end
        end

        // ------------------------------------------------------ write bank 1
        M_W_BANK1: begin
            fl_req  <= 1'b1;
            fl_cmd  <= FC_BANK;
            fl_data <= 8'h01;
            m_ret   <= M_W_ERASE;
            ms      <= M_FLW;
        end
        M_W_ERASE: begin
            op_state <= OS_ERASE;
            fl_req   <= 1'b1;
            fl_cmd   <= FC_ERASE;
            fl_addr  <= {wa[15:12], 12'h000};
            m_ret    <= M_W_RD;
            ms       <= M_FLW;
        end
        M_W_RD: begin
            op_state       <= OS_PROGRAM;
            img_raddr_main <= wa;
            tmr            <= 32'd0;
            ms             <= M_W_RD2;
        end
        M_W_RD2: begin
            tmr <= tmr + 32'd1;
            if (tmr == 32'd2) begin
                wbyte <= img_q;
                ms    <= M_W_PROG;
            end
        end
        M_W_PROG: begin
            if (wbyte == 8'hFF) begin
                ms <= M_W_NEXT;                         // erased state already
            end else begin
                fl_req  <= 1'b1;
                fl_cmd  <= FC_PROGRAM;
                fl_addr <= wa;
                fl_data <= wbyte;
                m_ret   <= M_W_NEXT;
                ms      <= M_FLW;
            end
        end
        M_W_NEXT: begin
            wa <= wa + 16'd1;
            // progress: 32 cells across rec_len bytes
            if (prog_acc + 16'd32 >= rec_len) begin
                prog_acc   <= prog_acc + 16'd32 - rec_len;
                prog_cells <= prog_cells + 6'd1;
            end else begin
                prog_acc <= prog_acc + 16'd32;
            end
            if (wa + 16'd1 == rec_len) begin
                wa         <= 16'd0;
                prog_acc   <= 16'd0;
                prog_cells <= 6'd0;
                op_state   <= OS_VERIFY;
                ms         <= M_V_RD;
            end else if (wa[11:0] == 12'hFFF) begin
                ms <= M_W_ERASE;                        // next 4 KiB sector
            end else begin
                ms <= M_W_RD;
            end
        end

        // ------------------------------------------------------ verify
        M_V_RD: begin
            img_raddr_main <= wa;
            fl_req  <= 1'b1;
            fl_cmd  <= FC_READ;
            fl_addr <= wa;
            m_ret   <= M_V_CMP;
            ms      <= M_FLW;
        end
        M_V_CMP: begin
            if (fl_rd != img_q) begin
                op_state <= OS_FAIL_VERIFY;
                ms       <= M_W_BANK0;
            end else begin
                wa <= wa + 16'd1;
                if (prog_acc + 16'd32 >= rec_len) begin
                    prog_acc   <= prog_acc + 16'd32 - rec_len;
                    prog_cells <= prog_cells + 6'd1;
                end else begin
                    prog_acc <= prog_acc + 16'd32;
                end
                if (wa + 16'd1 == rec_len) begin
                    op_state   <= OS_DONE;
                    prog_cells <= 6'd32;
                    ms         <= M_W_BANK0;
                end else begin
                    ms <= M_V_RD;
                end
            end
        end

        M_W_BANK0: begin
            fl_req  <= 1'b1;
            fl_cmd  <= FC_BANK;
            fl_data <= 8'h00;
            m_ret   <= M_W_END;
            ms      <= M_FLW;
        end
        M_W_END: begin
            cart_state <= CS_READY;
            if (op_state == OS_DONE) cur_state <= 2'd3;
            ms <= M_IDLE;
        end

        // ------------------------------------------------------ wait for a flash command
        M_FLW: begin
            if (fl_done) begin
                if (fl_err) begin
                    // only erase/program poll can time out
                    if (fl_cmd == FC_ERASE)        op_state <= OS_FAIL_ERASE;
                    else if (fl_cmd == FC_PROGRAM) op_state <= OS_FAIL_PROG;
                    ms <= M_W_BANK0;
                end else begin
                    ms <= m_ret;
                end
            end
        end

        default: ms <= M_IDLE;
        endcase
    end
end

// =====================================================================
// UI
// =====================================================================
reg  [7:0] hdr_char, cur_char;
always @(*) begin
    hdr_char = hdr[ui_tidx[3:0]];
    cur_char = cur_title[ui_tidx];
end

ereader_ui uui (
    .clk          ( clk ),
    .cart_state   ( cart_state ),
    .hdr_valid    ( hdr_valid ),
    .flash_id     ( fl_id ),
    .flash_id_valid ( flash_id_valid ),
    .cur_state    ( cur_state ),
    .backup_state ( backup_state ),
    .src          ( src ),
    .card_state   ( card_state ),
    .card_ready   ( card_ready ),
    .set_valid    ( set_valid ),
    .set_n        ( set_n ),
    .set_mask     ( set_mask ),
    .rec_len      ( rec_len ),
    .dispatch     ( rec_dispatch ),
    .last_err     ( last_err ),
    .last_warn    ( last_warn ),
    .op_state     ( op_state ),
    .prog_cells   ( prog_cells ),
    .tidx         ( ui_tidx ),
    .hdr_char     ( hdr_char ),
    .cur_char     ( cur_char ),
    .card_char    ( card_title_char ),
    .tw_we        ( tw_we ),
    .tw_addr      ( tw_addr ),
    .tw_data      ( tw_data )
);

endmodule

`default_nettype wire
