//
// ereader_record.v
//
// Builds or validates the e-Reader saved-application record at the start of the
// bank-1 image (all fields little-endian):
//
//   0x00  CRC-32 (reflected 0xEDB88320, init 0xAA478422, no final xor) over 0x04..end
//   0x04  title, NUL terminated, zero padded (0x24 bytes)
//   0x28  dispatch | cardHeaderByte << 8 | storedRegion << 16
//   0x2C  programSize  (encoded stream length incl. its 2/6-byte prefix)
//   0x30  extraSize    (0 for dotcode applications)
//   0x34  encoded stream (VPK data, left compressed)
//
// BUILD (after the strip decoder filled 0x04..0x27 and 0x34..):
//   dispatch = 0x0C NES flag | 0x06 if u32 prefix == size-6 and bytes 4,5 == 0 (GBA)
//            | 0x04 otherwise (Z80); empty title becomes "Untitled".
// CHECK (image loaded from a .sav): title present, size sane, CRC matches.
//
// Also keeps the first 32 title bytes for the on-screen display.
//

`default_nettype none

module ereader_record (
    input  wire         clk,
    input  wire         reset,

    input  wire         start_build,
    input  wire         start_check,
    input  wire  [14:0] total,
    input  wire         nes,
    input  wire  [7:0]  h0c,
    input  wire  [7:0]  h0d,

    // image ports (read: 1 cycle latency)
    output reg   [15:0] rd_addr,
    input  wire  [7:0]  rd_q,
    output reg          we,
    output reg   [15:0] waddr,
    output reg   [7:0]  wdata,

    output wire         busy,
    output reg          done,           // pulse
    output reg          ok,             // valid with done, held until next start
    output reg   [2:0]  err,            // 1 no title, 2 bad size, 3 CRC mismatch
    output reg   [15:0] rec_len,
    output reg   [7:0]  dispatch,

    input  wire  [4:0]  title_idx,
    output wire  [7:0]  title_char
);

localparam [31:0] CRC_INIT = 32'hAA478422;

function [31:0] crc_byte;
    input [31:0] c;
    input [7:0]  d;
    integer i;
    reg [31:0] x;
    begin
        x = c ^ {24'd0, d};
        for (i = 0; i < 8; i = i + 1)
            x = x[0] ? ((x >> 1) ^ 32'hEDB88320) : (x >> 1);
        crc_byte = x;
    end
endfunction

function [7:0] untitled;
    input [2:0] i;
    begin
        case (i)
        3'd0: untitled = "U"; 3'd1: untitled = "n"; 3'd2: untitled = "t"; 3'd3: untitled = "i";
        3'd4: untitled = "t"; 3'd5: untitled = "l"; 3'd6: untitled = "e"; default: untitled = "d";
        endcase
    end
endfunction

localparam [3:0]
    R_IDLE  = 4'd0,
    R_HDR   = 4'd1,     // read 0x00..0x39
    R_HDRN  = 4'd2,
    R_EVAL  = 4'd3,
    R_UNT   = 4'd4,     // write "Untitled"
    R_FIELD = 4'd5,     // write 0x28..0x33
    R_GAP   = 4'd6,
    R_CRC   = 4'd7,
    R_CRCN  = 4'd8,
    R_WCRC  = 4'd9,
    R_FIN   = 4'd10,
    R_FAIL  = 4'd11;

reg  [3:0]  st;
reg         mode_check;
assign busy = (st != R_IDLE);

reg  [7:0]  title_r [0:31];
assign title_char = title_r[title_idx];

reg  [15:0] ia;         // issue address
reg  [15:0] iend;       // last address to issue
reg  [3:0]  cnt;
reg  [2:0]  drn;

reg         p1_v, p2_v;
reg  [15:0] p1_a, p2_a;

reg  [31:0] stored_crc;
reg  [7:0]  title0;
reg  [31:0] f_size, f_extra;
reg  [47:0] enc6;
reg  [31:0] crc;
reg  [7:0]  f_disp;

wire [7:0]  card_hdr = {h0c[3:0], h0d[7:4]};

always @(posedge clk) begin
    done <= 1'b0;
    we   <= 1'b0;
    p2_v <= p1_v;
    p2_a <= p1_a;
    p1_v <= 1'b0;

    if (reset) begin
        st      <= R_IDLE;
        ok      <= 1'b0;
        err     <= 3'd0;
        rec_len <= 16'd0;
        p1_v    <= 1'b0;
        p2_v    <= 1'b0;
    end else begin
        case (st)
        R_IDLE: if (start_build || start_check) begin
            mode_check <= start_check;
            ok   <= 1'b0;
            err  <= 3'd0;
            ia   <= 16'h0000;
            iend <= 16'h0039;
            st   <= R_HDR;
        end

        // ---------------------------------------------- header bytes
        R_HDR: begin
            rd_addr <= ia;
            p1_v    <= 1'b1;
            p1_a    <= ia;
            ia      <= ia + 16'd1;
            if (ia == iend) begin
                drn <= 3'd3;
                st  <= R_HDRN;
            end
        end
        R_HDRN: begin
            if (drn != 3'd0) drn <= drn - 3'd1;
            else st <= R_EVAL;
        end

        R_EVAL: begin
            if (mode_check) begin
                if (title0 == 8'h00 || title0 == 8'hFF) begin
                    err <= 3'd1; st <= R_FAIL;
                end else if (f_size[31:16] != 16'd0 || f_extra[31:16] != 16'd0 ||
                             (f_size + f_extra) > 32'h0000EFCC) begin
                    err <= 3'd2; st <= R_FAIL;
                end else begin
                    rec_len  <= 16'h0034 + f_size[15:0] + f_extra[15:0];
                    dispatch <= f_disp;
                    st       <= R_GAP;
                    cnt      <= 4'd0;
                end
            end else begin
                rec_len <= 16'h0034 + {1'b0, total};
                if (nes)
                    dispatch <= 8'h0C;
                else if (total >= 15'd6 && enc6[31:0] == ({17'd0, total} - 32'd6) &&
                         enc6[39:32] == 8'h00 && enc6[47:40] == 8'h00)
                    dispatch <= 8'h06;
                else
                    dispatch <= 8'h04;
                cnt <= 4'd0;
                st  <= (title0 == 8'h00) ? R_UNT : R_FIELD;
            end
        end

        R_UNT: begin
            we    <= 1'b1;
            waddr <= 16'h0004 + {12'd0, cnt};
            wdata <= untitled(cnt[2:0]);
            cnt   <= cnt + 4'd1;
            if (cnt == 4'd7) begin
                cnt <= 4'd0;
                st  <= R_FIELD;
            end
        end

        R_FIELD: begin
            we    <= 1'b1;
            waddr <= 16'h0028 + {12'd0, cnt};
            case (cnt)
            4'd0:    wdata <= dispatch;
            4'd1:    wdata <= card_hdr;
            4'd2:    wdata <= (h0d[3:0] == 4'd2) ? 8'h02 : 8'h00;
            4'd4:    wdata <= total[7:0];
            4'd5:    wdata <= {1'b0, total[14:8]};
            default: wdata <= 8'h00;
            endcase
            cnt <= cnt + 4'd1;
            if (cnt == 4'd11) begin
                cnt <= 4'd0;
                st  <= R_GAP;
            end
        end

        // let the last write land before reading the image back
        R_GAP: begin
            cnt <= cnt + 4'd1;
            if (cnt == 4'd3) begin
                ia   <= 16'h0004;
                iend <= rec_len - 16'd1;
                crc  <= CRC_INIT;
                st   <= R_CRC;
            end
        end

        // ---------------------------------------------- CRC over 0x04 .. rec_len-1
        R_CRC: begin
            rd_addr <= ia;
            p1_v    <= 1'b1;
            p1_a    <= ia;
            ia      <= ia + 16'd1;
            if (ia == iend) begin
                drn <= 3'd3;
                st  <= R_CRCN;
            end
        end
        R_CRCN: begin
            if (drn != 3'd0) drn <= drn - 3'd1;
            else if (mode_check) begin
                if (crc == stored_crc) st <= R_FIN;
                else begin err <= 3'd3; st <= R_FAIL; end
            end else begin
                cnt <= 4'd0;
                st  <= R_WCRC;
            end
        end
        R_WCRC: begin
            we    <= 1'b1;
            waddr <= {14'd0, cnt[1:0]};
            wdata <= crc[cnt[1:0]*8 +: 8];
            cnt   <= cnt + 4'd1;
            if (cnt == 4'd3) st <= R_FIN;
        end

        R_FIN: begin
            ok   <= 1'b1;
            done <= 1'b1;
            st   <= R_IDLE;
        end
        R_FAIL: begin
            ok   <= 1'b0;
            done <= 1'b1;
            st   <= R_IDLE;
        end
        default: st <= R_IDLE;
        endcase

        // ---------------------------------------------- stage-2 consumers
        if (p2_v) begin
            if (st == R_HDR || st == R_HDRN) begin
                case (p2_a[5:0])
                6'h00: stored_crc[7:0]   <= rd_q;
                6'h01: stored_crc[15:8]  <= rd_q;
                6'h02: stored_crc[23:16] <= rd_q;
                6'h03: stored_crc[31:24] <= rd_q;
                6'h04: title0            <= rd_q;
                6'h28: f_disp            <= rd_q;
                6'h2C: f_size[7:0]       <= rd_q;
                6'h2D: f_size[15:8]      <= rd_q;
                6'h2E: f_size[23:16]     <= rd_q;
                6'h2F: f_size[31:24]     <= rd_q;
                6'h30: f_extra[7:0]      <= rd_q;
                6'h31: f_extra[15:8]     <= rd_q;
                6'h32: f_extra[23:16]    <= rd_q;
                6'h33: f_extra[31:24]    <= rd_q;
                6'h34: enc6[7:0]         <= rd_q;
                6'h35: enc6[15:8]        <= rd_q;
                6'h36: enc6[23:16]       <= rd_q;
                6'h37: enc6[31:24]       <= rd_q;
                6'h38: enc6[39:32]       <= rd_q;
                6'h39: enc6[47:40]       <= rd_q;
                default: ;
                endcase
            end
            if (st == R_CRC || st == R_CRCN) begin
                crc <= crc_byte(crc, rd_q);
                if (p2_a >= 16'h0004 && p2_a < 16'h0024)
                    title_r[p2_a[4:0] - 5'd4] <= rd_q;
            end
        end
    end
end

endmodule

`default_nettype wire
