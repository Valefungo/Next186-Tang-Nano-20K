//--------------------------------------------------------------------------------------------------------
// sd_legacy_bridge.v
//
// Next186's embedded (closed-source) BIOS talks to its boot disk by
// bit-banging classic SD-card SPI commands through system.v's port-0x3da
// shifter (SD_n_CS/SD_CK/SD_DI/SD_DO), assuming a physical card whose
// LBA 0 is the disk's MBR. This module stands in for that card: it is
// an SPI SD-card *slave* that answers the BIOS's init handshake with
// canned responses and serves block reads/writes from the shared
// MiSTle-Dev sd_card.v controller, so the disk is an ordinary image file
// on the same FAT32 card the other cores use (resolved by the companion).
//
// Bit timing (both sides run on clk_cpu): for each byte system.v's master
// drives SD_CK high for one clk every other clk, 8 times. MOSI is stable
// during each high clk and moves to the next bit at its end; the master
// samples MISO during that same high clk. So this slave samples MOSI on
// the clk where SD_CK rises and must already present the bit on MISO
// then: MISO is the MSB of a shift register that is shifted after each
// rising edge and reloaded with the next byte after the 8th.
//
// sd_card.v side follows NanoMig's paula_floppy.v: hold rstart/wstart
// until rbusy shows the request was taken (the companion reads rstart and
// rsector live while it services the request), capture read bytes from
// outen/outaddr/outbyte into a local buffer, and answer writes with
// inbyte <= buffer[outaddr] (one clk latency, sd_rw drives outaddr ahead).
//
// Supported: CMD0, CMD8, CMD55/ACMD41, CMD58, CMD9, CMD17/18 (single/
// multi-block read), CMD24/25 (single/multi-block write), CMD12.
//--------------------------------------------------------------------------------------------------------

`timescale 1ns / 1ps

module sd_legacy_bridge (
    input             clk,
    input             reset,

    input             sd_n_cs,
    input             sd_clk,
    input             sd_mosi,
    output            sd_miso,

    output reg        rstart_o,
    output reg        wstart_o,
    output reg [31:0] rsector_o,
    input             rbusy,
    input             rdone,

    input       [2:0] rsrc_i,
    input       [2:0] my_drive_index,
    input             outen_i,
    input       [8:0] outaddr_i,
    input       [7:0] outbyte_i,
    output reg  [7:0] inbyte_o
);

    localparam [3:0]
        S_IDLE     = 4'd0,
        S_CMD      = 4'd1,   // receiving argument/CRC bytes of a command
        S_R1       = 4'd2,   // sending R1
        S_TRAIL    = 4'd3,   // sending the 4 bytes after R1 of CMD8 (R7) / CMD58 (R3)
        S_CSD      = 4'd4,   // sending token + 16 CSD bytes + 2 CRC (CMD9)
        S_RD_WAIT  = 4'd5,   // 0xFF while the sector is fetched from sd_card.v
        S_RD_DATA  = 4'd6,   // token + 512 bytes + 2 CRC
        S_WR_TOKEN = 4'd7,   // waiting for the master's start token
        S_WR_DATA  = 4'd8,   // receiving 512 bytes + 2 CRC
        S_WR_RESP  = 4'd9,   // sending the data-response byte
        S_WR_BUSY  = 4'd10;  // 0x00 (busy) until the write is done

    wire my_turn = (rsrc_i == my_drive_index);

    // ---------------- SPI bit level ----------------
    reg sd_clk_d;
    always @(posedge clk) sd_clk_d <= reset ? 1'b0 : sd_clk;
    wire sclk_rise = sd_clk & ~sd_clk_d;

    reg [2:0] bitcnt;
    reg [6:0] shin;
    reg [7:0] txsr;
    assign sd_miso = txsr[7];
    wire       byte_done = sclk_rise && !sd_n_cs && (bitcnt == 3'd7);
    wire [7:0] rx        = {shin, sd_mosi};

    // ---------------- protocol state ----------------
    reg [3:0]  state;
    reg [5:0]  cmd;
    reg [31:0] arg;
    reg [2:0]  cidx;
    reg [9:0]  idx;
    reg        idle_st;   // R1 "in idle state" bit, cleared by ACMD41
    reg        multi;     // current transfer is CMD18/CMD25

    // ---------------- sd_card.v request machinery ----------------
    reg        rd_req, rd_inflight, rd_discard, rd_got_all, rd_ready;
    reg [31:0] rd_sector;
    reg        wr_req, wr_inflight, wr_done;
    reg [31:0] wr_sector;
    reg        req_taken;  // rbusy seen for the request in flight

    // ---------------- sector buffers ----------------
    // Separate read/write buffers so a stale read that is still landing
    // (e.g. the prefetch after a multi-block read is stopped by CMD12)
    // can never overwrite write data.
    reg [7:0] rbuf [0:511];
    reg [8:0] rbuf_raddr;
    reg [7:0] rbuf_q;
    always @(posedge clk) begin
        if (outen_i && my_turn && rd_inflight)
            rbuf[outaddr_i] <= outbyte_i;
        rbuf_q <= rbuf[rbuf_raddr];
    end

    reg [7:0] wbuf [0:511];
    wire wbuf_we = byte_done && (state == S_WR_DATA) && (idx < 10'd512);
    always @(posedge clk) begin
        if (wbuf_we)
            wbuf[idx[8:0]] <= rx;
        inbyte_o <= wbuf[outaddr_i];
    end

    // ---------------- canned register contents ----------------
    function [7:0] trailer_byte(input [1:0] i);
        if (cmd == 6'd58)            // OCR: power-up done + CCS (SDHC, block addressing)
            case (i)
                2'd0: trailer_byte = 8'hc0;
                2'd1: trailer_byte = 8'hff;
                2'd2: trailer_byte = 8'h80;
                default: trailer_byte = 8'h00;
            endcase
        else                         // CMD8 R7: echo voltage/check pattern
            case (i)
                2'd0: trailer_byte = arg[31:24];
                2'd1: trailer_byte = arg[23:16];
                2'd2: trailer_byte = arg[15:8];
                default: trailer_byte = arg[7:0];
            endcase
    endfunction

    // CSD v2.0. The BIOS only reads bytes 8/9 (C_SIZE low 16 bits) and
    // reports C_SIZE+1 units of 512KB; 249 -> 125000KB = FDOS-128M.img.
    localparam [0:16*8-1] CSD_BYTES = {
        8'h40, 8'h0e, 8'h00, 8'h32, 8'h5b, 8'h59, 8'h00, 8'h00,
        8'h00, 8'hf9, 8'h7f, 8'h80, 8'h0a, 8'h40, 8'h00, 8'h01
    };
    function [7:0] csd_byte(input [3:0] i);
        csd_byte = CSD_BYTES[i*8 +: 8];
    endfunction

    task queue_read(input [31:0] sector);
        begin
            rd_sector <= sector;
            rd_req    <= 1'b1;
            rd_ready  <= 1'b0;
            if (rd_inflight && !rd_got_all) rd_discard <= 1'b1;
        end
    endtask

    task cancel_read;
        begin
            rd_req   <= 1'b0;
            rd_ready <= 1'b0;
            if (rd_inflight && !rd_got_all) rd_discard <= 1'b1;
        end
    endtask

    always @(posedge clk) begin
        if (reset) begin
            bitcnt <= 3'd0; shin <= 7'd0; txsr <= 8'hff;
            state <= S_IDLE; cmd <= 6'd0; arg <= 32'd0; cidx <= 3'd0; idx <= 10'd0;
            idle_st <= 1'b1; multi <= 1'b0;
            rd_req <= 1'b0; rd_inflight <= 1'b0; rd_discard <= 1'b0; rd_got_all <= 1'b0;
            rd_ready <= 1'b0; rd_sector <= 32'd0;
            wr_req <= 1'b0; wr_inflight <= 1'b0; wr_done <= 1'b0; wr_sector <= 32'd0;
            req_taken <= 1'b0;
            rstart_o <= 1'b0; wstart_o <= 1'b0; rsector_o <= 32'd0;
            rbuf_raddr <= 9'd0;
        end else begin
            // ================= sd_card.v side =================
            if (!rd_inflight && !wr_inflight) begin
                if (rd_req) begin
                    rsector_o   <= rd_sector;
                    rstart_o    <= 1'b1;
                    rd_req      <= 1'b0;
                    rd_inflight <= 1'b1;
                    rd_got_all  <= 1'b0;
                    rd_discard  <= 1'b0;
                    req_taken   <= 1'b0;
                end else if (wr_req) begin
                    rsector_o   <= wr_sector;
                    wstart_o    <= 1'b1;
                    wr_req      <= 1'b0;
                    wr_inflight <= 1'b1;
                    req_taken   <= 1'b0;
                end
            end

            if ((rstart_o || wstart_o) && my_turn && rbusy) begin
                rstart_o  <= 1'b0;
                wstart_o  <= 1'b0;
                req_taken <= 1'b1;
            end

            if (rd_inflight && outen_i && my_turn && outaddr_i == 9'd511) begin
                rd_got_all <= 1'b1;
                if (!rd_discard) rd_ready <= 1'b1;
            end

            if (req_taken && !rbusy) begin
                req_taken <= 1'b0;
                if (rd_inflight) begin
                    rd_inflight <= 1'b0;
                    rd_discard  <= 1'b0;
                end
                if (wr_inflight) begin
                    wr_inflight <= 1'b0;
                    wr_done     <= 1'b1;
                end
            end

            // ================= SPI side =================
            if (sd_n_cs) begin
                bitcnt <= 3'd0;
                txsr   <= 8'hff;
                state  <= S_IDLE;
            end else if (sclk_rise) begin
                shin <= {shin[5:0], sd_mosi};

                if (bitcnt != 3'd7) begin
                    bitcnt <= bitcnt + 3'd1;
                    txsr   <= {txsr[6:0], 1'b1};
                end else begin
                    bitcnt <= 3'd0;
                    txsr   <= 8'hff;   // default next byte, overridden below

                    case (state)
                        S_IDLE, S_RD_WAIT: begin
                            if (rx[7:6] == 2'b01) begin
                                // command start; a multi-block read is
                                // stopped by whatever command arrives
                                if (state == S_RD_WAIT) cancel_read();
                                cmd   <= rx[5:0];
                                cidx  <= 3'd1;
                                state <= S_CMD;
                            end else if (state == S_RD_WAIT && rd_ready) begin
                                txsr       <= 8'hfe;
                                rbuf_raddr <= 9'd0;
                                idx        <= 10'd0;
                                state      <= S_RD_DATA;
                            end
                        end

                        S_CMD: begin
                            case (cidx)
                                3'd1: arg[31:24] <= rx;
                                3'd2: arg[23:16] <= rx;
                                3'd3: arg[15:8]  <= rx;
                                3'd4: arg[7:0]   <= rx;
                                default: ;
                            endcase
                            if (cidx != 3'd5)
                                cidx <= cidx + 3'd1;
                            else begin
                                state <= S_R1;
                                case (cmd)
                                    6'd0:  begin idle_st <= 1'b1; txsr <= 8'h01; end
                                    6'd41: begin idle_st <= 1'b0; txsr <= 8'h00; end
                                    6'd8, 6'd55, 6'd58, 6'd9:
                                           txsr <= {7'd0, idle_st};
                                    6'd12: begin cancel_read(); txsr <= 8'h00; end
                                    6'd17, 6'd18: begin
                                           multi <= (cmd == 6'd18);
                                           queue_read(arg);
                                           txsr <= 8'h00;
                                    end
                                    6'd24, 6'd25: begin
                                           multi     <= (cmd == 6'd25);
                                           wr_sector <= arg;
                                           txsr <= 8'h00;
                                    end
                                    default: txsr <= {5'd0, 1'b1, 1'b0, idle_st}; // illegal command
                                endcase
                            end
                        end

                        S_R1: begin
                            idx <= 10'd0;
                            case (cmd)
                                6'd8, 6'd58: begin txsr <= trailer_byte(2'd0); state <= S_TRAIL; end
                                6'd9:        begin txsr <= 8'hfe;              state <= S_CSD;   end
                                6'd17, 6'd18:                                  state <= S_RD_WAIT;
                                6'd24, 6'd25:                                  state <= S_WR_TOKEN;
                                default:                                       state <= S_IDLE;
                            endcase
                        end

                        S_TRAIL: begin
                            if (idx < 10'd3) begin
                                txsr <= trailer_byte(idx[1:0] + 2'd1);
                                idx  <= idx + 10'd1;
                            end else
                                state <= S_IDLE;
                        end

                        S_CSD: begin
                            // idx = byte just sent: 0 token, 1..16 CSD, 17..18 CRC
                            if (idx < 10'd16)      txsr <= csd_byte(idx[3:0]);
                            if (idx == 10'd18)     state <= S_IDLE;
                            idx <= idx + 10'd1;
                        end

                        S_RD_DATA: begin
                            // idx = byte just sent: 0 token, 1..512 data, 513..514 CRC
                            if (idx < 10'd512) begin
                                txsr       <= rbuf_q;
                                rbuf_raddr <= idx[8:0] + 9'd1;
                            end
                            if (idx == 10'd514) begin
                                rd_ready <= 1'b0;
                                if (multi) begin
                                    queue_read(rd_sector + 32'd1);
                                    state <= S_RD_WAIT;
                                end else
                                    state <= S_IDLE;
                            end
                            idx <= idx + 10'd1;
                        end

                        S_WR_TOKEN: begin
                            if (rx == (multi ? 8'hfc : 8'hfe)) begin
                                idx   <= 10'd0;
                                state <= S_WR_DATA;
                            end else if (multi && rx == 8'hfd)
                                state <= S_IDLE;     // stop-tran token, nothing pending
                        end

                        S_WR_DATA: begin
                            // idx = byte just received: 0..511 data, 512..513 CRC
                            if (idx == 10'd513) begin
                                wr_req  <= 1'b1;
                                wr_done <= 1'b0;
                                txsr    <= 8'h05;    // data accepted
                                state   <= S_WR_RESP;
                            end
                            idx <= idx + 10'd1;
                        end

                        S_WR_RESP: begin
                            txsr  <= 8'h00;
                            state <= S_WR_BUSY;
                        end

                        S_WR_BUSY: begin
                            if (wr_done) begin
                                wr_done <= 1'b0;
                                if (multi) begin
                                    wr_sector <= wr_sector + 32'd1;
                                    state     <= S_WR_TOKEN;
                                end else
                                    state     <= S_IDLE;
                            end else
                                txsr <= 8'h00;
                        end

                        default: state <= S_IDLE;
                    endcase
                end
            end
        end
    end

endmodule
