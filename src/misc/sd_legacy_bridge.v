//--------------------------------------------------------------------------------------------------------
// sd_legacy_bridge.v
//
// Next186's embedded (closed-source) BIOS blob still bit-bangs classic
// SD-SPI-mode commands directly on CPU port 0x3da, assuming the whole
// physical SD card is a literal MBR+FAT16 DOS volume starting at LBA 0
// (see system.v's SD_n_CS/SD_DI/SD_CK/SD_DO handling, and the BIOS's own
// sdinit_/sdread_/sdcmd routines — the same bit-bang convention is also
// visible in this project's bootstrap.asm). We cannot change that BIOS
// (no source available for the exact binary shipped in this core), so
// this module instead stands in for the physical card: it is an ordinary
// SPI-mode-0 SD-card *slave*, bit-for-bit protocol compatible with what
// the BIOS already drives, wired in system.v exactly where the real
// SD_n_CS/SD_DI/SD_CK/SD_DO pins used to go.
//
// Underneath, instead of a real card, CMD17 (single block read) and
// CMD24 (single block write) are served from the shared MiSTle-Dev
// sd_card.v controller (one "drive" slot of its 8-source rstart/wstart
// bus), which resolves the DOS boot image to a real file on the same
// shared FAT32 card the other MiSTle-Dev cores already use (ordinary
// file, no dedicated/reserved area, fragmentation handled by the
// companion exactly as for any other core's disk image).
//
// SPI mode 0 (CPOL=0, CPHA=0): MOSI/CS are driven by the BIOS's bit-bang
// master before the clock's rising edge, sampled by us on the rising
// edge; MISO is driven by us after the falling edge, for the master to
// sample on the next rising edge.
//
// IMPORTANT — sd_clk is a real, edge-timed signal, not a free-running
// strobe: system.v's bit-bang master (the SD_CK/sd_dct/sd_dout/SDI
// shift register around line 1580) only toggles sd_clk, and only shifts
// one bit, once per *hardware* SPI half-period (which itself spans
// several `clk` cycles), triggered in bursts by individual CPU OUT
// instructions to port 0x3da — long idle gaps (software loop/call
// overhead) separate those bursts. An earlier version of this module
// advanced one bit per `clk` tick unconditionally, completely ignoring
// sd_clk, racing far ahead of the real protocol. Both this module and
// system.v's master run in the same `clk`/`clk_cpu` domain, so a plain
// same-domain edge detector on sd_clk is enough (no metastability
// synchronizer needed) — bit transfers below are gated on sd_clk's
// falling edge, matching exactly when system.v's own master latches
// SD_DO into SDI and advances sd_dout (see the `~sd_dct[0]` branch
// there).
//--------------------------------------------------------------------------------------------------------

`timescale 1ns / 1ps

module sd_legacy_bridge (
    input        clk,          // CPU clock domain (clk_cpu), same as the bit-bang master
    input        reset,

    // "physical SD card" side: bit-level SPI mode 0, exactly what the
    // BIOS's bit-bang master already drives (was wired to real pins).
    input        sd_n_cs,
    input        sd_clk,
    input        sd_mosi,
    output reg   sd_miso,

    // sd_card.v sector interface for this one drive (index fixed by the
    // caller placing rstart_o/wstart_o at the right bit of its 8-bit bus)
    output reg        rstart_o,
    output reg        wstart_o,
    output reg [31:0] rsector_o,
    input             rbusy,
    input             rdone,

    // shared with the other drives on the same sd_card.v instance; this
    // module only reacts when rsrc_i selects it
    input       [2:0] rsrc_i,
    input       [2:0] my_drive_index,
    input              outen_i,
    input       [8:0]  outaddr_i,
    input       [7:0]  outbyte_i,
    output reg  [7:0]  inbyte_o
);

    localparam [3:0]
        ST_IDLE       = 4'd0,
        ST_CMD        = 4'd1,  // collecting the 6-byte command frame
        ST_RESP_R1    = 4'd2,  // sending the R1 status byte
        ST_WAIT_XFER  = 4'd3,  // waiting for sd_card.v to finish the sector transfer
        ST_TOKEN      = 4'd4,  // sending the data-start token (0xFE)
        ST_DATA       = 4'd5,  // streaming the sector/CSD payload + 2 dummy CRC bytes
        ST_WRITE_RECV = 4'd6,  // receiving a sector to write from the master
        ST_WRITE_RESP = 4'd7,  // sending the data-response byte after a write
        ST_TRAILER4   = 4'd8;  // 4 extra bytes after R1 (CMD8's R7 / CMD58's R3)

    reg [3:0] state;

    // ---- sd_clk edge detector (see header note) ----
    reg sd_clk_d;
    always @(posedge clk) begin
        if (reset) sd_clk_d <= 1'b0;
        else       sd_clk_d <= sd_clk;
    end
    wire sd_clk_fall = sd_clk_d & ~sd_clk;

    // ---- bit-level SPI-mode-0 slave shift registers ----
    reg [2:0] bitcnt;      // 0..7 within the current byte
    reg [7:0] shin;        // bits shifted in from sd_mosi
    reg [7:0] shout;       // bits to shift out on sd_miso
    reg       cs_d;
    reg       is_small_xfer; // 0 = 512+2-byte sector (CMD17), 1 = 18-byte CSD block (CMD9)

    wire byte_done = (bitcnt == 3'd7); // completing a byte on this falling edge

    // ---- command-frame accumulation ----
    reg [2:0]  cmd_byte_idx;   // 0..5 within the 6-byte command
    reg [7:0]  cmd_opcode;
    reg [31:0] cmd_arg;

    // ---- data-phase byte counter (512 sector bytes + 2 CRC, or 16 CSD + 2 CRC) ----
    reg [9:0] data_idx;

    wire is_cmd0  = cmd_opcode[5:0] == 6'd0;
    wire is_cmd8  = cmd_opcode[5:0] == 6'd8;
    wire is_cmd9  = cmd_opcode[5:0] == 6'd9;
    wire is_cmd17 = cmd_opcode[5:0] == 6'd17;
    wire is_cmd24 = cmd_opcode[5:0] == 6'd24;
    wire is_cmd58 = cmd_opcode[5:0] == 6'd58;

    // can't bit-select a literal constant directly (rejected by the
    // Gowin synthesizer), hence this intermediate wire
    wire [7:0] token_byte = 8'hfe; // SD data-start token

    // ---- canned R7 (CMD8) / R3 (CMD58, OCR) 4-byte trailers ----
    // CMD8: real cards echo back the check pattern/voltage field from the
    // command argument verbatim — simplest correct answer is to echo
    // cmd_arg exactly (the BIOS only checks the last byte == 0xAA, which
    // it itself sent as the argument's low byte).
    // CMD58: OCR register. Bit 30 (CCS) must be set so the BIOS's
    // `test al, 40h` sees an SDHC/SDXC card and uses block (not byte)
    // addressing for CMD17/CMD24 — exactly how this bridge already
    // treats cmd_arg as a raw sector number.
    function [7:0] trailer_byte(input [1:0] idx);
        if (is_cmd58) begin
            case (idx)
                2'd0: trailer_byte = 8'hc0; // OCR[31:24]: power-up done + CCS
                2'd1: trailer_byte = 8'hff; // OCR[23:16]: voltage window
                2'd2: trailer_byte = 8'h80; // OCR[15:8]
                default: trailer_byte = 8'h00; // OCR[7:0]
            endcase
        end else begin
            case (idx)
                2'd0: trailer_byte = cmd_arg[31:24];
                2'd1: trailer_byte = cmd_arg[23:16];
                2'd2: trailer_byte = cmd_arg[15:8];
                default: trailer_byte = cmd_arg[7:0];
            endcase
        end
    endfunction

    // ---- canned CSD (CMD9) ----
    // Version 2.0 (SDHC) CSD. Only bytes 8/9 (C_SIZE low 16 bits) are
    // actually read back by the BIOS (`mov cx,[di-10]` / `rol cx,8`,
    // giving "kilosectors" = C_SIZE+1, each unit = 512KB) to print the
    // HDD0 capacity line; everything else is unchecked filler. C_SIZE=249
    // here matches FDOS-128M.img's actual 131072000-byte size
    // ((249+1)*512KB = 125000KB).
    localparam [0:16*8-1] CSD_BYTES = {
        8'h40, 8'h0e, 8'h00, 8'h32, 8'h5b, 8'h59, 8'h00, 8'h00,
        8'h00, 8'hf9, 8'h7f, 8'h80, 8'h0a, 8'h40, 8'h00, 8'h01
    };
    function [7:0] csd_byte(input [4:0] idx);
        csd_byte = CSD_BYTES[idx*8 +: 8];
    endfunction

    // sd_card.v's outaddr/outbyte/outen are shared by every drive on the
    // bus; only react when sd_card.v is currently servicing *our* drive.
    wire my_turn = (rsrc_i == my_drive_index);

    always @(posedge clk) begin
        if (reset) begin
            state         <= ST_IDLE;
            bitcnt        <= 3'd0;
            cs_d          <= 1'b1;
            sd_miso       <= 1'b1;
            rstart_o      <= 1'b0;
            wstart_o      <= 1'b0;
            rsector_o     <= 32'd0;
            inbyte_o      <= 8'h00;
            cmd_byte_idx  <= 3'd0;
            data_idx      <= 10'd0;
            is_small_xfer <= 1'b0;
        end else begin
            cs_d <= sd_n_cs;

            // CS rising = master aborted/ended the transaction: go idle,
            // drop any pending sd_card.v request so we never leave it
            // stuck waiting on a half-finished transfer.
            if (sd_n_cs) begin
                state    <= ST_IDLE;
                bitcnt   <= 3'd0;
                rstart_o <= 1'b0;
                wstart_o <= 1'b0;
            end else if (!cs_d && sd_n_cs == 1'b0) begin
                // CS just went active (falling edge) while not already mid
                // transaction: (re)start byte framing for a fresh command.
                if (state == ST_IDLE) begin
                    bitcnt       <= 3'd0;
                    cmd_byte_idx <= 3'd0;
                end
            end

            if (!sd_n_cs && sd_clk_fall) begin
                // ---- SPI mode 0: one bit exchanged per real sd_clk
                // falling edge (see header note) ----
                shin <= {shin[6:0], sd_mosi};

                if (byte_done) begin
                    bitcnt <= 3'd0;
                    case (state)
                        ST_IDLE, ST_CMD: begin
                            // a full command byte has just arrived
                            if (cmd_byte_idx == 3'd0)
                                cmd_opcode <= {shin[6:0], sd_mosi};
                            else if (cmd_byte_idx == 3'd1)
                                cmd_arg[31:24] <= {shin[6:0], sd_mosi};
                            else if (cmd_byte_idx == 3'd2)
                                cmd_arg[23:16] <= {shin[6:0], sd_mosi};
                            else if (cmd_byte_idx == 3'd3)
                                cmd_arg[15:8]  <= {shin[6:0], sd_mosi};
                            else if (cmd_byte_idx == 3'd4)
                                cmd_arg[7:0]   <= {shin[6:0], sd_mosi};

                            if (cmd_byte_idx == 3'd5) begin
                                // full 6-byte frame received (5th byte was
                                // the CRC, ignored outside CMD0/CMD8 where
                                // the master always sends the fixed values
                                // 0x95/0x87 anyway)
                                cmd_byte_idx  <= 3'd0;
                                state         <= ST_RESP_R1;
                                is_small_xfer <= is_cmd9;

                                // R1: bit0 = "in idle state". The BIOS's
                                // sdinit checks this is exactly 1 after
                                // CMD0/CMD8 (still idle, ACMD41 not done
                                // yet) and exactly 0 after CMD9 (idle
                                // already cleared) — see sdinit's
                                // `dec ah`/`or ah,ah` checks in
                                // BIOS_Next186.asm.
                                shout <= (is_cmd0 || is_cmd8) ? 8'h01 : 8'h00;

                                if (is_cmd17) begin
                                    rsector_o <= cmd_arg;
                                    rstart_o  <= 1'b1;
                                end else if (is_cmd24) begin
                                    rsector_o <= cmd_arg;
                                    wstart_o  <= 1'b1;
                                end
                            end else
                                cmd_byte_idx <= cmd_byte_idx + 3'd1;
                        end

                        ST_RESP_R1: begin
                            if (is_cmd17) begin
                                state <= ST_WAIT_XFER;
                            end else if (is_cmd24) begin
                                state    <= ST_WRITE_RECV;
                                data_idx <= 10'd0;
                            end else if (is_cmd8 || is_cmd58) begin
                                state    <= ST_TRAILER4;
                                data_idx <= 10'd0;
                            end else if (is_cmd9) begin
                                state <= ST_TOKEN;
                            end else begin
                                // CMD41/CMD55/etc: nothing further beyond
                                // the R1 byte already shifted out above.
                                state <= ST_IDLE;
                            end
                        end

                        ST_TRAILER4: begin
                            if (data_idx == 10'd3) state <= ST_IDLE;
                            data_idx <= data_idx + 10'd1;
                        end

                        ST_TOKEN: begin
                            state    <= ST_DATA;
                            data_idx <= 10'd0;
                        end

                        ST_DATA: begin
                            if (is_small_xfer) begin
                                if (data_idx == 10'd17)
                                    state <= ST_IDLE;
                                else
                                    data_idx <= data_idx + 10'd1;
                            end else begin
                                if (data_idx == 10'd513) begin
                                    rstart_o <= 1'b0;
                                    state    <= ST_IDLE;
                                end else
                                    data_idx <= data_idx + 10'd1;
                            end
                        end

                        ST_WRITE_RECV: begin
                            // byte 0 of the write phase is the 0xFE start
                            // token sent by the master; bytes 1..512 are
                            // the sector payload; bytes 513/514 are the
                            // (ignored) CRC.
                            if (data_idx >= 10'd1 && data_idx <= 10'd512)
                                inbyte_o <= {shin[6:0], sd_mosi};

                            if (data_idx == 10'd514) begin
                                state <= ST_WRITE_RESP;
                                shout <= 8'b0000_0101; // data accepted
                            end
                            data_idx <= data_idx + 10'd1;
                        end

                        ST_WRITE_RESP: begin
                            wstart_o <= 1'b0;
                            state    <= ST_IDLE;
                        end

                        default: state <= ST_IDLE;
                    endcase
                end else
                    bitcnt <= bitcnt + 3'd1;

                // ---- drive sd_miso for the *next* bit, full 8-bit
                // MSB-first (mode 0: valid before the master's next
                // sampling falling edge) ----
                case (state)
                    ST_RESP_R1, ST_WRITE_RESP:
                        sd_miso <= shout[3'd7 - bitcnt];
                    ST_WAIT_XFER:
                        sd_miso <= 1'b1; // 0xFF filler while the real read is in flight
                    ST_TOKEN:
                        sd_miso <= token_byte[3'd7 - bitcnt];
                    ST_TRAILER4:
                        sd_miso <= trailer_byte(data_idx[1:0])[3'd7 - bitcnt];
                    ST_DATA:
                        sd_miso <= is_small_xfer
                                   ? ((data_idx < 10'd16)
                                        ? csd_byte(data_idx[4:0])[3'd7 - bitcnt]
                                        : 1'b1) // 2 dummy CRC bytes after the 16-byte CSD
                                   : ((data_idx < 10'd512)
                                        ? (my_turn && outen_i && (outaddr_i == data_idx[8:0])
                                             ? outbyte_i[3'd7 - bitcnt]
                                             : 1'b1)
                                        : 1'b1); // 2 dummy CRC bytes
                    default:
                        sd_miso <= 1'b1; // idle line level / 0xFF filler
                endcase
            end

            // ---- move out of ST_WAIT_XFER once sd_card.v has the sector
            // ready for us (only once it is actually our drive's turn) ----
            if (state == ST_WAIT_XFER && my_turn && rdone) begin
                state <= ST_TOKEN;
            end
        end
    end

endmodule
