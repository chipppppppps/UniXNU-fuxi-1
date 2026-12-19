# merge.py <log> <name-substring> <out>: rebuild one shader library from every copy of it in a relay log, whichever function or launch sent it
import re,sys,base64,zlib
log,pat,out=sys.argv[1:];A={};H=set()
for l in open(log,'rb'):
    m=re.search(rb'web air (\S+) head bytes=(\d+) deflated=(\d+) parts=(\d+)',l)
    if m and pat.encode() in m[1]: H.add((int(m[2]),int(m[3]),int(m[4])))
    m=re.search(rb'web air (\S+) (\d+)/(\d+) ([A-Za-z0-9+/=]+)\s*$',l)
    if m and pat.encode() in m[1]:
        n,i=int(m[3]),int(m[2])
        if i==n-1 or len(m[4])==440: A.setdefault(n,{}).setdefault(i,set()).add(m[4])
print('heads',H)
for n,d in A.items():
    miss=[i for i in range(n) if i not in d];bad=[i for i in d if len(d[i])>1]
    print(n,'parts, missing',miss,'conflict',bad)
    if not miss and not bad:
        b=zlib.decompress(base64.b64decode(b''.join(next(iter(d[i])) for i in range(n))));open(out,'wb').write(b);print('wrote',out,len(b),b[:4])
