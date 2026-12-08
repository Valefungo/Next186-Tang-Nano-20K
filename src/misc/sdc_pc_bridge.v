// ====================================================================
// sdc_pc_bridge.v - sector access for drives 0 (A:) and 1 (D:)
//
// CPU side (I/O ports 0x270-0x277, used by the BIOS INT 13h for DL=00h
// and DL=81h):
//   270h  W: 01h read sector, 02h write sector, 03h reset FIFO pointer,
//            04h clear the selected drive's media-changed flag
//         R: status  bit 0 busy, 1 drq (data ready), 2 error,
//                    3 always 1, 4 image mounted on the selected drive,
//                    5 media changed (an image was inserted or removed
//                      on the selected drive since the last 04h),
//                    7 not busy
//   271h  W/R: bit 0 selects the drive (0 = A:, 1 = D:)
//   272h-275h  W: sector number (LBA) bytes 0..3
//              R: size of the selected drive's image in 512-byte
//                 sectors, bytes 0..3 (0 = no image)
//   276h  W/R: sector count (unused, one sector per command)
//   277h  R/W: 512-byte sector buffer, 8 or 16 bit (REP INSW/OUTSW).
//              Reading/writing advances the buffer pointer; command 03h
//              or the end of a transfer resets it to 0.
//
// A write is: 03h, 512 bytes into 277h, LBA, 02h, wait until not busy.
// A read is:  LBA, 01h, wait until not busy, 512 bytes from 277h.
//
// sd_card.v side follows NanoMig's paula_floppy.v (same as
// sd_legacy_bridge.v): rstart/wstart are held until rbusy shows the
// request was taken (the companion reads rstart and rsector live while
// it services it), read bytes are captured from outen/outaddr/outbyte,
// and writes are answered with inbyte = buffer[outaddr] one clock after
// outaddr, like sd_card.v's own sector buffer. The transfer is over when
// rbusy drops again.
// ====================================================================

`timescale 1ns / 1ps

module sdc_pc_bridge (
    input             clk,
    input             reset,

    input             CS,
    input             WR,
    input             WORD,
    input      [2:0]  addr,
    input      [15:0] din,
    output reg [15:0] dout,
    output            oe,

    output reg [1:0]  rstart_o,
    output reg [1:0]  wstart_o,
    output reg [31:0] rsector_o,
    input             rbusy,
    input             rdone,

    input       [2:0] rsrc_i,
    input             outen_i,
    input       [8:0] outaddr_i,
    input       [7:0] outbyte_i,
    output      [7:0] inbyte_o,

    // image size in 512-byte sectors for drives 0 and 1 (0 = none)
    input      [31:0] size0_i,
    input      [31:0] size1_i,
    // one-clock pulses: the companion inserted/removed an image on drive 0/1
    input             ins0_i,
    input             ins1_i,

    output            irq
);

    reg        busy, drq, err, is_write, sel_drive, taken;
    reg [31:0] lba;
    reg [7:0]  sector_count;
    reg [7:0]  cpu_ptr;      // word pointer 0..255
    reg        cpu_bodd;     // byte half for 8-bit accesses
    reg        outaddr_lsb_d;
    reg [1:0]  changed;

    assign oe  = CS && ~WR;
    assign irq = 1'b1;

    wire        my_turn = (rsrc_i == {2'b00, sel_drive});
    wire [31:0] sel_size = sel_drive ? size1_i : size0_i;

    // ---------------- sector buffer: even bytes in lo, odd in hi ----------------
    wire fill_wr = busy && !is_write && my_turn && outen_i;
    wire cpu_wr  = !busy && CS && WR && (addr == 3'd7);

    wire [7:0] ram_addr = busy ? outaddr_i[8:1] : cpu_ptr;
    wire wre_lo = busy ? (fill_wr && ~outaddr_i[0]) : (cpu_wr && (WORD || ~cpu_bodd));
    wire wre_hi = busy ? (fill_wr &&  outaddr_i[0]) : (cpu_wr && (WORD ||  cpu_bodd));
    wire [7:0] din_lo = busy ? outbyte_i : din[7:0];
    wire [7:0] din_hi = busy ? outbyte_i : (WORD ? din[15:8] : din[7:0]);
    wire [7:0] dout_lo, dout_hi;

    Gowin_SP_256x8 ram_lo_inst (
        .dout(dout_lo), .clk(clk), .oce(1'b1), .ce(1'b1), .reset(reset),
        .wre(wre_lo), .ad(ram_addr), .din(din_lo)
    );
    Gowin_SP_256x8 ram_hi_inst (
        .dout(dout_hi), .clk(clk), .oce(1'b1), .ce(1'b1), .reset(reset),
        .wre(wre_hi), .ad(ram_addr), .din(din_hi)
    );

    // the RAM output is one clock behind ram_addr, so pick the lane with
    // the delayed outaddr bit (sd_rw.v expects inbyte one clock after outaddr)
    always @(posedge clk) outaddr_lsb_d <= outaddr_i[0];
    assign inbyte_o = outaddr_lsb_d ? dout_hi : dout_lo;

    wire [15:0] cpu_fifo_q = {dout_hi, dout_lo};
    wire [7:0]  status = {~busy, 1'b0, changed[sel_drive], (sel_size != 32'd0), 1'b1, err, drq, busy};

    always @(*) begin
        case (addr)
            3'd0: dout = {8'h00, status};
            3'd1: dout = {15'd0, sel_drive};
            3'd2: dout = {8'h00, sel_size[7:0]};
            3'd3: dout = {8'h00, sel_size[15:8]};
            3'd4: dout = {8'h00, sel_size[23:16]};
            3'd5: dout = {8'h00, sel_size[31:24]};
            3'd6: dout = {8'h00, sector_count};
            default: dout = WORD ? cpu_fifo_q : {8'h00, cpu_bodd ? cpu_fifo_q[15:8] : cpu_fifo_q[7:0]};
        endcase
    end

    always @(posedge clk) begin
        if (reset) begin
            busy <= 1'b0; drq <= 1'b0; err <= 1'b0; is_write <= 1'b0;
            sel_drive <= 1'b0; taken <= 1'b0; changed <= 2'b00;
            lba <= 32'd0; sector_count <= 8'd1;
            cpu_ptr <= 8'd0; cpu_bodd <= 1'b0;
            rstart_o <= 2'b00; wstart_o <= 2'b00; rsector_o <= 32'd0;
        end else begin
            // ---------------- CPU registers ----------------
            if (CS && WR && !busy) begin
                case (addr)
                    3'd0: case (din[7:0])
                        // No image on the selected drive: fail at once. A
                        // request sd_card.v can't get served stays pending
                        // there and its busy flag would stall C: as well.
                        8'h01, 8'h02: if (sel_size == 32'd0) begin
                            drq <= 1'b0;
                            err <= 1'b1;
                        end else begin
                            is_write  <= (din[7:0] == 8'h02);
                            busy      <= 1'b1;
                            drq       <= 1'b0;
                            err       <= 1'b0;
                            taken     <= 1'b0;
                            rsector_o <= lba;
                            if (din[7:0] == 8'h02) wstart_o[sel_drive] <= 1'b1;
                            else                   rstart_o[sel_drive] <= 1'b1;
                        end
                        8'h03: begin
                            drq      <= 1'b0;
                            err      <= 1'b0;
                            cpu_ptr  <= 8'd0;
                            cpu_bodd <= 1'b0;
                        end
                        8'h04: changed[sel_drive] <= 1'b0;
                        default: ;
                    endcase
                    3'd1: sel_drive    <= din[0];
                    3'd2: lba[7:0]     <= din[7:0];
                    3'd3: lba[15:8]    <= din[7:0];
                    3'd4: lba[23:16]   <= din[7:0];
                    3'd5: lba[31:24]   <= din[7:0];
                    3'd6: sector_count <= din[7:0];
                    default: ;
                endcase
            end

            // media change from the companion (after the 04h above, so a
            // simultaneous insert wins)
            if (ins0_i) changed[0] <= 1'b1;
            if (ins1_i) changed[1] <= 1'b1;

            // buffer pointer for 277h accesses (reads and writes)
            if (CS && !busy && addr == 3'd7) begin
                if (WORD) cpu_ptr <= cpu_ptr + 8'd1;
                else begin
                    cpu_bodd <= ~cpu_bodd;
                    if (cpu_bodd) cpu_ptr <= cpu_ptr + 8'd1;
                end
            end

            // ---------------- sd_card.v request ----------------
            if ((rstart_o != 2'b00 || wstart_o != 2'b00) && my_turn && rbusy) begin
                rstart_o <= 2'b00;
                wstart_o <= 2'b00;
                taken    <= 1'b1;
            end

            if (busy && taken && !rbusy) begin
                busy     <= 1'b0;
                taken    <= 1'b0;
                drq      <= !is_write;
                cpu_ptr  <= 8'd0;
                cpu_bodd <= 1'b0;
            end
        end
    end

endmodule
