"""Type keys into the emulated Next186 and check what DOS programs get.

Keys are fed as the Set 2 bytes hid_pc.v emits (E0 prefixes included);
pcemu applies the 8042 translation once the BIOS has turned it on.
KEYTEST.COM (keytest.asm) must run from AUTOEXEC.BAT redirected to
C:\\K.TXT ("KEYTEST > C:\\K.TXT"); it reads keys with INT 16h AH=10h and
prints each AX. Typing starts once it signals it is waiting.

usage: runkeys.py <biosdir> <c.img> <us|it> [million_instructions]
  us: US layout; it: run "KEYB IT,,C:\\DOS\\KEYBOARD.SYS" before KEYTEST
  (MS-DOS 6.22, code page 437). mtools must be on PATH (or in $MTOOLS_DIR).
"""
import os, sys, subprocess
HERE = os.path.dirname(os.path.abspath(__file__))
biosdir, img, mode = sys.argv[1], sys.argv[2], sys.argv[3]
M = float(sys.argv[4]) if len(sys.argv) > 4 else 300
sys.argv = ['pcemu', biosdir, img, str(M)]
exec(open(os.path.join(HERE, 'pcemu.py')).read().split("if __name__ == '__main__':")[0])

def tap(code, e0=False, mods=()):
    seq = []
    for m, me0 in mods: seq += [0xE0] * me0 + [m]
    seq += [0xE0] * e0 + [code] + [0xE0] * e0 + [0xF0, code]
    for m, me0 in reversed(mods): seq += [0xE0] * me0 + [0xF0, m]
    return seq
SHIFT, CTRL = (0x12, False), (0x14, False)
RCTRL, ALTGR = (0x14, True), (0x11, True)

if mode == 'us':
    keys = [
        (tap(0x1C), 0x1E61, 'a'),
        (tap(0x1C, mods=[SHIFT]), 0x1E41, 'Shift+a'),
        (tap(0x5A), 0x1C0D, 'Enter'),
        (tap(0x74, True), 0x4D00, 'Right (E0)'),
        (tap(0x74), 0x4D00, 'KP6, NumLock off'),
        (tap(0x77), None, 'NumLock'),
        (tap(0x74), 0x4D36, 'KP6, NumLock on'),
        (tap(0x74, True), 0x4D00, 'Right (E0), NumLock on'),
        (tap(0x77), None, 'NumLock'),
        (tap(0x5A, True), 0x1C0D, 'KP Enter (E0)'),
        (tap(0x4A, True), 0xE02F, 'KP / (E0)'),
        (tap(0x4A), 0x352F, '/'),
        (tap(0x61), 0x2B5C, 'ISO key'),
        (tap(0x05), 0x3B00, 'F1'),
        (tap(0x83), 0x4100, 'F7'),
        (tap(0x78), 0x8500, 'F11'),
        (tap(0x07), 0x8600, 'F12'),
        (tap(0x21, mods=[CTRL]), 0x2E03, 'Ctrl+C'),
        (tap(0x21, mods=[RCTRL]), 0x2E03, 'RCtrl+C'),
        (tap(0x22, mods=[ALTGR]), 0x2D00, 'AltGr+X'),
        (tap(0x58), None, 'CapsLock'),
        (tap(0x1C), 0x1E41, 'a, CapsLock on'),
        (tap(0x58), None, 'CapsLock'),
        (tap(0x6C, True), 0x4700, 'Home (E0)'),
        (tap(0x71, True), 0x5300, 'Del (E0)'),
        (tap(0x76), 0x011B, 'Esc'),
    ]
else:
    keys = [
        (tap(0x4C), 0x2795, ';-key = o grave'),
        (tap(0x4C, mods=[SHIFT]), 0x2787, 'Shift = c cedilla'),
        (tap(0x4C, mods=[ALTGR]), 0x2740, 'AltGr = @'),
        (tap(0x52, mods=[ALTGR]), 0x2823, "'-key AltGr = #"),
        (tap(0x54), 0x1A8A, '[-key = e grave'),
        (tap(0x54, mods=[ALTGR]), 0x1A5B, 'AltGr = ['),
        (tap(0x5B, mods=[ALTGR]), 0x1B5D, ']-key AltGr = ]'),
        (tap(0x61), 0x563C, 'ISO key = <'),
        (tap(0x61, mods=[SHIFT]), 0x563E, 'Shift = >'),
        (tap(0x3D, mods=[SHIFT]), 0x082F, 'Shift+7 = /'),
        (tap(0x4E), 0x0C27, "--key = '"),
        (tap(0x55), 0x0D8D, '=-key = i grave'),
        (tap(0x5D), 0x2B97, '\\-key = u grave'),
        (tap(0x1C), 0x1E61, 'a'),
        (tap(0x76), 0x011B, 'Esc'),
    ]
for seq, _, _ in keys: kbfeed.extend(seq)
kbfeed_on = lambda: rd16(0x4F0) == 0x544B          # KEYTEST waiting ('KT')
print(run(M, slice_n=20000))
print(screen()[-600:])

mt = os.path.join(os.environ['MTOOLS_DIR'], 'mtype') if 'MTOOLS_DIR' in os.environ else 'mtype'
got = subprocess.run([mt, '-i', img + '@@32256', '::K.TXT'], capture_output=True, text=True,
                     env=dict(os.environ, MTOOLS_SKIP_CHECK='1')).stdout.split()
want = [(w, n) for _, w, n in keys if w is not None]
bad = 0
for i, (w, n) in enumerate(want):
    g = got[i] if i < len(got) else '----'
    ok = g == '%04X' % w
    bad += not ok
    print('%-28s want %04X got %s %s' % (n, w, g, '' if ok else '<-- DIFF'))
print('RESULT:', 'ALL OK' if not bad and len(got) == len(want) else '%d differences' % bad)
