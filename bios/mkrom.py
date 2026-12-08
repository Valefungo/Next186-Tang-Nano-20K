#!/usr/bin/env python3
"""Turn an 8KB BIOS binary into the files the Gowin build uses.

    mkrom.py BIOS.bin OUT.mi gowin_prom_bios.v

- OUT.mi: Gowin memory init file, 2048 little-endian 32-bit words.
- gowin_prom_bios.v: the INIT_RAM_xx defparams of its four 8-bit pROM
  lanes are rewritten in place (lane k holds byte k of every 32-bit word;
  INIT_RAM_jj covers words 32*jj..32*jj+31, lowest word in the low bits).
  These defparams, not the .mi, are what synthesis actually uses.
"""
import re
import sys

WORDS, LANES = 2048, 4


def main():
    bin_path, mi_path, v_path = sys.argv[1:4]
    data = open(bin_path, 'rb').read()
    if len(data) != WORDS * LANES:
        sys.exit(f'{bin_path}: expected {WORDS * LANES} bytes, got {len(data)}')

    with open(mi_path, 'w', newline='\n') as f:
        f.write('#File_format=Hex\n#Address_depth=2048\n#Data_width=32\n')
        for w in range(WORDS):
            f.write('%08X\n' % int.from_bytes(data[4 * w:4 * w + 4], 'little'))

    v = open(v_path, 'rb').read().decode('ascii')

    def init_value(lane, row):
        lane_bytes = bytes(data[4 * w + lane] for w in range(32 * row, 32 * row + 32))
        return int.from_bytes(lane_bytes, 'little')

    def repl(m):
        lane, row = int(m.group(1)), int(m.group(2), 16)
        return "defparam prom_inst_%d.INIT_RAM_%s = 256'h%064X;" % (lane, m.group(2), init_value(lane, row))

    v, n = re.subn(r"defparam prom_inst_(\d)\.INIT_RAM_([0-9A-F]{2}) = 256'h[0-9A-F]{64};", repl, v)
    if n != LANES * 64:
        sys.exit(f'{v_path}: expected {LANES * 64} INIT_RAM lines, found {n}')
    open(v_path, 'wb').write(v.encode('ascii'))


if __name__ == '__main__':
    main()
