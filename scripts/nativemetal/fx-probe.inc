// fuxi r362 probe: time every AIR->ir3 compile; one summary line per process at most every 2 s.
static void nm_v2_diag_logf(const char *fmt, ...);
template <class... A> static int32_t fx_air_compile(A... a) {
    static std::atomic<uint64_t> sN{0}, sUs{0}, sMax{0}, sLast{0};
    const uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    const auto r = nm_air_compile(a...);
    const uint64_t t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), us = (t1 - t0) / 1000u;
    const uint64_t n = ++sN, tot = (sUs += us);
    uint64_t mx = sMax.load();
    while (us > mx && !sMax.compare_exchange_weak(mx, us)) {}
    if (t1 - sLast.load() > 2000000000ull) {
        sLast = t1;
        const char *cd = nm_v2_air_cache_dir();
        const char *env = getenv("NATIVE_METAL_CACHE_DIR");
        struct stat sb{}; const int se = cd ? stat(cd, &sb) : -9; const int werr = (cd && access(cd, W_OK)) ? errno : 0;
        nm_v2_diag_logf("FXCOMPILE n=%llu total=%llums max=%llums last=%llums euid=%u dir=%s w=%d st=%d uid=%u mode=%o errno=%d env=%s", (unsigned long long)n,
                        (unsigned long long)(tot / 1000u), (unsigned long long)(sMax.load() / 1000u), (unsigned long long)(us / 1000u),
                        (unsigned)geteuid(), cd ? cd : "-", cd ? access(cd, W_OK) : -9, se, (unsigned)sb.st_uid, (unsigned)sb.st_mode, werr, env ? env : "-");
    }
    return (int32_t)r;
}
// fuxi r381 probe: the runtime's pass profiler (GPU timestamps of every 40th submit) writes to stderr; build-fox.py renames the Rust
// archive's _write to _fx_write, which sends those lines to os_log (r381: a pipe() here got backboardd killed by its sandbox).
extern "C" __attribute__((visibility("hidden"))) ssize_t fx_write(int fd, const void *buf, size_t n) {
    if (fd != 2) return write(fd, buf, n);
    const char *p = (const char *)buf, *e = p + n;
    while (p < e) {
        const char *q = (const char *)memchr(p, '\n', (size_t)(e - p));
        if (!q) q = e;
        char line[400]; const size_t l = std::min<size_t>((size_t)(q - p), sizeof line - 1);
        memcpy(line, p, l); line[l] = 0;
        static std::atomic<uint32_t> sN{0};
        if ((strstr(line, "NM-PROF") || !strncmp(line, "  #", 3)) && sN.fetch_add(1u) < 4000u) os_log(OS_LOG_DEFAULT, "fuxi-web %{public}s", line);
        p = q + 1;
    }
    return (ssize_t)n;
}
__attribute__((constructor)) static void fx_prof_init(void) {
    const char *pn = getprogname();
    if (pn && !strcmp(pn, "backboardd")) setenv("NATIVE_METAL_PROFILE_PASSES", "1", 1);
}
