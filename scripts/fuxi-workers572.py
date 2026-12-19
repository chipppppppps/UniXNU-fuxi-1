"""Analyze a benchmark-only serial capture, split by FPS reports."""
import re
import sys
from pathlib import Path
from statistics import median

def analyze(part, gesture):
    rows = re.findall(r'\[ui571\] (\d+) (\d+).*',part)
    streams = re.findall(r'\[pace560\] swap ([0-6-]+)',part)
    sync = re.findall(r'\[sync572\] (.*)',part)
    if not rows or not streams or not sync:
        raise ValueError(f'incomplete gesture {gesture}')
    print(gesture, sync[-1].strip())
    swaps = streams[-1]
    samples = [(int(t), int(s)) for t,s in rows]
    workers = re.findall(r'\[worker572\] ([01]) (\d+) (\d+) ([0-4]+) ([^\r\n]*)', part)
    for p,tid,cpu,states,name in workers:
        if len(states)!=len(samples):
            print(f'skipped gesture {gesture}: {len(rows)} timestamps, {len(states)} worker samples')
            return
    for group in re.finditer(r'4{4,}',swaps):
        tail = [i for i,(_,s) in enumerate(samples) if group.start()<=s<group.end()]
        if len(tail)<2:
            continue
        print('tail_us',samples[tail[0]][0],samples[tail[-1]][0])
        for p,tid,cpu,states,name in sorted(workers,key=lambda w:-int(w[2])):
            def activity(indices):
                times = [samples[i][0] for i in indices if states[i] in '234']
                return (len(times), round(median(b-a for a,b in zip(times,times[1:]))/1000,2) if len(times)>1 else None)
            early=activity(i for i,(t,s) in enumerate(samples) if 100000<=t<450000)
            late=activity(tail)
            if late[0] or early[0]>=4:
                print(('SB','BB')[int(p)],tid,cpu,early,late,name)

if __name__=='__main__':
    parts=Path(sys.argv[1]).read_bytes().decode('latin1').split('[fps522]')[:-1]
    for gesture,part in enumerate(parts):
        analyze(part, gesture)
