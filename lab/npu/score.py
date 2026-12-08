import pickle, sys
tag = sys.argv[1]
checks = pickle.load(open(sys.argv[2], 'rb'))
log = open('/home/tim/VSCode/llm.asm-radxa3w/tests/logs/2026-12-08-npu-lab.log', 'rb').read().replace(b'\r', b'').decode('latin1')
log = log[log.rfind('\nRUN %s\n' % tag):].split('\n')
T = {}
last = None
for l in log:
    if l.startswith('LAB T'):
        f = l.split(); last = (int(f[4]), int(f[6]), f[8])
    if l.startswith('LAB C'):
        T[int(l.split()[2], 16)] = (int(l.split('=')[1], 16), last); last = None
for name, c, n, want, first in checks:
    got, t = T.get(c, (None, None))
    print('%-34s %-5s %s' % (name, 'OK' if got == want else 'WRONG', '' if t is None else ('timeout, status ' + t[2] if t[1] else 'ns %d' % t[0])))
for l in log:
    if 'tok/s' in l or 'trap' in l or l.startswith('LAB R 00000000fde4') or l.startswith('LAB W 00000000fde4') or l.startswith('LAB N'): print(l[:120])
