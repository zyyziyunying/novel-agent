"""Kill isolated child writers at observable transaction boundaries (T6)."""
import json
import os
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from store import Store, TEMP, LIMIT, check, digest

COUNT = 1000
TEXT = "第一章改为未拆信。"


def accept(s):
    return s.save("accept", 1, 1, TEXT, proposal="edit")


def child(folder, backend, phase):
    def barrier(point):
        if point == phase:
            print(point, flush=True)
            signal.pause()

    s = Store(folder, backend, barrier)
    if phase == 'restart':
        # Only signal readiness after a complete head audit and an actual write lock.
        s.sql('begin immediate')
        s.db.rollback()
        print('ready', flush=True)
        s.close()
        return
    vid = accept(s)
    print(f'ack:{vid}', flush=True)
    signal.pause()


def launch(folder, backend, phase):
    command = [sys.executable, '-B', __file__, str(folder), backend, phase]
    start = time.perf_counter()
    with subprocess.Popen(command, stdout=subprocess.PIPE, text=True) as p:
        try:
            check(select.select([p.stdout], [], [], 30)[0], 'child timeout')
            reply = p.stdout.readline().strip()
            elapsed = round((time.perf_counter()-start)*1000, 3)
            if phase == 'restart':
                check(reply == 'ready' and p.wait(timeout=30) == 0, reply)
                check(elapsed <= LIMIT['recovery'], elapsed)
                return elapsed
            check(reply == (f'ack:{COUNT+1}' if phase == 'ack' else phase), (phase, reply))
            p.kill()
            check(p.wait(timeout=30) == -signal.SIGKILL, 'kill failed')
        finally:
            if p.poll() is None:
                p.kill()


def verify(s, committed):
    head = s.head(1)
    check(head == (COUNT+1 if committed else 1), 'version')
    check(s.read(head) == (TEXT if committed else '第1章' + '信' * 1997), 'text')
    expected = 'accepted' if committed else 'pending'
    check(s.one("select status from proposals where id='edit'") == expected, 'proposal')
    check(s.one("select count(*) from pending") == 0, 'unfinished journal')
    check(s.one("select count(*) from events where request='accept'") == int(committed), 'receipt')
    check(s.one("select count(*) from tasks where state='pending' and stale_from=1") ==
          int(committed), 'missing or duplicate invalidation')
    for table in ('tasks', 'versions', 'events'):
        check(s.one('select count(*) from ' + table) == COUNT + int(committed), table)
    check(s.one("pragma integrity_check") == 'ok', 'integrity')
    check(s.one("pragma foreign_key_check") is None, 'foreign key')
    if s.repo is not None:
        latest = s.repo[s.ref("main")]
        check(latest.message.strip() == ("accept" if committed else str(COUNT)), 'git head')
        if committed:
            check(latest.parents[0].message.strip() == str(COUNT), 'duplicate Git revision')


def experiment(backend):
    with tempfile.TemporaryDirectory(dir=TEMP) as tmp:
        base = Path(tmp) / "fixed"
        s = Store(base, backend)
        for c in range(1, COUNT+1):
            s.save(str(c), c, None, f'第{c}章' + '信' * (1998-len(str(c))))
        with s.db:
            s.sql("update tasks set state='ready'")
            s.sql("insert into proposals values('edit','main',?,'pending')", (COUNT,))
        s.close()
        stages = ['before', 'transaction', 'before_reply', 'ack']
        if backend == 'B':
            stages += ['journal', 'git', 'committed']
        for phase in stages:
            with tempfile.TemporaryDirectory(dir=TEMP) as trial:
                work = Path(trial) / "work"
                shutil.copytree(base, work)
                launch(work, backend, phase)
                elapsed = launch(work, backend, "restart")
                s = Store(work, backend)
                committed = phase in ('committed', 'ack', 'before_reply')
                verify(s, committed)
                check(accept(s) == accept(s) == COUNT+1, 'replay')
                verify(s, True)
                s.close()
                second = launch(work, backend, "restart")
                s = Store(work, backend)
                verify(s, True)
                s.close()
                print(json.dumps(dict(backend=backend, chapters=COUNT, phase=phase,
                                      first='new' if committed else 'old',
                                      restart_ms=elapsed, second_ms=second,
                                      after_retry='one version, receipt and task',
                                      script=digest(Path(__file__).read_text()))), flush=True)


if __name__ == '__main__':
    if len(sys.argv) == 4:
        child(Path(sys.argv[1]), *sys.argv[2:])
    else:
        TEMP.mkdir(parents=True, exist_ok=True)
        for name in "AB":
            experiment(name)
