# log -> AIR files: undump.py <log> <outdir>
import re,sys,base64,zlib,collections,os
t=open(sys.argv[1],'rb').read().decode('latin1'); P=collections.defaultdict(dict); N={}
for m in re.finditer(r'(\w[\w.-]*)\[\d+\] fuxi-web air (\S+) (\d+)/(\d+) ([A-Za-z0-9+/=]+)',t): k=(m[1],m[2]); P[k][int(m[3])]=m[5]; N[k]=int(m[4])
for k,n in N.items():
    miss=[i for i in range(n) if i not in P[k]]
    if miss: print(k,'missing',miss,'of',n); continue
    try: d=zlib.decompress(base64.b64decode(''.join(P[k][i] for i in range(n))))
    except Exception as e: print(k,'bad',e); continue
    f=os.path.join(sys.argv[2],k[0]+'_'+re.sub(r'\W','_',k[1])+'.air'); open(f,'wb').write(d); print(f,len(d),d[:4])
