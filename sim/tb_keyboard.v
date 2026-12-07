// Testbench: USB keyboard path, companion packets -> hid_pc.v -> KB_8042.v.
//
// Replays FPGA-Companion's ps2helper.c packets for one key press and one
// release (target HID, cmd 1, HID usage (bit 7 = release), usage again,
// then the PS/2 set-2 bytes it computed itself) and prints every byte the
// CPU reads from port 60h, with set-2 -> set-1 translation enabled as a
// PC BIOS does.
//
// Run:  iverilog -o tb sim/tb_keyboard.v src/companion/hid_pc.v src/KB_8042.v && vvp tb
`timescale 1ns/1ps
module tb;
    reg clk = 0;  always #23 clk = ~clk;   // ~21.6 MHz
    reg reset = 1;

    reg        strobe = 0, start = 0;
    reg  [7:0] din = 0;
    wire [7:0] hid_dout;
    wire       kb_stb, ms_stb, hid_irq;
    wire [7:0] kb_data, ms_data;

    hid_pc hid (
        .clk(clk), .reset(reset),
        .data_in_strobe(strobe), .data_in_start(start), .data_in(din), .data_out(hid_dout),
        .inject_kb_stb(kb_stb), .inject_kb_data(kb_data),
        .inject_mouse_stb(ms_stb), .inject_mouse_data(ms_data), .irq(hid_irq)
    );

    reg        CS = 0, WR = 0, cmd = 0;
    reg  [7:0] cpu_dout = 0;
    wire [7:0] kb_port;
    wire       I_KB, I_MOUSE, CPU_RST;
    tri1 ps2c1, ps2c2, ps2d1, ps2d2;

    KB_Mouse_8042 kbc (
        .CS(CS), .WR(WR), .cmd(cmd), .din(cpu_dout), .dout(kb_port), .clk(clk),
        .I_KB(I_KB), .I_MOUSE(I_MOUSE), .CPU_RST(CPU_RST),
        .PS2_CLK1(ps2c1), .PS2_CLK2(ps2c2), .PS2_DATA1(ps2d1), .PS2_DATA2(ps2d2),
        .inject_kb_stb(kb_stb), .inject_kb_data(kb_data),
        .inject_mouse_stb(ms_stb), .inject_mouse_data(ms_data)
    );

    // one SPI byte as mcu_spi.v delivers it: a 1-clk strobe, ~1 us apart
    task spi_byte(input [7:0] b, input is_start);
        begin
            @(posedge clk) begin strobe <= 1; start <= is_start; din <= b; end
            @(posedge clk) begin strobe <= 0; start <= 0; end
            repeat (25) @(posedge clk);
        end
    endtask

    task packet(input [7:0] p0, input [7:0] p1, input [7:0] p2, input [7:0] p3, input integer n);
        begin
            spi_byte(8'h01, 1);          // HID cmd 1 (target byte is consumed by mcu_spi)
            spi_byte(p0, 0);
            if (n > 1) spi_byte(p1, 0);
            if (n > 2) spi_byte(p2, 0);
            if (n > 3) spi_byte(p3, 0);
        end
    endtask

    task io_write(input is_cmd, input [7:0] v);
        begin
            @(posedge clk) begin CS <= 1; WR <= 1; cmd <= is_cmd; cpu_dout <= v; end
            @(posedge clk) begin CS <= 0; WR <= 0; end
            repeat (5) @(posedge clk);
        end
    endtask


    // ---- INT 09h model: a program (DZ/DN) hooks INT 09h, reads port 60h,
    // then chains to the BIOS set-2 handler, which reads port 60h again.
    // IRQ1 is edge-triggered (8259), a new edge during the ISR stays pending.
    reg ikb_d = 0, irq_pending = 0, in_isr = 0, f0 = 0;
    integer chars = 0;
    reg [7:0] hook_b, bios_b;
    always @(posedge clk) begin
        ikb_d <= I_KB;
        if (I_KB && !ikb_d) irq_pending <= 1;
    end
    task port60(output [7:0] b);
        begin
            @(posedge clk) begin CS <= 1; WR <= 0; cmd <= 0; end
            @(negedge clk) b = kb_port;
            @(posedge clk) CS <= 0;
            repeat (30) @(posedge clk);
        end
    endtask
    task run_isrs;
        integer k;
        begin
            for (k = 0; k < 200000; k = k + 1) begin
                @(posedge clk);
                if (irq_pending) begin
                    irq_pending <= 0;
                    port60(hook_b);
                    port60(bios_b);
                    if (bios_b == 8'hf0) f0 = 1;
                    else begin
                        if (!f0 && bios_b == 8'h1c) begin chars = chars + 1; $display("  BIOS: 'a' typed (hook read %02x)", hook_b); end
                        f0 = 0;
                    end
                    repeat (200) @(posedge clk);   // rest of the ISR + EOI
                end
            end
        end
    endtask

    reg [7:0] st, v;
    integer   nread = 0;
    task drain;     // poll port 64h, read 60h while OBF
        integer k;
        begin
            for (k = 0; k < 4000; k = k + 1) begin
                @(posedge clk) begin CS <= 1; WR <= 0; cmd <= 1; end
                @(negedge clk) st = kb_port;
                @(posedge clk) CS <= 0;
                if (st[0]) begin
                    @(posedge clk) begin CS <= 1; WR <= 0; cmd <= 0; end
                    @(negedge clk) v = kb_port;
                    @(posedge clk) CS <= 0;
                    $display("  port 60h -> %02x", v);
                    nread = nread + 1;
                end
                repeat (20) @(posedge clk);
            end
        end
    endtask

    initial begin
        repeat (10) @(posedge clk); reset = 0; repeat (10) @(posedge clk);

        // BIOS: command byte with translation (bit 6) and kbd interrupt
        io_write(1, 8'h60);
        io_write(0, 8'h45);
        drain;

        $display("press A (HID 04): companion sends 04 04 1C");
        packet(8'h04, 8'h04, 8'h1c, 8'h00, 3);
        drain;
        $display("release A: companion sends 84 04 F0 1C");
        packet(8'h84, 8'h04, 8'hf0, 8'h1c, 4);
        drain;
        $display("bytes read: %0d (expected 2: 1E, 9E)", nread);

        // BIOS default: no translation (raw set 2), INT 09h hooked by DZ
        io_write(1, 8'h60);
        io_write(0, 8'h05);
        repeat (100) @(posedge clk);
        irq_pending = 0;
        fork
            run_isrs;
            begin
                packet(8'h04, 8'h04, 8'h1c, 8'h00, 3);
                repeat (2000) @(posedge clk);
                packet(8'h84, 8'h04, 8'hf0, 8'h1c, 4);
            end
        join
        $display("characters typed for one tap of A: %0d (expected 1)", chars);
        if (chars == 1) $display("ALL TESTS PASSED"); else $display("TEST FAILED");
        $finish;
    end
endmodule
