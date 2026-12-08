// Two-clock OSD check: tile 0 set via companion commands, overlay visible only
// while enabled. Run: iverilog -o tb sim/tb_osd.v src/companion/osd_u8g2.v && vvp tb
`timescale 1ns/1ps
module tb;
  reg clk = 0; always #23 clk = ~clk;      // 21.6 MHz SPI side
  reg clkp = 0; always #20 clkp = ~clkp;   // 25.2 MHz pixel side
  reg reset = 1;
  reg stb = 0, start = 0; reg [7:0] din = 0;
  reg [9:0] h = 0, v = 0;
  always @(posedge clkp) begin h <= h == 799 ? 0 : h + 1; if (h == 799) v <= v == 524 ? 0 : v + 1; end
  wire hs = !(h >= 656 && h < 752), vs = !(v >= 490 && v < 492);
  wire de = h < 640 && v < 480;
  wire [5:0] r, g, b;
  osd_u8g2 dut(.clk(clk), .reset(reset), .data_in_strobe(stb), .data_in_start(start), .data_in(din),
    .clk_pix(clkp), .hs(hs), .vs(vs), .r_in(6'd20), .g_in(6'd20), .b_in(6'd20), .r_out(r), .g_out(g), .b_out(b));
  task sb(input s, input [7:0] d); begin @(posedge clk) begin stb <= 1; start <= s; din <= d; end @(posedge clk) stb <= 0; repeat (3) @(posedge clk); end endtask
  integer white, changed, minx, maxx, miny, maxy, frame;
  always @(posedge clkp) if (v == 0 && h == 0) begin
    if (frame > 0) $display("frame %0d: white=%0d changed=%0d box x %0d..%0d y %0d..%0d", frame, white, changed, minx, maxx, miny, maxy);
    white = 0; changed = 0; minx = 9999; maxx = -1; miny = 9999; maxy = -1; frame = frame + 1;
  end else if (de) begin
    if (r == 63 && g == 63 && b == 63) begin white = white + 1;
      if (h < minx) minx = h; if (h > maxx) maxx = h; if (v < miny) miny = v; if (v > maxy) maxy = v; end
    if (r != 20 || g != 20 || b != 20) changed = changed + 1;
  end
  integer i;
  initial begin
    frame = 0; white = 0; changed = 0;
    repeat (10) @(posedge clk); reset = 0;
    // tile 0 (top-left 8x8) all set
    sb(1, 8'd2); sb(0, 8'd0); for (i = 0; i < 8; i = i + 1) sb(0, 8'hff);
    // frames with OSD hidden, then shown, then hidden
    repeat (2) @(posedge clkp) ; wait (frame == 3);
    sb(1, 8'd1); sb(0, 8'd1);
    wait (frame == 6);
    sb(1, 8'd1); sb(0, 8'd0);
    wait (frame == 8);
    $finish;
  end
endmodule
