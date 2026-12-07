// Testbench for src/misc/sd_legacy_bridge.v.
//
// The SPI master below is a cycle-accurate copy of system.v's port-0x3da
// shifter (sd_dout/sd_dct/sd_run/SD_CK/SDI), and the command sequences
// follow the Next186 BIOS SD routines (sdinit/sdread/sdwrite in
// BIOS_Next186.asm). The sd_card.v side is a behavioural model: it waits
// a while (companion latency) after rstart/wstart, raises rbusy, then
// either streams a sector over outen/outaddr/outbyte or reads one back
// through outaddr/inbyte with one clock of latency, like sd_rw.v.
//
// Run:  iverilog -o tb sim/tb_sd_legacy_bridge.v src/misc/sd_legacy_bridge.v && vvp tb
`timescale 1ns/1ps
module tb;
    reg clk = 0;
    always #31 clk = ~clk;
    reg reset = 1;

    // ---------------- system.v SPI master ----------------
    reg [7:0] sd_dout = 8'hff, SDI = 8'h00;
    reg [4:0] sd_dct = 0;
    reg       sd_run = 0, SD_CK = 0, SD_n_CS = 1;
    wire      SD_DI = sd_dout[7];
    wire      SD_DO;
    reg       start = 0;
    reg [7:0] start_byte = 8'hff;

    always @(posedge clk) begin
        if (start) begin
            sd_dout <= start_byte; sd_dct <= 15; sd_run <= 1;
        end else if (sd_run) begin
            SD_CK <= sd_dct[0];
            if (~sd_dct[0]) begin
                sd_dout <= {sd_dout[6:0], 1'b0};
                SDI     <= {SDI[6:0], SD_DO};
            end
            if (sd_dct == 0) sd_run <= 0; else sd_dct <= sd_dct - 1;
        end
    end

    // ---------------- sd_card.v model ----------------
    reg        rbusy = 0, rdone = 0, outen = 0;
    reg [8:0]  outaddr = 0;
    reg [7:0]  outbyte = 0;
    reg [2:0]  rsrc = 0;
    wire       rstart_o, wstart_o;
    wire [31:0] rsector_o;
    wire [7:0] inbyte_o;

    function [7:0] pattern(input [31:0] sec, input [8:0] i);
        pattern = sec[7:0] ^ i[7:0] ^ {i[8], 7'd0} ^ 8'h5a;
    endfunction

    reg [7:0] wdisk [0:16*512-1];
    integer   n_reads = 0, n_writes = 0;

    initial begin : model
        reg [31:0] sec; reg is_w; integer i;
        forever begin
            @(posedge clk);
            if (rstart_o || wstart_o) begin
                sec = rsector_o; is_w = wstart_o;
                repeat (300) @(posedge clk);          // companion translating the sector
                rsrc <= 3'd2; rbusy <= 1;
                repeat (20) @(posedge clk);
                if (!is_w) begin
                    n_reads = n_reads + 1;
                    for (i = 0; i < 512; i = i + 1) begin
                        outen <= 1; outaddr <= i; outbyte <= pattern(sec, i);
                        @(posedge clk); outen <= 0;
                        repeat (2) @(posedge clk);
                    end
                end else begin
                    n_writes = n_writes + 1;
                    for (i = 0; i < 512; i = i + 1) begin
                        outaddr <= i;
                        @(posedge clk); @(posedge clk);
                        wdisk[sec*512 + i] = inbyte_o;
                    end
                end
                repeat (10) @(posedge clk);
                rdone <= 1; @(posedge clk); rdone <= 0; rbusy <= 0;
            end
        end
    end

    sd_legacy_bridge dut (
        .clk(clk), .reset(reset),
        .sd_n_cs(SD_n_CS), .sd_clk(SD_CK), .sd_mosi(SD_DI), .sd_miso(SD_DO),
        .rstart_o(rstart_o), .wstart_o(wstart_o), .rsector_o(rsector_o),
        .rbusy(rbusy), .rdone(rdone),
        .rsrc_i(rsrc), .my_drive_index(3'd2),
        .outen_i(outen), .outaddr_i(outaddr), .outbyte_i(outbyte), .inbyte_o(inbyte_o)
    );

    // ---------------- BIOS-like routines ----------------
    integer errors = 0;
    task check(input cond, input [8*64-1:0] what);
        if (!cond) begin errors = errors + 1; $display("FAIL: %0s", what); end
        else $display("ok:   %0s", what);
    endtask

    task xfer(input [7:0] b, output [7:0] r);
        begin
            @(negedge clk) begin start_byte = b; start = 1; end
            @(negedge clk) start = 0;
            wait (!sd_run);
            repeat (12) @(posedge clk);        // OUT/IN/loop overhead
            r = SDI;
        end
    endtask

    reg [7:0] r;
    task sdrb; xfer(8'hff, r); endtask

    task cs(input on);
        begin @(negedge clk) SD_n_CS = ~on; repeat (4) @(posedge clk); end
    endtask

    task sdresp;   // wait for a non-0xFF byte, like the BIOS
        integer n;
        begin
            n = 0; sdrb;
            while (r == 8'hff && n < 65536) begin sdrb; n = n + 1; end
        end
    endtask

    task sdcmd(input [47:0] c);
        integer k;
        begin
            for (k = 5; k >= 0; k = k - 1) xfer(c[k*8 +: 8], r);
            sdresp;
        end
    endtask

    task sdcmd8T(input [47:0] c); begin sdrb; sdcmd(c); end endtask

    task read_block(input [31:0] sec, output integer bad);
        integer i;
        begin
            bad = 0;
            sdresp;
            if (r != 8'hfe) bad = 1000;
            for (i = 0; i < 512; i = i + 1) begin
                sdrb; if (r != pattern(sec, i)) bad = bad + 1;
            end
            sdrb; sdrb;
        end
    endtask

    task write_block(input [7:0] token, input [31:0] sec, output [7:0] resp);
        integer i;
        begin
            xfer(token, r);
            for (i = 0; i < 512; i = i + 1) xfer(pattern(sec + 100, i), r);
            sdrb; sdrb;
            sdrb; resp = r;
            sdrb; while (r[0] == 0) sdrb;      // sdwwait
        end
    endtask

    function integer cmp_written(input [31:0] sec);
        integer i;
        begin
            cmp_written = 0;
            for (i = 0; i < 512; i = i + 1)
                if (wdisk[sec*512 + i] !== pattern(sec + 100, i)) cmp_written = cmp_written + 1;
        end
    endfunction

    integer bad; reg [7:0] t[0:17]; integer k; reg [7:0] resp;
    initial begin
        repeat (10) @(posedge clk); reset = 0;
        repeat (10) @(posedge clk);

        // ---- sdinit ----
        for (k = 0; k < 10; k = k + 1) sdrb;
        cs(1);
        sdcmd(48'h40_00000000_95);      check(r == 8'h01, "CMD0 R1 == 01");
        sdcmd8T(48'h48_000001aa_87);    check(r == 8'h01, "CMD8 R1 == 01");
        for (k = 0; k < 4; k = k + 1) begin sdrb; t[k] = r; end
        check(t[3] == 8'haa, "CMD8 R7 check pattern == AA");
        k = 0;
        repeat (1) begin
            sdcmd8T(48'h77_00000000_ff); sdrb;
            sdcmd(48'h69_40000000_ff);
        end
        check(r == 8'h00, "ACMD41 R1 == 00 (init done)");
        sdcmd8T(48'h7a_00000000_ff);
        for (k = 0; k < 4; k = k + 1) begin sdrb; t[k] = r; end
        check(t[0][6] == 1'b1, "CMD58 OCR CCS bit set");
        sdcmd8T(48'h49_00000000_ff);    check(r == 8'h00, "CMD9 R1 == 00");
        sdresp;                         check(r == 8'hfe, "CMD9 data token FE");
        for (k = 0; k < 18; k = k + 1) begin sdrb; t[k] = r; end
        check({t[8], t[9]} == 16'h00f9, "CSD C_SIZE == 249 (125MB)");
        cs(0); sdrb;

        // ---- CMD17 ----
        cs(1);
        sdcmd(48'h51_00000005_ff);      check(r == 8'h00, "CMD17 R1 == 00");
        read_block(5, bad);             check(bad == 0, "CMD17 sector 5 data");
        cs(0); sdrb;

        // ---- CMD18 x2 + CMD12 ----
        cs(1);
        sdcmd(48'h52_00000007_ff);      check(r == 8'h00, "CMD18 R1 == 00");
        read_block(7, bad);             check(bad == 0, "CMD18 block 1 = sector 7");
        read_block(8, bad);             check(bad == 0, "CMD18 block 2 = sector 8");
        sdcmd(48'h4c_00000000_ff);      check(r == 8'h00, "CMD12 R1 == 00");
        cs(0); sdrb;

        // ---- CMD24 ----
        cs(1);
        sdcmd(48'h58_00000009_ff);      check(r == 8'h00, "CMD24 R1 == 00");
        write_block(8'hfe, 9, resp);    check((resp & 8'h0e) == 8'h04, "CMD24 data accepted");
        cs(0); sdrb;
        check(cmp_written(9) == 0, "CMD24 sector 9 written correctly");

        // ---- CMD25 x2 ----
        cs(1);
        sdcmd(48'h59_0000000b_ff);      check(r == 8'h00, "CMD25 R1 == 00");
        write_block(8'hfc, 11, resp);   check((resp & 8'h0e) == 8'h04, "CMD25 block 1 accepted");
        write_block(8'hfc, 12, resp);   check((resp & 8'h0e) == 8'h04, "CMD25 block 2 accepted");
        xfer(8'hfd, r); sdrb; sdrb; while (r[0] == 0) sdrb;
        cs(0); sdrb;
        check(cmp_written(11) == 0, "CMD25 sector 11 written correctly");
        check(cmp_written(12) == 0, "CMD25 sector 12 written correctly");

        // ---- clean state after all that ----
        cs(1);
        sdcmd(48'h51_00000003_ff);      check(r == 8'h00, "CMD17 again R1 == 00");
        read_block(3, bad);             check(bad == 0, "CMD17 sector 3 data");
        cs(0); sdrb;

        $display("reads=%0d writes=%0d", n_reads, n_writes);
        if (errors == 0) $display("ALL TESTS PASSED");
        else             $display("%0d TEST(S) FAILED", errors);
        $finish;
    end

    initial begin #2_000_000_000; $display("TIMEOUT"); $finish; end
endmodule
