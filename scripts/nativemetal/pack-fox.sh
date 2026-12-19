#!/bin/zsh
# fuxi: put the NativeMetal bundle into the gpuaddon (addons/NativeAdrenoMetalNM.bundle) + TrustCache mod 6, repack as round $1
set -e; cd /Users/kerfand/UniXNU-Fuxi-iOS27; source ./env.sh; R=$1
S=UniXNU/out/fuxi/ios-27.0.1-24A446-v57ap/fuxi/payload/stage; P=$S/EFI/UniXNU/Payloads; mkdir -p backup/round$R
cp $P/kernel.macho.gpuaddon $P/kernel.macho.trustcache backup/round$R/
mkdir -p work/nm-ios/out-fox/NativeAdrenoMetal.bundle; cp work/nm-ios/out/NativeAdrenoMetal.bundle/Info.plist work/nm-ios/out-fox/NativeAdrenoMetal.bundle/; B=work/nm-ios/out-fox/NativeAdrenoMetal.bundle; cp work/nm-ios/out-fox/NativeAdrenoMetal $B/NativeAdrenoMetal; codesign --force --sign - --pagesize 4096 $B
rm -rf work/nm-ios/addon && mkdir -p work/nm-ios/addon && cp -R $B/. work/nm-ios/addon/
python3 UniXNU/scripts/addon-add-dir.py backup/round$R/kernel.macho.gpuaddon $P/kernel.macho.gpuaddon addons/NativeAdrenoMetalNM.bundle work/nm-ios/addon
H=$(codesign -dvvv work/nm-ios/addon/NativeAdrenoMetal 2>&1 | sed -n 's/^CDHash=//p'); echo "cdhash $H"
H=$H R=$R python3 - <<'PY'
import struct,os
P="UniXNU/out/fuxi/ios-27.0.1-24A446-v57ap/fuxi/payload/stage/EFI/UniXNU/Payloads/kernel.macho.trustcache"
tc=open(f"backup/round{os.environ['R']}/kernel.macho.trustcache","rb").read()
assert struct.unpack_from("<I",tc,0)[0]==7
o6=struct.unpack_from("<I",tc,4+6*4)[0]; assert struct.unpack_from("<I",tc,o6)[0]==2
uuid=tc[o6+4:o6+20]; cnt=struct.unpack_from("<I",tc,o6+20)[0]; raw=tc[o6+24:o6+24+cnt*24]; assert len(tc)==o6+24+cnt*24
h={raw[i:i+20]:raw[i:i+24] for i in range(0,len(raw),24)}
hb=bytes.fromhex(os.environ["H"]); h[hb]=hb+bytes([2,0,0,0])
open(P,"wb").write(tc[:o6]+struct.pack("<I",2)+uuid+struct.pack("<I",len(h))+b"".join(h[k] for k in sorted(h))); print("mod6",cnt,"->",len(h))
d=open(P.replace("trustcache","gpuaddon"),"rb").read(); print("total ok",struct.unpack_from("<Q",d,16)[0]==len(d))
PY

