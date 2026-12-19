// host check: AIR -> NIR/IR3 with the same translator the phone runs. nmt <metallib|bitcode> [function] [n|d|b]
#include "air_to_nir/air_to_nir_cabi.h"
#include <cstdio>
#include <cstring>
#include <fstream>
#include <iterator>
#include <vector>
int main(int c, char **v) {
    std::ifstream f(v[1], std::ios::binary); std::vector<uint8_t> d((std::istreambuf_iterator<char>(f)), {});
    const bool lib = d.size() > 4 && !memcmp(d.data(), "MTLB", 4);
    if (c < 3) {NmAirFunctionDesc *fn = nullptr; uint32_t n = 0; printf("status %d\n", nm_air_metallib_list_functions(d.data(), d.size(), 0, &fn, &n)); for (uint32_t i = 0; i < n; ++i) printf("%u %s %llu\n", fn[i].stage, fn[i].name, (unsigned long long)fn[i].bitcode_size); return 0;}
    const bool frag = c > 4 && v[4][0] == 'f';
    NmAirCompiler *k = nullptr; nm_air_compiler_create(NM_AIR_CHIP_ADRENO_740, &k);
    NmAirCompileRequest q{}; if (lib) {q.metallib_bytes = d.data(); q.metallib_size = d.size();} else {q.bitcode_bytes = d.data(); q.bitcode_size = d.size();}
    q.function_name = strcmp(v[2], "-") ? v[2] : nullptr; const char *m = c > 3 ? v[3] : "b";
    q.flags = NM_AIR_FLAG_ALLOW_FP16 | NM_AIR_FLAG_BINDLESS | NM_AIR_FLAG_TIER2_ARGBUF | NM_AIR_FLAG_SINGLE_SAMPLE | (frag ? NM_AIR_FLAG_FS_DESC_SET_1 : 0) | NM_AIR_FLAG_CAPTURE_DISASM | NM_AIR_FLAG_CAPTURE_NIR;
    NmAirCompiledShader s{}; NmAirStatus r = nm_air_compile(k, &q, &s);
    printf("status %d %s\n", r, s.error_detail_utf8 ? s.error_detail_utf8 : "");
    if (r) return 1;
    if (*m != 'd') puts(s.nir_utf8 ? s.nir_utf8 : "-"); if (*m != 'n') puts(s.disasm_utf8 ? s.disasm_utf8 : "-");
    for (uint32_t i = 0; i < s.reflection.binding_count; ++i) {auto &b = s.reflection.bindings[i]; printf("bind kind=%u idx=%u slot=%u size=%u %s\n", b.kind, b.metal_index, b.desc_slot, b.type_size, b.name);}
    for (uint32_t i = 0; i < s.reflection.input_count; ++i) {auto &b = s.reflection.inputs[i]; printf("in loc=%u slot=%u reg=%x inloc=%u mask=%x half=%u flat=%u %s\n", b.location, b.slot, b.regid, b.inloc, b.compmask, b.half, b.flat, b.name);}
    for (uint32_t i = 0; i < s.reflection.output_count; ++i) {auto &b = s.reflection.outputs[i]; printf("out loc=%u slot=%u reg=%x mask=%x half=%u %s\n", b.location, b.slot, b.regid, b.compmask, b.half, b.name);}
    for (uint32_t i = 0; i < s.reflection.ubo_range_count; ++i) {auto &b = s.reflection.ubo_ranges[i]; printf("ubo bind=%u set=%u %u..%u -> %u\n", b.binding, b.desc_set, b.start_bytes, b.end_bytes, b.dst_offset_bytes);}
    for (uint32_t i = 0; i < s.reflection.inline_sampler_count; ++i) {auto &b = s.reflection.inline_samplers[i]; printf("samp slot=%u addr=%u,%u mag=%u min=%u unnorm=%u\n", b.desc_slot, b.address_s, b.address_t, b.mag_filter, b.min_filter, b.unnormalized_coords);}
    for (uint32_t i = 0; i < s.reflection.num_sampler_prefetch; ++i) {auto &b = s.reflection.sampler_prefetch[i]; printf("prefetch src=%u samp=%u tex=%u dst=%u wr=%x half=%u\n", b.src, b.samp_bindless_id, b.tex_bindless_id, b.dst, b.wrmask, b.half_precision);}
}
