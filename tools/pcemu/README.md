# pcemu: Next186 PC emulator for debugging without the FPGA

A Python + [Unicorn](https://www.unicorn-engine.org/) emulator that boots
this repository's BIOS and a real C: disk image, so BIOS changes, DOS
drivers and programs (EMS, keyboard, Windows 3.0 real mode) can be tried
in a minute instead of a Gowin build and a trip to the hardware.

It is not a model of the FPGA: it runs the BIOS and the disk, and models
just the hardware those touch.

| Modelled | How |
|---|---|
| SD card of the BIOS | `sdinit`/`sdread`/`sdwrite`/`sdverify` hooked by their addresses in the BIOS listing and served from the image file |
| 8042 keyboard controller | Command byte, Set 2 -> Set 1 translation with the `set2to1` table read from `src/KB_8042.v`, IRQ1 with the ~1 ms byte gap of the real device |
| Port 61h | Bits 3..0 as written, bit 4 refresh toggle, bit 5 timer 2 |
| EMS (`src/ems_map.v`) | Ports 260h-26Ch, 8 MB of pages, an exact model of the four E000h windows |
| Timer | INT 08h every 500,000 instructions |

Not modelled: VGA planar modes, sound, the A:/D: bridge (ports 270h-277h
report "no image"), the PS/2 mouse, real timing.

## Requirements

- Python 3 with `unicorn` and `capstone` (`pip install unicorn capstone`)
- `mtools` (to put files into the image and read results back)
- `nasm` (for the DOS test programs) and JWasm (for the BIOS listing)

## The BIOS directory

pcemu needs the ROM and its listing, from which it takes the addresses of
the SD routines:

```sh
mkdir biosdir
jwasm -q -bin -Fo biosdir/bios.bin -Fl=biosdir/bios.lst bios/BIOS_Next186.asm
```

## Running

The image is written to (DOS writes files), so always use a copy. The
partition starts at sector 63, hence the `@@32256` offset for mtools.

Plain boot, printing the text screen at the end:

```sh
python3 tools/pcemu/pcemu.py biosdir c_copy.img 300
```

Keyboard check (`runkeys.py`):

```sh
nasm -f bin tools/pcemu/keytest.asm -o KEYTEST.COM
export MTOOLS_SKIP_CHECK=1
mcopy -o -i c_copy.img@@32256 KEYTEST.COM ::KEYTEST.COM
printf '@ECHO OFF\r\nPATH=C:\\DOS\r\nKEYTEST > C:\\K.TXT\r\n' > autoexec.bat
mcopy -o -i c_copy.img@@32256 autoexec.bat ::AUTOEXEC.BAT
python3 tools/pcemu/runkeys.py biosdir c_copy.img us
```

For the Italian layout add `KEYB IT,,C:\DOS\KEYBOARD.SYS` before
`KEYTEST` and pass `it`. Each key is listed with the INT 16h value
expected and the one obtained, then `RESULT: ALL OK` or the number of
differences.

EMS (`runems.py`), with `DEVICE=C:\NEXTEMS.SYS` in `CONFIG.SYS` and for
example `EMS4TEST > C:\T.TXT` in `AUTOEXEC.BAT`:

```sh
nasm -f bin -l nextems.lst src/nextems.asm -o NEXTEMS.SYS
python3 tools/pcemu/runems.py biosdir c_copy.img nextems.lst
```

## Writing new experiments

`runkeys.py` and `runems.py` show the pattern: set `sys.argv`, `exec()`
the part of `pcemu.py` before `if __name__`, then use what it defines:

- `run(million_instructions, stop=None, slice_n=...)` runs the PC;
- `probes` is a list of functions called after every slice;
- `screen()` returns the text screen;
- `mu` is the Unicorn instance, `R`/`W` read and write registers,
  `rd16`/`lin` read memory;
- `kbfeed` and `kbfeed_on` feed keyboard bytes;
- `emmlog`, `ems.log` and `intlog` count INT 67h calls, EMS port writes
  and interrupts.

Found this way:
- Windows 3.0 /R hanging on its logo was the CPU's PUSH SP, not the BIOS;
- the EMS driver bugs;
- MS-DOS `KEYB` needing the port 61h refresh toggle and paced keyboard
  bytes.
