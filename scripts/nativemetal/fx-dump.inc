// fuxi r413 probe: one shader function as base64 lines of deflated AIR, so that it can be translated and read on the Mac
// (work/nm-host/undump.py). Six functions per process; the log relay drops nothing at this pace.
#include <zlib.h>
static NSData *nm_v2_extract_function_bitcode(NSData *metallib, NSString *funcName);
static void fx_dump_air(NSData *lib, NSString *name, NSString *note) {
    static std::mutex lock; static std::vector<std::string> seen;
    {std::lock_guard<std::mutex> g(lock);
     const std::string n = name.UTF8String ?: "-";
     if (seen.size() >= 6 || std::find(seen.begin(), seen.end(), n) != seen.end()) return;
     seen.push_back(n);}
    NSData *bc = nm_v2_extract_function_bitcode(lib, name) ?: lib;
    if (!bc.length || bc.length > 200000) {os_log_error(OS_LOG_DEFAULT, "fuxi-web air %{public}s size %lu: skipped", name.UTF8String ?: "-", (unsigned long)bc.length); return;}
    static dispatch_queue_t q; static dispatch_once_t once;
    dispatch_once(&once, ^{q = dispatch_queue_create("fuxi.air", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));});
    dispatch_async(q, ^{
        uLongf n = compressBound(bc.length); NSMutableData *z = [NSMutableData dataWithLength:n];
        if (compress2((Bytef *)z.mutableBytes, &n, (const Bytef *)bc.bytes, bc.length, 9) != Z_OK) return;
        z.length = n;
        const std::string s = [z base64EncodedStringWithOptions:0].UTF8String;
        const size_t step = 440, parts = (s.size() + step - 1) / step;
        os_log_error(OS_LOG_DEFAULT, "fuxi-web air %{public}s head bytes=%lu deflated=%lu parts=%zu %{public}s", name.UTF8String ?: "-", (unsigned long)bc.length, (unsigned long)n, parts, note.UTF8String ?: "");
        for (size_t i = 0; i < parts; ++i) {
            os_log_error(OS_LOG_DEFAULT, "fuxi-web air %{public}s %zu/%zu %{public}s", name.UTF8String ?: "-", i, parts, s.substr(i * step, step).c_str());
            usleep(15000);
        }
    });
}
