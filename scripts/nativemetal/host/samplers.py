# every constexpr sampler in a set of metallibs: old form (global of two i64) and new form (inttoptr constant)
import sys,subprocess,re,os,collections,tempfile
old=collections.defaultdict(set);new=collections.defaultdict(set)
t=tempfile.mkdtemp()
for p in sys.argv[1:]:
    d=open(p,'rb').read();i=0;k=0
    while (i:=d.find(b'\xde\xc0\x17\x0b',i))>=0 and k<900:
        import struct
        off,sz=struct.unpack_from('<II',d,i+8);b=d[i:i+off+sz];i+=max(off+sz,4);k+=1
        f=t+'/a.bc';open(f,'wb').write(b);o=subprocess.run(['llvm-dis','-o','-',f],capture_output=True,text=True,errors='replace').stdout
        n=os.path.basename(p)
        for m in re.finditer(r'@(__air_sampler_state\S*) = .*?\[2 x i64\] (.*?)(, align|$)',o,re.M): old[m[2]].add(n)
        for m in re.finditer(r'(air\.\w*sample\w*|air\.\w*gather\w*|air\.\w+)\.?[\w.]*\([^\n]*?inttoptr \(i64 (-?\d+) to ptr addrspace\(2\)\)',o): new[int(m[2])&(2**64-1)].add(n+':'+m[1][:28])
for a,s in old.items():
    v=[int(x)&(2**64-1) for x in re.findall(r'i64 (-?\d+)',a)];print('old',[hex(x) for x in v],sorted(s)[:3])
for a,s in sorted(new.items()): print('new',hex(a),sorted(s)[:4])
