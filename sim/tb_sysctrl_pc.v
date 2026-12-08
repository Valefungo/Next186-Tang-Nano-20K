// Testbench for src/companion/sysctrl_pc.v through the real mcu_spi.v.
//
// The SPI master replays FPGA-Companion's sysctrl.c sequences byte for
// byte: sys_status_is_valid() (target 0, cmd 0, dummy, 4 bytes) and
// sys_get_config() (target 0, cmd 8, dummy, then the XML until NUL, read
// twice). SPI mode 1 like the RP2040 companion: MOSI changes on the
// rising edge, both sides sample on the falling edge.
//
// Run:  iverilog -o tb sim/tb_sysctrl_pc.v src/companion/mcu_spi.v src/companion/sysctrl_pc.v && vvp tb
`timescale 1ns/1ps
module tb;
    reg clk = 0;  always #31 clk = ~clk;   // ~16 MHz core clock
    reg reset = 1;

    reg ss = 1, sck = 0, mosi = 0;
    wire miso;
    wire sys_strobe, hid_strobe, osd_strobe, sdc_strobe, start, act;
    wire [7:0] mcu_dout, sys_din;

    mcu_spi spi (
        .clk(clk), .reset(reset),
        .spi_io_ss(ss), .spi_io_clk(sck), .spi_io_din(mosi), .spi_io_dout(miso),
        .mcu_sys_strobe(sys_strobe), .mcu_hid_strobe(hid_strobe),
        .mcu_osd_strobe(osd_strobe), .mcu_sdc_strobe(sdc_strobe), .mcu_start(start),
        .mcu_sys_din(sys_din), .mcu_hid_din(8'h00), .mcu_osd_din(8'h00), .mcu_sdc_din(8'h00),
        .mcu_dout(mcu_dout), .spi_activity(act)
    );

    wire int_n; wire [1:0] leds; wire cfg_done, hold;
    sysctrl_pc #(.HOLD_TIMEOUT(27'd0)) sys (
        .clk(clk), .reset(reset),
        .data_in_strobe(sys_strobe), .data_in_start(start), .data_in(mcu_dout), .data_out(sys_din),
        .buttons(2'b00), .hid_irq_n(1'b1), .sdc_irq_n(1'b1), .int_out_n(int_n), .leds(leds), .cfg_read_done(cfg_done), .core_hold(hold)
    );

    task tx(input [7:0] b, output [7:0] r);
        integer i;
        begin
            for (i = 7; i >= 0; i = i - 1) begin
                #250 sck = 1; mosi = b[i];
                #250 sck = 0; r[i] = miso;
            end
            #800;   // inter-byte gap
        end
    endtask

    reg [7:0] r, b0, b1, id, cold, c;
    reg [8*1000-1:0] xml;
    integer len, i, errors = 0;

    task check(input cond, input [8*60-1:0] what);
        if (!cond) begin errors = errors + 1; $display("FAIL: %0s", what); end
        else $display("ok:   %0s", what);
    endtask

    // mcu_spi.v's SPI-clock-domain toggle has no reset; on the FPGA it
    // powers up as 0, in simulation it would stay X forever.
    initial spi.spi_data_in_ready = 1'b0;

    initial begin
        repeat (20) @(posedge clk); reset = 0; repeat (20) @(posedge clk);

        // A running companion notices the newly loaded core: the IRQ line is
        // low, sys_handle_interrupts() reads IRQ_CTRL (ack 0xff), then
        // sys_handle_event() reads IRQ_SRC and must see the coldboot bit.
        check(int_n == 0, "IRQ asserted after core load");
        #500 ss = 0;
        tx(8'h00, r); tx(8'h05, r); tx(8'hff, r); tx(8'h00, c);
        #500 ss = 1;
        check(c[0] == 1, "IRQ_CTRL reports sys irq pending");
        #2000 ss = 0;
        tx(8'h00, r); tx(8'h06, r); tx(8'h00, r); tx(8'h00, c);
        #500 ss = 1;
        check(c[0] == 1, "IRQ_SRC reports coldboot (companion resets itself)");
        repeat (10) @(posedge clk);
        check(int_n == 1, "IRQ released after ack");
        #2000 ss = 0;
        tx(8'h00, r); tx(8'h06, r); tx(8'h00, r); tx(8'h00, c);
        #500 ss = 1;
        check(c[0] == 0, "coldboot reported only once");

        // after its reset: sys_status_is_valid()
        #500 ss = 0;
        tx(8'h00, r); tx(8'h00, r); tx(8'h00, r);
        tx(8'h00, b0); tx(8'h00, b1); tx(8'h00, id); tx(8'h00, cold);
        #500 ss = 1;
        $display("status: %02x %02x id=%02x cold=%02x", b0, b1, id, cold);
        check(b0 == 8'h5c && b1 == 8'h42 && id == 8'h00, "status magic 5c 42, core id 0");

        // sys_get_config(), pass 1: length
        #2000 ss = 0;
        tx(8'h00, r); tx(8'h08, r); tx(8'h00, r);
        tx(8'h00, c);
        check(c == "<", "first config byte is '<'");
        len = 0;
        while (len < 8191 && c != 0) begin tx(8'h00, c); len = len + 1; end
        #500 ss = 1;
        $display("config length: %0d", len);
        check(len == sys.CFG_LEN - 1, "config length = CFG_LEN - 1");

        // pass 2: data
        #2000 ss = 0;
        tx(8'h00, r); tx(8'h08, r); tx(8'h00, r);
        for (i = 0; i < len; i = i + 1) begin tx(8'h00, c); xml[(999-i)*8 +: 8] = c; end
        #500 ss = 1;
        $display("config: %0s", xml);
        check(xml[(999-0)*8 +: 8] == "<" && xml[(999-len+1)*8 +: 8] == ">", "config text framed by < ... >");

        check(cfg_done == 1, "cfg_read_done set");

        // CPU held in reset until the companion's ready action: SETVAL 'R'=0
        check(hold == 1, "CPU held in reset before ready");
        #2000 ss = 0;
        tx(8'h00, r); tx(8'h04, r); tx("R", r); tx(8'h00, r);
        #500 ss = 1;
        repeat (10) @(posedge clk);
        check(hold == 0, "CPU released by SETVAL R=0");
        if (errors == 0) $display("ALL TESTS PASSED"); else $display("%0d TEST(S) FAILED", errors);
        $finish;
    end
endmodule
