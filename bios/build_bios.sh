#!/bin/sh
# Assemble the BIOS and update the ROM contents used by the Gowin build.
# Needs JWasm (https://github.com/Baron-von-Riedesel/JWasm); set JWASM_BIN if
# it is not on PATH. Run the Gowin build afterwards.
set -e
cd "$(dirname "$0")"
# (not JWASM: JWasm reads that variable for extra command-line options)
JWASM_BIN=${JWASM_BIN:-jwasm}
ROM=../src/gowin_prom

"$JWASM_BIN" -q -bin -Fo BIOS_Next186.bin BIOS_Next186.asm
size=$(wc -c < BIOS_Next186.bin)
[ "$size" -eq 8192 ] || { echo "BIOS_Next186.bin is $size bytes, expected 8192" >&2; exit 1; }

cp BIOS_Next186.bin "$ROM/BIOS_Next186.bin"
python3 mkrom.py BIOS_Next186.bin "$ROM/BIOS_Next186.mi" "$ROM/gowin_prom_bios.v"
rm -f BIOS_Next186.bin BIOS_Next186.err
echo "BIOS ROM updated in $ROM"
