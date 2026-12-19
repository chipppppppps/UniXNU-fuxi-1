// fuxi r401: landscape. While the display's orientation is 90 or 270 degrees, QuartzCore's MetalContext::get_surface renders the portrait
// framebuffer through a texture with the private MTLTextureDescriptor.rotation (a 2436x1125 view of the 1125x2436 surface), an Apple GPU
// feature. This driver has no such textures: every import failed (iosurface_p0_bounds_err) and the screen kept its last portrait frame.
// In backboardd its "orientation is 1 or 3" result becomes 0, so landscape content is drawn rotated into the portrait framebuffer by
// the path QuartzCore has anyway (taken when framebuffer compression is on). Inactive unless the five instructions match exactly once.
__attribute__((constructor)) static void fuxi_nm_rotation(void) {
    const char *pn = getprogname();
    if (!pn || strcmp(pn, "backboardd")) return;
    void *sym = dlsym(RTLD_DEFAULT, "CARenderServerStart");
#if __has_feature(ptrauth_calls)
    sym = ptrauth_strip(sym, ptrauth_key_function_pointer);
#endif
    Dl_info dli = {};
    if (!sym || !dladdr(sym, &dli) || !dli.dli_fbase) return;
    unsigned long size = 0;
    const auto *text = (const uint32_t *)getsectiondata((const struct mach_header_64 *)dli.dli_fbase, "__TEXT", "__text", &size);
    // ldrh w8,[x0,#0x2c8]; mov w9,#0xfd; and w8,w8,w9; cmp w8,#1; cset w19,eq
    static const uint32_t want[5] = {0x79459008u, 0x52801fa9u, 0x0a090108u, 0x7100051fu, 0x1a9f17f3u};
    uintptr_t site = 0; unsigned found = 0;
    for (size_t i = 0; text && i + 5 <= size / 4; ++i)
        if (text[i] == want[0] && !memcmp(text + i, want, sizeof want)) { site = (uintptr_t)(text + i + 4); ++found; }
    if (found != 1) { os_log_error(OS_LOG_DEFAULT, "fuxi-web rotation: matches=%u (expected 1), inactive", found); return; }
    const vm_address_t page = site & ~(uintptr_t)(vm_page_size - 1);
    if (vm_protect(mach_task_self(), page, vm_page_size, FALSE, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS) {
        os_log_error(OS_LOG_DEFAULT, "fuxi-web rotation: page not writable, inactive"); return;
    }
    const uint32_t zero = 0x52800013u;   // mov w19, #0
    const bool wrote = vm_write(mach_task_self(), site, (vm_offset_t)&zero, sizeof zero) == KERN_SUCCESS;
    const bool restored = vm_protect(mach_task_self(), page, vm_page_size, FALSE, VM_PROT_READ | VM_PROT_EXECUTE) == KERN_SUCCESS;
    sys_icache_invalidate((void *)site, sizeof zero);
    os_log_error(OS_LOG_DEFAULT, "fuxi-web rotation: drawn into the portrait framebuffer wrote=%d rest=%d", wrote ? 1 : 0, restored ? 1 : 0);
}
