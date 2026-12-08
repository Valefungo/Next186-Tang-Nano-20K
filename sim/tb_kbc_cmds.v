// 8042 controller command replies (KB_8042.v): AAh, ABh, A9h, C0h, D0h,
// E0h answer through the output buffer; D1h swallows the next 60h byte,
// D2h/D3h echo it back as keyboard/mouse data; 20h still works.
// Run: iverilog -o tb sim/tb_kbc_cmds.v src/KB_8042.v && vvp tb
`timescale 1ns/1ps
module tb;
    reg clk = 0; always #23 clk = ~clk;
    reg CS = 0, WR = 0, cmd = 0; reg [7:0] din = 0;
    wire [7:0] dout; wire I_KB, I_MOUSE, CPU_RST;
    tri1 c1, c2, d1, d2;
    KB_Mouse_8042 dut(.CS(CS), .WR(WR), .cmd(cmd), .din(din), .dout(dout), .clk(clk),
        .I_KB(I_KB), .I_MOUSE(I_MOUSE), .CPU_RST(CPU_RST),
        .PS2_CLK1(c1), .PS2_CLK2(c2), .PS2_DATA1(d1), .PS2_DATA2(d2),
        .inject_kb_stb(1'b0), .inject_kb_data(8'h00), .inject_mouse_stb(1'b0), .inject_mouse_data(8'h00));
    task out(input c, input [7:0] v); begin @(posedge clk) begin CS <= 1; WR <= 1; cmd <= c; din <= v; end @(posedge clk) CS <= 0; repeat (5) @(posedge clk); end endtask
    task inp(input c, output [7:0] v); begin @(posedge clk) begin CS <= 1; WR <= 0; cmd <= c; end @(negedge clk) v = dout; @(posedge clk) CS <= 0; repeat (5) @(posedge clk); end endtask
    integer errors = 0;
    task check(input cond, input [8*48-1:0] what); begin if (!cond) begin errors = errors + 1; $display("FAIL: %0s", what); end else $display("ok:   %0s", what); end endtask
    reg [7:0] st, v; integer n;
    // poll 64h bit 0 like the hung loop, give up after 2000 polls
    task reply(output [7:0] r, output ok); begin n = 0; inp(1, st); while (!st[0] && n < 2000) begin inp(1, st); n = n + 1; end ok = st[0]; inp(0, r); end endtask
    reg ok;
    initial begin
        repeat (20) @(posedge clk);
        // drain whatever the PS/2 interfaces present after power-up
        repeat (4) begin repeat (200) @(posedge clk); inp(0, v); end
        repeat (200) @(posedge clk); inp(1, st);
        check(!st[0], "output buffer empty before the tests");
        out(1, 8'haa); reply(v, ok); check(ok && v == 8'h55, "AAh self test -> 55h"); $display("      AA -> %h", v);
        out(1, 8'hab); reply(v, ok); check(ok && v == 8'h00, "ABh kb interface test -> 00h");
        out(1, 8'ha9); reply(v, ok); check(ok && v == 8'h00, "A9h aux interface test -> 00h");
        out(1, 8'hc0); reply(v, ok); check(ok, "C0h input port answered");
        out(1, 8'hd0); reply(v, ok); check(ok && v[0] && v[1], "D0h output port: no reset, A20 on");
        out(1, 8'he0); reply(v, ok); check(ok && v == 8'h00, "E0h test inputs -> 00h");
        out(1, 8'had); out(1, 8'hab); reply(v, ok); check(ok && v == 8'h00, "reply even with keyboard disabled (ADh)");
        out(1, 8'hae);
        out(1, 8'hd1); out(0, 8'hdf); repeat (50) @(posedge clk); inp(1, st); check(!st[0], "D1h + byte: nothing comes back");
        out(1, 8'hd2); out(0, 8'h5a); reply(v, ok); check(ok && v == 8'h5a && !st[5], "D2h echoes as keyboard data");
        out(1, 8'hd3); out(0, 8'ha5); reply(v, ok); check(ok && v == 8'ha5 && st[5], "D3h echoes as mouse data");
        out(1, 8'h20); inp(1, st); inp(0, v); check(st[0], "20h read command byte still answered");
        out(0, 8'hed); reply(v, ok); check(ok && v == 8'hfa, "keyboard command EDh still ACKed (FAh)");
        // the Windows 3.0 hang: aux port disabled, then AD, D4 F4, AE, wait
        out(1, 8'ha7); out(1, 8'had); out(1, 8'hd4); out(0, 8'hf4); out(1, 8'hae);
        reply(v, ok); check(ok && v == 8'hfa && st[5], "mouse F4h ACKed although aux was disabled (A7h)");
        out(1, 8'had); out(0, 8'hf4); out(1, 8'hae);
        reply(v, ok); check(ok && v == 8'hfa && !st[5], "keyboard F4h ACKed after AD/AE");
        out(0, 8'hee); reply(v, ok); check(ok && v == 8'hee, "keyboard EEh echo -> EEh");
        out(0, 8'hf0); reply(v, ok); check(ok && v == 8'hfa, "keyboard F0h -> FAh");
        out(0, 8'h00); reply(v, ok); check(ok && v == 8'hfa, "F0h 00h -> FAh ...");
        reply(v, ok); check(ok && v == 8'h02, "... then scan code set 2");
        out(1, 8'hd4); out(0, 8'he9);
        reply(v, ok); check(ok && v == 8'hfa, "mouse E9h -> FAh ...");
        reply(v, ok); check(ok && v == 8'h20, "... status byte 1");
        reply(v, ok); check(ok && v == 8'h02, "... status byte 2");
        reply(v, ok); check(ok && v == 8'h64, "... status byte 3");
        if (errors == 0) $display("ALL TESTS PASSED"); else $display("%0d FAILED", errors);
        $finish;
    end
endmodule
