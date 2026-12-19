"""Analyze a gesture trace captured with USB swipe 32762 1 0 0 0. Disable with 32762 0 0 0 0.
Each [ui571] row has elapsed us, validated swap count, then two sets of
thread ID, hex (wait hint << 8 | state), cumulative CPU us and context switches.
The first registered thread is used as a main-thread proxy. No worker stacks are sampled."""
import sys
import re,collections
from pathlib import Path
data=Path(sys.argv[1]).read_bytes().decode('latin1')
parts=data.split('[fps522]')[:-1]
print('gestures',len(parts))
for i,part in enumerate(parts):
 rows=[]
 for ln in re.findall(r'\[ui571\] ([0-9a-f ]+)',part):
  fields=ln.split()
  if len(fields)==10:rows.append([int(x,16 if j in (3,7) else 10) for j,x in enumerate(fields)])
 s=re.findall(r'\[pace560\] swap ([0-6-]+)',part)
 if not s or not rows:print('missing',i);continue
 segments=list(re.finditer('4{4,}',s[-1]))
 print(i,len(rows),s[-1],flush=True)
 for match in segments:
  # counter k spans interval before swap k+1
  r=[a for a in rows if match.start()<=a[1]<match.end()]
  if len(r)<2:continue
  print('  interval',r[0][0],r[-1][0])
  for j in (2,6):
   valid=[a for a in r if a[j]]
   if len(valid)<2 or valid[0][j]!=valid[-1][j]:continue
   a,b=valid[0],valid[-1]
   print('SB' if j==2 else 'BB',len(valid),collections.Counter(hex(x[j+1]) for x in valid), 'cpu_us',(b[j+2]-a[j+2])%2**32,'csw',b[j+3]-a[j+3])
