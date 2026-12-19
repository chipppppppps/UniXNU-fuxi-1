# same shaders through the translator before and after a change: list every difference
import subprocess,sys,concurrent.futures as cf
jobs=[]
for p in sys.argv[1:]:
    for l in subprocess.run(['./nmt',p],capture_output=True,text=True).stdout.splitlines()[1:]:
        st,n=l.split(' ')[:2]
        if st in '012': jobs.append((p,n,'f' if st=='1' else 'x'))
def r(j):
    o=[subprocess.run([t,j[0],j[1],'d',j[2]],capture_output=True,text=True,errors='replace') for t in('./nmt-old','./nmt')]
    return j,o[0].stdout==o[1].stdout,o[0].stdout[:60].split('\n')[0],o[1].stdout[:60].split('\n')[0],o[1].returncode
same=0;ok=0
with cf.ThreadPoolExecutor(10) as ex:
    for j,s,a,b,rc in ex.map(r,jobs):
        same+=s;ok+=b.startswith('status 0')
        if not s: print('DIFF',j[0].split('/')[-1],j[1],'|',a,'|',b,rc)
print('shaders',len(jobs),'identical',same,'translated',ok)
