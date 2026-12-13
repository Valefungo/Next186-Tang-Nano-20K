"""Boot the emulated Next186 and report the EMS driver's state at the end.

Prints the screen, the INT 67h calls made (AH, and AL for subfunctions),
the EMS port writes, and the pages/handles NEXTEMS.SYS has allocated
(found in memory by its EMMXXXX0 header, offsets from its NASM listing).

usage: runems.py <biosdir> <c.img> <nextems.lst> [million_instructions]
  nextems.lst: nasm -f bin -l nextems.lst src/nextems.asm -o NEXTEMS.SYS
"""
import os, sys, re
HERE = os.path.dirname(os.path.abspath(__file__))
biosdir, img, lstfile = sys.argv[1], sys.argv[2], sys.argv[3]
M = float(sys.argv[4]) if len(sys.argv) > 4 else 300
sys.argv = ['pcemu', biosdir, img, str(M)]
exec(open(os.path.join(HERE, 'pcemu.py')).read().split("if __name__ == '__main__':")[0])
print(run(M), flush=True)
print(screen())
print('cs:ip %04x:%04x' % (R(UC_X86_REG_CS), R(UC_X86_REG_IP)))
print('INT67:', sorted(emmlog.items()))
print('EMS hw log: %d entries, first %s, last %s' % (len(ems.log), ems.log[:6], ems.log[-6:]))
lst = open(lstfile).read()
def off(n): return int(re.search(r'^\s*\d+ ([0-9A-F]{8}) .*?\b' + n + r'\b', lst, re.M).group(1), 16)
mem = bytes(mu.mem_read(0, 0xA0000))
base = next(i - 10 for i in range(len(mem))
            if mem.startswith(b'EMMXXXX0', i) and mem[i-6:i-4] == b'\x00\x80' and i - 10 > 0x600)
used = rd16(base + off('used_total'))
act = mu.mem_read(base + off('h_active'), 64)
pages = [rd16(base + off('h_pages') + 2 * h) for h in range(64)]
print('driver seg %04x, used pages %d (%d KB)' % (base >> 4, used, used * 16),
      'handles', [(h, pages[h]) for h in range(64) if act[h]])
