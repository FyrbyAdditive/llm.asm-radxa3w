"""draft.py: how often a suffix-match guess of the token after next is right, on the model's own replies.
At each reply position i (context = everything before, plus the token a just picked at i), guess the token at i+1
as what followed the most recent earlier occurrence of the last k tokens ending in a (longest k in kmax..kmin)."""
import json, sys, glob
def run(ctx_len, toks, kmin, kmax):
    hit = tried = total = 0
    for i in range(ctx_len, len(toks) - 1):                   # toks[i] just picked; guess toks[i+1]
        total += 1
        g = None
        for k in range(kmax, kmin - 1, -1):
            if i + 1 - k < 0: continue
            key = toks[i + 1 - k:i + 1]
            for j in range(i - 1, k - 2, -1):                  # most recent earlier end position j
                if toks[j + 1 - k:j + 1] == key:
                    g = toks[j + 1]; break
            if g is not None: break
        if g is not None:
            tried += 1; hit += g == toks[i + 1]
    return hit, tried, total
sets = {}
seqs = json.load(open('qref-seqs.json'))
sets['qref-seqs (%d replies)' % len(seqs)] = [(n, t) for n, t in seqs]
for d in ('fin1', 'fin2', 'ref'):
    for f in sorted(glob.glob(d + '/*.gen_tok')):
        t = [int(x) for x in open(f).read().strip().split(',') if x]
        sets.setdefault(d + ' replies alone', []).append((1, t))
        if 'long' in f: sets[d + ' long reply'] = [(1, t)]
for name, ss in sets.items():
    for kmin in (1, 2, 3):
        H = T = N = 0
        for n, t in ss:
            h, tr, tot = run(n, t, kmin, 8); H += h; T += tr; N += tot
        print('%-28s k>=%d: guessed %5.1f%% of %5d positions, right %5.1f%% of guesses, right overall %5.1f%%' % (name, kmin, 100 * T / N, N, 100 * H / max(T, 1), 100 * H / N))
