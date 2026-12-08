module packet_picker #(parameter real VIDEO_RATE = 0, parameter bit IT_CONTENT = 0, parameter int AUDIO_BIT_WIDTH = 16,
  parameter int AUDIO_RATE = 0, parameter bit [63:0] VENDOR_NAME = 0, parameter bit [127:0] PRODUCT_DESCRIPTION = 0,
  parameter bit [7:0] SOURCE_DEVICE_INFORMATION = 0)
 (input logic clk_pixel, clk_audio, reset, input logic [1:0] stmode, input logic [7:0] cea, input logic video_field_end,
  packet_enable, input logic [4:0] packet_pixel_counter, input logic [AUDIO_BIT_WIDTH-1:0] audio_sample_word [1:0],
  output logic [23:0] header, output logic [55:0] sub [3:0]);
  assign header = 0; assign sub[0] = 0; assign sub[1] = 0; assign sub[2] = 0; assign sub[3] = 0;
endmodule
module packet_assembler(input logic clk_pixel, reset, data_island_period, input logic [23:0] header,
  input logic [55:0] sub [3:0], output logic [8:0] packet_data, output logic [4:0] counter);
  assign packet_data = 0; assign counter = 0;
endmodule
module tmds_channel #(parameter int CN = 0)(input logic clk_pixel, input logic [7:0] video_data, input logic [3:0] data_island_data,
  input logic [1:0] control_data, input logic [2:0] mode, output logic [9:0] tmds);
  assign tmds = 0;
endmodule
module serializer #(parameter int NUM_CHANNELS = 3, parameter int VIDEO_RATE = 0)(input logic clk_pixel, clk_pixel_x5, reset,
  input logic [9:0] tmds_internal [NUM_CHANNELS-1:0], output logic [2:0] tmds, output logic tmds_clock);
  assign tmds = 0; assign tmds_clock = 0;
endmodule
