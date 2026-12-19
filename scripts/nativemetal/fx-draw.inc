// fuxi r412/r413 probe (Douyin / bilibili video flashes in one colour): what the draws that sample a video-sized texture are given.
// Two draws of every pipeline and one in 600 after that, at most 240 lines per process; geometry and texture facts only.
#define FXDRAW(...) do {if (sLines.fetch_add(1u) < 240u) os_log_error(OS_LOG_DEFAULT, "fuxi-web draw " __VA_ARGS__);} while (0)
static void fx_draw_probe(NMV2RenderCommandEncoder *enc, const NmV2DrawBundle *dt) {
    static const bool sOn = []() {const char *p = getprogname(); return p && (!strcmp(p, "Aweme") || !strcmp(p, "bili-universal"));}();
    if (!sOn || !dt || !enc->_colorAttachments[0]) return;
    static std::atomic<uint32_t> sLines{0}, sAll{0};
    if (sLines.load() >= 240u) return;
    NMV2RenderPipelineState *p = enc->_pipeline;
    NMV2RenderSlotTable *s = enc->_slots;
    bool video = false;
    for (int i = 0; i < 4; ++i) {NMV2Texture *t = s->fragmentTextures[i]; if (t && t->_desc.width >= 240 && t->_desc.height >= 240) video = true;}
    if (!video) return;
    static std::atomic<uintptr_t> sPso[64];
    static std::atomic<uint32_t> sSeen[64];
    const uintptr_t key = (uintptr_t)(__bridge void *)p;
    uint32_t k = 0;
    for (; k < 64; ++k) {uintptr_t o = sPso[k].load(); if (o == key) break; if (!o && sPso[k].compare_exchange_strong(o, key)) break; if (o == key) break;}
    if (k == 64) return;
    const uint32_t seen = sSeen[k].fetch_add(1u);
    if (seen >= 2u && seen != 20u && seen != 60u && (seen % 600u)) return;
    const uint32_t id = ++sAll;
    const NmV2RenderPipelineDesc &d = p->_descTemplate;
    NMV2Texture *rt = enc->_colorAttachments[0];
    FXDRAW("%u pso%u #%u vs=%{public}s fs=%{public}s gl=%d/%d rt=%lux%lu f%lu lay=%u prim=%u n=%u first=%u idx=%d", id, k, seen,
           p->_vertexFunction->_name.UTF8String ?: "-", p->_fragmentFunction->_name.UTF8String ?: "-", (int)p->_openGLModeEnabled, (int)enc->_passOpenGLModeEnabled,
           (unsigned long)rt->_desc.width, (unsigned long)rt->_desc.height, (unsigned long)rt->_desc.pixelFormat, (unsigned)rt->_layout,
           dt->draw_prim_type, dt->draw_count, dt->draw_vertex_start, (int)!(dt->flags & NM_V2_DRAW_BUNDLE_DRAW_DIRECT));
    FXDRAW("%u link out=%u vpc=%u nonpos=%u pos=%u reg=%x,%x,%x dst=%x,%x ij=%x pf=%u[%u,%u,%u]", id, d.vs_out_count, d.vpc_stride, d.num_nonpos_var, d.pos_loc,
           d.vs_out_reg[0], d.vs_out_reg[1], d.vs_out_reg[2], d.vs_vpc_dst[0], d.vs_vpc_dst[1], d.ps_ij_persp_pixel_regid,
           p->_fsPrefetch.count, p->_fsPrefetch.cmds[0].src, p->_fsPrefetch.cmds[1].src, p->_fsPrefetch.cmds[2].src);
    // r413: the shaders themselves, what the fragment stage's buffers hold, and what this target held from an earlier frame
    {
        uint32_t px[4] = {}; const uint64_t bpr = rt->_bytesPerRow, h = rt->_desc.height;
        if (rt->_res.cpu_ptr && rt->_layout == NM_LAYOUT_LINEAR && bpr >= 16) for (int q = 0; q < 4; ++q) {
            const uint64_t o = (h * (2 * q + 1) / 8) * bpr + ((bpr * (2 * q + 1) / 8) & ~3ull);
            if (o + 4 <= rt->_res.size_bytes) memcpy(&px[q], (const uint8_t *)rt->_res.cpu_ptr + o, 4);
        }
        FXDRAW("%u before cpu=%d surf=%d bpr=%llu size=%llu shadow=%d px=%08x,%08x,%08x,%08x", id, rt->_res.cpu_ptr != nullptr, rt->_iosurface != nullptr, (unsigned long long)bpr,
               (unsigned long long)rt->_res.size_bytes, rt->_iosurfaceShadowRoot != nil, px[0], px[1], px[2], px[3]);
    }
    for (uint32_t slot = 0; slot < 8; ++slot) {
        const void *c = s->fragmentBuffers[slot] ? s->fragmentBuffers[slot]->_res.cpu_ptr : (s->fragmentTransientBuffers[slot] ? s->fragmentTransientBuffers[slot]->_res.cpu_ptr : nullptr);
        if (!c) continue;
        const uint64_t room = s->fragmentSizes[slot];
        for (uint64_t at = 0; at < room && at < 192; at += 64) {
            uint32_t w[16] = {}; memcpy(w, (const uint8_t *)c + s->fragmentOffsets[slot] + at, (size_t)std::min<uint64_t>(room - at, sizeof w));
            FXDRAW("%u fbuf%u+%llu room=%llu %x %x %x %x %x %x %x %x %x %x %x %x %x %x %x %x", id, slot, (unsigned long long)at, (unsigned long long)room,
                   w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7], w[8], w[9], w[10], w[11], w[12], w[13], w[14], w[15]);
        }
    }
    auto base = [&](uint32_t slot, uint64_t *room) -> const uint8_t * {
        const void *c = s->vertexBuffers[slot] ? s->vertexBuffers[slot]->_res.cpu_ptr : (s->vertexTransientBuffers[slot] ? s->vertexTransientBuffers[slot]->_res.cpu_ptr : nullptr);
        *room = s->vertexSizes[slot];
        return c ? (const uint8_t *)c + s->vertexOffsets[slot] : nullptr;
    };
    for (uint32_t a = 0; a < p->_vertexAttrCount && a < 4; ++a) {
        const NmV2VertexAttrDesc &at = p->_vertexAttrs[a];
        const uint32_t slot = p->_vertexBindingSlotMap[at.buffer_index], stride = p->_vertexBindingStrides[at.buffer_index];
        uint64_t room = 0; const uint8_t *b = base(slot, &room);
        float v[4][2] = {};
        for (uint32_t i = 0; b && i < 4; ++i) {const uint64_t o = (uint64_t)(dt->draw_vertex_start + i) * stride + at.offset; if (o + 8 <= room) memcpy(v[i], b + o, 8);}
        FXDRAW("%u attr%u fmt=%u slot=%u off=%u stride=%u inst=%u dst=%x cpu=%d room=%llu (%.3f %.3f)(%.3f %.3f)(%.3f %.3f)(%.3f %.3f)", id, a, at.vertex_format, slot, at.offset, stride,
               (unsigned)p->_vertexBindingPerInstance[at.buffer_index], at.dst_regid, b != nullptr, (unsigned long long)room,
               v[0][0], v[0][1], v[1][0], v[1][1], v[2][0], v[2][1], v[3][0], v[3][1]);
    }
    if (p->_vertexAttrCount == 0) for (uint32_t slot = 0; slot < 3; ++slot) {
        uint64_t room = 0; const uint8_t *b = base(slot, &room);
        if (!b) continue;
        float f[16] = {}; memcpy(f, b, (size_t)std::min<uint64_t>(room, sizeof f));
        FXDRAW("%u vbuf%u room=%llu %.3f %.3f %.3f %.3f | %.3f %.3f %.3f %.3f | %.3f %.3f %.3f %.3f | %.3f %.3f %.3f %.3f", id, slot, (unsigned long long)room,
               f[0], f[1], f[2], f[3], f[4], f[5], f[6], f[7], f[8], f[9], f[10], f[11], f[12], f[13], f[14], f[15]);
    }
    for (int i = 0; i < 4; ++i) {
        NMV2Texture *t = s->fragmentTextures[i];
        if (!t) continue;
        uint32_t px[4] = {};   // four texels across the picture: equal everywhere = the upload is flat, not the sampling
        const uint64_t bpr = t->_bytesPerRow, h = t->_desc.height;
        if (t->_res.cpu_ptr && t->_layout == NM_LAYOUT_LINEAR && bpr >= 16) for (int q = 0; q < 4; ++q) {
            const uint64_t o = (h * (2 * q + 1) / 8) * bpr + ((bpr * (2 * q + 1) / 8) & ~3ull);
            if (o + 4 <= t->_res.size_bytes) memcpy(&px[q], (const uint8_t *)t->_res.cpu_ptr + o, 4);
        }
        FXDRAW("%u tex%d %lux%lu f%lu nm%u lay=%u bpr=%llu mips=%lu surf=%d shadow=%d px=%08x,%08x,%08x,%08x", id, i, (unsigned long)t->_desc.width, (unsigned long)h,
               (unsigned long)t->_desc.pixelFormat, (unsigned)t->_nmPixelFormat, (unsigned)t->_layout, (unsigned long long)bpr, (unsigned long)t->_desc.mipmapLevelCount,
               t->_iosurface != nullptr, t->_iosurfaceShadowRoot != nil, px[0], px[1], px[2], px[3]);
    }
}
