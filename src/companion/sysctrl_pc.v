/*
 * sysctrl_pc.v – system-control target for Next186 + FPGA Companion
 *
 *   CMD 0  SPI_SYS_STATUS  – validity magic + core id + coldboot flag
 *   CMD 1  SPI_SYS_LEDS    – accept LED value (ignored for now)
 *   CMD 3  SPI_SYS_BUTTONS – return onboard button state
 *   CMD 5  SPI_SYS_IRQ_CTRL
 *   CMD 6  SPI_SYS_IRQ_SRC
 *   CMD 8  SPI_SYS_READ_CFG – stream this core's built-in XML config
 *
 * Everything else is acknowledged with 0x00 so the MCU does not hang.
 */

module sysctrl_pc (
  input            clk,
  input            reset,

  input            data_in_strobe,
  input            data_in_start,
  input      [7:0] data_in,
  output reg [7:0] data_out,

  // physical buttons (active-high on Tang Nano 20K)
  input      [1:0] buttons,

  // IRQ lines from other targets
  input            hid_irq_n,
  input            sdc_irq_n,

  // interrupt line to Companion (active low)
  output           int_out_n,

  // optional LED mirror
  output reg [1:0] leds,

  // bring-up diagnostic: the companion read the XML config up to its NUL
  output reg       cfg_read_done,

  // CPU reset hold, released by the companion's "ready" action (SETVAL
  // 'R'=0) or after HOLD_TIMEOUT clocks if no companion answers, like
  // NanoMig's sysctrl main_reset.
  output reg       core_hold
);

  parameter HOLD_TIMEOUT = 27'd64_800_000;   // ~3 s at 21.6 MHz
  reg [26:0] hold_timeout;
  reg [7:0]  setval_id;

  // Core id 0 = generic core, like the other MiSTle cores (the companion
  // warns "Is this an old legacy core?" for anything else).
  localparam [7:0] CORE_ID = 8'h00;

  // ------------------------------------------------------------------
  // Built-in XML config, served over SPI_SYS_READ_CFG (CMD 8) so the
  // Companion learns about Next186's three sd_card.v drives (indices
  // match sd_legacy_bridge.v/sdc_pc_bridge.v: 0=Floppy A:, 1=Flash D:,
  // 2=boot C:) without needing a shared /config.xml file on the SD
  // card, which would also be picked up by whichever other MiSTle-Dev
  // core is flashed next and could clobber its own menu/defaults.
  //
  // sys_get_config() (FPGA-Companion/src/sysctrl.c) reads this byte by
  // byte starting right after the command+one throwaway byte, and
  // stops at the first 0x00 — hence the explicit NUL terminator below.
  // ------------------------------------------------------------------
  // The fileselector `default` attributes do NOT mount anything: the
  // companion only auto-mounts what an ini file lists (`driveN=/sd/...`,
  // see FPGA-Companion inifile.c / sdc_mount_defaults()), loaded by the
  // `init` action exactly as NanoMig's amiga.xml does with amiga.ini.
  // `ready` (run by the companion after mounting the images) releases the
  // CPU from reset, exactly like NanoMig's amiga.xml.
  // Floppy A: can be swapped at any time (the BIOS reports the change to
  // DOS through INT 13h AH=16h, see sdc_pc_bridge.v status bit 5); C: and
  // D: are fixed disks, so choosing a new image for them resets the PC.
  // `save` writes the mounted images back to next186.ini.
  localparam CFG_LEN = 752; // 751 XML chars + 1 NUL terminator
  localparam [0:CFG_LEN*8-1] CFG_XML = {
    "<config name=\"Next186\"><actions>",
    "<action name=\"init\"><load file=\"next186.ini\"/></action>",
    "<action name=\"ready\"><set id=\"R\" value=\"0\"/></action>",
    "<action name=\"save\"><save file=\"next186.ini\"/></action>",
    "<action name=\"reset\"><set id=\"R\" value=\"1\"/><delay ms=\"10\"/><set id=\"R\" value=\"0\"/></action>",
    "<action name=\"reset_hide\"><link action=\"reset\"/><hide/></action>",
    "</actions><menu label=\"Next186\">",
    "<fileselector label=\"Floppy A:\" ext=\"img\" index=\"0\" default=\"floppy_a.img\"/>",
    "<fileselector label=\"Disk D:\" ext=\"img\" index=\"1\" default=\"flash_d.img\" action=\"reset_hide\"/>",
    "<fileselector label=\"Boot C:\" ext=\"img\" index=\"2\" default=\"FDOS-128M.img\" action=\"reset_hide\"/>",
    "<button label=\"Save settings\" action=\"save\"/>",
    "<button label=\"Reset\" action=\"reset_hide\"/>",
    "</menu></config>",
    8'h00
  };

  function [7:0] cfg_byte(input [10:0] idx);
    cfg_byte = (idx < CFG_LEN) ? CFG_XML[idx*8 +: 8] : 8'h00;
  endfunction

  reg [10:0] state; // widened from the original 4 bits: CFG_LEN needs >511
  reg [7:0] command;
  reg       coldboot;
  reg       sys_int;
  reg [1:0] buttons_d, buttons_d2;
  reg       btn_irq_en;

  // any pending system interrupt pulls IRQ low
  assign int_out_n = sys_int ? 1'b0 : 1'b1;

  always @(posedge clk) begin
    if (reset) begin
      state       <= 11'd0;
      data_out    <= 8'h00;
      coldboot    <= 1'b1;
      sys_int     <= 1'b1;          // request attention after reset
      leds        <= 2'b00;
      btn_irq_en  <= 1'b1;
      cfg_read_done <= 1'b0;
      core_hold    <= 1'b1;
      hold_timeout <= HOLD_TIMEOUT;
    end else begin
      // button edge detection → raise interrupt
      buttons_d  <= buttons;
      buttons_d2 <= buttons_d;
      if (btn_irq_en && (buttons_d2 != buttons_d)) begin
        sys_int    <= 1'b1;
        btn_irq_en <= 1'b0;
      end

      // release the CPU anyway if no companion ever answers
      if (hold_timeout != 27'd0) begin
        hold_timeout <= hold_timeout - 27'd1;
        if (hold_timeout == 27'd1) core_hold <= 1'b0;
      end

      if (data_in_strobe) begin
        if (data_in_start) begin
          state   <= 11'd0;
          command <= data_in;
        end else begin
          state <= state + 11'd1;

          // ----------------------------------------------------------
          // CMD 0 – STATUS: 0x5c 0x42 validity signature, core id,
          // coldboot. Reading it does NOT clear the coldboot flag: the
          // companion learns about a newly loaded core through
          // IRQ_CTRL/IRQ_SRC below and resets itself (NanoMig's
          // sysctrl.v behaves the same way). It does prove a companion
          // is talking to us, so from now on the CPU waits for its
          // "ready" action instead of the no-companion timeout.
          // ----------------------------------------------------------
          if (command == 8'd0) begin
            if (state == 11'd0) data_out <= 8'h5c;
            if (state == 11'd1) data_out <= 8'h42;
            if (state == 11'd2) data_out <= CORE_ID;
            if (state == 11'd3) begin
              data_out     <= {7'd0, coldboot};
              hold_timeout <= 27'd0;
            end
            if (state >= 11'd4) data_out <= 8'h00;
          end

          // ----------------------------------------------------------
          // CMD 1 – LEDs (two bits)
          // ----------------------------------------------------------
          if (command == 8'd1 && state == 11'd0)
            leds <= data_in[1:0];

          // ----------------------------------------------------------
          // CMD 3 – BUTTONS
          // ----------------------------------------------------------
          if (command == 8'd3) begin
            if (state == 11'd0) begin
              data_out   <= {6'd0, buttons_d2};
              btn_irq_en <= 1'b1;        // re-arm edge detect
            end
          end

          // ----------------------------------------------------------
          // CMD 4 – SETVAL: id byte, then value. Only "R" (CPU reset:
          // 1 = hold, 0 = run) is used, as in NanoMig's sysctrl.v.
          // ----------------------------------------------------------
          if (command == 8'd4) begin
            if (state == 11'd0) setval_id <= data_in;
            if (state == 11'd1 && setval_id == "R") begin
              core_hold    <= data_in[0];
              hold_timeout <= 27'd0;
            end
          end

          // ----------------------------------------------------------
          // CMD 5 – IRQ_CTRL: first byte acks (bit 0 = sys irq), the
          // reply is the pending mask (bit 0 sys, 1 hid, 3 sdc).
          // ----------------------------------------------------------
          if (command == 8'd5 && state == 11'd0) begin
            if (data_in[0]) sys_int <= 1'b0;
            data_out <= {4'b0000, ~sdc_irq_n, 1'b0, ~hid_irq_n, sys_int};
          end

          // ----------------------------------------------------------
          // CMD 6 – IRQ_SRC: bit 0 coldboot (the companion resets itself
          // to re-initialise for this core), bit 2 button change. Reading
          // it acknowledges the coldboot notification, as in NanoMig.
          // ----------------------------------------------------------
          if (command == 8'd6 && state == 11'd0) begin
            data_out <= {5'd0, ~btn_irq_en, 1'b0, coldboot};
            coldboot <= 1'b0;
          end

          // ----------------------------------------------------------
          // CMD 8 – READ_CFG: stream CFG_XML. mcu_spi.v shifts out
          // data_out during the byte *after* the strobe that set it,
          // so what is written at state==0 (first payload byte, the
          // MCU's discarded tx(0)) is what sys_get_config() reads next
          // and checks for '<'. Same mapping as CMD 0 above. It's a
          // pure function of `state`, so each of the two reads
          // sys_get_config() does restarts from byte 0.
          // ----------------------------------------------------------
          if (command == 8'd8) begin
            data_out <= cfg_byte(state);
            if (state == CFG_LEN - 1) cfg_read_done <= 1'b1;
          end

          // all other commands → return 0
        end
      end
    end
  end

endmodule
