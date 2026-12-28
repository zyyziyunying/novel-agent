"""Reproducible S1 workload, local API timings and end-to-end history checks."""
import argparse
import json
import math
import os
import platform
import random
import shutil
import sqlite3
import statistics
import subprocess
import tempfile
import threading
import time
from pathlib import Path

from store import LIMIT, POLICY, TEMP, Store, check, digest, git, patch

clock = time.perf_counter


def ms(start):
    return round(1000 * (clock() - start), 4)


def chapters(n):
    # Equal length Chinese samples, no common filler across chapters.
    alphabet = ''.join(chr(0x4e00 + i) for i in range(1024))

    def paragraph(rng):
        return ''.join(rng.choices(alphabet, k=97)) + '，。\n'

    for ch in range(1, n + 1):
        rng = random.Random(POLICY['seed'] + ch)
        lines = [paragraph(rng) for _ in range(20)]
        lines[6] = lines[1]
        versions = [''.join(lines)]
        for pos in (1, 104, 350, 699, 899, 1997):
            v = versions[-1]
            versions.append(v[:pos] + '舟' + v[pos+1:])
        for i in (1, 8, 18):
            v = versions[-1]
            versions.append(v[:i*100] + paragraph(rng) + v[(i+1)*100:])
        versions.append(''.join(paragraph(rng) for _ in range(20)))
        check(len(set(versions)) == 11 and all(len(v) == 2000 for v in versions), ch)
        yield versions


def size(folder):
    total = blocks = 0
    for root, _, names in os.walk(folder):
        for name in names:
            try:
                st = os.stat(os.path.join(root, name))
            except FileNotFoundError:
                continue
            total += st.st_size
            blocks += st.st_blocks * 512
    return dict(bytes=total, allocated=blocks)


def compact(root, backend):
    samples = [size(root)['bytes']]
    stop = threading.Event()

    def sample():
        while not stop.wait(.02):
            samples.append(size(root)['bytes'])

    monitor = threading.Thread(target=sample)
    start = clock()
    monitor.start()
    try:
        con = sqlite3.connect(root / 'work.db')
        con.execute("vacuum")
        con.close()
        if backend == 'B':
            # Only the newly created disposable bare repository is addressed.
            repo = root / 'book.git'
            check(repo.is_relative_to(TEMP) and (repo / 'HEAD').is_file(), repo)
            env = dict(PATH=os.environ['PATH'], GIT_CONFIG_NOSYSTEM='1',
                       GIT_CONFIG_GLOBAL=os.devnull, GIT_TERMINAL_PROMPT='0')
            subprocess.run(['git', '--git-dir', str(repo), '-c', 'pack.threads=2',
                            'gc', '--quiet'], env=env, timeout=180, check=True)
    finally:
        stop.set()
        monitor.join()
    return dict(ms=ms(start), peak_sampled_bytes=max(samples + [size(root)['bytes']]))


def verify(store, texts, order, ids):
    for ch, number in order:
        vid = ids[ch, number]
        parent = ids.get((ch, number-1))
        row = store.sql('''select v.branch,v.ch,v.number,v.parent,e.request,t.stale_from,
                         e.base, v.origin=e.oid or (v.origin is null and e.oid is null)
                         from versions v join events e on v.id=e.version
                         join tasks t on t.event=e.id where v.id=?''', (vid,)).fetchone()
        check(row == ('main', ch, number, parent, f'{ch}:{number}', ch, vid-1, 1), row)
        check(store.read(vid) == texts[ch-1][number-1], vid)
        check(store.head(ch) == ids[ch, 11], ch)
    check(store.one("select count(*) from versions") == len(ids), 'version count')
    check(store.one("select count(*) from tasks") == len(ids), 'task count')
    check(store.one("select count(*) from pending") == 0, 'journal')
    if store.repo is None:
        check(store.one("select count(*) from objects") == len(ids), 'object count')
    else:
        # Chapter 1 is already at v11 when later chapters are revised.
        for ch in range(1, len(texts)+1):
            oid = store.one("select origin from versions where id=?", ids[ch, 11])
            check(store.blob(oid, 1) == texts[0][10], 'snapshot')
            if ch < len(texts):
                check(store.blob(oid, ch+1) == texts[ch][0], 'unmodified chapter')
    for (vid,) in store.sql("select basis from proposals"):
        check(store.read(vid) == texts[store.one('select ch from versions where id=?', vid)-1][0],
              'proposal origin')


def fork_test(s, snapshot):
    results = {}
    heads = {c: s.head(c) for c in range(1, 54)}
    for branch, outcome in [('death', '死亡'), ('escape', '假死'), ('survival', '幸存')]:
        start = clock()
        s.fork(branch, snapshot)
        results[branch] = dict(create_ms=ms(start))
        for c in range(1, 51):
            check(s.head(c, branch) == c, 'prefix not shared')
        for c in range(51, 54):
            vid = s.save(f'{branch}-{c}', c, None, outcome + str(c), branch=branch)
            s.meta('memory', f'{branch}:{c}', [vid, outcome])
        with s.db:
            s.sql("insert into proposals values (?,?,?,'pending')",
                  (branch, branch, s.one('select tip from branches where name=?', branch)))
    s.save('revise', 53, s.head(53, 'escape'), '假死修订', branch='escape')
    s.meta('memory', 'escape:53', [s.head(53, 'escape'), '假死修订'])
    folder = s.folder
    backend = 'B' if s.repo else 'A'
    s.close()
    s = Store(folder, backend)
    for b, text in [('escape', '假死修订'), ('survival', '幸存53'), ('death', '死亡53')]:
        start = clock()
        vid = s.head(53, b)
        value = s.read(vid)
        results[b]['switch_read_ms'] = ms(start)
        memory = s.get('memory', f'{b}:53')
        check(value == text and memory[0] == vid and text.startswith(memory[1]), b)
        check(s.one("select branch from proposals where id=?", b) == b, b)
        check(all(s.head(c, b) == c for c in range(1, 51)), b)
    check(heads == {c: s.head(c) for c in heads}, 'main changed')
    s.close()
    return results


def measure(s, texts, ids):
    n = len(texts)
    stats = {k: [] for k in ('save', 'read', 'diff')}
    rng = random.Random(POLICY['seed'])
    for i in range(POLICY['samples']):
        ch = (1, n//2, n, rng.randint(1, n))[i % 4]
        before = texts[ch-1][-1]
        target = before[:123] + ('改%03d' % i) + before[127:]
        source = s.head(ch)
        start = clock()
        vid = s.save(f'sample-{i}', ch, source, target)
        stats['save'].append(ms(start))
        check(s.read(vid) == target, 'save')
        number = rng.randint(1, 11)
        start = clock()
        body = s.read(ids[ch, number])
        stats['read'].append(ms(start))
        check(body == texts[ch-1][number-1], 'read')
        lo, hi = [(1, 6), (6, 11), (1, 11)][i % 3]
        start = clock()
        change = s.diff(ids[ch, lo], ids[ch, hi])
        stats['diff'].append(ms(start))
        check(patch(texts[ch-1][lo-1], change) == texts[ch-1][hi-1], 'diff')
    return stats


def run(folder, backend, n, trial):
    start_all = clock()
    root = folder / 'work'
    texts = list(chapters(n))
    result = dict(backend=backend, chapters=n, trial=trial, versions=n*11,
                  corpus=digest(''.join(digest(v) for row in texts for v in row)))
    ids = {}
    start = clock()
    s = Store(root, backend)
    for ch, row in enumerate(texts, 1):
        ids[ch, 1] = s.save(f'{ch}:1', ch, None, row[0])
    result['initial_ms'] = ms(start)
    result['initial'] = size(root)
    start = clock()
    with s.db:
        s.db.executemany("insert into proposals values (?,'main',?,'pending')",
                         [(f'p{ch}', ids[ch, 1]) for ch in range(1, n+1)])
    for ch, row in enumerate(texts, 1):
        for number, body in enumerate(row[1:], 2):
            ids[ch, number] = s.save(f'{ch}:{number}', ch, ids[ch, number-1], body)
    result['edit_ms'] = ms(start)
    result['active'] = size(root)
    s.close()
    result['built'] = size(root)
    start = clock()
    s = Store(root, backend)
    result['reopen_ms'] = ms(start)
    order = list(ids)
    verify(s, texts, order, ids)
    random.Random(POLICY['seed']).shuffle(order)
    verify(s, texts, order, ids)
    s.close()
    result['maintenance'] = compact(root, backend)
    result['compact'] = size(root)
    s = Store(root, backend)
    verify(s, texts, order, ids)
    s.close()
    result['history_checks'] = 3 * len(order)
    # Use a fresh copy of the same compact state for latency and branch tests.
    replica = folder / 'samples'
    shutil.copytree(root, replica)
    s = Store(replica, backend)
    result['samples_ms'] = measure(s, texts, ids)
    s.close()
    s = Store(root, backend)
    result['branches'] = fork_test(s, 50)
    result['forked'] = size(root)
    for k, series in result['samples_ms'].items():
        result[k] = dict(median=statistics.median(series),
                         p95=sorted(series)[math.ceil(.95*len(series))-1])
        if n == 1000:
            check(result[k]['p95'] <= LIMIT[k], k)
    result['elapsed_s'] = round(clock()-start_all, 3)
    check(result['elapsed_s'] < 1800, 'trial timeout')
    return result


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--smoke', action='store_true')
    opt = parser.parse_args()
    TEMP.mkdir(parents=True, exist_ok=True)
    print(json.dumps(dict(protocol=POLICY, platform=platform.platform(),
                          python=platform.python_version(), git=subprocess.check_output(
                              ['git', '--version'], text=True).strip(),
                          libgit2=git.LIBGIT2_VERSION, pygit2=git.__version__,
                          sqlite=sqlite3.sqlite_version,
                          scripts={f.name: digest(f.read_text()) for f in
                                   (Path(__file__), Path(__file__).with_name('store.py'))})), flush=True)
    for n in ([100] if opt.smoke else POLICY['sizes']):
        for trial in range(1, 1+(1 if opt.smoke else POLICY['rounds'])):
            for backend in ('AB' if trial % 2 else 'BA'):
                with tempfile.TemporaryDirectory(dir=TEMP) as tmp:
                    print(json.dumps(run(Path(tmp), backend, n, trial)), flush=True)


if __name__ == "__main__":
    main()
