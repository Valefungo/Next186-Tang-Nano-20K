// Thin adapter between Next186_SoC.v (plain Verilog-2001, can't declare
// or connect a SystemVerilog unpacked-array port) and hdmi.sv's
// `audio_sample_word` port, which needs exactly that. No real audio goes
// over HDMI here — Next186's audio already comes out over its own analog
// sigma-delta pins (sigma_l/sigma_r), unrelated to this fix — so this
// just ties both channels to silence, which still lets hdmi.sv emit
// correct (silent) audio sample/ACR packets as part of a fully valid
// HDMI stream.
module hdmi_next186_wrapper (
    input  clk_pixel_x5,
    input  clk_pixel,
    input  clk_audio,
    input  reset,
    input  vmode480,
    input  hsync_ext, vsync_ext, de_ext,
    input  [23:0] rgb,
    output [2:0] tmds,
    output tmds_clock
);

logic [15:0] audio_silence [1:0];
assign audio_silence[0] = 16'd0;
assign audio_silence[1] = 16'd0;

hdmi u_hdmi (
    .clk_pixel_x5(clk_pixel_x5),
    .clk_pixel(clk_pixel),
    .clk_audio(clk_audio),
    .reset(reset),
    .vmode480(vmode480),
    .hsync_ext(hsync_ext),
    .vsync_ext(vsync_ext),
    .de_ext(de_ext),
    .rgb(rgb),
    .audio_sample_word(audio_silence),
    .tmds(tmds),
    .tmds_clock(tmds_clock)
);

endmodule
