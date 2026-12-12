// SPDX-License-Identifier: MIT
// fuxi-fpengine: In-device Unicorn ARM64 ELF dual-engine (libCoreADI.so + libCoreFP.so via libstoreapi.so)
// Runs Apple's ARM64 Android CoreADI & CoreFP libraries inside Unicorn Engine on iOS 27 (or macOS host for testing),
// provisions real Anisette (X-Apple-I-MD / X-Apple-I-MD-M / X-Apple-I-MD-RINFO) against Apple GSA,
// and serves them over http://127.0.0.1:6969/anisette for libFuxiAppleID.dylib.

#import <Foundation/Foundation.h>
#include <unicorn/unicorn.h>

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

#include <map>
#include <string>
#include <vector>

// ============================================================================
// ELF64 structures (AArch64)
// ============================================================================
struct Elf64_Ehdr {
    uint8_t  e_ident[16];
    uint16_t e_type, e_machine;
    uint32_t e_version;
    uint64_t e_entry, e_phoff, e_shoff;
    uint32_t e_flags;
    uint16_t e_ehsize, e_phentsize, e_phnum, e_shentsize, e_shnum, e_shstrndx;
};
struct Elf64_Phdr {
    uint32_t p_type, p_flags;
    uint64_t p_offset, p_vaddr, p_paddr, p_filesz, p_memsz, p_align;
};
struct Elf64_Shdr {
    uint32_t sh_name, sh_type;
    uint64_t sh_flags, sh_addr, sh_offset, sh_size;
    uint32_t sh_link, sh_info;
    uint64_t sh_addralign, sh_entsize;
};
struct Elf64_Dyn {
    int64_t  d_tag;
    uint64_t d_val;
};
struct Elf64_Sym {
    uint32_t st_name;
    uint8_t  st_info, st_other;
    uint16_t st_shndx;
    uint64_t st_value, st_size;
};
struct Elf64_Rela {
    uint64_t r_offset, r_info;
    int64_t  r_addend;
};

static constexpr uint32_t PT_LOAD = 1;
static constexpr uint32_t PT_DYNAMIC = 2;
static constexpr uint32_t R_AARCH64_ABS64 = 257;
static constexpr uint32_t R_AARCH64_GLOB_DAT = 1025;
static constexpr uint32_t R_AARCH64_JUMP_SLOT = 1026;
static constexpr uint32_t R_AARCH64_RELATIVE = 1027;

// Linux AArch64 struct stat (128 bytes)
struct linux_aarch64_stat {
    uint64_t st_dev;
    uint64_t st_ino;
    uint32_t st_mode;
    uint32_t st_nlink;
    uint32_t st_uid;
    uint32_t st_gid;
    uint64_t st_rdev;
    uint64_t __pad1;
    int64_t  st_size;
    int32_t  st_blksize;
    int32_t  __pad2;
    int64_t  st_blocks;
    int64_t  st_atim_sec, st_atim_nsec;
    int64_t  st_mtim_sec, st_mtim_nsec;
    int64_t  st_ctim_sec, st_ctim_nsec;
    uint32_t __pad3[2];
};

static uint64_t page_align_down(uint64_t x) { return x & ~0xFFFULL; }
static uint64_t page_align_up(uint64_t x) { return (x + 0xFFFULL) & ~0xFFFULL; }

// ============================================================================
// Unicorn ARM64 Guest Runtime
// ============================================================================
static constexpr uint64_t kHeapBase  = 0x30000000ULL;
static constexpr uint64_t kHeapSize  = 0x04000000ULL; // 64 MiB
static constexpr uint64_t kStackBase = 0x40000000ULL;
static constexpr uint64_t kStackSize = 0x00400000ULL; // 4 MiB
static constexpr uint64_t kTlsBase   = 0x42000000ULL;
static constexpr uint64_t kTlsSize   = 0x00010000ULL;
static constexpr uint64_t kErrnoAddr = 0x42001000ULL;
static constexpr uint64_t kStubBase  = 0x50000000ULL;
static constexpr uint64_t kStubSize  = 0x00020000ULL;
static constexpr uint64_t kRetSentinel = 0x5001FFF0ULL;

struct LoadedElf {
    std::string name;
    uint64_t base = 0;
    uint64_t size = 0;
    std::map<std::string, uint64_t> exports;
    std::vector<uint64_t> init_funcs;
};

struct GuestEngine {
    uc_engine *uc = nullptr;
    uc_hook stub_hook = 0;
    uc_hook unmapped_hook = 0;
    std::string lib_dir;
    std::string adi_dir;

    uint64_t next_elf_base = 0x10000000ULL;
    uint64_t heap_cursor = kHeapBase;
    std::map<uint64_t, size_t> alloc_sizes;
    std::map<std::string, LoadedElf> elfs;
    std::map<uint64_t, std::string> dl_handles;
    uint64_t next_dl_handle = 0x70000001ULL;

    std::vector<std::string> stub_names;
    std::map<std::string, uint64_t> stub_addrs;
    std::map<uint32_t, uint64_t> tls_keys;
    uint32_t next_tls_key = 1;

    uint64_t gmalloc(size_t sz) {
        if (sz == 0) sz = 16;
        sz = (sz + 15ULL) & ~15ULL;
        if (heap_cursor + sz > kHeapBase + kHeapSize) return 0;
        uint64_t addr = heap_cursor;
        heap_cursor += sz;
        alloc_sizes[addr] = sz;
        return addr;
    }

    uint64_t gcalloc(size_t n, size_t sz) {
        size_t total = n * sz;
        uint64_t addr = gmalloc(total);
        if (addr && total) {
            std::vector<uint8_t> zeros(total, 0);
            uc_mem_write(uc, addr, zeros.data(), total);
        }
        return addr;
    }

    void gfree(uint64_t addr) {
        alloc_sizes.erase(addr);
    }

    std::string read_cstr(uint64_t addr, size_t maxLen = 4096) {
        if (!addr) return "";
        std::string s;
        char buf[256];
        while (s.size() < maxLen) {
            size_t chunk = std::min(sizeof(buf), maxLen - s.size());
            if (uc_mem_read(uc, addr + s.size(), buf, chunk) != UC_ERR_OK) break;
            for (size_t i = 0; i < chunk; ++i) {
                if (buf[i] == '\0') return s;
                s.push_back(buf[i]);
            }
        }
        return s;
    }

    uint64_t alloc_cstr(const std::string &s) {
        uint64_t addr = gmalloc(s.size() + 1);
        if (addr) uc_mem_write(uc, addr, s.c_str(), s.size() + 1);
        return addr;
    }

    uint64_t get_or_create_stub(const std::string &name) {
        auto it = stub_addrs.find(name);
        if (it != stub_addrs.end()) return it->second;
        uint64_t idx = stub_names.size();
        uint64_t addr = kStubBase + idx * 4;
        stub_names.push_back(name);
        stub_addrs[name] = addr;
        // Write ARM64 RET (0xd65f03c0) at stub address; UC_HOOK_CODE intercepts before execution
        uint32_t ret_insn = 0xd65f03c0U;
        uc_mem_write(uc, addr, &ret_insn, 4);
        return addr;
    }

    uint64_t resolve_symbol(const std::string &name) {
        // Check already-loaded ELFs first
        for (auto &kv : elfs) {
            auto it = kv.second.exports.find(name);
            if (it != kv.second.exports.end()) return it->second;
        }
        return get_or_create_stub(name);
    }

    bool load_elf(const std::string &filename, LoadedElf **out = nullptr) {
        auto existing = elfs.find(filename);
        if (existing != elfs.end()) {
            if (out) *out = &existing->second;
            return true;
        }
        std::string full = (filename.find('/') != std::string::npos) ? filename : (lib_dir + "/" + filename);
        FILE *f = fopen(full.c_str(), "rb");
        if (!f) {
            fprintf(stderr, "[fpengine] failed to open ELF: %s\n", full.c_str());
            return false;
        }
        fseek(f, 0, SEEK_END);
        long fsz = ftell(f);
        fseek(f, 0, SEEK_SET);
        std::vector<uint8_t> data((size_t)fsz);
        if (fread(data.data(), 1, data.size(), f) != data.size()) { fclose(f); return false; }
        fclose(f);

        if (data.size() < sizeof(Elf64_Ehdr) || memcmp(data.data(), "\x7f""ELF", 4) != 0) return false;
        const auto *eh = (const Elf64_Ehdr *)data.data();

        uint64_t min_va = UINT64_MAX, max_va = 0;
        for (uint16_t i = 0; i < eh->e_phnum; ++i) {
            const auto *ph = (const Elf64_Phdr *)(data.data() + eh->e_phoff + i * eh->e_phentsize);
            if (ph->p_type == PT_LOAD) {
                if (ph->p_vaddr < min_va) min_va = ph->p_vaddr;
                if (ph->p_vaddr + ph->p_memsz > max_va) max_va = ph->p_vaddr + ph->p_memsz;
            }
        }
        uint64_t base = next_elf_base;
        uint64_t map_size = page_align_up(max_va - page_align_down(min_va));
        next_elf_base = page_align_up(base + map_size + 0x01000000ULL);

        uc_err err = uc_mem_map(uc, base, map_size, UC_PROT_ALL);
        if (err != UC_ERR_OK) {
            fprintf(stderr, "[fpengine] uc_mem_map(%s, 0x%llx, 0x%llx) failed: %s\n",
                    filename.c_str(), (unsigned long long)base, (unsigned long long)map_size, uc_strerror(err));
            return false;
        }

        for (uint16_t i = 0; i < eh->e_phnum; ++i) {
            const auto *ph = (const Elf64_Phdr *)(data.data() + eh->e_phoff + i * eh->e_phentsize);
            if (ph->p_type == PT_LOAD && ph->p_filesz > 0) {
                uc_mem_write(uc, base + ph->p_vaddr, data.data() + ph->p_offset, ph->p_filesz);
            }
        }

        LoadedElf &elf = elfs[filename];
        elf.name = filename;
        elf.base = base;
        elf.size = map_size;

        // Parse sections for .dynsym, .dynstr, .rela.dyn, .rela.plt, .init_array
        const auto *shs = (const Elf64_Shdr *)(data.data() + eh->e_shoff);
        const char *shstr = (const char *)(data.data() + shs[eh->e_shstrndx].sh_offset);
        const Elf64_Shdr *dynsym_sh = nullptr, *dynstr_sh = nullptr;
        std::vector<const Elf64_Shdr *> rela_shs;
        for (uint16_t i = 0; i < eh->e_shnum; ++i) {
            const char *sn = shstr + shs[i].sh_name;
            if (shs[i].sh_type == 11) dynsym_sh = &shs[i];
            else if (!strcmp(sn, ".dynstr")) dynstr_sh = &shs[i];
            else if (shs[i].sh_type == 4) rela_shs.push_back(&shs[i]);
            else if (shs[i].sh_type == 14) { // SHT_INIT_ARRAY
                for (uint64_t o = 0; o + 8 <= shs[i].sh_size; o += 8) {
                    uint64_t fn = 0;
                    memcpy(&fn, data.data() + shs[i].sh_offset + o, 8);
                    if (fn && fn != UINT64_MAX) elf.init_funcs.push_back(base + fn);
                }
            }
        }

        const auto *syms = dynsym_sh ? (const Elf64_Sym *)(data.data() + dynsym_sh->sh_offset) : nullptr;
        size_t nsyms = dynsym_sh ? (dynsym_sh->sh_size / sizeof(Elf64_Sym)) : 0;
        const char *dynstr = dynstr_sh ? (const char *)(data.data() + dynstr_sh->sh_offset) : "";

        for (size_t i = 0; i < nsyms; ++i) {
            if (syms[i].st_name && syms[i].st_shndx != 0 && syms[i].st_value != 0) {
                elf.exports[dynstr + syms[i].st_name] = base + syms[i].st_value;
            }
        }

        // Apply relocations
        for (const auto *rsh : rela_shs) {
            size_t count = rsh->sh_size / sizeof(Elf64_Rela);
            const auto *relas = (const Elf64_Rela *)(data.data() + rsh->sh_offset);
            for (size_t i = 0; i < count; ++i) {
                uint32_t rtype = (uint32_t)(relas[i].r_info & 0xFFFFFFFFULL);
                uint32_t rsym  = (uint32_t)(relas[i].r_info >> 32);
                uint64_t target_addr = base + relas[i].r_offset;
                uint64_t val = 0;
                if (rtype == R_AARCH64_RELATIVE) {
                    val = base + (uint64_t)relas[i].r_addend;
                } else if (rtype == R_AARCH64_GLOB_DAT || rtype == R_AARCH64_JUMP_SLOT || rtype == R_AARCH64_ABS64) {
                    if (rsym < nsyms) {
                        const char *sname = dynstr + syms[rsym].st_name;
                        if (syms[rsym].st_shndx != 0 && syms[rsym].st_value != 0) {
                            val = base + syms[rsym].st_value + (uint64_t)relas[i].r_addend;
                        } else {
                            val = resolve_symbol(sname) + (uint64_t)relas[i].r_addend;
                        }
                    }
                } else {
                    continue;
                }
                uc_mem_write(uc, target_addr, &val, 8);
            }
        }

        printf("[fpengine] loaded %s @ 0x%llx (size=0x%llx, exports=%zu)\n",
               filename.c_str(), (unsigned long long)base, (unsigned long long)map_size, elf.exports.size());
        if (out) *out = &elf;
        return true;
    }

    uint64_t call(uint64_t fn, uint64_t a0 = 0, uint64_t a1 = 0, uint64_t a2 = 0,
                  uint64_t a3 = 0, uint64_t a4 = 0, uint64_t a5 = 0, uint64_t a6 = 0) {
        uint64_t sp = kStackBase + kStackSize - 0x4000;
        uint64_t lr = kRetSentinel;
        uc_reg_write(uc, UC_ARM64_REG_SP, &sp);
        uc_reg_write(uc, UC_ARM64_REG_LR, &lr);
        uc_reg_write(uc, UC_ARM64_REG_X0, &a0);
        uc_reg_write(uc, UC_ARM64_REG_X1, &a1);
        uc_reg_write(uc, UC_ARM64_REG_X2, &a2);
        uc_reg_write(uc, UC_ARM64_REG_X3, &a3);
        uc_reg_write(uc, UC_ARM64_REG_X4, &a4);
        uc_reg_write(uc, UC_ARM64_REG_X5, &a5);
        uc_reg_write(uc, UC_ARM64_REG_X6, &a6);

        uc_err err = uc_emu_start(uc, fn, kRetSentinel, 0, 0);
        if (err != UC_ERR_OK) {
            uint64_t pc = 0;
            uc_reg_read(uc, UC_ARM64_REG_PC, &pc);
            fprintf(stderr, "[fpengine] uc_emu_start(0x%llx) error=%s pc=0x%llx\n",
                    (unsigned long long)fn, uc_strerror(err), (unsigned long long)pc);
        }
        uint64_t ret = 0;
        uc_reg_read(uc, UC_ARM64_REG_X0, &ret);
        return ret;
    }
};

// ============================================================================
// Linux <-> Darwin helpers & HLE Stub Dispatcher
// ============================================================================
static int translate_linux_oflags(int lf) {
    int df = lf & 3; // O_RDONLY/O_WRONLY/O_RDWR match
    if (lf & 0x0040) df |= O_CREAT;
    if (lf & 0x0080) df |= O_EXCL;
    if (lf & 0x0200) df |= O_TRUNC;
    if (lf & 0x0400) df |= O_APPEND;
    if (lf & 0x0800) df |= O_NONBLOCK;
    if (lf & 0x80000) df |= O_CLOEXEC;
    return df;
}

static void fill_linux_stat(const struct stat &st, linux_aarch64_stat &lst) {
    memset(&lst, 0, sizeof(lst));
    lst.st_dev = (uint64_t)st.st_dev;
    lst.st_ino = (uint64_t)st.st_ino;
    lst.st_mode = (uint32_t)st.st_mode;
    lst.st_nlink = (uint32_t)st.st_nlink;
    lst.st_uid = (uint32_t)st.st_uid;
    lst.st_gid = (uint32_t)st.st_gid;
    lst.st_rdev = (uint64_t)st.st_rdev;
    lst.st_size = (int64_t)st.st_size;
    lst.st_blksize = (int32_t)st.st_blksize;
    lst.st_blocks = (int64_t)st.st_blocks;
    lst.st_atim_sec = st.st_atimespec.tv_sec;
    lst.st_atim_nsec = st.st_atimespec.tv_nsec;
    lst.st_mtim_sec = st.st_mtimespec.tv_sec;
    lst.st_mtim_nsec = st.st_mtimespec.tv_nsec;
    lst.st_ctim_sec = st.st_ctimespec.tv_sec;
    lst.st_ctim_nsec = st.st_ctimespec.tv_nsec;
}

static void set_guest_errno(GuestEngine *eng, int e) {
    int32_t v = e;
    uc_mem_write(eng->uc, kErrnoAddr, &v, 4);
}

static void stub_dispatcher(uc_engine *uc, uint64_t address, uint32_t /*size*/, void *user_data) {
    auto *eng = (GuestEngine *)user_data;
    if (address == kRetSentinel) {
        uc_emu_stop(uc);
        return;
    }
    uint64_t idx = (address - kStubBase) / 4;
    if (idx >= eng->stub_names.size()) return;
    const std::string &sym = eng->stub_names[idx];

    uint64_t x[8];
    int regs[8] = {UC_ARM64_REG_X0, UC_ARM64_REG_X1, UC_ARM64_REG_X2, UC_ARM64_REG_X3,
                   UC_ARM64_REG_X4, UC_ARM64_REG_X5, UC_ARM64_REG_X6, UC_ARM64_REG_X7};
    for (int i = 0; i < 8; ++i) uc_reg_read(uc, regs[i], &x[i]);
    uint64_t ret = 0;

    if (sym == "malloc") {
        ret = eng->gmalloc((size_t)x[0]);
    } else if (sym == "calloc") {
        ret = eng->gcalloc((size_t)x[0], (size_t)x[1]);
    } else if (sym == "free") {
        eng->gfree(x[0]);
    } else if (sym == "posix_memalign") {
        uint64_t ptr = eng->gmalloc((size_t)x[2]);
        uc_mem_write(uc, x[0], &ptr, 8);
        ret = ptr ? 0 : ENOMEM;
    } else if (sym == "memcpy" || sym == "memmove" || sym == "__memcpy_chk") {
        if (x[2] > 0) {
            std::vector<uint8_t> buf((size_t)x[2]);
            uc_mem_read(uc, x[1], buf.data(), buf.size());
            uc_mem_write(uc, x[0], buf.data(), buf.size());
        }
        ret = x[0];
    } else if (sym == "memset" || sym == "__memset_chk") {
        if (x[2] > 0) {
            std::vector<uint8_t> buf((size_t)x[2], (uint8_t)(x[1] & 0xFF));
            uc_mem_write(uc, x[0], buf.data(), buf.size());
        }
        ret = x[0];
    } else if (sym == "memcmp") {
        std::vector<uint8_t> a((size_t)x[2]), b((size_t)x[2]);
        uc_mem_read(uc, x[0], a.data(), a.size());
        uc_mem_read(uc, x[1], b.data(), b.size());
        ret = (uint64_t)(int64_t)memcmp(a.data(), b.data(), a.size());
    } else if (sym == "memchr" || sym == "__memchr_chk") {
        std::vector<uint8_t> a((size_t)x[2]);
        uc_mem_read(uc, x[0], a.data(), a.size());
        void *p = memchr(a.data(), (int)(x[1] & 0xFF), a.size());
        ret = p ? (x[0] + (uint64_t)((uint8_t *)p - a.data())) : 0;
    } else if (sym == "strncpy") {
        std::string src = eng->read_cstr(x[1], (size_t)x[2]);
        std::vector<char> dst((size_t)x[2], 0);
        memcpy(dst.data(), src.data(), std::min(src.size(), dst.size()));
        uc_mem_write(uc, x[0], dst.data(), dst.size());
        ret = x[0];
    } else if (sym == "strlen") {
        ret = eng->read_cstr(x[0], 65536).size();
    } else if (sym == "strcmp") {
        ret = (uint64_t)(int64_t)strcmp(eng->read_cstr(x[0]).c_str(), eng->read_cstr(x[1]).c_str());
    } else if (sym == "arc4random") {
        ret = arc4random();
    } else if (sym == "gettimeofday") {
        struct timeval tv;
        int rc = gettimeofday(&tv, nullptr);
        if (rc == 0 && x[0]) {
            int64_t out[2] = { (int64_t)tv.tv_sec, (int64_t)tv.tv_usec };
            uc_mem_write(uc, x[0], out, sizeof(out));
        }
        ret = (uint64_t)(int64_t)rc;
    } else if (sym == "clock_gettime") {
        struct timespec ts;
        int rc = clock_gettime(CLOCK_REALTIME, &ts);
        if (rc == 0 && x[1]) {
            int64_t out[2] = { (int64_t)ts.tv_sec, (int64_t)ts.tv_nsec };
            uc_mem_write(uc, x[1], out, sizeof(out));
        }
        ret = (uint64_t)(int64_t)rc;
    } else if (sym == "__errno") {
        ret = kErrnoAddr;
    } else if (sym == "__system_property_get") {
        std::string prop = eng->read_cstr(x[0]);
        std::string val = "";
        if (prop == "ro.product.model") val = "Xiaomi 13";
        else if (prop == "ro.build.version.release") val = "14";
        else if (prop == "ro.build.version.sdk") val = "34";
        uc_mem_write(uc, x[1], val.c_str(), val.size() + 1);
        ret = val.size();
    } else if (sym == "open") {
        std::string path = eng->read_cstr(x[0]);
        int flags = translate_linux_oflags((int)x[1]);
        mode_t mode = (mode_t)(x[2] & 0777);
        int fd = ::open(path.c_str(), flags, mode ? mode : 0644);
        if (fd < 0) set_guest_errno(eng, errno);
        ret = (uint64_t)(int64_t)fd;
    } else if (sym == "close") {
        int rc = ::close((int)x[0]);
        if (rc < 0) set_guest_errno(eng, errno);
        ret = (uint64_t)(int64_t)rc;
    } else if (sym == "read") {
        std::vector<uint8_t> buf((size_t)x[2]);
        ssize_t n = ::read((int)x[0], buf.data(), buf.size());
        if (n > 0) uc_mem_write(uc, x[1], buf.data(), (size_t)n);
        if (n < 0) set_guest_errno(eng, errno);
        ret = (uint64_t)(int64_t)n;
    } else if (sym == "pread") {
        std::vector<uint8_t> buf((size_t)x[2]);
        ssize_t n = ::pread((int)x[0], buf.data(), buf.size(), (off_t)x[3]);
        if (n > 0) uc_mem_write(uc, x[1], buf.data(), (size_t)n);
        if (n < 0) set_guest_errno(eng, errno);
        ret = (uint64_t)(int64_t)n;
    } else if (sym == "write") {
        std::vector<uint8_t> buf((size_t)x[2]);
        uc_mem_read(uc, x[1], buf.data(), buf.size());
        ssize_t n = ::write((int)x[0], buf.data(), buf.size());
        if (n < 0) set_guest_errno(eng, errno);
        ret = (uint64_t)(int64_t)n;
    } else if (sym == "fstat") {
        struct stat st;
        int rc = ::fstat((int)x[0], &st);
        if (rc == 0 && x[1]) {
            linux_aarch64_stat lst;
            fill_linux_stat(st, lst);
            uc_mem_write(uc, x[1], &lst, sizeof(lst));
        } else if (rc < 0) set_guest_errno(eng, errno);
        ret = (uint64_t)(int64_t)rc;
    } else if (sym == "lstat" || sym == "stat") {
        std::string path = eng->read_cstr(x[0]);
        struct stat st;
        int rc = (sym == "lstat") ? ::lstat(path.c_str(), &st) : ::stat(path.c_str(), &st);
        if (rc == 0 && x[1]) {
            linux_aarch64_stat lst;
            fill_linux_stat(st, lst);
            uc_mem_write(uc, x[1], &lst, sizeof(lst));
        } else if (rc < 0) set_guest_errno(eng, errno);
        ret = (uint64_t)(int64_t)rc;
    } else if (sym == "mkdir") {
        std::string path = eng->read_cstr(x[0]);
        int rc = ::mkdir(path.c_str(), (mode_t)(x[1] ? x[1] : 0755));
        if (rc < 0) set_guest_errno(eng, errno);
        ret = (uint64_t)(int64_t)rc;
    } else if (sym == "chmod") {
        std::string path = eng->read_cstr(x[0]);
        int rc = ::chmod(path.c_str(), (mode_t)x[1]);
        if (rc < 0) set_guest_errno(eng, errno);
        ret = (uint64_t)(int64_t)rc;
    } else if (sym == "ftruncate") {
        int rc = ::ftruncate((int)x[0], (off_t)x[1]);
        if (rc < 0) set_guest_errno(eng, errno);
        ret = (uint64_t)(int64_t)rc;
    } else if (sym == "unlink") {
        std::string path = eng->read_cstr(x[0]);
        int rc = ::unlink(path.c_str());
        if (rc < 0) set_guest_errno(eng, errno);
        ret = (uint64_t)(int64_t)rc;
    } else if (sym == "umask") {
        ret = (uint64_t)::umask((mode_t)x[0]);
    } else if (sym == "getpagesize") {
        ret = 4096;
    } else if (sym == "dlopen") {
        std::string path = eng->read_cstr(x[0]);
        std::string baseName = path;
        auto slash = path.rfind('/');
        if (slash != std::string::npos) baseName = path.substr(slash + 1);
        LoadedElf *loaded = nullptr;
        if (eng->load_elf(baseName, &loaded)) {
            uint64_t h = eng->next_dl_handle++;
            eng->dl_handles[h] = baseName;
            ret = h;
        } else {
            ret = 0;
        }
    } else if (sym == "dlsym") {
        std::string sname = eng->read_cstr(x[1]);
        auto hit = eng->dl_handles.find(x[0]);
        if (hit != eng->dl_handles.end()) {
            auto &elf = eng->elfs[hit->second];
            auto sit = elf.exports.find(sname);
            if (sit != elf.exports.end()) ret = sit->second;
        }
        if (!ret) ret = eng->resolve_symbol(sname);
    } else if (sym == "dlclose") {
        ret = 0;
    } else if (sym == "dlerror") {
        ret = 0;
    } else if (sym == "pthread_key_create") {
        uint32_t k = eng->next_tls_key++;
        eng->tls_keys[k] = 0;
        if (x[0]) uc_mem_write(uc, x[0], &k, 4);
        ret = 0;
    } else if (sym == "pthread_getspecific") {
        ret = eng->tls_keys[(uint32_t)x[0]];
    } else if (sym == "pthread_setspecific") {
        eng->tls_keys[(uint32_t)x[0]] = x[1];
        ret = 0;
    } else if (sym == "pthread_once") {
        // single-threaded guest: mark once_control=1 and jump to init_routine if not yet run
        uint32_t ctrl = 0;
        uc_mem_read(uc, x[0], &ctrl, 4);
        if (ctrl == 0) {
            ctrl = 1;
            uc_mem_write(uc, x[0], &ctrl, 4);
            // Push nothing, just run init_routine synchronously via nested call not needed;
            // we can redirect PC to x[1] with same LR!
            uc_reg_write(uc, UC_ARM64_REG_PC, &x[1]);
            return;
        }
        ret = 0;
    } else if (sym.rfind("pthread_", 0) == 0 || sym == "__cxa_atexit" || sym == "__cxa_finalize" ||
               sym == "__register_atfork" || sym == "flock" || sym == "openlog" || sym == "closelog" ||
               sym == "__android_log_vprint") {
        ret = 0;
    } else if (sym == "atoi") {
        ret = (uint64_t)(int64_t)atoi(eng->read_cstr(x[0]).c_str());
    } else if (sym == "atoll") {
        ret = (uint64_t)(int64_t)atoll(eng->read_cstr(x[0]).c_str());
    } else {
        fprintf(stderr, "[fpengine] unhandled stub: %s(0x%llx, 0x%llx, 0x%llx)\n",
                sym.c_str(), (unsigned long long)x[0], (unsigned long long)x[1], (unsigned long long)x[2]);
        ret = 0;
    }

    uc_reg_write(uc, UC_ARM64_REG_X0, &ret);
}

static bool unmapped_mem_hook(uc_engine *uc, uc_mem_type type, uint64_t address,
                              int size, int64_t value, void * /*user_data*/) {
    uint64_t pc = 0, lr = 0;
    uc_reg_read(uc, UC_ARM64_REG_PC, &pc);
    uc_reg_read(uc, UC_ARM64_REG_LR, &lr);
    fprintf(stderr, "[fpengine] UNMAPPED type=%d addr=0x%llx size=%d val=0x%llx pc=0x%llx lr=0x%llx\n",
            (int)type, (unsigned long long)address, size, (unsigned long long)value,
            (unsigned long long)pc, (unsigned long long)lr);
    return false;
}

// ============================================================================
// High-Level CoreADI Provisioning & OTP API
// ============================================================================
struct AnisetteResult {
    bool ok = false;
    int adi_err = 0;
    std::string mid_b64;
    std::string otp_b64;
    std::string rinfo;
    std::string device_id;
};

static GuestEngine gEng;
static LoadedElf *gStoreApi = nullptr;
static pthread_mutex_t gEngLock = PTHREAD_MUTEX_INITIALIZER;
static std::string gDeviceId = "53B61E30-966E-FBBD-6F15-539294FF5FA7";
static std::string gClientInfo = "<Xiaomi 13> <Android;14;34> <com.apple.android.music/7.0.3 (com.apple.android.music/1516)>";

static NSString *iso_utc_now(void) {
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    df.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"UTC"];
    df.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss'Z'";
    return [df stringFromDate:[NSDate date]];
}

static NSData *http_post_plist(NSString *urlStr, NSDictionary *bodyDict, NSDictionary<NSString *, NSString *> *headers, NSError **outErr, NSDictionary **outRespHdrs = nullptr) {
    NSData *body = [NSPropertyListSerialization dataWithPropertyList:bodyDict format:NSPropertyListXMLFormat_v1_0 options:0 error:outErr];
    if (!body) return nil;
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]];
    req.HTTPMethod = @"POST";
    req.HTTPBody = body;
    [req setValue:@"application/x-apple-plist" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"*/*" forHTTPHeaderField:@"Accept"];
    [req setValue:@"akd/1.0 CFNetwork/1404.0.5 Darwin/22.3.0" forHTTPHeaderField:@"User-Agent"];
    [req setValue:[NSString stringWithUTF8String:gClientInfo.c_str()] forHTTPHeaderField:@"X-MMe-Client-Info"];
    [req setValue:[NSString stringWithUTF8String:gDeviceId.c_str()] forHTTPHeaderField:@"X-Mme-Device-Id"];
    [req setValue:iso_utc_now() forHTTPHeaderField:@"X-Apple-I-Client-Time"];
    [req setValue:@"UTC" forHTTPHeaderField:@"X-Apple-I-TimeZone"];
    [req setValue:@"en_US" forHTTPHeaderField:@"X-Apple-Locale"];
    [req setValue:@"0" forHTTPHeaderField:@"X-Apple-I-SRL-NO"];
    [req setValue:@"53B61E30966EFBBD6F15539294FF5FA753B61E30966EFBBD6F15539294FF5FA7" forHTTPHeaderField:@"X-Apple-I-MD-LU"];
    for (NSString *k in headers) [req setValue:headers[k] forHTTPHeaderField:k];

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *respData = nil;
    __block NSError *respErr = nil;
    __block NSDictionary *respHdrs = nil;
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        if ([r isKindOfClass:NSHTTPURLResponse.class]) {
            respHdrs = [(NSHTTPURLResponse *)r allHeaderFields];
        }
        respData = d;
        respErr = e;
        dispatch_semaphore_signal(sem);
    }];
    [task resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));
    if (outErr) *outErr = respErr;
    if (outRespHdrs) *outRespHdrs = respHdrs;
    return respData;
}

static bool init_guest_engine(const std::string &libDir, const std::string &adiDir) {
    gEng.lib_dir = libDir;
    gEng.adi_dir = adiDir;
    mkdir(adiDir.c_str(), 0755);

    uc_err err = uc_open(UC_ARCH_ARM64, UC_MODE_ARM, &gEng.uc);
    if (err != UC_ERR_OK) {
        fprintf(stderr, "[fpengine] uc_open failed: %s\n", uc_strerror(err));
        return false;
    }

    // Enable FP/NEON (CPACR_EL1.FPEN = 0b11 << 20)
    uint64_t cpacr = (3ULL << 20);
    uc_reg_write(gEng.uc, UC_ARM64_REG_CPACR_EL1, &cpacr);

    uc_mem_map(gEng.uc, kHeapBase, kHeapSize, UC_PROT_READ | UC_PROT_WRITE);
    uc_mem_map(gEng.uc, kStackBase, kStackSize, UC_PROT_READ | UC_PROT_WRITE);
    uc_mem_map(gEng.uc, kTlsBase, kTlsSize, UC_PROT_READ | UC_PROT_WRITE);
    uc_mem_map(gEng.uc, kStubBase, kStubSize, UC_PROT_READ | UC_PROT_EXEC);

    uint64_t tpidr = kTlsBase + 0x100;
    uc_reg_write(gEng.uc, UC_ARM64_REG_TPIDR_EL0, &tpidr);

    // Write sentinel RET at kRetSentinel
    uint32_t ret_insn = 0xd65f03c0U;
    uc_mem_write(gEng.uc, kRetSentinel, &ret_insn, 4);

    uc_hook_add(gEng.uc, &gEng.stub_hook, UC_HOOK_CODE, (void *)stub_dispatcher, &gEng, kStubBase, kStubBase + kStubSize - 1);
    uc_hook_add(gEng.uc, &gEng.unmapped_hook, UC_HOOK_MEM_UNMAPPED, (void *)unmapped_mem_hook, &gEng, 1, 0);

    // Load libCoreADI.so first, then libstoreapi.so
    if (!gEng.load_elf("libCoreADI.so")) return false;
    if (!gEng.load_elf("libstoreapi.so", &gStoreApi)) return false;

    // Configure CoreADI via libstoreapi.so exported C wrappers
    uint64_t fn_load  = gStoreApi->exports["kq56gsgHG6"];
    uint64_t fn_setid = gStoreApi->exports["Sph98paBcz"];
    uint64_t fn_setp  = gStoreApi->exports["nf92ngaK92"];
    if (!fn_load || !fn_setid || !fn_setp) {
        fprintf(stderr, "[fpengine] missing CoreADI wrapper symbols!\n");
        return false;
    }

    uint64_t path_arg = gEng.alloc_cstr(libDir);
    int32_t rc1 = (int32_t)gEng.call(fn_load, path_arg);
    printf("[fpengine] ADILoadLibraryWithPath(%s) -> %d\n", libDir.c_str(), rc1);

    // Set 16-byte deterministic Android ID
    uint64_t id_buf = gEng.alloc_cstr("fuxi24A446001234");
    int32_t rc2 = (int32_t)gEng.call(fn_setid, id_buf, 16);
    printf("[fpengine] ADISetAndroidID -> %d\n", rc2);

    uint64_t adi_arg = gEng.alloc_cstr(adiDir);
    int32_t rc3 = (int32_t)gEng.call(fn_setp, adi_arg);
    printf("[fpengine] ADISetProvisioningPath(%s) -> %d\n", adiDir.c_str(), rc3);

    return (rc1 == 0 && rc2 == 0 && rc3 == 0);
}

static bool provision_machine(int64_t dsid) {
    @autoreleasepool {
        // 1. Fetch URL bag from gsa.apple.com
        NSMutableURLRequest *bagReq = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://gsa.apple.com/grandslam/GsService2/lookup"]];
        [bagReq setValue:@"akd/1.0 CFNetwork/1568.300.101 Darwin/24.3.0" forHTTPHeaderField:@"User-Agent"];
        [bagReq setValue:[NSString stringWithUTF8String:gClientInfo.c_str()] forHTTPHeaderField:@"X-MMe-Client-Info"];
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block NSData *bagData = nil;
        [[[NSURLSession sharedSession] dataTaskWithRequest:bagReq completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            (void)r; (void)e; bagData = d; dispatch_semaphore_signal(sem);
        }] resume];
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));
        if (!bagData) { fprintf(stderr, "[fpengine] failed to fetch GSA URL bag\n"); return false; }

        NSDictionary *bag = [NSPropertyListSerialization propertyListWithData:bagData options:0 format:nil error:nil];
        NSDictionary *urls = bag[@"urls"];
        NSString *startUrl = urls[@"midStartProvisioning"];
        NSString *endUrl   = urls[@"midFinishProvisioning"];
        if (!startUrl || !endUrl) { fprintf(stderr, "[fpengine] missing provisioning URLs in bag\n"); return false; }

        // 2. Call midStartProvisioning to get SPIM
        NSDictionary *startBody = @{@"Header": @{}, @"Request": @{}};
        NSData *startRespData = http_post_plist(startUrl, startBody, @{}, nil);
        if (!startRespData) { fprintf(stderr, "[fpengine] midStartProvisioning failed\n"); return false; }
        NSDictionary *startResp = [NSPropertyListSerialization propertyListWithData:startRespData options:0 format:nil error:nil];
        NSString *spimB64 = startResp[@"Response"][@"spim"];
        if (!spimB64) { fprintf(stderr, "[fpengine] missing spim in response: %s\n", startResp.description.UTF8String); return false; }
        NSData *spim = [[NSData alloc] initWithBase64EncodedString:spimB64 options:0];

        // 3. Call ADIProvisioningStart(dsid, spim, spim_len, &cpim, &cpim_len, &session)
        uint64_t fn_start = gStoreApi->exports["rsegvyrt87"];
        uint64_t g_spim = gEng.gmalloc(spim.length);
        uc_mem_write(gEng.uc, g_spim, spim.bytes, spim.length);
        uint64_t g_cpim_ptr = gEng.gmalloc(8);
        uint64_t g_cpim_len = gEng.gmalloc(4);
        uint64_t g_session  = gEng.gmalloc(4);
        int32_t rc = (int32_t)gEng.call(fn_start, (uint64_t)dsid, g_spim, spim.length, g_cpim_ptr, g_cpim_len, g_session);
        printf("[fpengine] ADIProvisioningStart -> %d\n", rc);
        if (rc != 0) return false;

        uint64_t cpim_addr = 0; uint32_t cpim_len = 0, session = 0;
        uc_mem_read(gEng.uc, g_cpim_ptr, &cpim_addr, 8);
        uc_mem_read(gEng.uc, g_cpim_len, &cpim_len, 4);
        uc_mem_read(gEng.uc, g_session, &session, 4);
        std::vector<uint8_t> cpim_bytes(cpim_len);
        uc_mem_read(gEng.uc, cpim_addr, cpim_bytes.data(), cpim_len);
        NSString *cpimB64 = [[NSData dataWithBytes:cpim_bytes.data() length:cpim_len] base64EncodedStringWithOptions:0];

        // 4. Call midFinishProvisioning with CPIM to get ptm, tk, rinfo
        NSDictionary *endBody = @{@"Header": @{}, @"Request": @{@"cpim": cpimB64}};
        NSDictionary *endHdrs = nil;
        NSData *endRespData = http_post_plist(endUrl, endBody, @{}, nil, &endHdrs);
        if (!endRespData) { fprintf(stderr, "[fpengine] midFinishProvisioning failed\n"); return false; }
        NSDictionary *endResp = [NSPropertyListSerialization propertyListWithData:endRespData options:0 format:nil error:nil];
        NSDictionary *r = endResp[@"Response"];
        NSString *ptmB64 = r[@"ptm"];
        NSString *tkB64  = r[@"tk"];
        id rinfoObj = r[@"X-Apple-I-MD-RINFO"] ?: r[@"rinfo"] ?: endHdrs[@"X-Apple-I-MD-RINFO"] ?: endHdrs[@"x-apple-i-md-rinfo"];
        NSString *rinfoStr = rinfoObj ? [NSString stringWithFormat:@"%@", rinfoObj] : @"17106176";
        printf("[fpengine] midFinishProvisioning respKeys=%s rinfo=%s\n",
               [[r.allKeys componentsJoinedByString:@","] UTF8String], rinfoStr.UTF8String);
        if (!ptmB64 || !tkB64) { fprintf(stderr, "[fpengine] missing ptm/tk: %s\n", endResp.description.UTF8String); return false; }
        NSData *ptm = [[NSData alloc] initWithBase64EncodedString:ptmB64 options:0];
        NSData *tk  = [[NSData alloc] initWithBase64EncodedString:tkB64 options:0];

        // 5. Call ADIProvisioningEnd(session, ptm, ptm_len, tk, tk_len)
        uint64_t fn_end = gStoreApi->exports["uv5t6nhkui"];
        uint64_t g_ptm = gEng.gmalloc(ptm.length);
        uint64_t g_tk  = gEng.gmalloc(tk.length);
        uc_mem_write(gEng.uc, g_ptm, ptm.bytes, ptm.length);
        uc_mem_write(gEng.uc, g_tk, tk.bytes, tk.length);
        rc = (int32_t)gEng.call(fn_end, (uint64_t)session, g_ptm, ptm.length, g_tk, tk.length);
        printf("[fpengine] ADIProvisioningEnd -> %d\n", rc);
        if (rc != 0) return false;

        // 6. Persist routing info directly to adi_dir/rinfo.txt AND call ADISetIDMSRouting
        std::string rinfoPath = gEng.adi_dir + "/rinfo.txt";
        if (FILE *rf = fopen(rinfoPath.c_str(), "wb")) {
            fprintf(rf, "%s\n", rinfoStr.UTF8String);
            fclose(rf);
        }
        uint64_t fn_setr = gStoreApi->exports["gJa8aF901k"];
        if (fn_setr) {
            uint64_t rinfo = (uint64_t)strtoull(rinfoStr.UTF8String, nullptr, 10);
            gEng.call(fn_setr, rinfo, (uint64_t)dsid);
        }
        return true;
    }
}

static AnisetteResult generate_anisette(int64_t dsid = -2) {
    AnisetteResult res;
    pthread_mutex_lock(&gEngLock);
    @autoreleasepool {
        uint64_t fn_isprov = gStoreApi->exports["aslgmuibau"];
        int32_t prov = (int32_t)gEng.call(fn_isprov, (uint64_t)dsid);
        std::string rinfoPath = gEng.adi_dir + "/rinfo.txt";
        bool hasRinfo = (access(rinfoPath.c_str(), R_OK) == 0);
        if (prov != 0 || !hasRinfo) {
            printf("[fpengine] need provision (rc=%d, hasRinfo=%d), provisioning now...\n", prov, hasRinfo ? 1 : 0);
            if (!provision_machine(dsid)) {
                res.adi_err = prov ? prov : -1;
                pthread_mutex_unlock(&gEngLock);
                return res;
            }
        }

        uint64_t fn_otp = gStoreApi->exports["qi864985u0"];
        uint64_t g_mid_ptr = gEng.gmalloc(8), g_mid_len = gEng.gmalloc(4);
        uint64_t g_otp_ptr = gEng.gmalloc(8), g_otp_len = gEng.gmalloc(4);
        int32_t rc = (int32_t)gEng.call(fn_otp, (uint64_t)dsid, g_mid_ptr, g_mid_len, g_otp_ptr, g_otp_len);
        if (rc != 0) {
            printf("[fpengine] ADIOTPRequest failed (%d), re-provisioning...\n", rc);
            if (provision_machine(dsid)) {
                rc = (int32_t)gEng.call(fn_otp, (uint64_t)dsid, g_mid_ptr, g_mid_len, g_otp_ptr, g_otp_len);
            }
        }
        res.adi_err = rc;
        if (rc == 0) {
            uint64_t mid_addr = 0, otp_addr = 0; uint32_t mid_len = 0, otp_len = 0;
            uc_mem_read(gEng.uc, g_mid_ptr, &mid_addr, 8);
            uc_mem_read(gEng.uc, g_mid_len, &mid_len, 4);
            uc_mem_read(gEng.uc, g_otp_ptr, &otp_addr, 8);
            uc_mem_read(gEng.uc, g_otp_len, &otp_len, 4);
            std::vector<uint8_t> mid(mid_len), otp(otp_len);
            uc_mem_read(gEng.uc, mid_addr, mid.data(), mid_len);
            uc_mem_read(gEng.uc, otp_addr, otp.data(), otp_len);

            uint64_t rinfo = 17106176;
            std::string rinfoPath = gEng.adi_dir + "/rinfo.txt";
            if (FILE *rf = fopen(rinfoPath.c_str(), "rb")) {
                unsigned long long saved = 0;
                if (fscanf(rf, "%llu", &saved) == 1 && saved != 0) rinfo = saved;
                fclose(rf);
            } else {
                uint64_t fn_getr = gStoreApi->exports["jkag7Bg01u"];
                if (fn_getr) {
                    uint64_t g_rinfo = gEng.gmalloc(8);
                    uint64_t tmp = 0;
                    if ((int32_t)gEng.call(fn_getr, (uint64_t)dsid, g_rinfo) == 0) {
                        uc_mem_read(gEng.uc, g_rinfo, &tmp, 8);
                        if (tmp != 0) rinfo = tmp;
                    }
                }
            }

            res.mid_b64 = [[[NSData dataWithBytes:mid.data() length:mid_len] base64EncodedStringWithOptions:0] UTF8String];
            res.otp_b64 = [[[NSData dataWithBytes:otp.data() length:otp_len] base64EncodedStringWithOptions:0] UTF8String];
            res.rinfo   = std::to_string(rinfo);
            res.device_id = gDeviceId;
            res.ok = true;
        }
    }
    pthread_mutex_unlock(&gEngLock);
    return res;
}

static void run_http_server(uint16_t port) {
    int srv = socket(AF_INET, SOCK_STREAM, 0);
    int yes = 1;
    setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    struct sockaddr_in addr = {};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons(port);
    if (bind(srv, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(srv, 16) != 0) {
        fprintf(stderr, "[fpengine] bind/listen failed on 127.0.0.1:%u (errno=%d)\n", port, errno);
        return;
    }
    printf("[fpengine] listening on http://127.0.0.1:%u/anisette\n", port);
    fflush(stdout);
    for (;;) {
        int c = accept(srv, nullptr, nullptr);
        if (c < 0) continue;
        char req[1024];
        ssize_t n = recv(c, req, sizeof(req) - 1, 0);
        if (n > 0) {
            req[n] = 0;
            bool isStore = (strstr(req, "GET /store") != nullptr);
            AnisetteResult r = generate_anisette(isStore ? -1 : -2);
            char body[1024];
            if (r.ok) {
                if (isStore) {
                    snprintf(body, sizeof(body),
                             "{\"ok\":true,\"X-Apple-AMD\":\"%s\",\"X-Apple-AMD-M\":\"%s\",\"X-Apple-AMD-RINFO\":\"%s\",\"X-Mme-Device-Id\":\"%s\"}\n",
                             r.otp_b64.c_str(), r.mid_b64.c_str(), r.rinfo.c_str(), r.device_id.c_str());
                } else {
                    snprintf(body, sizeof(body),
                             "{\"ok\":true,\"X-Apple-I-MD\":\"%s\",\"X-Apple-I-MD-M\":\"%s\",\"X-Apple-I-MD-RINFO\":\"%s\",\"X-Mme-Device-Id\":\"%s\"}\n",
                             r.otp_b64.c_str(), r.mid_b64.c_str(), r.rinfo.c_str(), r.device_id.c_str());
                }
            } else {
                snprintf(body, sizeof(body), "{\"ok\":false,\"error\":%d}\n", r.adi_err);
            }
            char hdr[256];
            int hl = snprintf(hdr, sizeof(hdr),
                              "HTTP/1.1 %s\r\nContent-Type: application/json\r\nContent-Length: %zu\r\nConnection: close\r\n\r\n",
                              r.ok ? "200 OK" : "500 Internal Server Error", strlen(body));
            send(c, hdr, (size_t)hl, 0);
            send(c, body, strlen(body), 0);
        }
        close(c);
    }
}

#include <spawn.h>
#include <sys/wait.h>

static void *sapd_supervisor(void *) {
    const char *sapd_path = "/usr/libexec/sapd";
    if (access(sapd_path, X_OK) != 0) {
        fprintf(stderr, "[fpengine] sapd not executable at %s (errno=%d)\n", sapd_path, errno);
        return nullptr;
    }
    for (;;) {
        pid_t pid = 0;
        char *argv_s[] = { (char *)sapd_path, nullptr };
        char *envp_s[] = { (char *)"HOME=/private/var/ngpu/sapd-home", (char *)"PATH=/usr/bin:/bin:/usr/sbin:/sbin", nullptr };
        int rc = posix_spawn(&pid, sapd_path, nullptr, nullptr, argv_s, envp_s);
        if (rc != 0) {
            fprintf(stderr, "[fpengine] posix_spawn(%s) failed: %d (%s)\n", sapd_path, rc, strerror(rc));
            sleep(5);
            continue;
        }
        fprintf(stderr, "[fpengine] spawned sapd pid=%d\n", (int)pid);
        int st = 0;
        waitpid(pid, &st, 0);
        fprintf(stderr, "[fpengine] sapd pid=%d exited status=0x%x (exit=%d sig=%d)\n",
                (int)pid, st, WIFEXITED(st) ? WEXITSTATUS(st) : -1, WIFSIGNALED(st) ? WTERMSIG(st) : 0);
        sleep(5);
    }
    return nullptr;
}

int main(int argc, char **argv) {
    bool testOnly = false;
    std::string libDir = "/private/var/ngpu/fp-engines";
    std::string adiDir = "/private/var/db/fuxi-adi";
    for (int i = 1; i < argc; ++i) {
        if (!strcmp(argv[i], "--lib-dir") && i + 1 < argc) libDir = argv[++i];
        else if (!strcmp(argv[i], "--adi-dir") && i + 1 < argc) adiDir = argv[++i];
        else if (!strcmp(argv[i], "--test")) testOnly = true;
    }
    if (!testOnly) {
        int con = open("/dev/console", O_WRONLY | O_NOCTTY);
        if (con >= 0) { dup2(con, 1); dup2(con, 2); if (con > 2) close(con); }
    }
    setvbuf(stdout, nullptr, _IOLBF, 0);
    setvbuf(stderr, nullptr, _IOLBF, 0);
    if (!init_guest_engine(libDir, adiDir)) {
        fprintf(stderr, "[fpengine] init_guest_engine FAILED\n");
        return 1;
    }
    if (testOnly) {
        AnisetteResult r = generate_anisette(-2);
        printf("[fpengine] TEST ok=%d err=%d\n  X-Apple-I-MD: %s\n  X-Apple-I-MD-M: %s\n  X-Apple-I-MD-RINFO: %s\n",
               r.ok ? 1 : 0, r.adi_err, r.otp_b64.c_str(), r.mid_b64.c_str(), r.rinfo.c_str());
        return r.ok ? 0 : 2;
    }
    pthread_t sapd_th;
    if (pthread_create(&sapd_th, nullptr, sapd_supervisor, nullptr) == 0) {
        pthread_detach(sapd_th);
    }
    run_http_server(6969);
    return 0;
}
