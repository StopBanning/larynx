#!/usr/bin/env python3
"""The first dictation after a pause on a Mac short of memory: is it slower, and does the key-down warm-up help?

Runs `larynx serve` with the downloaded models, lets it sit idle (optionally while another process takes memory,
so macOS moves the idle Larynx to disk), then does what a dictation does: the key-down warm-up, a few seconds of
"talking", then speech to text and cleanup on a fixture. Both ways, taken in turn so a busy spell hits both:
  none   no warm-up (before Nov 27)
  warm   the speech models woken at key-down (since Nov 27)
Nov 28, 16 GB Mac with swap nearly full, Larynx pushed down to 0-58 MB in memory: none median 125 ms, worst 657
(4 rounds); warm median 45 ms, worst 95 (8 rounds). Also warming cleanup and the word checks made no measurable
difference (40 vs 45 ms median, 8 rounds), so Larynx doesn't.
Never touches the microphone, the clipboard or other apps. Takes about (idle + talk) x rounds x 2 seconds.
"""
import argparse
import json
import statistics
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
p.add_argument('--binary', default=str(ROOT / '.build/release/larynx'))
p.add_argument('--fixture', default=str(ROOT / 'tests/fixtures/report.wav'))
p.add_argument('--idle', type=float, default=60, help='seconds idle before each dictation')
p.add_argument('--talk', type=float, default=2.5, help='seconds between key-down and key-up')
p.add_argument('--rounds', type=int, default=4)
p.add_argument('--squeeze', type=float, default=0, help='GB another process takes and keeps touching while idle')
p.add_argument('--arms', default='none,warm')
a = p.parse_args()

serve = subprocess.Popen([a.binary, 'serve'], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)


def send(msg, want):
    serve.stdin.write(json.dumps(msg) + '\n')
    serve.stdin.flush()
    return wait(want)


def wait(want):
    for line in serve.stdout:
        try:
            body = json.loads(line)
        except ValueError:
            continue
        if body.get('event') == 'error':
            sys.exit(f'serve error: {body}')
        if body.get('event') == want:
            return body
    sys.exit('serve exited')


def rss_mb():
    out = subprocess.run(['ps', '-o', 'rss=', '-p', str(serve.pid)], capture_output=True, text=True).stdout.strip()
    return int(out or 0) // 1024


SQUEEZER = '''
import sys, time
gb = float(sys.argv[1]); chunks = [bytearray(64 << 20) for _ in range(int(gb * 16))]
while True:
    for c in chunks:
        for i in range(0, len(c), 16384): c[i] = (c[i] + 1) & 255
    time.sleep(0.5)
'''


def idle(seconds):
    hog = subprocess.Popen([sys.executable, '-I', '-c', SQUEEZER, str(a.squeeze)]) if a.squeeze else None
    time.sleep(seconds)
    if hog:
        hog.kill()
        hog.wait()


wait('ready')
dictate = {'cmd': 'transcribe', 'path': a.fixture}
send(dictate, 'result')  # load the word list and everything else once
arms = a.arms.split(',')
rows = {arm: [] for arm in arms}
for r in range(a.rounds):
    for arm in (arms if r % 2 == 0 else arms[::-1]):
        idle(a.idle)
        before = rss_mb()
        if arm != 'none':
            serve.stdin.write(json.dumps({'cmd': 'warm'}) + '\n')
            serve.stdin.flush()
        time.sleep(a.talk)
        res = send(dictate, 'result')
        total, asr = res['totalMs'], res['asrMs']
        rows[arm].append((total, asr, total - asr, before))
        print(f'round {r + 1} {arm:5} key-up to text {total:5} ms (speech {asr:4}, cleanup {total - asr:4}); '
              f'memory in RAM before key-down {before} MB', flush=True)
serve.stdin.write(json.dumps({'cmd': 'quit'}) + '\n')
serve.stdin.flush()
serve.wait(timeout=10)
print()
for arm, rs in rows.items():
    med = lambda i: statistics.median(x[i] for x in rs)
    print(f'{arm:5} median key-up to text {med(0):6.0f} ms (speech {med(1):5.0f}, cleanup {med(2):4.0f}); worst {max(x[0] for x in rs)} ms')
