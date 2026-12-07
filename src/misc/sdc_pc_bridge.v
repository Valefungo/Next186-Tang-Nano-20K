// ====================================================================
// sdc_pc_bridge.v - USB Floppy & Flash Storage Controller for Next186 SoC
// Connects 80186 I/O ports 0x0270-0x0277 to the shared MiSTle-Dev
// sd_card.v controller instead of talking to the FPGA Companion
// directly (as the original sdc_pc.v did). Keeps the exact same
// CPU-facing register interface as sdc_pc.v so nothing on the DOS/
// driver side needs to change: only the backend differs — Floppy A:
// and USB-Flash D: are now ordinary files on the same shared FAT32
// card the other six MiSTle-Dev cores already use, resolved by the
// companion via sd_card.v exactly like any other core's disk images,
// instead of whatever separate source the original sdc_pc.v read from.
//
// Provides the same 512-byte sector FIFO with 16-bit fast REP INSW /
// OUTSW support, using the same 2x Gowin_SP_256x8 dedicated BSRAM
// blocks as the original.
// ====================================================================

`timescale 1ns / 1ps

module sdc_pc_bridge (
    input             clk,          // 21.6 MHz CPU clock
    input             reset,

    // 80186 I/O bus interface (Ports 0x0270 - 0x0277) — unchanged from sdc_pc.v
    input             CS,
    input             WR,
    input             WORD,
    input      [2:0]  addr,
    input      [15:0] din,
    output reg [15:0] dout,
    output            oe,

    // sd_card.v sector interface: this module owns drive indices 0 (A:)
    // and 1 (D:) of the shared 8-source bus. rstart_o/wstart_o are the
    // two bits this module drives; rsector_o is only meaningful while
    // one of them is set (sd_card.v serializes requests, only one
    // source is ever active at a time in practice).
    output reg [1:0]  rstart_o,
    output reg [1:0]  wstart_o,
    output reg [31:0] rsector_o,
    input             rbusy,
    input             rdone,

    // shared with every other drive on the same sd_card.v instance
    input       [2:0] rsrc_i,
    input              outen_i,
    input       [8:0]  outaddr_i,
    input       [7:0]  outbyte_i,
    output      [7:0]  inbyte_o,

    output            irq            // active-low IRQ to Pico (pin 51) — kept for pinout compatibility, driven inactive
);

    // CPU registers
    reg        busy;
    reg        drq;
    reg        err;
    reg        is_write;
    reg        sel_drive;           // 0 = Floppy A:, 1 = USB Flash D:
    reg [31:0] lba;
    reg [7:0]  sector_count;
    reg [7:0]  cpu_ptr;             // 0..255 word pointer
    reg        cpu_bodd;
    reg        pending_req;

    // sd_card.v write counter: there is no per-byte "give me the next
    // write byte now" strobe exposed by sd_card.v/sd_rw.v, so writes are
    // streamed from this local buffer at a fixed linear pace starting
    // the moment wstart_o is accepted, same assumption as
    // sd_legacy_bridge.v's write path — needs checking against sd_rw.v's
    // actual write timing before being trusted on real hardware.
    reg [8:0]  wr_ptr;

    assign oe = CS && ~WR;
    assign irq = 1'b1; // no more direct IRQ to the companion; nothing polls this path anymore

    wire my_turn = (rsrc_i[1:0] == {1'b0, sel_drive}); // drive 0 or 1, never 2 (that's the boot C: bridge)

    // ----------------------------------------------------------------
    // 512-byte Sector Buffer using 2x Gowin_SP_256x8 BSRAM Primitives
    // Bank Low (even bytes) + Bank High (odd bytes) — unchanged from sdc_pc.v
    // ----------------------------------------------------------------
    wire [7:0] fill_addr = outaddr_i[8:1];
    wire [7:0] ram_addr  = busy ? (is_write ? wr_ptr[8:1] : fill_addr) : cpu_ptr;

    wire fill_wr = my_turn && outen_i && !is_write;
    wire cpu_wr  = CS && WR && (addr == 3'd7);

    wire wre_lo = busy ? (fill_wr && ~outaddr_i[0]) : (cpu_wr && (WORD || ~cpu_bodd));
    wire wre_hi = busy ? (fill_wr &&  outaddr_i[0]) : (cpu_wr && (WORD ||  cpu_bodd));

    wire [7:0] din_lo = busy ? outbyte_i : din[7:0];
    wire [7:0] din_hi = busy ? outbyte_i : (WORD ? din[15:8] : din[7:0]);

    wire [7:0] dout_lo;
    wire [7:0] dout_hi;

    Gowin_SP_256x8 ram_lo_inst (
        .dout(dout_lo),
        .clk(clk),
        .oce(1'b1),
        .ce(1'b1),
        .reset(reset),
        .wre(wre_lo),
        .ad(ram_addr),
        .din(din_lo)
    );

    Gowin_SP_256x8 ram_hi_inst (
        .dout(dout_hi),
        .clk(clk),
        .oce(1'b1),
        .ce(1'b1),
        .reset(reset),
        .wre(wre_hi),
        .ad(ram_addr),
        .din(din_hi)
    );

    wire [15:0] cpu_fifo_q = {dout_hi, dout_lo};
    assign inbyte_o = wr_ptr[0] ? dout_hi : dout_lo;

    // ----------------------------------------------------------------
    // CPU Read Port Bus Mux — unchanged from sdc_pc.v
    // ----------------------------------------------------------------
    wire [15:0] status_reg = {8'h00, ~busy, 2'b00, 1'b0, 1'b1, err, drq, busy};

    always @(*) begin
        case (addr)
            3'd0: dout = status_reg;
            3'd1: dout = {15'd0, sel_drive};
            3'd2: dout = {8'h00, lba[7:0]};
            3'd3: dout = {8'h00, lba[15:8]};
            3'd4: dout = {8'h00, lba[23:16]};
            3'd5: dout = {8'h00, lba[31:24]};
            3'd6: dout = {8'h00, sector_count};
            3'd7: dout = WORD ? cpu_fifo_q : (cpu_bodd ? {8'h00, cpu_fifo_q[15:8]} : {8'h00, cpu_fifo_q[7:0]});
            default: dout = 16'h0000;
        endcase
    end

    // ----------------------------------------------------------------
    // Control State Machine
    // ----------------------------------------------------------------
    always @(posedge clk) begin
        if (reset) begin
            busy         <= 1'b0;
            drq          <= 1'b0;
            err          <= 1'b0;
            is_write     <= 1'b0;
            sel_drive    <= 1'b0;
            lba          <= 32'd0;
            sector_count <= 8'd1;
            cpu_ptr      <= 8'd0;
            cpu_bodd     <= 1'b0;
            pending_req  <= 1'b0;
            rstart_o     <= 2'b00;
            wstart_o     <= 2'b00;
            rsector_o    <= 32'd0;
            wr_ptr       <= 9'd0;
        end else begin
            // ------------------------------------------------------------
            // CPU Port Control — unchanged from sdc_pc.v
            // ------------------------------------------------------------
            if (CS && WR) begin
                case (addr)
                    3'd0: begin
                        if (din[7:0] == 8'h01) begin
                            // CMD: READ SECTOR
                            busy        <= 1'b1;
                            drq         <= 1'b0;
                            err         <= 1'b0;
                            is_write    <= 1'b0;
                            cpu_ptr     <= 8'd0;
                            cpu_bodd    <= 1'b0;
                            pending_req <= 1'b1;
                        end else if (din[7:0] == 8'h02) begin
                            // CMD: WRITE SECTOR
                            busy        <= 1'b1;
                            drq         <= 1'b0;
                            err         <= 1'b0;
                            is_write    <= 1'b1;
                            cpu_ptr     <= 8'd0;
                            cpu_bodd    <= 1'b0;
                            pending_req <= 1'b1;
                        end else if (din[7:0] == 8'h03) begin
                            // CMD: RESET FIFO / CONTROLLER
                            busy        <= 1'b0;
                            drq         <= 1'b1;
                            err         <= 1'b0;
                            is_write    <= 1'b0;
                            cpu_ptr     <= 8'd0;
                            cpu_bodd    <= 1'b0;
                            pending_req <= 1'b0;
                        end
                    end
                    3'd1: sel_drive    <= din[0];
                    3'd2: lba[7:0]     <= din[7:0];
                    3'd3: lba[15:8]    <= din[7:0];
                    3'd4: lba[23:16]   <= din[7:0];
                    3'd5: lba[31:24]   <= din[7:0];
                    3'd6: sector_count <= din[7:0];
                    3'd7: begin
                        if (WORD) cpu_ptr <= cpu_ptr + 8'd1;
                        else begin
                            cpu_bodd <= ~cpu_bodd;
                            if (cpu_bodd) cpu_ptr <= cpu_ptr + 8'd1;
                        end
                    end
                endcase
            end else if (CS && ~WR && addr == 3'd7) begin
                if (WORD) cpu_ptr <= cpu_ptr + 8'd1;
                else begin
                    cpu_bodd <= ~cpu_bodd;
                    if (cpu_bodd) cpu_ptr <= cpu_ptr + 8'd1;
                end
            end

            // ------------------------------------------------------------
            // sd_card.v request/response handling
            // ------------------------------------------------------------
            if (pending_req && rstart_o == 2'b00 && wstart_o == 2'b00) begin
                // issue the request onto the correct bit of the shared bus
                rsector_o <= lba;
                if (is_write) begin
                    wstart_o[sel_drive] <= 1'b1;
                    wr_ptr              <= 9'd0;
                end else
                    rstart_o[sel_drive] <= 1'b1;
            end

            if (my_turn && rdone) begin
                // read: sd_card.v has just streamed the full sector into
                // our local buffer via outen_i/outaddr_i/outbyte_i above;
                // write: sd_card.v/sd_rw.v has just finished writing the
                // sector we streamed out via inbyte_o.
                rstart_o[sel_drive] <= 1'b0;
                wstart_o[sel_drive] <= 1'b0;
                busy                <= 1'b0;
                drq                 <= 1'b1;
                pending_req         <= 1'b0;
                cpu_ptr             <= 8'd0;
                cpu_bodd            <= 1'b0;
            end

            if (is_write && wstart_o[sel_drive] && wr_ptr < 9'd511)
                wr_ptr <= wr_ptr + 9'd1;
        end
    end

endmodule
