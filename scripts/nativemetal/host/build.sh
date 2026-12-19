#!/bin/zsh
set -e; cd /Users/kerfand/UniXNU-Fuxi-iOS27/work/nm-host; M=../../UniXNU/.cache/mesa-work; B=mesa; N=../ref/foxnm/cpp/air-to-nir
F=(-std=c++20 -O1 -g -DHAVE_FUNC_ATTRIBUTE_PACKED=1 -DNM_AIR_HAS_MESA=1 -DUTIL_ARCH_LITTLE_ENDIAN=1 -DUTIL_ARCH_BIG_ENDIAN=0 -DHAVE_PTHREAD=1 -DHAVE_TIMESPEC_GET=1 -DHAVE_STRUCT_TIMESPEC=1 -I$N/include -I$N/src)
for s in include src src/compiler src/compiler/nir src/freedreno src/freedreno/common src/freedreno/ir3; do F+=(-isystem $M/$s); done
for s in src src/compiler src/compiler/nir src/freedreno/ir3 src/freedreno/isa; do F+=(-isystem $B/$s); done
mkdir -p o; for s in mtlb_parser bitcode_reader air_metadata air_to_nir ir3_pipeline air_to_nir_cabi air_cache; do clang++ $F -c $N/src/$s.cpp -o o/$s.o & done; wait
clang++ $F nmt.cpp o/*.o $B/src/freedreno/ir3/libfreedreno_ir3.a $B/src/freedreno/isa/libir3encode.a $B/src/freedreno/isa/libir3decode.a $B/src/freedreno/common/libfreedreno_common.a $B/src/compiler/nir/libnir.a $B/src/compiler/isaspec/libisaspec.a $B/src/compiler/libcompiler.a $B/src/util/libmesa_util.a $B/src/c11/impl/libmesa_util_c11.a $B/src/util/libmesa_util_simd.a $B/src/util/blake3/libblake3.a -lz -framework CoreFoundation -o nmt
