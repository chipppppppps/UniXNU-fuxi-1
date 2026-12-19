// fuxi r376: the display scans 8-bit BGRA directly (zero-copy flips); half-float 'RGhA' framebuffers are converted with a copy each
// frame. CA picks RGhA when CADeviceIsVirtualized, so that one branch in backboardd is made a NOP, as our m2v plugin does (the
// text below is its helper from UniXNU-fuxi/scripts/build-fuxi-gpu-addon.py).
#include <dlfcn.h>
#include <mach-o/loader.h>
#include <mach-o/getsect.h>
#include <mach/mach.h>
#include <libkern/OSCacheControl.h>
#include <os/log.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif
[[maybe_unused]] static bool fuxiHasFourCC(const uint32_t *insns, size_t lo, size_t hi, uint32_t fourcc) {
    const uint32_t lo16 = fourcc & 0xffffu, hi16 = (fourcc >> 16) & 0xffffu;
    const uint32_t movzLo = 0x52800000u | (lo16 << 5), movkHi = 0x72a00000u | (hi16 << 5);
    const uint32_t movzHi = 0x52a00000u | (hi16 << 5), movkLo = 0x72800000u | (lo16 << 5);
    for (size_t i = lo; i + 1 < hi; ++i) {
        const uint32_t a = insns[i], b = insns[i + 1];
        const uint32_t rd = a & 31u;
        if ((a & 0xffffffe0u) == movzLo && (b & 0xffffffe0u) == movkHi && (b & 31u) == rd) return true;
        if ((a & 0xffffffe0u) == movzHi && (b & 0xffffffe0u) == movkLo && (b & 31u) == rd) return true;
        // Also allow 1 intervening instruction between movz and movk.
        if (i + 2 < hi) {
            const uint32_t c = insns[i + 2];
            if ((a & 0xffffffe0u) == movzLo && (c & 0xffffffe0u) == movkHi && (c & 31u) == rd) return true;
            if ((a & 0xffffffe0u) == movzHi && (c & 0xffffffe0u) == movkLo && (c & 31u) == rd) return true;
        }
    }
    return false;
}
[[maybe_unused]] static unsigned fuxi_nm_patch_fb_branch(void *caStartSym) {
    if (!caStartSym) return 0x6E40;
#if __has_feature(ptrauth_calls)
    void *rawSym = ptrauth_strip(caStartSym, ptrauth_key_function_pointer);
#else
    void *rawSym = caStartSym;
#endif
    Dl_info dli = {};
    if (!dladdr(rawSym, &dli) || !dli.dli_fbase) return 0x6E40;
    const auto *mh = reinterpret_cast<const struct mach_header_64 *>(dli.dli_fbase);
    if (mh->magic != MH_MAGIC_64) return 0x6E40;
    const uint8_t *cmdPtr = reinterpret_cast<const uint8_t *>(mh + 1);
    intptr_t slide = 0;
    uintptr_t textStart = 0;
    size_t textSize = 0;
    for (uint32_t c = 0; c < mh->ncmds; ++c) {
        const auto *lc = reinterpret_cast<const struct load_command *>(cmdPtr);
        if (lc->cmd == LC_SEGMENT_64) {
            const auto *seg = reinterpret_cast<const struct segment_command_64 *>(lc);
            if (!strncmp(seg->segname, "__TEXT", 16)) {
                slide = reinterpret_cast<intptr_t>(mh) - static_cast<intptr_t>(seg->vmaddr);
                const auto *secs = reinterpret_cast<const struct section_64 *>(seg + 1);
                for (uint32_t s = 0; s < seg->nsects; ++s) {
                    if (!strncmp(secs[s].sectname, "__text", 16)) {
                        textStart = static_cast<uintptr_t>(static_cast<intptr_t>(secs[s].addr) + slide);
                        textSize = static_cast<size_t>(secs[s].size);
                        break;
                    }
                }
                break;
            }
        }
        cmdPtr += lc->cmdsize;
    }
    const uintptr_t symAddr = reinterpret_cast<uintptr_t>(rawSym);
    if (!textStart || textSize < 4096 || symAddr < textStart || symAddr >= textStart + textSize) return 0x6E40;
    const auto *insns = reinterpret_cast<const uint32_t *>(textStart);
    const size_t count = textSize / 4;
    uintptr_t foundSite = 0;
    uint32_t foundWord = 0;
    unsigned foundCount = 0;
    auto scan = [&](bool strict) {
        foundSite = 0; foundWord = 0; foundCount = 0;
        for (size_t i = 8; i + 8 < count; ++i) {
            const uint32_t w = insns[i];
            if (strict) {
                if (w != 0x37000608u) continue;
            } else {
                if ((w & 0xfff80000u) != 0x37000000u) continue;
                const uint32_t imm14 = (w >> 5) & 0x3fffu;
                if (imm14 == 0 || imm14 >= 0x100u) continue;
            }
            const uint32_t rt = w & 31u;
            bool hasLdrb = false;
            for (size_t back = 1; back <= 6 && !hasLdrb; ++back) {
                const uint32_t p = insns[i - back];
                // ldrb wRt, [xRn, #imm12]
                if ((p & 0xffc0001fu) == (0x39400000u | rt)) {
                    const uint32_t rn = (p >> 5) & 31u;
                    for (size_t b2 = back + 1; b2 <= back + 8 && b2 <= i; ++b2) {
                        const uint32_t q = insns[i - b2];
                        // adrp xRn, #page
                        if ((q & 0x9f00001fu) == (0x90000000u | rn)) { hasLdrb = true; break; }
                    }
                }
            }
            if (!hasLdrb) continue;
            const size_t lo = i > 256 ? i - 256 : 0;
            const size_t hi = (i + 256 < count) ? i + 256 : count;
            if (!fuxiHasFourCC(insns, lo, hi, 0x52476841u)) continue; // 'RGhA'
            if (!fuxiHasFourCC(insns, lo, hi, 0x42475241u) && !fuxiHasFourCC(insns, lo, hi, 0x26424741u)) continue; // 'BGRA' or '&BGA'
            foundSite = textStart + i * 4;
            foundWord = w;
            ++foundCount;
        }
    };
    scan(true);
    if (foundCount != 1) scan(false);
    if (foundCount != 1) {
        os_log_error(OS_LOG_DEFAULT, "fuxi-web fb-bgra scan: matches=%u (expected 1)", foundCount);
        return 0x6E41;
    }
    const uint64_t unslid = static_cast<uint64_t>(static_cast<intptr_t>(foundSite) - slide);
    if (foundWord == 0xd503201fu) return 0x6E42;
    const vm_address_t page = foundSite & ~(uintptr_t)(vm_page_size - 1);
    if (vm_protect(mach_task_self(), page, vm_page_size, FALSE, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS) return 0x6E51;
    const uint32_t nop = 0xd503201fu;
    const bool wrote = vm_write(mach_task_self(), foundSite, (vm_offset_t)&nop, sizeof nop) == KERN_SUCCESS;
    const bool restored = vm_protect(mach_task_self(), page, vm_page_size, FALSE, VM_PROT_READ | VM_PROT_EXECUTE) == KERN_SUCCESS;
    sys_icache_invalidate((void *)foundSite, sizeof nop);
    os_log_error(OS_LOG_DEFAULT, "fuxi-web fb-bgra patched unslid=0x%llx word=0x%08x wrote=%d rest=%d",
                 (unsigned long long)unslid, foundWord, wrote ? 1 : 0, restored ? 1 : 0);
    if (!wrote) return 0x6E52;
    if (!restored) return 0x6E53;
    return 0x6E42;
}

__attribute__((constructor)) static void fuxi_nm_fb_bgra(void) {
    const char *pn = getprogname();
    if (!pn || strcmp(pn, "backboardd")) return;
    setenv("CA_DISABLE_FRAMEBUFFER_COMPRESSION", "1", 1);
    setenv("CA_DISPLAY_EDR_HEADROOM", "1", 1);
    setenv("CA_FP16_MIN_HEADROOM", "1e30", 1);
    setenv("CA_ALLOW_EDR_MIRRORING", "0", 1);
    const unsigned rc = fuxi_nm_patch_fb_branch(dlsym(RTLD_DEFAULT, "CARenderServerStart"));
    os_log_error(OS_LOG_DEFAULT, "fuxi-web fb-bgra rc=0x%x", rc);
}
