#!/usr/bin/env python3
"""Next186 whole-PC emulator under Unicorn: our BIOS ROM + a C: image.

Models what the BIOS and DOS programs need from the core: the SD backend
of the BIOS (sdinit/sdread/sdwrite/sdverify, hooked by their listing
labels), the 8042 with the KB_8042.v Set 2 -> Set 1 translation, IRQ1
and its 1 ms byte gap, port 61h, the EMS hardware of src/ems_map.v, and
INT 08h ticks. Not modelled: VGA planar modes, sound, the A:/D: bridge.

usage: pcemu.py <biosdir> <c.img> [million_instructions]
  <biosdir> holds bios.bin (8 KB ROM) and bios.lst (JWasm listing), see
  README.md. The image is written to: work on a copy.
Other scripts load everything above "if __name__" with exec() and add
their own probes (see runkeys.py, runems.py)."""
import os, struct, sys, re, collections, time
from unicorn import *
from unicorn.x86_const import *

S = sys.argv[1]
IMG = sys.argv[2]
SECS = float(sys.argv[3]) if len(sys.argv) > 3 else 300
rom = open(S + '/bios.bin', 'rb').read()
lst = open(S + '/bios.lst', encoding='latin1').read()
def lab(name):
    return int(re.search(r'^([0-9A-F]{4})\s+' + name + r'\b', lst, re.M).group(1), 16)
SDINIT, SDREAD, SDWRITE, SDVERIFY = lab('sdinit'), lab('sdread'), lab('sdwrite'), lab('sdverify')

disk = open(IMG, 'r+b')
disk.seek(0, 2); DSECT = disk.tell() // 512

mu = Uc(UC_ARCH_X86, UC_MODE_16)
mu.mem_map(0, 0x110000)
mu.mem_write(0xFE000, rom)

R = lambda r: mu.reg_read(r)
W = lambda r, v: mu.reg_write(r, v)
def lin(seg, off): return ((seg << 4) + off) & 0xFFFFF
def rd16(a): return struct.unpack('<H', mu.mem_read(a, 2))[0]
def wr16(a, v): mu.mem_write(a, struct.pack('<H', v & 0xffff))

icount = 0          # instructions executed so far (approx, slice granularity)

# ---------------- 8042 ----------------
class KBC:
    def __init__(s):
        s.q = collections.deque(); s.mouse_next = False; s.cmd = None; s.ccb = 0
    def status(s):
        if not s.q: return 0x1c
        return 0x1d | (0x20 if s.q[0][1] else 0)
    def rd60(s):
        s.last_read = icount
        if s.q: return s.q.popleft()[0]
        return 0
    last_read = 0
    def wr64(s, v):
        if v == 0xd4: s.mouse_next = True
        elif v == 0x20: s.q.append((s.ccb, False))
        elif v == 0x60: s.cmd = 0x60
    def wr60(s, v):
        if s.cmd == 0x60: s.ccb = v; s.cmd = None; return
        if s.mouse_next: s.mouse_next = False; return  # no mouse: never answers
        s.q.append((0xfa, False))
        if v == 0xff: s.q.append((0xaa, False))
        elif v == 0xf2: s.q.extend([(0xab, False), (0x83, False)])
kbc = KBC()

# Keyboard feed: Set 2 bytes as hid_pc.v emits them; with the 8042 command
# byte bit 6 set they go through the same translation as KB_8042.v.
import re as _re
_v = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'src', 'KB_8042.v')).read()
SET2TO1 = {int(a, 16): int(b, 16) for a, b in _re.findall(r"8'h([0-9A-F]{2}): set2to1 = 8'h([0-9A-F]{2});", _v)}
kbfeed = collections.deque()
kbfeed_on = lambda: True
kb_brk = False
irq1_busy = False
def kb_feed_tick():
    global kb_brk, irq1_busy
    # KB_8042.v INJ_GAP: next byte ~1 ms (about 20000 instructions) after a read of 60h
    if not kbc.q and kbfeed and kbfeed_on() and icount - kbc.last_read >= 20000:
        while kbfeed:
            b = kbfeed.popleft()
            if kbc.ccb & 0x40:
                if b == 0xF0: kb_brk = True; continue
                b = (0x80 if kb_brk else 0) | SET2TO1.get(b, b); kb_brk = False
            kbc.q.append((b, False)); break
    if kbc.q and not kbc.q[0][1] and not irq1_busy and R(UC_X86_REG_EFLAGS) & 0x200 \
            and not pic_mask & 2 and not irq_shadow():
        inject(9); irq1_busy = True

# ---------------- EMS (src/ems_map.v) ----------------
# Four 16KB windows at E000h onto 16KB pages of an 8MB "SDRAM". The frame
# in guest memory holds the mapped pages; on every remap the old contents
# go back to the backing store and the new page is copied in.
class EMS:
    def __init__(s):
        s.phys = bytearray(8 << 20)
        s.page = [64, 65, 66, 67]
        s.enable = False
        s.log = []
    def slot_addr(s, k): return 0xE0000 + k * 0x4000
    def save(s, k):
        p = s.page[k] * 0x4000
        s.phys[p:p + 0x4000] = mu.mem_read(s.slot_addr(k), 0x4000)
    def load(s, k):
        a = s.slot_addr(k); p = s.page[k] * 0x4000
        mu.mem_write(a, bytes(s.phys[p:p + 0x4000]))
        mu.ctl_remove_cache(a, a + 0x4000)
    def legacy(s, store):
        # physical segment 14h is what E000h shows with EMS off (BIOS map)
        p = 0x14 << 16
        if store: s.phys[p:p + 0x10000] = mu.mem_read(0xE0000, 0x10000)
        else:
            mu.mem_write(0xE0000, bytes(s.phys[p:p + 0x10000])); mu.ctl_remove_cache(0xE0000, 0xF0000)
    def rd(s, port):
        r = (port - 0x260) >> 1
        if r < 4: return s.page[r]
        return {4: 0x454D, 5: 448, 6: 64}.get(r, 0)
    def wr(s, port, v, size):
        r = (port - 0x260) >> 1
        if r < 4:
            if size == 1:
                v = (s.page[r] & 0x100 | v & 0xff) if not port & 1 else (s.page[r] & 0xff | (v & 1) << 8)
            v &= 0x1ff
            s.log.append(('map', r, v))
            # phys is kept current by the frame write hook, so a remap only
            # has to bring the new page in
            s.page[r] = v
            if s.enable: s.load(r)
        elif r == 4 and (size == 2 or not port & 1):
            en = bool(v & 1)
            if v & 2: print('EMS: D000h frame requested (not modelled)')
            if en != s.enable:
                if en:
                    s.legacy(True); s.enable = True
                    for k in range(4): s.load(k)
                else:
                    s.enable = False; s.legacy(False)
            s.log.append(('ctl', v))
ems = EMS()
def hk_frame_write(uc, access, addr, size, value, ud):
    # a write through one window lands in SDRAM and in every window on that page
    if not ems.enable: return
    data = (value & ((1 << (8 * size)) - 1)).to_bytes(size, 'little')
    for i, b in enumerate(data):
        a = addr + i
        if not 0xE0000 <= a < 0xF0000: continue
        k, off = (a - 0xE0000) >> 14, a & 0x3FFF
        p = ems.page[k]
        ems.phys[p * 0x4000 + off] = b
        for j in range(4):
            if j != k and ems.page[j] == p:
                mu.mem_write(ems.slot_addr(j) + off, bytes([b]))
mu.hook_add(UC_HOOK_MEM_WRITE, hk_frame_write, None, 0xE0000, 0xEFFFF)
vbl = 0
ports_seen = collections.Counter()
def hk_in(uc, port, size, ud):
    global vbl
    ports_seen[('in', port)] += 1
    if port == 0x64: return kbc.status()
    if port == 0x60: return kbc.rd60()
    if port == 0x61:
        # like system.v: bits 3..0 as written, bit 4 refresh toggle, bit 5 timer 2
        n = ports_seen[('in', 0x61)]
        return (p61 & 0x0F) | (0x10 if n & 1 else 0) | (0x20 if n & 2 else 0)
    if port == 0x3da:
        vbl ^= 9; return vbl
    if port in (0x40, 0x41, 0x42):
        return (0xffff - int(time.time() * 1193182)) >> (8 * (ports_seen[('in', port)] & 1)) & 0xff
    if port in (0x21, 0xa1): return pic_mask
    if 0x260 <= port <= 0x26f:
        v = ems.rd(port & ~1)
        return (v >> 8 if port & 1 else v) & 0xff if size == 1 else v
    if port == 0x270: return 0x88          # A:/D: bridge: idle, no image mounted
    if 0x271 <= port <= 0x277: return 0
    return 0xff if size == 1 else 0xffff
pic_mask = 0
p61 = 0
def hk_out(uc, port, size, value, ud):
    global pic_mask
    ports_seen[('out', port)] += 1
    if port == 0x64: kbc.wr64(value & 0xff)
    elif port == 0x60: kbc.wr60(value & 0xff)
    elif port == 0x21: pic_mask = value & 0xff
    elif port == 0x61:
        global p61; p61 = value & 0xff
    elif port == 0x20 and value & 0x20:
        global irq1_busy; irq1_busy = False     # EOI
    elif 0x260 <= port <= 0x26f: ems.wr(port, value, size)
mu.hook_add(UC_HOOK_INSN, hk_in, None, 1, 0, UC_X86_INS_IN)
mu.hook_add(UC_HOOK_INSN, hk_out, None, 1, 0, UC_X86_INS_OUT)
slice_start = 0
def icount_now(): return icount

# ---------------- SD backend ----------------
disklog = []
def do_ret():
    sp = R(UC_X86_REG_SP); ss = R(UC_X86_REG_SS)
    ip = rd16(lin(ss, sp)); W(UC_X86_REG_SP, (sp + 2) & 0xffff)
    W(UC_X86_REG_IP, ip)
def sd_hook(uc, addr, size, ud):
    off = addr - 0xF0000
    ax, dx, cx, bx, es = R(UC_X86_REG_AX), R(UC_X86_REG_DX), R(UC_X86_REG_CX), R(UC_X86_REG_BX), R(UC_X86_REG_ES)
    if off == SDINIT:
        W(UC_X86_REG_AX, min(DSECT // 1024, 0xffff)); do_ret(); return
    lba = dx << 16 | ax
    base = (es << 4) + bx
    n = 0
    for i in range(cx):
        if lba + i >= DSECT: break
        a = base + 512 * i
        if off == SDWRITE:
            disk.seek((lba + i) * 512); disk.write(bytes(mu.mem_read(a, 512)))
        elif off == SDREAD:
            disk.seek((lba + i) * 512); mu.mem_write(a, disk.read(512))
            mu.ctl_remove_cache(a, a + 512)     # host writes do not invalidate translated code
        n += 1
    disklog.append(('W' if off == SDWRITE else 'R', lba, cx))
    W(UC_X86_REG_AX, n); do_ret()
for o in (SDINIT, SDREAD, SDWRITE, SDVERIFY):
    mu.hook_add(UC_HOOK_CODE, sd_hook, None, 0xF0000 + o, 0xF0000 + o)

# ---------------- interrupts ----------------
def inject(vec):
    fl = R(UC_X86_REG_EFLAGS)
    sp = R(UC_X86_REG_SP); ss = R(UC_X86_REG_SS)
    cs = R(UC_X86_REG_CS); ip = R(UC_X86_REG_IP)
    sp = (sp - 6) & 0xffff
    mu.mem_write(lin(ss, sp), struct.pack('<HHH', ip, cs, fl & 0xffff))
    W(UC_X86_REG_SP, sp)
    W(UC_X86_REG_EFLAGS, fl & ~0x300)
    nip, ncs = struct.unpack('<HH', mu.mem_read(vec * 4, 4))
    W(UC_X86_REG_CS, ncs); W(UC_X86_REG_IP, nip)

intlog = collections.Counter()
emmlog = collections.Counter()      # INT 67h calls: (AH, AL for subfunctions)
def hk_intr(uc, intno, ud):
    intlog[intno] += 1
    if intno == 0x67:
        ax = R(UC_X86_REG_AX)
        emmlog[(ax >> 8, ax & 0xff) if ax >> 8 in (0x4e, 0x4f, 0x50, 0x51, 0x52, 0x53, 0x54, 0x57, 0x58, 0x59, 0x5b, 0x5d) else (ax >> 8,)] += 1
    inject(intno)
mu.hook_add(UC_HOOK_INTR, hk_intr)

import capstone as _cs
_md = _cs.Cs(_cs.CS_ARCH_X86, _cs.CS_MODE_16)
def irq_shadow():
    # real CPUs hold off interrupts for one instruction after MOV SS / POP SS / STI
    cs, ip = R(UC_X86_REG_CS), R(UC_X86_REG_IP)
    for k in range(1, 7):
        if ip < k: break
        b = bytes(mu.mem_read(lin(cs, ip - k), k))
        ins = list(_md.disasm(b, 0))
        if len(ins) == 1 and ins[0].size == k:
            t = ins[0].mnemonic + ' ' + ins[0].op_str
            if t.startswith('mov ss') or t.startswith('pop ss') or t.startswith('sti'): return True
    return False

def screen():
    v = mu.mem_read(0xB8000, 4000)
    out = []
    for r in range(25):
        line = bytes(v[r * 160:(r + 1) * 160:2]).decode('cp437').rstrip()
        out.append(line)
    while out and not out[-1]: out.pop()
    return '\n'.join(out)

# per-slice hooks supplied by the experiment
probes = []

def run(minstr=300, stop=None, tick=500_000, slice_n=None):
    """deterministic: INT 08 every `tick` guest instructions"""
    global icount
    slice_n = slice_n or tick
    W(UC_X86_REG_CS, 0xF000); W(UC_X86_REG_IP, 0xE05B)
    t0 = time.time(); next_tick = tick
    halted = ticks = 0
    while icount < minstr * 1_000_000:
        pc = lin(R(UC_X86_REG_CS), R(UC_X86_REG_IP))
        n = max(1, min(slice_n, next_tick - icount))
        try:
            mu.emu_start(pc, 0x200000, count=n)
        except UcError as e:
            print('UcError', e, 'at %04x:%04x' % (R(UC_X86_REG_CS), R(UC_X86_REG_IP)))
            return 'error'
        pc2 = lin(R(UC_X86_REG_CS), R(UC_X86_REG_IP))
        if pc2 and mu.mem_read(pc2 - 1, 1) == b'\xf4' and icount + n > icount:
            # HLT: the slice ended early; skip to the tick
            halted += 1; icount = next_tick
            W(UC_X86_REG_IP, R(UC_X86_REG_IP))
        else:
            icount += n
        for p in probes: p()
        kb_feed_tick()
        if stop and stop(): return 'stop'
        if icount >= next_tick:
            if R(UC_X86_REG_EFLAGS) & 0x200 and not pic_mask & 1 and not irq_shadow():
                inject(8); ticks += 1; next_tick += tick
            else:
                next_tick = icount + 50       # retry very soon
    print('time %.1fs, %d Minstr, ticks %d, halts %d' % (time.time() - t0, icount // 1_000_000, ticks, halted))
    return 'max'

if __name__ == '__main__':
    r = run(SECS)
    print(r)
    print(screen())
    print('disk ops', len(disklog), disklog[-5:])
    print('cs:ip %04x:%04x' % (R(UC_X86_REG_CS), R(UC_X86_REG_IP)))

def cga_png(path):
    import zlib
    v = bytes(mu.mem_read(0xB8000, 0x4000))
    rows = []
    for y in range(200):
        base = (y & 1) * 0x2000 + (y >> 1) * 80
        line = bytearray([0])
        for x in range(640):
            line.append(255 if v[base + (x >> 3)] & (0x80 >> (x & 7)) else 0)
        rows.append(bytes(line))
    raw = b''.join(rows)
    def chunk(t, d): return struct.pack('>I', len(d)) + t + d + struct.pack('>I', zlib.crc32(t + d) & 0xffffffff)
    open(path, 'wb').write(b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', 640, 200, 8, 0, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(raw)) + chunk(b'IEND', b''))
