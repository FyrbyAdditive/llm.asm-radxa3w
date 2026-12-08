import re, sys, collections
log = open('/home/tim/VSCode/llm.asm-radxa3w/tests/logs/2026-12-07-linux-npu.log', 'rb').read().replace(b'\r', b'').decode('latin1').split('\n')
runs = []  # (shape, {submit: [cmds]}, buffers)
cur = None
for l in log:
    m = re.match(r'TRACE-RUN (.*)', l)
    if m:
        cur = {'shape': m.group(1), 'cmds': collections.OrderedDict(), 'buf': [], 'sub': 0}
        runs.append(cur); continue
    if cur is None: continue
    if l.startswith('TRACE submit'):
        cur['sub'] += 1; cur['buf'] = []
    m = re.match(r'TRACE buffer (\d+): handle (\d+) size (\d+) dma (\w+)', l)
    if m: cur['buf'].append((int(m.group(3)), int(m.group(4), 16)))
    m = re.match(r'TRACE cmd (\d+)\.(\d+) (\w+)', l)
    if m: cur['cmds'].setdefault(cur['sub'], []).append(int(m.group(3), 16))
    m = re.match(r'sizes (.*)', l)
    if m: cur['sizes'] = m.group(1)
import pickle
pickle.dump(runs, open('runs.pkl', 'wb'))
for r in runs:
    print(r['shape'], r.get('sizes'), [(hex(d), s) for s, d in r['buf']], {k: len(v) for k, v in r['cmds'].items()},
          'submits equal' if r['cmds'].get(1) == r['cmds'].get(2) else 'submits differ')
# table of registers that differ
keys = []
for r in runs:
    for c in r['cmds'][1][:113]:
        k = (c >> 48, c & 0xffff)
        if k not in keys: keys.append(k)
print('%-12s' % 'reg', *['%-14s' % r['shape'].replace(' ', ',') for r in runs])
for k in keys:
    vals = []
    for r in runs:
        v = [(c >> 16) & 0xffffffff for c in r['cmds'][1][:113] if (c >> 48, c & 0xffff) == k]
        vals.append('/'.join('%x' % x for x in v))
    if len(set(vals)) > 1:
        print('%04x:%04x   ' % k, *['%-14s' % v for v in vals])
for r in runs:
    print(r['shape'], ['%016x' % c for c in r['cmds'][1][113:]])
