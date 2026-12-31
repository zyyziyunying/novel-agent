"""Exercise the archive verifier against in-memory copies, without editing a run."""
import contextlib
import copy
import io

import verify as archive


class Sample:
    def __init__(self, rows):
        self.rows = copy.deepcopy(rows)

    def read_text(self):
        return ''.join(archive.encode(row)+'\n' for row in self.rows)


def expect_rejection(study, rows, edits):
    expected = archive.digest(rows)
    with contextlib.redirect_stdout(io.StringIO()):
        # Use the same serialization in the positive control. Rejecting every
        # input, including a correct one, must never pass these checks.
        study(Sample(rows))
        for name, mutate in edits.items():
            sample = Sample(rows)
            mutate(sample.rows)
            assert archive.digest(sample.rows) != expected, name
            try:
                study(sample)
            except AssertionError:
                continue
            raise AssertionError(f'accepted altered record: {name}')
    assert archive.digest(rows) == expected
    print('PASS', study.__name__, len(edits), 'altered copies rejected')


def replace(value, *path):
    def mutate(rows):
        target = rows
        for key in path[:-1]:
            target = target[key]
        target[path[-1]] = value
    return mutate


def overrun(rows):
    for frame in rows[6]['split']['frames']:
        frame[9] = 10001


def main():
    matrix, special, author = (archive.read(archive.HERE/(name+'.jsonl'))
                               for name in ('matrix','special','author'))
    stopped = next(i for i, row in enumerate(matrix) if row['split']['result']=='inputLimit')
    expect_rejection(archive.matrix, matrix, {
        'source': replace('wrong',0,'probes'),
        'wire': replace('wrong',0,'direct','last','wire'),
        'missing citation': replace([],0,'direct','last','response','refs'),
        'false claim': replace('林舟亲眼看见。',0,'direct','last','response','text'),
        'lost dependency': replace(1,0,'direct','frames',-1,6),
        'overlap': replace([[2,10],[9,14]],0,'direct','last','ranges'),
        'short run': replace(3,0,'direct','delivered'),
        'proof': replace('wrong',0,'split','proof'),
        'underreported input': replace(77,0,'direct','frames',0,0),
        'free observation': replace(0,0,'direct','frames',0,8),
        'additional read': replace(1,0,'split','reread','attempts'),
        'balance reset': replace(20000000,0,'split','last','balance'),
        'changed peak': replace(999,12,'direct','peak'),
        'probe time': replace(-1,0,'probeUs',0,0),
        'build P95': overrun,
        'missing run': lambda rows: rows.pop(-6),
        'missing frame': lambda rows: rows[0]['split']['frames'].pop(),
        'answer on refusal': replace(matrix[0]['split']['last']['response'],stopped,'split','last','response'),
        'charge refused frame': replace(sum(f[0] for f in matrix[stopped]['split']['frames']),
                                        stopped,'split','total'),
    })
    expect_rejection(archive.special, special, {
        'version change': replace('v3',2,'pin','version'),
        'wider range': replace(650,2,'pin','end'),
        'early recall': replace(68,2,'at'),
        'free recall': replace(0,2,'reread','units'),
        'missed correction': replace([],4,'changed'),
        'reversed decision': replace(True,8,'uses',0,'adopt'),
        'wrong owner': replace('r1',8,'owners',0),
        'dispatch after correction': replace(1,9,'calls'),
        'dispatch over cap': replace(1,10,'calls'),
        'unbilled failure': replace(0,11,'costs',-1,'attempts'),
    })
    expect_rejection(archive.BASE['author'], author, {
        'unauthorized draft': replace(1,5,'drafts'),
        'lost memory': replace([101,100,100],7,'coverage'),
        'missing restart': lambda rows: rows.pop(),
    })


if __name__=='__main__':
    main()
