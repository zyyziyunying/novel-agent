"""Deterministic S1 acceptance cases. Never read an author's workspace."""
import json
import tempfile
import time
from pathlib import Path

from store import TEMP, Conflict, Damaged, Store, check, digest, filename, git, patch


def rejects(error, operation):
    try:
        operation()
    except error as exc:
        return str(exc)
    raise AssertionError(f'expected {error.__name__}')


def validate_nodes(work_id, chapters, nodes):
    # Evidence follows the shared UTF-16 offset convention, including surrogate pairs.
    visited = set()
    for node in nodes:
        key, owner, parent, ch, version, start, end, evidence = node
        if (owner != work_id or key in visited or
                (parent is not None and parent not in visited)):
            raise Conflict('wrong work, cycle or missing parent')
        if (ch, version) not in chapters:
            raise Conflict('missing version')
        raw = chapters[ch, version].encode('utf-16-le')
        if not (0 <= start < end <= len(raw)//2 and
                raw[start*2:end*2] == evidence.encode('utf-16-le')):
            raise Conflict('invalid evidence')
        visited.add(key)


def contracts():
    chapters = {(1, 1): '📚信封'}
    good = ('n1', 'w', None, 1, 1, 2, 4, '信封')
    validate_nodes('w', chapters, [good])
    result = {}
    for label, position, value in [('foreign', 1, 'other'), ('cycle', 2, 'n1'),
                                   ('missing', 4, 2), ('bounds', 6, 20),
                                   ('surrogate', 5, 1), ('forged', 7, '信纸')]:
        bad = list(good)
        bad[position] = value
        result[label] = rejects(Conflict, lambda: validate_nodes('w', chapters, [bad]))
    return result


def require_continuation(s):
    if s.one("select 1 from tasks where state='pending'"):
        raise Conflict("stale")
    if s.get('review', 'pending'):
        raise Conflict("review")
    if s.get('memory', 'source') != [s.head(c) for c in range(1, 4)]:
        raise Conflict("source")


def earlier_edit(s, fact):
    # Known dependencies only. No claim about automated semantic inference.
    for c, text in enumerate(['已拆信，推开木们。', '向阿岚转述。', '阿岚调查。'], 1):
        s.save(f'first-{c}', c, None, text)
    s.meta('memory', 'source', [1, 2, 3])
    s.meta('dependency', '1', [2, 3])
    with s.db:
        s.sql("update tasks set state='ready'")
        s.sql("insert into proposals values ('old','main',3,'pending')")
    require_continuation(s)
    vid = s.save("edit", 1, 1, "未拆信，推开木们。" if fact else "已拆信，推开木门。")
    check(rejects(Conflict, lambda: require_continuation(s)) == 'stale', 'pending')
    check(rejects(Conflict, lambda: s.save('old-accept', 4, None, '下一章', proposal='old'))
          == 'source', 'stale proposal')
    affected = s.get('dependency', '1') if fact else []
    s.meta('review', 'pending', affected)
    s.save("restore", 1, vid, restore=1)
    with s.db:
        s.sql("update tasks set state='ready'")
    if fact:
        check(rejects(Conflict, lambda: require_continuation(s)) == 'review', 'review')
        s.meta('review', 'pending', [])
    require_continuation(s)
    check(s.head(2) == 2 and s.head(3) == 3 and s.head(4) is None, 'other chapters')
    return affected


def version_test(s):
    initial = '📚雨夜，来客敲门。\n重复。\n重复。\n结尾。'
    versions = [initial.replace("来客", f"第{i}位来客") for i in range(1, 12)]
    for i, text in enumerate(versions, 1):
        s.save(f'save-{i}', 1, s.head(1), text)
    other = s.save('other', 2, None, '第二章')
    for lo, hi in [(1, 6), (6, 11), (1, 11), (11, 1)]:
        check(patch(versions[lo-1], s.diff(lo, hi)) == versions[hi-1], 'compare')
    clock = time.perf_counter()
    original = s.save('restore', 1, 11, restore=1)
    elapsed = round((time.perf_counter()-clock)*1000, 4)
    check(s.read(original) == versions[0] and s.head(1) == 1, 'restore v1')
    text = s.read(original).replace('敲门', '叩门')
    new = s.save('author', 1, original, text)
    check(s.sql('select number,parent from versions where id=?', (new,)).fetchone()
          == (12, 1), 'v12 parent')
    check(s.read(11) == versions[-1] and s.head(2) == other, 'v11 and other')
    check(s.read(new).replace('叩门', '敲门') == versions[0], 'range')
    # Saving the same content under a new version must reuse its object.
    s.reads = 0
    duplicate = s.save('same-text', 1, new, initial.replace('来客', '第1位来客'))
    save_reads = s.reads
    check(save_reads <= 1 and duplicate != original, 'unrelated chapter loaded')
    if s.repo is not None:
        def blob_id(vid):
            oid = s.one('select origin from versions where id=?', vid)
            return s.repo[oid].tree[filename(1)].id
        check(blob_id(original) == blob_id(duplicate), 'duplicate Git blob')
    else:
        check(s.one('select count(*) from objects') == 13, 'duplicate SQLite object')
    s.reads = 0
    check(s.read(duplicate) == versions[0] and s.reads == 1, 'history scope')
    s.reads = 0
    before = s.db.total_changes
    s.meta("description", "ref", "整理邮戳")
    check(s.reads == 0 and s.db.total_changes-before == 1, 'metadata touched body')
    return dict(restore_ms=elapsed, restored=1, next_number=12, comparisons=4,
                same_text_reused=True, save_body_reads=save_reads,
                history_body_reads=1, metadata_body_reads=s.reads)


def retry_test(s):
    old = s.save('seed', 1, None, '正文')
    with s.db:
        s.sql("insert into proposals values ('edit','main',1,'pending')")
    accepted = s.save('r', 1, old, '稿甲', proposal='edit')
    check(rejects(Conflict, lambda: s.save('other', 1, old, '稿乙')) == 'version', 'stale')
    check(rejects(Conflict, lambda: s.save('r', 1, old, '稿乙')) == 'request', 'reuse')
    check(s.save('r', 1, old, '稿甲', proposal='edit') == accepted, 'receipt')
    check(s.read(s.head(1)) == '稿甲' and s.one("select count(*) from events") == 2,
          'lost update')
    check(s.one("select count(*) from proposals where status='accepted'") == 1 and
          s.one('select count(*) from tasks') == 2, 'repeat decision')
    return dict(replays=1, rejected=2, decisions=1)


def migrate(source, folder, backend, interrupt=False):
    # Preserve arbitrary historical protocol fields in an archive. Split out
    # actual chapter versions into the candidate stores, then round-trip both.
    data = json.loads(source.read_text())
    check(data['schemaVersion'] == 2, 'format')
    staging = folder / 'stage'
    for index, work in enumerate(data['works']):
        s = Store(staging / str(index), backend)
        for ch in work['chapters']:
            previous = None
            mapping = {}
            for version in ch['versions']:
                previous = s.save(version['id'], ch['number'], previous, version.pop('body'))
                version['stored'] = previous
                mapping[version['id']] = previous
            if previous != mapping[ch['head']]:
                s.save('restore-' + ch['id'], ch['number'], previous, restore=mapping[ch['head']])
        s.meta('archive', 'work', work)
        s.close()
        if interrupt:
            raise InterruptedError('half imported')
    catalog = Store(staging / 'catalog', 'A')
    catalog.meta('archive', 'catalog', {**data, 'works': [w['id'] for w in data['works']]})
    catalog.close()
    check(export(staging, backend) == json.loads(source.read_text()), 'pre-switch audit')
    staging.rename(folder / 'active')


def export(folder, backend):
    catalog = Store(folder / 'catalog', 'A')
    data = catalog.get('archive', 'catalog')
    catalog.close()
    for i, work_id in enumerate(data['works']):
        s = Store(folder / str(i), backend)
        work = s.get('archive', 'work')
        check(work['id'] == work_id, work_id)
        for ch in work['chapters']:
            for v in ch['versions']:
                vid = v.pop('stored')
                v['body'] = s.read(vid)
                if v['id'] == ch['head']:
                    check(s.head(ch['number']) == vid, 'wrong migrated head')
        s.close()
        data['works'][i] = work
    return data


def migration_test(folder, backend, sample):
    original = (TEMP / f'{sample}.json').read_bytes()
    source = folder / 'backup.json'
    folder.mkdir()
    source.write_bytes(original)
    rejects(InterruptedError, lambda: migrate(source, folder, backend, True))
    check(not (folder/'active').exists() and source.read_bytes() == original, 'rollback')
    (folder/'stage').rename(folder/'incomplete')
    migrate(source, folder, backend)
    data = export(folder / 'active', backend)
    check(data == json.loads(original) and source.read_bytes() == original, 'roundtrip')
    check(data['works'][0]['knowledgeLinks'] != data['works'][1]['knowledgeLinks'], 'pins')
    check(data['works'][0]['discussions'][0]['turns'][-1]['errorCode'] == 'interrupted',
          'interruption')
    return dict(works=len(data['works']), receipts=len(data['receipts']),
                equal=True, backup_preserved=True, sample=digest(original.decode()))


def damage_test(folder, backend):
    s = Store(folder, backend)
    s.save('initial', 1, None, '原文')
    s.save('later', 1, 1, '新版')
    first = s.one('select origin from versions where id=1')
    if backend == 'A':
        with s.db:
            s.sql("delete from objects where key=?", (digest('新版'),))
    s.close()
    outcomes = {}
    if backend == 'B':
        file = folder / 'markdown/0000/000001.md'
        file.write_text('外部修改')
        outcomes['external'] = rejects(Damaged, lambda: Store(folder, backend))
        check(file.read_text() == '外部修改', 'overwrote external change')
        file.write_text('新版')
        repo = Store(folder, backend)
        tip = repo.ref('main')
        repo.repo.references['refs/heads/main'].set_target(first)
        repo.close()
        outcomes['divergence'] = rejects(Damaged, lambda: Store(folder, backend))
        # Simulate loss of the referenced commit in this disposable loose-object repo.
        isolated = git.Repository(folder / 'book.git')
        isolated.references['refs/heads/main'].set_target(tip)
        isolated.free()
        obj = folder / 'book.git/objects' / tip[:2] / tip[2:]
        obj.rename(folder / 'unavailable')
    outcomes['missing'] = rejects(Damaged, lambda: Store(folder, backend))
    check(all('damage' in detail for detail in outcomes.values()), outcomes)
    return outcomes


def main():
    TEMP.mkdir(parents=True, exist_ok=True)
    result = {'contracts': contracts(), 'script': digest(Path(__file__).read_text())}
    for b in 'AB':
        with tempfile.TemporaryDirectory(dir=TEMP) as tmp:
            path = Path(tmp)
            report = result[b] = {}
            for label, fn in [('T2', version_test), ('T3-typo', lambda s: earlier_edit(s, False)),
                              ('T3-fact', lambda s: earlier_edit(s, True)), ('T5', retry_test)]:
                s = Store(path / label, b)
                report[label] = fn(s)
                s.close()
            for variant in ['legacy', 'extended']:
                report[variant] = migration_test(path / variant, b, variant)
            report['T7'] = damage_test(path / 'damage', b)
    print(json.dumps(result, indent=2, ensure_ascii=False))


if __name__ == "__main__":
    main()
