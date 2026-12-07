// Next186-specific adaptation of the MiSTle-Dev family's shared HDMI
// encoder (originally "Implementation of HDMI Spec v1.4a" by Sameer Puri
// https://github.com/sameer/hdmi, forked across this project family —
// see A2600Nano/src/hdmi/hdmi.sv commit fbc50ec46b75e86e79df7e8846025a616446abd5
// for the version this was adapted from).
//
// Next186 previously used its own, unrelated src/hdmi/svo_*.v stack,
// which sends plain DVI (RGB + sync only, no InfoFrames at all — no
// AVI/audio/source-description packets, nothing on the HDMI data
// island). On real hardware this showed up as a monitor-side video
// defect (horizontal smear that gets steadily worse moving right across
// each line, clean again at the start of the next line) — consistent
// with a sink that has to guess the pixel format purely from sync
// timing instead of being told by an AVI InfoFrame, on an already
// slightly nonstandard total line count. Every other MiSTle-Dev core on
// this same physical board already sends real HDMI (with InfoFrames) via
// this exact file family and works fine on the same monitor, which is
// why this file exists instead of patching svo_hdmi_out.v.
//
// Unlike the Atari ST-derived cores (which switch between NTSC/PAL/mono
// via the `stmode`/`screen` ports this file originally had), Next186
// always outputs one fixed geometry: standard 640x480@60, CEA VIC=1
// (text mode included — its 400 lines sit at the top of the 480-line
// frame, see system.v's VGA_SG instantiation). The packet_picker/
// packet_assembler/tmds_channel/serializer submodules below are 100%
// unmodified from the proven shared library (see the "Vendored
// unmodified" note in each of those files).
//
// Unlike the stock module (which free-runs its own cx/cy from a single
// reset and never looks at them again), this version re-synchronizes cx
// and cy to hsync_ext/vsync_ext's real falling edges every line/frame.
// Those two signals — along with de_ext and rgb — are Next186_SoC.v's
// existing out_hsync/out_vsync/out_de/hdmi_r,g,b, which are already
// correctly aligned with each other (the 19-pixel de_sft/hsync_sft/
// vsync_sft delay there exists specifically to match system.v's
// FIFO->latch->DAC->output pipeline latency on the colour data). Deriving
// cx/cy from the real edges, instead of trusting a from-reset free-run to
// never drift relative to system.v's own VGA_SG counters, means this
// module is correct regardless of exactly when reset/FifoStart_pix
// release relative to each other — it just locks onto whatever is
// actually already being shown.
module hdmi
#(
    parameter bit IT_CONTENT = 1'b1,
    parameter int AUDIO_RATE = 44100,
    parameter int AUDIO_BIT_WIDTH = 16,
    parameter bit [8*8-1:0] VENDOR_NAME = {"Unknown", 8'd0},
    parameter bit [8*16-1:0] PRODUCT_DESCRIPTION = {"FPGA", 96'd0},
    parameter bit [7:0] SOURCE_DEVICE_INFORMATION = 8'h00
)
(
    input logic			      clk_pixel_x5,
    input logic			      clk_pixel,
    input logic			      clk_audio,
    input logic			      reset,
    input logic                      hsync_ext, vsync_ext, de_ext, // Next186_SoC.v's out_hsync/out_vsync/out_de (positive polarity, already pipeline-delay-aligned with rgb)
    input logic [23:0]		      rgb,
    input logic [AUDIO_BIT_WIDTH-1:0] audio_sample_word [1:0],

    output logic [2:0] tmds,
    output logic tmds_clock
);

localparam int NUM_CHANNELS = 3;
// VIC=1 (like VIC=2/17 used by the other cores) requires negative
// hsync/vsync polarity; VGA_SG's raw_hsync/raw_vsync (which out_hsync/
// out_vsync are just a delayed copy of) are positive-pulse, hence the
// inversion here.
wire hsync = ~hsync_ext;
wire vsync = ~vsync_ext;

// system.v's VGA_SG always produces standard 640x480@60 (800x525) for
// HDMI, in every video mode (see the comment at its instantiation).
// These constants must match its tc_* values: the resync points are the
// hcount/vcount values at which raw_hsync/raw_vsync fall (tc_hesync,
// tc_vesync).
localparam [10:0] frame_width  = 11'd800;
localparam [10:0] screen_width = 11'd640;
localparam [10:0] HSYNC_RESYNC_CX = 11'd752;
localparam [9:0]  frame_height  = 10'd525;
localparam [9:0]  screen_height = 10'd480;
localparam [9:0]  vsync_resync_cy = 10'd491;

wire [7:0] cea = 8'd1; // VIC=1, 640x480p60 — see header note on text mode

reg [10:0] cx;
reg [9:0] cy;
reg hsync_ext_d, vsync_ext_d;

localparam real VIDEO_RATE = 25175000;

always_ff @(posedge clk_pixel)
begin
    hsync_ext_d <= hsync_ext;
    vsync_ext_d <= vsync_ext;
    if (reset)
    begin
        cx <= 11'd0;
        cy <= 10'd0;
    end
    else
    begin
        if (hsync_ext_d && !hsync_ext)
            cx <= HSYNC_RESYNC_CX;
        else
            cx <= cx == frame_width-1'b1 ? 11'd0 : cx + 1'b1;

        if (vsync_ext_d && !vsync_ext)
            cy <= vsync_resync_cy;
        else if (cx == frame_width-1'b1)
            cy <= cy == frame_height-1'b1 ? 10'd0 : cy + 1'b1;
    end
end

logic video_data_period = 0;
always_ff @(posedge clk_pixel)
begin
    if (reset)
        video_data_period <= 0;
    else
        video_data_period <= de_ext;
end

logic [2:0] mode = 3'd1;
logic [23:0] video_data = 24'd0;
logic [5:0] control_data = 6'd0;
logic [11:0] data_island_data = 12'd0;

generate
    begin: true_hdmi_output
        logic video_guard = 1;
        logic video_preamble = 0;
        always_ff @(posedge clk_pixel)
        begin
            if (reset)
            begin
                video_guard <= 1;
                video_preamble <= 0;
            end
            else
            begin
                video_guard <= cx >= frame_width - 2 && cx < frame_width && (cy == frame_height - 1 || cy < screen_height - 1);
                video_preamble <= cx >= frame_width - 10 && cx < frame_width - 2 && (cy == frame_height - 1 || cy < screen_height - 1);
            end
        end

        int max_num_packets_alongside;
        logic [4:0] num_packets_alongside;
        always_comb
        begin
            max_num_packets_alongside = (frame_width - screen_width - 2 - 8 - 4 - 2 - 2 - 8 - 4) / 32;
            if (max_num_packets_alongside > 18)
                num_packets_alongside = 5'd18;
            else
                num_packets_alongside = 5'(max_num_packets_alongside);
        end

        logic data_island_period_instantaneous;
        assign data_island_period_instantaneous = num_packets_alongside > 0 && cx >= screen_width + 14 && cx < screen_width + 14 + num_packets_alongside * 32;
        logic packet_enable;
        assign packet_enable = data_island_period_instantaneous && 5'(cx + screen_width + 18) == 5'd0;

        logic data_island_guard = 0;
        logic data_island_preamble = 0;
        logic data_island_period = 0;
        always_ff @(posedge clk_pixel)
        begin
            if (reset)
            begin
                data_island_guard <= 0;
                data_island_preamble <= 0;
                data_island_period <= 0;
            end
            else
            begin
                data_island_guard <= num_packets_alongside > 0 && (
                    (cx >= screen_width + 12 && cx < screen_width + 14) ||
                    (cx >= screen_width + 14 + num_packets_alongside * 32 && cx < screen_width + 14 + num_packets_alongside * 32 + 2)
                );
                data_island_preamble <= num_packets_alongside > 0 && cx >= screen_width + 4 && cx < screen_width + 12;
                data_island_period <= data_island_period_instantaneous;
            end
        end

        logic [23:0] header;
        logic [55:0] sub [3:0];
        logic video_field_end;
        assign video_field_end = cx == screen_width - 1'b1 && cy == screen_height - 1'b1;
        logic [4:0] packet_pixel_counter;
        packet_picker #(
            .VIDEO_RATE(VIDEO_RATE),
            .IT_CONTENT(IT_CONTENT),
            .AUDIO_RATE(AUDIO_RATE),
            .AUDIO_BIT_WIDTH(AUDIO_BIT_WIDTH),
            .VENDOR_NAME(VENDOR_NAME),
            .PRODUCT_DESCRIPTION(PRODUCT_DESCRIPTION),
            .SOURCE_DEVICE_INFORMATION(SOURCE_DEVICE_INFORMATION)
        ) packet_picker (.clk_pixel(clk_pixel), .clk_audio(clk_audio), .reset(reset), .cea(cea), .stmode(2'b00), .video_field_end(video_field_end), .packet_enable(packet_enable), .packet_pixel_counter(packet_pixel_counter), .audio_sample_word(audio_sample_word), .header(header), .sub(sub));
        logic [8:0] packet_data;
        packet_assembler packet_assembler (.clk_pixel(clk_pixel), .reset(reset), .data_island_period(data_island_period), .header(header), .sub(sub), .packet_data(packet_data), .counter(packet_pixel_counter));

        always_ff @(posedge clk_pixel)
        begin
            if (reset)
            begin
                mode <= 3'd2;
                video_data <= 24'd0;
                control_data = 6'd0;
                data_island_data <= 12'd0;
            end
            else
            begin
                mode <= data_island_guard ? 3'd4 : data_island_period ? 3'd3 : video_guard ? 3'd2 : video_data_period ? 3'd1 : 3'd0;
                video_data <= (cx < screen_width && cy < screen_height) ? rgb : 24'h000000;
                control_data <= {{1'b0, data_island_preamble}, {1'b0, video_preamble || data_island_preamble}, {vsync, hsync}};
                data_island_data[11:4] <= packet_data[8:1];
                data_island_data[3] <= cx != 0;
                data_island_data[2] <= packet_data[0];
                data_island_data[1:0] <= {vsync, hsync};
            end
        end
    end
endgenerate

logic [9:0] tmds_internal [NUM_CHANNELS-1:0];
genvar i;
generate
    for (i = 0; i < NUM_CHANNELS; i++)
    begin: tmds_gen
        tmds_channel #(.CN(i)) tmds_channel (.clk_pixel(clk_pixel), .video_data(video_data[i*8+7:i*8]), .data_island_data(data_island_data[i*4+3:i*4]), .control_data(control_data[i*2+1:i*2]), .mode(mode), .tmds(tmds_internal[i]));
    end
endgenerate

serializer #(.NUM_CHANNELS(NUM_CHANNELS)) serializer(.clk_pixel(clk_pixel), .clk_pixel_x5(clk_pixel_x5), .reset(reset), .tmds_internal(tmds_internal), .tmds(tmds), .tmds_clock(tmds_clock));

endmodule
