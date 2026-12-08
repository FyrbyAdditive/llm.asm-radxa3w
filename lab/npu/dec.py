import pickle, sys, xml.etree.ElementTree as ET
X = '/home/tim/VSCode/llm.asm-refs/research3/mesa/src/gallium/drivers/rocket/registers.xml'
ns = {'r': 'http://nouveau.freedesktop.org/'}
root = ET.parse(X).getroot()
regs = {}
def walk(node, base, prefix):
    for ch in node:
        tag = ch.tag.split('}')[1]
        if tag == 'domain':
            walk(ch, 0, ch.get('name') + '_')
        elif tag in ('reg32',):
            off = base + int(ch.get('offset'), 0)
            fields = []
            for b in ch:
                if b.tag.split('}')[1] == 'bitfield':
                    lo = int(b.get('low', b.get('pos', '0'))); hi = int(b.get('high', b.get('pos', '0')))
                    fields.append((b.get('name'), lo, hi))
            regs[off] = (prefix + ch.get('name'), fields)
walk(root, 0, '')
def decode(reg, val):
    if reg not in regs: return '?%04x = %x' % (reg, val)
    name, fields = regs[reg]
    parts = []
    seen = 0
    for f, lo, hi in fields:
        m = ((1 << (hi - lo + 1)) - 1)
        v = (val >> lo) & m
        seen |= m << lo
        if v: parts.append('%s=%d' % (f, v) if v < 4096 else '%s=0x%x' % (f, v))
    rest = val & ~seen
    return '%s: %s%s' % (name, ' '.join(parts) or '0', ' REST=%x' % rest if rest else '')
if __name__ == '__main__':
    runs = pickle.load(open('runs.pkl', 'rb'))
    a = runs[int(sys.argv[1])]; b = runs[int(sys.argv[2])] if len(sys.argv) > 2 else None
    for i, c in enumerate(a['cmds'][1][:113]):
        reg, val = c & 0xffff, (c >> 16) & 0xffffffff
        s = '%3d %04x %04x %08x %s' % (i, c >> 48, reg, val, decode(reg, val))
        if b:
            c2 = b['cmds'][1][i]
            if c2 != c: s += '\n      vs %s: %08x %s' % (b['shape'], (c2 >> 16) & 0xffffffff, decode(reg, (c2 >> 16) & 0xffffffff))
        print(s)
