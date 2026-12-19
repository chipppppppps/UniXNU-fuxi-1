#!/usr/bin/env python3
"""Fetch the production Xiaomi 13 a740_zap.mbn without storing it in the repo.

The pinned blob (12088 bytes, sha256 TARGET) is the odm/firmware/a740_zap.*
set from the official OS3.0.308.0.WMCCNXM OTA. Only ~3.3 MB is downloaded
via HTTP Range requests into the OTA payload. If FUXI_A740_ZAP_MBN_B64 is
set and matches the pin it is used instead; a mismatching secret is ignored
in favour of the OTA fetch. Usage: fetch-a740-zap.py <output-path>
"""
import base64, os, pathlib, urllib.request, struct, lzma, bz2, hashlib, sys
OTA_URL = "https://cdnorg.d.miui.com/OS3.0.308.0.WMCCNXM/fuxi-ota_full-OS3.0.308.0.WMCCNXM-user-16.0-fe3bcb77ce.zip"
TARGET="4d6dc27cd353e5833e18c7566e0d7f8d91e2357eb99dac1ff4915d7a581ed587"
class RangeFile:
    def __init__(self,url):
        self.url=url; self.downloaded=0
        req=urllib.request.Request(url,headers={"Range":"bytes=0-0"})
        with urllib.request.urlopen(req) as r:
            cr=r.headers.get("Content-Range","")
            self.total=int(cr.split("/")[-1]); r.read()
    def read(self,start,length):
        req=urllib.request.Request(self.url,headers={"Range":f"bytes={start}-{start+length-1}"})
        with urllib.request.urlopen(req) as r:
            assert r.status==206, (r.status,self.url)
            d=r.read(); self.downloaded+=len(d); return d
def varint(buf,pos):
    result=0;shift=0
    while True:
        b=buf[pos];pos+=1;result|=(b&0x7f)<<shift
        if not b&0x80:break
        shift+=7
    return result,pos
def parse(buf):
    pos=0;fields=[]
    while pos<len(buf):
        key,pos=varint(buf,pos);num=key>>3;wt=key&7
        if wt==0: v,pos=varint(buf,pos)
        elif wt==2: l,pos=varint(buf,pos);v=buf[pos:pos+l];pos+=l
        elif wt==5: v=buf[pos:pos+4];pos+=4
        elif wt==1: v=buf[pos:pos+8];pos+=8
        else: raise ValueError(wt)
        fields.append((num,wt,v))
    return fields
def payload_info(rf):
    tail=rf.read(rf.total-131072,131072)
    idx=tail.rfind(b'PK\x05\x06'); eocd=tail[idx:idx+22]
    _,_,_,_,entries,cd_size,cd_off,_=struct.unpack('<IHHHHIIH',eocd)
    if cd_off==0xFFFFFFFF or entries==0xFFFF:
        loc=tail.rfind(b'PK\x06\x07'); z64_off=struct.unpack_from('<Q',tail,loc+8)[0]
        z64=rf.read(z64_off,56)
        entries,cd_size,cd_off=struct.unpack_from('<QQQ',z64,32)
    cd=rf.read(cd_off,cd_size); pos=0; files={}
    while pos<len(cd):
        f=struct.unpack_from('<IHHHHHHIIIHHHHHII',cd,pos)
        method,comp,uncomp,namelen,extralen,commentlen,localoff=f[4],f[8],f[9],f[10],f[11],f[12],f[16]
        name=cd[pos+46:pos+46+namelen].decode(); extra=cd[pos+46+namelen:pos+46+namelen+extralen]
        ep=0
        while ep+4<=len(extra):
            tag,sz=struct.unpack_from('<HH',extra,ep);val=extra[ep+4:ep+4+sz]
            if tag==1:
                vp=0
                if uncomp==0xFFFFFFFF: uncomp=struct.unpack_from('<Q',val,vp)[0];vp+=8
                if comp==0xFFFFFFFF: comp=struct.unpack_from('<Q',val,vp)[0];vp+=8
                if localoff==0xFFFFFFFF: localoff=struct.unpack_from('<Q',val,vp)[0];vp+=8
            ep+=4+sz
        files[name]=(method,comp,uncomp,localoff); pos+=46+namelen+extralen+commentlen
    method,comp,uncomp,localoff=files["payload.bin"]
    lh=rf.read(localoff,30); nl,el=struct.unpack_from('<HH',lh,26)
    data_start=localoff+30+nl+el
    hdr=rf.read(data_start,24); assert hdr[:4]==b'CrAU'
    major,manifest_size,meta_sig=struct.unpack_from('>QQI',hdr,4)
    manifest=rf.read(data_start+24,manifest_size)
    blob_start=data_start+24+manifest_size+meta_sig
    parts={}
    for num,wt,v in parse(manifest):
        if num!=13: continue
        name=None;ops=[]
        for n,w,val in parse(v):
            if n==1: name=val.decode()
            elif n==8:
                op={}
                for nn,ww,vv in parse(val):
                    if nn in (4,6):
                        ext={en:ev for en,ew,ev in parse(vv)}; op.setdefault(nn,[]).append(ext)
                    elif ww==0: op[nn]=vv
                    else: op[nn]=len(vv)
                ops.append(op)
        parts[name]=ops
    return blob_start,parts
class PartitionReader:
    def __init__(self,rf,blob_start,ops):
        self.rf=rf;self.blob=blob_start;self.ops=ops;self.cache={}
        self.block_map={}
        for i,o in enumerate(ops):
            for ext in o.get(6,[]):
                for b in range(ext[1],ext[1]+ext[2]): self.block_map[b]=i
    def op_data(self,i):
        if i in self.cache: return self.cache[i]
        o=self.ops[i];typ=o[1]
        if typ==6: data=b""
        else:
            raw=self.rf.read(self.blob+o.get(2,0),o.get(3,0))
            data=raw if typ==0 else bz2.decompress(raw) if typ==1 else lzma.decompress(raw)
        self.cache[i]=data;return data
    def read_block(self,b):
        i=self.block_map[b];o=self.ops[i];pos=0
        for ext in o[6]:
            if ext[1]<=b<ext[1]+ext[2]: pos+=(b-ext[1])*4096;break
            pos+=ext[2]*4096
        return self.op_data(i)[pos:pos+4096]
    def read(self,off,length):
        out=bytearray()
        while length>0:
            b,within=off//4096,off%4096;take=min(length,4096-within)
            out+=self.read_block(b)[within:within+take];off+=take;length-=take
        return bytes(out)
class Erofs:
    def __init__(self,reader):
        self.r=reader; blk=reader.read_block(0); sb=blk[1024:]
        assert sb[:4]==bytes.fromhex('e2e1f5e0'), sb[:4].hex()
        self.blkszbits=sb[12]; self.root_nid=struct.unpack_from('<H',sb,14)[0]
        self.meta_blk=struct.unpack_from('<I',sb,40)[0]
    def inode(self,nid):
        off=self.meta_blk*4096+nid*32; raw=self.r.read(off,64)
        i_format,xattr,mode=struct.unpack_from('<HHH',raw,0)
        version=i_format&1;layout=(i_format>>1)&7
        if version==0:
            size=struct.unpack_from('<I',raw,8)[0];u=struct.unpack_from('<I',raw,16)[0];isz=32
        else:
            size=struct.unpack_from('<Q',raw,8)[0];u=struct.unpack_from('<I',raw,16)[0];isz=64
        return dict(nid=nid,off=off,layout=layout,xattr=xattr,mode=mode,size=size,u=u,isz=isz)
    def data(self,ino):
        size,layout=ino['size'],ino['layout']
        if layout==0: return self.r.read(ino['u']*4096,size)
        if layout==2:
            xsz=0 if ino['xattr']==0 else 12+(ino['xattr']-1)*4
            inline=ino['off']+ino['isz']+xsz
            if size<=4096: return self.r.read(inline,size)
            head=size//4096
            return self.r.read(ino['u']*4096,head*4096)+self.r.read(inline,size-head*4096)
        raise NotImplementedError(f"layout {layout} size {size}")
    def listdir(self,ino):
        data=self.data(ino);entries=[]
        for s in range(0,len(data),4096):
            blk=data[s:s+4096]
            if len(blk)<12:break
            first_nameoff=struct.unpack_from('<H',blk,8)[0]
            if first_nameoff==0:continue
            count=first_nameoff//12
            for i in range(count):
                nid,nameoff,ftype=struct.unpack_from('<QHB',blk,i*12)
                end=struct.unpack_from('<H',blk,(i+1)*12+8)[0] if i+1<count else len(blk)
                name=blk[nameoff:end].split(b'\x00')[0].decode(errors='replace')
                entries.append((name,nid,ftype))
        return entries
def extract_zap(url):
    rf=RangeFile(url); blob,parts=payload_info(rf)
    if "odm" not in parts: raise ValueError("no odm partition "+str(list(parts)))
    reader=PartitionReader(rf,blob,parts["odm"]); fs=Erofs(reader)
    # root entries values nid; listdir returns tuples, rebuild
    root_entries={n:nid for n,nid,t in fs.listdir(fs.inode(fs.root_nid))}
    fw_entries={n:nid for n,nid,t in fs.listdir(fs.inode(root_entries["firmware"]))}
    blobs={}
    for ext in ("b00","b01","b02","mdt"):
        name=f"a740_zap.{ext}"; ino=fs.inode(fw_entries[name]); blobs[ext]=fs.data(ino)
    out=bytearray(12088);out[0:len(blobs['b00'])]=blobs['b00'];out[4096:4096+len(blobs['b01'])]=blobs['b01'];out[8192:8192+len(blobs['b02'])]=blobs['b02']
    return bytes(out),rf.downloaded,blobs
if __name__ == "__main__":
    dest = sys.argv[1]
    blob = None
    raw = os.environ.get("FUXI_A740_ZAP_MBN_B64", "").strip()
    if raw:
        try:
            cand = base64.b64decode(raw)
            if len(cand) == 12088 and hashlib.sha256(cand).hexdigest() == TARGET:
                blob = cand
                print("Using FUXI_A740_ZAP_MBN_B64 secret (matches pin)")
            else:
                print("FUXI_A740_ZAP_MBN_B64 secret does not match pin; fetching from official OTA instead")
        except Exception as e:
            print(f"Ignoring undecodable FUXI_A740_ZAP_MBN_B64 secret: {e}")
    if blob is None:
        blob, downloaded, _ = extract_zap(OTA_URL)
        print(f"Fetched a740_zap from official Xiaomi OTA ({downloaded} bytes downloaded)")
    h = hashlib.sha256(blob).hexdigest()
    if len(blob) != 12088 or h != TARGET:
        raise SystemExit(f"a740_zap mismatch: got {len(blob)} bytes sha256={h}, want 12088 bytes sha256={TARGET}")
    out = pathlib.Path(dest)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_bytes(blob)
    print(f"Verified fuxi a740_zap.mbn ({len(blob)} bytes, sha256={h[:16]}...) -> {dest}")
