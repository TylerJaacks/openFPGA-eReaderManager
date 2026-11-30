//
// ereader_ui.v
//
// Status screen composer: sweeps all 40x30 character cells continuously (one cell
// per clock, ~16 us per full redraw) and writes them into the text display RAM.
// Two pipeline stages: A decides what a cell shows, B produces the character.
//
// Character byte: bit 7 = highlight colour, bits 6..0 = glyph.
//

`default_nettype none

module ereader_ui (
    input  wire         clk,

    input  wire  [3:0]  cart_state,
    input  wire         hdr_valid,
    input  wire  [15:0] flash_id,
    input  wire         flash_id_valid,
    input  wire  [1:0]  cur_state,      // 0 unknown, 1 none, 2 valid (cur_char), 3 written (card_char)
    input  wire  [1:0]  backup_state,
    input  wire  [1:0]  src,
    input  wire  [3:0]  card_state,
    input  wire         card_ready,
    input  wire         set_valid,
    input  wire  [3:0]  set_n,
    input  wire  [12:0] set_mask,
    input  wire  [15:0] rec_len,
    input  wire  [7:0]  dispatch,
    input  wire  [3:0]  last_err,
    input  wire         last_warn,
    input  wire  [3:0]  op_state,
    input  wire  [5:0]  prog_cells,

    output reg   [4:0]  tidx,           // title character index requested this cycle
    input  wire  [7:0]  hdr_char,
    input  wire  [7:0]  cur_char,
    input  wire  [7:0]  card_char,

    output reg          tw_we,
    output reg   [10:0] tw_addr,
    output reg   [7:0]  tw_data
);

// BEGIN GENERATED IDS (tools/gen_ui_strings.py)
localparam [6:0] S_TITLE = 7'd0;
localparam [6:0] S_RULE = 7'd1;
localparam [6:0] S_HCART = 7'd2;
localparam [6:0] S_HCARD = 7'd3;
localparam [6:0] S_HWRITE = 7'd4;
localparam [6:0] S_HELP1 = 7'd5;
localparam [6:0] S_HELP2 = 7'd6;
localparam [6:0] S_HELP3 = 7'd7;
localparam [6:0] S_LSTATE = 7'd8;
localparam [6:0] S_LMODEL = 7'd9;
localparam [6:0] S_LFLASH = 7'd10;
localparam [6:0] S_LSAVED = 7'd11;
localparam [6:0] S_LBACKUP = 7'd12;
localparam [6:0] S_LSOURCE = 7'd13;
localparam [6:0] S_LTITLE = 7'd14;
localparam [6:0] S_LSTRIPS = 7'd15;
localparam [6:0] S_LSIZE = 7'd16;
localparam [6:0] S_LERROR = 7'd17;
localparam [6:0] S_DASH = 7'd18;
localparam [6:0] S_CS0 = 7'd19;
localparam [6:0] S_CS1 = 7'd20;
localparam [6:0] S_CS2 = 7'd21;
localparam [6:0] S_CS3 = 7'd22;
localparam [6:0] S_CS4 = 7'd23;
localparam [6:0] S_CS5 = 7'd24;
localparam [6:0] S_CS6 = 7'd25;
localparam [6:0] S_CS7 = 7'd26;
localparam [6:0] S_CS8 = 7'd27;
localparam [6:0] S_CS9 = 7'd28;
localparam [6:0] S_CS10 = 7'd29;
localparam [6:0] S_FLMX = 7'd30;
localparam [6:0] S_FLSANYO = 7'd31;
localparam [6:0] S_FLUNK = 7'd32;
localparam [6:0] S_SVNONE = 7'd33;
localparam [6:0] S_BK0 = 7'd34;
localparam [6:0] S_BK1 = 7'd35;
localparam [6:0] S_BK2 = 7'd36;
localparam [6:0] S_SRC0 = 7'd37;
localparam [6:0] S_SRC1 = 7'd38;
localparam [6:0] S_SRC2 = 7'd39;
localparam [6:0] S_KS0 = 7'd40;
localparam [6:0] S_KS1 = 7'd41;
localparam [6:0] S_KS2 = 7'd42;
localparam [6:0] S_KS3 = 7'd43;
localparam [6:0] S_KS4 = 7'd44;
localparam [6:0] S_KS5 = 7'd45;
localparam [6:0] S_KS6 = 7'd46;
localparam [6:0] S_KS7 = 7'd47;
localparam [6:0] S_KS8 = 7'd48;
localparam [6:0] S_KS9 = 7'd49;
localparam [6:0] S_KS10 = 7'd50;
localparam [6:0] S_KS11 = 7'd51;
localparam [6:0] S_KS12 = 7'd52;
localparam [6:0] S_BYTES = 7'd53;
localparam [6:0] S_TYZ80 = 7'd54;
localparam [6:0] S_TYGBA = 7'd55;
localparam [6:0] S_TYNES = 7'd56;
localparam [6:0] S_TYUNK = 7'd57;
localparam [6:0] S_E1 = 7'd58;
localparam [6:0] S_E2 = 7'd59;
localparam [6:0] S_E3 = 7'd60;
localparam [6:0] S_E4 = 7'd61;
localparam [6:0] S_E5 = 7'd62;
localparam [6:0] S_E6 = 7'd63;
localparam [6:0] S_E7 = 7'd64;
localparam [6:0] S_EWARN = 7'd65;
localparam [6:0] S_OS0 = 7'd66;
localparam [6:0] S_OS1 = 7'd67;
localparam [6:0] S_OS2 = 7'd68;
localparam [6:0] S_OS3 = 7'd69;
localparam [6:0] S_OS4 = 7'd70;
localparam [6:0] S_OS5 = 7'd71;
localparam [6:0] S_OS6 = 7'd72;
localparam [6:0] S_OS7 = 7'd73;
localparam [6:0] S_OS8 = 7'd74;
localparam [6:0] S_OS9 = 7'd75;
localparam [6:0] S_OS10 = 7'd76;
// END GENERATED IDS

localparam [2:0] K_SPACE = 3'd0, K_STR = 3'd1, K_HEX = 3'd2, K_LIT = 3'd3,
                 K_HDR = 3'd4, K_CUR = 3'd5, K_CARD = 3'd6, K_BAR = 3'd7;

function [7:0] hexc;
    input [3:0] n;
    begin
        hexc = (n < 4'd10) ? (8'h30 + {4'd0, n}) : (8'h37 + {4'd0, n});
    end
endfunction

// ------------------------------------------------------------ sweep counters
reg  [4:0]  row = 5'd0;
reg  [5:0]  col = 6'd0;

always @(posedge clk) begin
    if (col == 6'd39) begin
        col <= 6'd0;
        row <= (row == 5'd29) ? 5'd0 : row + 5'd1;
    end else begin
        col <= col + 6'd1;
    end
end

wire [5:0]  fc = col - 6'd9;            // field column (valid when col >= 9)
wire        lab = (col < 6'd9);

// ------------------------------------------------------------ stage A
reg  [2:0]  a_kind;
reg  [6:0]  a_sid;
reg  [5:0]  a_scol;
reg  [3:0]  a_nib;
reg  [7:0]  a_lit;
reg         a_hi;
reg  [5:0]  a_bar;

// strip map helpers (row 12): field column fc = 2*(i-1) shows strip i
wire [3:0]  sm_i   = fc[4:1] + 4'd1;
wire        sm_has = set_mask[sm_i];

reg  [2:0]  k;
reg  [6:0]  sid;
reg  [5:0]  scol;
reg  [3:0]  nib;
reg  [7:0]  lit;
reg         hi;
reg  [4:0]  ti;

always @(*) begin
    k    = K_SPACE;
    sid  = S_DASH;
    scol = 6'd0;
    nib  = 4'd0;
    lit  = 8'h20;
    hi   = 1'b0;
    ti   = fc[4:0];

    case (row)
    5'd0:  begin k = K_STR; sid = S_TITLE; scol = col; hi = 1'b1; end
    5'd1:  begin k = K_STR; sid = S_RULE;  scol = col; end
    5'd2:  begin k = K_STR; sid = S_HCART; scol = col; hi = 1'b1; end
    5'd3:  begin
        k = K_STR;
        if (lab) begin sid = S_LSTATE; scol = col; end
        else     begin sid = S_CS0 + {3'd0, cart_state}; scol = fc; hi = (cart_state == 4'd10); end
    end
    5'd4:  begin
        if (lab) begin k = K_STR; sid = S_LMODEL; scol = col; end
        else if (hdr_valid) begin
            if (fc < 6'd12)                        begin k = K_HDR; ti = fc[4:0]; end
            else if (fc >= 6'd13 && fc < 6'd17)    begin k = K_HDR; ti = fc[4:0] - 5'd1; end
        end else if (fc == 6'd0) begin k = K_LIT; lit = "-"; end
    end
    5'd5:  begin
        if (lab) begin k = K_STR; sid = S_LFLASH; scol = col; end
        else if (flash_id_valid) begin
            case (fc)
            6'd0: begin k = K_HEX; nib = flash_id[15:12]; end
            6'd1: begin k = K_HEX; nib = flash_id[11:8];  end
            6'd3: begin k = K_HEX; nib = flash_id[7:4];   end
            6'd4: begin k = K_HEX; nib = flash_id[3:0];   end
            default: if (fc >= 6'd6) begin
                k = K_STR; scol = fc - 6'd6;
                sid = (flash_id == 16'hC209) ? S_FLMX : (flash_id == 16'h6213) ? S_FLSANYO : S_FLUNK;
            end
            endcase
        end else if (fc == 6'd0) begin k = K_LIT; lit = "-"; end
    end
    5'd6:  begin
        if (lab) begin k = K_STR; sid = S_LSAVED; scol = col; end
        else case (cur_state)
            2'd2:    k = K_CUR;
            2'd3:    k = K_CARD;
            2'd1:    begin k = K_STR; sid = S_SVNONE; scol = fc; end
            default: if (fc == 6'd0) begin k = K_LIT; lit = "-"; end
        endcase
    end
    5'd7:  begin
        k = K_STR;
        if (lab) begin sid = S_LBACKUP; scol = col; end
        else     begin sid = S_BK0 + {5'd0, backup_state}; scol = fc; end
    end
    5'd9:  begin k = K_STR; sid = S_HCARD; scol = col; hi = 1'b1; end
    5'd10: begin
        k = K_STR;
        if (lab) begin sid = S_LSOURCE; scol = col; end
        else     begin sid = S_SRC0 + {5'd0, src}; scol = fc; end
    end
    5'd11: begin
        if (lab) begin k = K_STR; sid = S_LTITLE; scol = col; end
        else if (card_ready) k = K_CARD;
        else if (fc == 6'd0) begin k = K_LIT; lit = "-"; end
    end
    5'd12: begin
        if (lab) begin k = K_STR; sid = S_LSTRIPS; scol = col; end
        else if (set_valid) begin
            if (fc < 6'd24 && !fc[0] && sm_i <= set_n) begin
                k = K_LIT;
                lit = sm_has ? hexc(sm_i) : ".";
                hi  = sm_has;
            end
        end else if (fc == 6'd0) begin k = K_LIT; lit = "-"; end
    end
    5'd13: begin
        if (lab) begin k = K_STR; sid = S_LSIZE; scol = col; end
        else if (card_ready) begin
            case (fc)
            6'd0: begin k = K_LIT; lit = "0"; end
            6'd1: begin k = K_LIT; lit = "x"; end
            6'd2: begin k = K_HEX; nib = rec_len[15:12]; end
            6'd3: begin k = K_HEX; nib = rec_len[11:8];  end
            6'd4: begin k = K_HEX; nib = rec_len[7:4];   end
            6'd5: begin k = K_HEX; nib = rec_len[3:0];   end
            default: begin
                if (fc >= 6'd6 && fc < 6'd12) begin k = K_STR; sid = S_BYTES; scol = fc - 6'd6; end
                else if (fc >= 6'd14) begin
                    k = K_STR; scol = fc - 6'd14;
                    sid = (dispatch == 8'h04) ? S_TYZ80 : (dispatch == 8'h06) ? S_TYGBA :
                          (dispatch == 8'h0C) ? S_TYNES : S_TYUNK;
                end
            end
            endcase
        end else if (fc == 6'd0) begin k = K_LIT; lit = "-"; end
    end
    5'd14: begin
        k = K_STR;
        if (lab) begin sid = S_LSTATE; scol = col; end
        else     begin sid = S_KS0 + {3'd0, card_state}; scol = fc; hi = (card_state == 4'd4); end
    end
    5'd15: begin
        if (last_err != 4'd0 || last_warn) begin
            k = K_STR;
            if (lab) begin sid = S_LERROR; scol = col; end
            else begin
                scol = fc;
                sid  = (last_err != 4'd0) ? (S_E1 + {3'd0, last_err} - 7'd1) : S_EWARN;
            end
        end
    end
    5'd17: begin k = K_STR; sid = S_HWRITE; scol = col; hi = 1'b1; end
    5'd18: begin
        if (col != 6'd0) begin
            k = K_STR; sid = S_OS0 + {3'd0, op_state}; scol = col - 6'd1;
            hi = (op_state != 4'd0);
        end
    end
    5'd19: begin
        // progress bar: backup dump, or a write from the confirm prompt to its result
        if (!(cart_state == 4'd8 || (op_state >= 4'd1 && op_state <= 4'd8))) ;
        else if (col == 6'd1)                    begin k = K_LIT; lit = "["; end
        else if (col == 6'd34)                   begin k = K_LIT; lit = "]"; end
        else if (col >= 6'd2 && col < 6'd34)     k = K_BAR;
    end
    5'd22: begin k = K_STR; sid = S_HELP1; scol = col; end
    5'd23: begin k = K_STR; sid = S_HELP2; scol = col; end
    5'd25: begin k = K_STR; sid = S_HELP3; scol = col; hi = 1'b1; end
    default: ;
    endcase
end

reg  [4:0]  a_row;
reg  [5:0]  a_col;

always @(posedge clk) begin
    a_kind <= k;
    a_sid  <= sid;
    a_scol <= scol;
    a_nib  <= nib;
    a_lit  <= lit;
    a_hi   <= hi;
    a_bar  <= col - 6'd2;
    a_row  <= row;
    a_col  <= col;
    tidx   <= ti;
end

// ------------------------------------------------------------ stage B
wire [7:0] str_ch;
ui_strings ustr (
    .sid ( a_sid ),
    .col ( a_scol ),
    .ch  ( str_ch )
);

reg        nul_seen;
reg [7:0]  tch;
reg [7:0]  ch;

always @(*) begin
    case (a_kind)
    K_HDR:   tch = hdr_char;
    K_CUR:   tch = cur_char;
    default: tch = card_char;
    endcase
    case (a_kind)
    K_STR:   ch = str_ch;
    K_HEX:   ch = hexc(a_nib);
    K_LIT:   ch = a_lit;
    K_BAR:   ch = (a_bar < prog_cells) ? 8'h7F : 8'h1E;
    K_HDR, K_CUR, K_CARD:
        ch = (nul_seen || tch == 8'h00) ? 8'h20 :
             (tch < 8'h20 || tch > 8'h7E) ? "?" : tch;
    default: ch = 8'h20;
    endcase
end

always @(posedge clk) begin
    if (a_col == 6'd0)
        nul_seen <= 1'b0;
    else if ((a_kind == K_CUR || a_kind == K_CARD || a_kind == K_HDR) && tch == 8'h00 &&
             a_kind != K_HDR)
        nul_seen <= 1'b1;

    tw_we   <= 1'b1;
    tw_addr <= {a_row, a_col};
    tw_data <= {a_hi, ch[6:0]};
end

endmodule

`default_nettype wire
