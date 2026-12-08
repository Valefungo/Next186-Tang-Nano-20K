// Testbench for src/misc/sdc_pc_bridge.v (drives 0 = A:, 1 = D:).
//
// The CPU side issues one-clock I/O strobes like system.v (CS = IORQ &&
// CPU_CE && port in 270h-277h) in the sequences the BIOS uses. The
// sd_card.v side is the same behavioural model as tb_sd_legacy_bridge.v:
// companion latency, rbusy, sector streamed over outen/outaddr/outbyte
// for reads, read back through outaddr/inbyte (one clock latency) for
// writes. Uses Gowin's primitive simulation library for the SP RAMs.
//
// Run:  iverilog -o tb sim/tb_sdc_pc_bridge.v src/misc/sdc_pc_bridge.v \
//         src/gowin_sp/gowin_sp_256x8.v <Gowin>/IDE/simlib/gw2a/prim_sim.v && vvp tb
`timescale 1ns/1ps
module tb;
    reg clk = 0;  always #23 clk = ~clk;
    reg reset = 1;

    // ---------------- CPU side ----------------
    reg        CS = 0, WR = 0, WORD = 0;
    reg [2:0]  addr = 0;
    reg [15:0] din = 0;
    wire [15:0] dout;
    wire       oe;

    task io_wr(input [2:0] a, input [15:0] v, input w);
        begin
            @(posedge clk) begin CS <= 1; WR <= 1; WORD <= w; addr <= a; din <= v; end
            @(posedge clk) CS <= 0;
            repeat (4) @(posedge clk);
        end
    endtask
    task io_rd(input [2:0] a, input w, output [15:0] v);
        begin
            @(posedge clk) begin CS <= 1; WR <= 0; WORD <= w; addr <= a; end
            @(negedge clk) v = dout;
            @(posedge clk) CS <= 0;
            repeat (4) @(posedge clk);
        end
    endtask

    // ---------------- sd_card.v model ----------------
    reg        rbusy = 0, rdone = 0, outen = 0;
    reg [8:0]  outaddr = 0;
    reg [7:0]  outbyte = 0;
    reg [2:0]  rsrc = 0;
    wire [1:0] rstart_o, wstart_o;
    wire [31:0] rsector_o;
    wire [7:0] inbyte_o;
    reg [31:0] size0 = 0, size1 = 0;
    reg        ins0 = 0, ins1 = 0;

    function [7:0] pattern(input [2:0] drv, input [31:0] sec, input [8:0] i);
        pattern = {drv, 5'd0} ^ sec[7:0] ^ i[7:0] ^ {i[8], 7'd0} ^ 8'h3c;
    endfunction

    reg [7:0] written [0:511];
    integer   requests = 0;

    initial begin : model
        reg [31:0] sec; reg is_w; reg [2:0] drv; integer i;
        forever begin
            @(posedge clk);
            if (rstart_o != 0 || wstart_o != 0) begin
                sec = rsector_o; is_w = (wstart_o != 0);
                drv = (rstart_o[1] || wstart_o[1]) ? 3'd1 : 3'd0;
                requests = requests + 1;
                repeat (300) @(posedge clk);
                rsrc <= drv; rbusy <= 1;
                repeat (20) @(posedge clk);
                for (i = 0; i < 512; i = i + 1) begin
                    if (!is_w) begin
                        outen <= 1; outaddr <= i; outbyte <= pattern(drv, sec, i);
                        @(posedge clk) outen <= 0;
                        repeat (2) @(posedge clk);
                    end else begin
                        outaddr <= i;
                        @(posedge clk); @(posedge clk);
                        written[i] = inbyte_o;
                    end
                end
                repeat (10) @(posedge clk);
                rdone <= 1; @(posedge clk); rdone <= 0; rbusy <= 0;
            end
        end
    end

    sdc_pc_bridge dut (
        .clk(clk), .reset(reset),
        .CS(CS), .WR(WR), .WORD(WORD), .addr(addr), .din(din), .dout(dout), .oe(oe),
        .rstart_o(rstart_o), .wstart_o(wstart_o), .rsector_o(rsector_o),
        .rbusy(rbusy), .rdone(rdone), .rsrc_i(rsrc),
        .outen_i(outen), .outaddr_i(outaddr), .outbyte_i(outbyte), .inbyte_o(inbyte_o),
        .size0_i(size0), .size1_i(size1), .ins0_i(ins0), .ins1_i(ins1), .irq()
    );

    // ---------------- BIOS-like sequences ----------------
    integer errors = 0;
    task check(input cond, input [8*64-1:0] what);
        if (!cond) begin errors = errors + 1; $display("FAIL: %0s", what); end
        else $display("ok:   %0s", what);
    endtask

    reg [15:0] v, st;
    reg [31:0] sz;
    integer i, bad;

    task select(input d); io_wr(3'd1, {15'd0, d}, 0); endtask
    task set_lba(input [31:0] l);
        begin io_wr(3'd2, l[7:0], 0); io_wr(3'd3, l[15:8], 0); io_wr(3'd4, l[23:16], 0); io_wr(3'd5, l[31:24], 0); end
    endtask
    task get_size(output [31:0] s);
        begin
            io_rd(3'd2, 0, v); s[7:0] = v[7:0];   io_rd(3'd3, 0, v); s[15:8] = v[7:0];
            io_rd(3'd4, 0, v); s[23:16] = v[7:0]; io_rd(3'd5, 0, v); s[31:24] = v[7:0];
        end
    endtask
    task wait_ready;
        integer n;
        begin
            n = 0; io_rd(3'd0, 0, st);
            while (st[0] && n < 20000) begin io_rd(3'd0, 0, st); n = n + 1; end
        end
    endtask

    initial begin
        repeat (10) @(posedge clk); reset = 0; repeat (10) @(posedge clk);

        // nothing mounted yet
        select(0); io_rd(3'd0, 0, st);
        check(st[4] == 0, "drive 0 not mounted before insert");
        io_wr(3'd0, 16'h01, 0); io_rd(3'd0, 0, st);
        check(st[2] == 1 && st[0] == 0 && requests == 0, "read on empty drive: error, no sd_card request");

        // companion mounts A: (1.44MB) and D: (64MB)
        size0 = 32'd2880; size1 = 32'd131072;
        select(0); io_rd(3'd0, 0, st); get_size(sz);
        check(st[4] == 1 && sz == 32'd2880, "drive 0 mounted, 2880 sectors");
        select(1); io_rd(3'd0, 0, st); get_size(sz);
        check(st[4] == 1 && sz == 32'd131072, "drive 1 mounted, 131072 sectors");

        // read A: sector 17 with REP INSW
        select(0); set_lba(32'd17); io_wr(3'd0, 16'h01, 0); wait_ready;
        check(st[2] == 0 && st[1] == 1, "read A: done, drq set");
        bad = 0;
        for (i = 0; i < 256; i = i + 1) begin
            io_rd(3'd7, 1, v);
            if (v != {pattern(0, 17, 2*i+1), pattern(0, 17, 2*i)}) bad = bad + 1;
        end
        check(bad == 0, "A: sector 17 data (16-bit)");

        // read D: sector 4000 byte by byte
        select(1); set_lba(32'd4000); io_wr(3'd0, 16'h01, 0); wait_ready;
        bad = 0;
        for (i = 0; i < 512; i = i + 1) begin
            io_rd(3'd7, 0, v);
            if (v[7:0] != pattern(1, 4000, i)) bad = bad + 1;
        end
        check(bad == 0, "D: sector 4000 data (8-bit)");

        // write D: sector 5 with REP OUTSW
        select(1); io_wr(3'd0, 16'h03, 0);
        for (i = 0; i < 256; i = i + 1)
            io_wr(3'd7, {pattern(5, 5, 2*i+1), pattern(5, 5, 2*i)}, 1);
        set_lba(32'd5); io_wr(3'd0, 16'h02, 0); wait_ready;
        check(st[2] == 0, "write D: done");
        bad = 0;
        for (i = 0; i < 512; i = i + 1) if (written[i] !== pattern(5, 5, i)) bad = bad + 1;
        check(bad == 0, "D: sector 5 written correctly");

        check(requests == 3, "exactly three sd_card requests");

        // media change: companion inserts a new image on A:
        select(0); io_rd(3'd0, 0, st);
        check(st[5] == 0, "A: no media change yet");
        @(posedge clk) ins0 <= 1; @(posedge clk) ins0 <= 0;
        io_rd(3'd0, 0, st);
        check(st[5] == 1, "A: media changed after insert");
        select(1); io_rd(3'd0, 0, st);
        check(st[5] == 0, "D: not flagged by an A: insert");
        select(0); io_wr(3'd0, 16'h04, 0); io_rd(3'd0, 0, st);
        check(st[5] == 0, "A: 04h clears the flag");
        @(posedge clk) ins1 <= 1; @(posedge clk) ins1 <= 0;
        io_rd(3'd0, 0, st);
        check(st[5] == 0, "A: not flagged by a D: insert");
        select(1); io_rd(3'd0, 0, st);
        check(st[5] == 1, "D: media changed after insert");
        if (errors == 0) $display("ALL TESTS PASSED"); else $display("%0d TEST(S) FAILED", errors);
        $finish;
    end
endmodule
