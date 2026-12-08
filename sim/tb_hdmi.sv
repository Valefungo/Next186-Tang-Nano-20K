// Checks that src/hdmi_mistle/hdmi.sv sends a 2-clock video guard band right
// before each line and then exactly pixels 0..639 of it, for any upstream
// pipeline latency (LAT). Packet/TMDS submodules are stubbed (Icarus cannot
// elaborate them; only mode/video_data matter here).
// Run: iverilog -g2012 -Ptb.LAT=19 -o tb sim/tb_hdmi.sv src/hdmi_mistle/hdmi.sv sim/tb_hdmi_stubs.sv && vvp tb
`timescale 1ns/1ps
module tb;
  reg clk = 0; always #20 clk = ~clk;
  reg clk5 = 0; always #4 clk5 = ~clk5;
  reg clka = 0; always #50 clka = ~clka;
  reg reset = 1;
  reg [9:0] h = 0, v = 0;
  // VGA_SG-like raster, then an arbitrary pipeline delay (LAT) like de_sft
  parameter LAT = 23;
  wire de0 = h < 640 && v < 480;
  wire hs0 = h >= 656 && h < 752;
  wire vs0 = v >= 490 && v < 492;
  reg [LAT:0] de_s = 0, hs_s = 0, vs_s = 0;
  reg [23:0] rgb_s [0:LAT];
  integer i;
  always @(posedge clk) begin
    h <= h == 799 ? 0 : h + 1;
    if (h == 799) v <= v == 524 ? 0 : v + 1;
    de_s <= {de_s[LAT-1:0], de0}; hs_s <= {hs_s[LAT-1:0], hs0}; vs_s <= {vs_s[LAT-1:0], vs0};
    rgb_s[0] <= de0 ? {4'hA, v, h} : 24'h0;
    for (i = 1; i <= LAT; i = i + 1) rgb_s[i] <= rgb_s[i-1];
  end
  wire [2:0] tmds; wire tmdsc;
  logic [15:0] aud [1:0];
  assign aud[0] = 0; assign aud[1] = 0;
  hdmi dut(.clk_pixel_x5(clk5), .clk_pixel(clk), .clk_audio(clka), .reset(reset),
           .hsync_ext(hs_s[LAT]), .vsync_ext(vs_s[LAT]), .de_ext(de_s[LAT]), .rgb(rgb_s[LAT]),
           .audio_sample_word(aud), .tmds(tmds), .tmds_clock(tmdsc));
  // checker on the encoder's mode/video_data
  integer guard = 0, vid = 0, lines = 0, bad = 0, frames = 0;
  reg [2:0] pm = 0; reg [9:0] expect_col; reg [9:0] line_v;
  always @(posedge clk) if (!reset) begin
    pm <= dut.mode;
    if (dut.mode == 2) guard = guard + 1;
    if (dut.mode == 1) begin
      if (pm != 1) begin
        if (guard != 2) begin bad = bad + 1; if (bad < 5) $display("line %0d: guard %0d clocks", lines, guard); end
        expect_col = 0; line_v = dut.video_data[19:10];
      end
      if (dut.video_data[9:0] !== expect_col || dut.video_data[23:20] !== 4'hA || dut.video_data[19:10] !== line_v) begin
        bad = bad + 1; if (bad < 8) $display("line %0d: got col %0d (%h) expected %0d", lines, dut.video_data[9:0], dut.video_data, expect_col);
      end
      expect_col = expect_col + 1;
    end else begin
      if (pm == 1) begin
        if (expect_col != 640) begin bad = bad + 1; if (bad < 8) $display("line %0d: %0d pixels", lines, expect_col); end
        if (line_v != lines % 480) begin bad = bad + 1; if (bad < 8) $display("line %0d is raster line %0d", lines, line_v); end
        lines = lines + 1;
      end
      if (dut.mode != 2) guard = 0;
    end
  end
  initial begin
    repeat (20) @(posedge clk); reset = 0;
    // skip the first frame (locking), then check two frames
    wait (lines == 480); bad = 0; lines = 480;
    wait (lines == 1440);
    $display("checked %0d lines, %0d errors", lines - 480, bad);
    $display(bad == 0 ? "ALL TESTS PASSED" : "FAILED");
    $finish;
  end
endmodule
