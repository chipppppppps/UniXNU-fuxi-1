// SPDX-License-Identifier: BSD-2-Clause-Patent
// Xiaomi 13 (fuxi) live stall/CPU/memory diagnostic snapshot over USB serial.
// Compiled with Mach private headers (osfmk/DEVELOPMENT/startup.o.json) by build-sheng-source-storage.py.
#include <kern/task.h>
#include <mach/task_policy.h>
extern uint32_t fuxi_latch_count;
#include <mach/vm_param.h>
#include <kern/thread.h>
#include <kern/simple_lock.h>
#include <kern/clock.h>
#include <kern/misc_protos.h>
#include <machine/machine_routines.h>
#include <arm/thread.h>
#include <ipc/ipc_space.h>
#include <ipc/ipc_port.h>
#include <pexpert/pexpert.h>
#include <string.h>
#if defined(__arm64e__)
#include <ptrauth.h>
#define FUXI_STRIP_PC(v) ((uint64_t)ptrauth_strip((void *)(uintptr_t)(v), ptrauth_key_return_address))
#else
#define FUXI_STRIP_PC(v) ((uint64_t)(v))
#endif

// Exact private BSD process ABI (do not mix BSD headers with Mach-private headers).
struct proc;
typedef struct proc *proc_t;
extern char *proc_best_name(proc_t);
extern int proc_pid(proc_t);
extern task_t proc_task(proc_t);
extern void proc_name(int pid, char *buf, int size);
/* fuxi round 48: threads by context switches since the previous snapshot (who wakes up most often) */
#define FUXI_CSW_SLOTS 1024
static struct {uint64_t tid; uint32_t last; uint32_t gen;} gCsw[FUXI_CSW_SLOTS];
/* fuxi r407 PROBE: every thread of locationd, printed (3 times at most) while its main thread is blocked outside mach_msg */
struct fuxi_loc_row {uint64_t tid, pc, fp, delta; int64_t trap; unsigned st;};
static struct fuxi_loc_row *gLoc;   /* allocated at run time: the kernel __DATA segment is full */
static unsigned gLocCount, gLocSlide; static int gLocPid;
static struct {uint32_t delta; int pid; uint64_t tid; char name[20]; char tn[24]; uint64_t fp, pc; unsigned slide;} gCswTop[8];
extern volatile uint64_t armcpu_sample[8][16] __attribute__((weak_import));
/* fuxi round 46: per core, the thread seen most often in the last 16 timer interrupts */
static uint64_t gSamp[8][16];
static struct {unsigned hits; int pid; uint64_t tid; char name[20]; char tn[24];} gSampBest[8];
extern void proc_iterate(unsigned, int (*)(proc_t, void *), void *, int (*)(proc_t, void *), void *);
extern uint64_t recount_thread_time_mach(struct thread *thread);

#define PROC_RETURNED 0
#define PROC_ALLPROCLIST (1U << 0)
#define PROC_NOWAITTRANS (1U << 2)

#define FUXI_TOP_CPU 5
#define FUXI_TOP_MEM 10
#define FUXI_TOP_PCPU 12
#define FUXI_WATCHED 8
#define FUXI_PREV_SLOTS 512
#define FUXI_PREV_PROBE 8

static int profile_pid571[2];
static const char *const kWatchedProcs[FUXI_WATCHED] = {
	"SpringBoard",
	"backboardd",
	"locationd",
	"AppStore",
	"Spotlight",
	"Preferences",
	"wifid",
	"iconservicesagent",
};

struct fuxi_prev_thr {
	uint64_t tid;
	uint64_t cpu;
	uint32_t gen;
};

struct fuxi_cpu_row {
	char name[18];
	int pid;
	uint64_t tid;
	uint64_t delta_mach;
	uint64_t pc;
	int64_t trap;
	unsigned state;
	int pri;
	unsigned slide;
	uint64_t fp;         /* fuxi r392: user frame pointer */
	char tname[24];     /* fuxi: kernel thread name (thread_set_thread_name) */
	uint64_t cont;      /* fuxi: continuation, unslid */
};

struct fuxi_mem_row {
	char name[18];
	int pid;
	uint64_t fp_bytes;
	unsigned threads;
};

struct fuxi_watch_row {
	int present;
	int pid;
	uint64_t fp_bytes;
	uint64_t proc_delta_mach;
	unsigned threads;
	unsigned running;
	unsigned slide;
	/* Main thread (first thread in task->threads) */
	int has_main;
	uint64_t main_tid;
	uint64_t main_delta_mach;
	unsigned main_state;
	int main_pri;
	unsigned main_hint;
	uint64_t main_wait_ev;
	uint64_t main_cont;
	uint64_t main_pc;
	uint64_t main_lr;
	uint64_t main_fp;
	char fx[64];
	int64_t main_trap;
	uint64_t main_opt;
	unsigned main_dest_port;
	int main_peer_pid;
	/* Hottest non-main thread in this watched process */
	int has_hot;
	uint64_t hot_tid;
	uint64_t hot_delta_mach;
	unsigned hot_state;
	int hot_pri;
	int64_t hot_trap;
	uint64_t hot_pc;
	uint64_t hot_lr;
};

struct fuxi_snap_ctx {
	uint32_t gen;
	unsigned procs_seen;
	unsigned busy_tasks;
	struct fuxi_cpu_row top_cpu[FUXI_TOP_CPU];
	struct fuxi_mem_row top_mem[FUXI_TOP_MEM];
	struct fuxi_mem_row top_pcpu[FUXI_TOP_PCPU];   /* fuxi: per-process CPU (fp_bytes holds the mach-time delta) */
	uint64_t cur_proc_delta, all_delta, all_fp;
	struct fuxi_watch_row watched[FUXI_WATCHED];
};

static struct fuxi_prev_thr gPrevThr[FUXI_PREV_SLOTS];
static struct fuxi_snap_ctx gSnap;
static uint32_t gSnapGen;
static unsigned gSnapBusy;

static uint64_t
prev_thr_delta(uint64_t tid, uint64_t now_cpu, uint32_t gen)
{
	struct fuxi_prev_thr *slot = NULL;
	struct fuxi_prev_thr *spare = NULL;
	for (unsigned p = 0; p < FUXI_PREV_PROBE; ++p) {
		struct fuxi_prev_thr *cand = &gPrevThr[(tid + p) & (FUXI_PREV_SLOTS - 1)];
		if (cand->tid == tid) {
			slot = cand;
			break;
		}
		if (!spare && (!cand->tid || (uint32_t)(gen - cand->gen) > 2)) {
			spare = cand;
		}
	}
	uint64_t delta = 0;
	if (slot) {
		if (now_cpu >= slot->cpu) {
			delta = now_cpu - slot->cpu;
		}
		slot->cpu = now_cpu;
		slot->gen = gen;
	} else {
		struct fuxi_prev_thr *dst = spare ? spare : &gPrevThr[tid & (FUXI_PREV_SLOTS - 1)];
		dst->tid = tid;
		dst->cpu = now_cpu;
		dst->gen = gen;
	}
	return delta;
}

static void
insert_top_cpu(struct fuxi_snap_ctx *ctx, const struct fuxi_cpu_row *row)
{
	if (!row->delta_mach) {
		return;
	}
	for (unsigned i = 0; i < FUXI_TOP_CPU; ++i) {
		if (row->delta_mach > ctx->top_cpu[i].delta_mach) {
			for (unsigned j = FUXI_TOP_CPU - 1; j > i; --j) {
				ctx->top_cpu[j] = ctx->top_cpu[j - 1];
			}
			ctx->top_cpu[i] = *row;
			return;
		}
	}
}

static void
insert_top_mem(struct fuxi_snap_ctx *ctx, const char *name, int pid, uint64_t fp_bytes, unsigned threads)
{
	if (!fp_bytes) {
		return;
	}
	for (unsigned i = 0; i < FUXI_TOP_MEM; ++i) {
		if (fp_bytes > ctx->top_mem[i].fp_bytes) {
			for (unsigned j = FUXI_TOP_MEM - 1; j > i; --j) {
				ctx->top_mem[j] = ctx->top_mem[j - 1];
			}
			strlcpy(ctx->top_mem[i].name, name ? name : "?", sizeof(ctx->top_mem[i].name));
			ctx->top_mem[i].pid = pid;
			ctx->top_mem[i].fp_bytes = fp_bytes;
			ctx->top_mem[i].threads = threads;
			return;
		}
	}
}

static int
watched_index(const char *name)
{
	if (!name) {
		return -1;
	}
	for (unsigned i = 0; i < FUXI_WATCHED; ++i) {
		if (!strcmp(name, kWatchedProcs[i])) {
			return (int)i;
		}
	}
	return -1;
}

static uint64_t
mach_to_ms(uint64_t ticks)
{
	uint64_t ns = 0;
	absolutetime_to_nanoseconds(ticks, &ns);
	return ns / 1000000ULL;
}


extern proc_t proc_find(int pid);
extern void bsd_getthreadname(void *uth, char *buffer);
extern int proc_rele(proc_t p);
extern vm_map_t get_task_map_reference(task_t);
extern void vm_map_deallocate(vm_map_t map);
extern kern_return_t vm_map_read_user(vm_map_t map, vm_map_address_t src_addr, void *dst_p, vm_size_t size);
static void
fuxi_print_user_stack(const char *name, int pid, uint64_t fp)
{
	proc_t p = proc_find(pid);
	if (!p) {
		return;
	}
	task_t task = proc_task(p);
	vm_map_t map = task ? get_task_map_reference(task) : NULL;
	if (map) {
		char line[560];
		int at = snprintf(line, sizeof(line), "[fuxi-ui]   %s[%d] stack:", name, pid);
		for (int depth = 0; depth < 24 && fp && !(fp & 0xf) && at < (int)sizeof(line) - 20; ++depth) {
			uint64_t frame[2] = {0, 0};
			if (vm_map_read_user(map, (vm_map_address_t)fp, frame, sizeof(frame)) != KERN_SUCCESS) {
				break;
			}
			const uint64_t ret = FUXI_STRIP_PC(frame[1]);
			if (!ret) {
				break;
			}
			at += snprintf(line + at, sizeof(line) - (size_t)at, " %llx", (unsigned long long)ret);
			if (frame[0] <= fp) {
				break;
			}
			fp = frame[0];
		}
		printf("%s\n", line);
		vm_map_deallocate(map);
	}
	proc_rele(p);
}

static int
scan_proc(proc_t p, void *arg)
{
	((struct fuxi_snap_ctx *)arg)->cur_proc_delta = 0;
	struct fuxi_snap_ctx *ctx = (struct fuxi_snap_ctx *)arg;
	const char *name = proc_best_name(p);
	const int pid = proc_pid(p);
	task_t task = proc_task(p);
	if (!task) {
		return PROC_RETURNED;
	}
	++ctx->procs_seen;

	const uint64_t fp_bytes = (pid > 0) ? get_task_phys_footprint(task) : 0ULL;
	const int widx = watched_index(name);
	if ((unsigned)widx < 2) __atomic_store_n(&profile_pid571[widx], pid, __ATOMIC_RELAXED);

	if (!task_lock_try(task)) {
		++ctx->busy_tasks;
		return PROC_RETURNED;
	}

	const unsigned total_thr = (unsigned)task->thread_count;
	const unsigned slide = task->task_shared_region_slide;
	ipc_space_t space = NULL;
	if (widx >= 0 && task->itk_space) {
		space = task->itk_space;
		is_reference(space);
	}

	struct fuxi_watch_row *wr = (widx >= 0) ? &ctx->watched[widx] : NULL;
	if (wr && !wr->present) {
		wr->present = 1;
		wr->pid = pid;
		wr->fp_bytes = fp_bytes;
		wr->threads = total_thr;
		wr->slide = slide;
		wr->main_peer_pid = -1;
	} else {
		wr = NULL;
	}

	unsigned visited = 0;
	thread_t thread;
	queue_iterate(&task->threads, thread, thread_t, task_threads) {
		if (visited++ >= 512) {
			break;
		}
		// fuxi: read without the thread's sched_lock. simple_lock_try on it panicked "Invalid spinlock" (lck_spin_try_lock_nopreempt,
		// locks_arm.c:343) on every boot with this snapshot enabled. The task lock held here keeps the thread on task->threads and its
		// memory alive; the fields are diagnostics only, so a torn value is acceptable.
		bool irq = ml_set_interrupts_enabled(false);
		const uint64_t tid = thread->thread_id;
		const unsigned st = (unsigned)thread->state;
		const int pri = thread->sched_pri;
		const unsigned hint = (unsigned)thread->block_hint;
		const uint64_t wait_ev = (uint64_t)thread->wait_event;
		const uint64_t cont = (uint64_t)thread->continuation;
		const uint64_t now_cpu = recount_thread_time_mach(thread);
		uint64_t pc = 0, lr = 0, opt = 0, fp = 0;
		int64_t trap = 0;
		unsigned dest_port = 0;
		arm_saved_state_t *upcb = thread->machine.upcb;
		if (upcb && is_saved_state64(upcb)) {
			pc = FUXI_STRIP_PC((uint64_t)get_saved_state_pc(upcb));
			lr = FUXI_STRIP_PC((uint64_t)get_saved_state_lr(upcb));
			fp = (uint64_t)get_saved_state_fp(upcb);
			trap = (int64_t)get_saved_state_reg(upcb, 16);
			opt = (uint64_t)get_saved_state_reg(upcb, 1);
			dest_port = (unsigned)get_saved_state_reg(upcb, 3);
		}
		ml_set_interrupts_enabled(irq);
		// Probe: the GPU addon plugin names a parked thread "fx ..." with its status bar hook state (build-fuxi-gpu-addon.py).
		if (wr) {
			void *uth = get_bsdthread_info(thread);
			if (uth) {
				char tname[64] = "";
				bsd_getthreadname(uth, tname);
				if (tname[0] == 'f' && tname[1] == 'x' && tname[2] == ' ') {
					strlcpy(wr->fx, tname, sizeof(wr->fx));
				}
			}
		}

		/* fuxi round 34: where the ADSP loader thread waits (state, wait event, block hint, saved kernel frames) */
		if (pid == 0) {
			void *uth2 = get_bsdthread_info(thread);
			char tn2[64] = "";
			if (uth2) bsd_getthreadname(uth2, tn2);
			if (!strcmp(tn2, "adsp")) {
				uint64_t f[8] = {0};
				const struct arm_kernel_saved_state *ks = (const struct arm_kernel_saved_state *)thread->machine.kstackptr;
				if (ks && !(st & TH_RUN)) {
					f[0] = ks->lr; uint64_t fp = ks->fp;
					for (int i = 1; i < 8 && fp && (fp & 7) == 0 && fp >= VM_MIN_KERNEL_ADDRESS; ++i) {
						f[i] = ((const uint64_t *)fp)[1]; fp = ((const uint64_t *)fp)[0];
					}
				}
				printf("[fuxi-adsp-thr] st=0x%x pri=%d hint=%u ev=0x%llx cont=0x%llx f=%llx %llx %llx %llx %llx %llx %llx %llx\n",
				    st, pri, hint, (unsigned long long)VM_KERNEL_UNSLIDE_OR_PERM(wait_ev), (unsigned long long)(cont ? VM_KERNEL_UNSLIDE(cont) : 0),
				    (unsigned long long)VM_KERNEL_UNSLIDE(FUXI_STRIP_PC(f[0])), (unsigned long long)VM_KERNEL_UNSLIDE(FUXI_STRIP_PC(f[1])), (unsigned long long)VM_KERNEL_UNSLIDE(FUXI_STRIP_PC(f[2])), (unsigned long long)VM_KERNEL_UNSLIDE(FUXI_STRIP_PC(f[3])), (unsigned long long)VM_KERNEL_UNSLIDE(FUXI_STRIP_PC(f[4])), (unsigned long long)VM_KERNEL_UNSLIDE(FUXI_STRIP_PC(f[5])), (unsigned long long)VM_KERNEL_UNSLIDE(FUXI_STRIP_PC(f[6])), (unsigned long long)VM_KERNEL_UNSLIDE(FUXI_STRIP_PC(f[7])));
			}
		}
		const uint64_t delta = prev_thr_delta(tid, now_cpu, ctx->gen);
		ctx->cur_proc_delta += delta;
		{
			const uint32_t cs = thread->c_switch;
			unsigned slot = (unsigned)(tid * 2654435761u) % FUXI_CSW_SLOTS, probes = 0;
			while (gCsw[slot].tid && gCsw[slot].tid != tid && probes++ < 16) slot = (slot + 1) % FUXI_CSW_SLOTS;
			uint32_t d = 0;
			if (gCsw[slot].tid == tid) d = cs - gCsw[slot].last;
			if (probes < 16) {gCsw[slot].tid = tid; gCsw[slot].last = cs;}
			unsigned low = 0;
			for (unsigned k = 1; k < 8; ++k) if (gCswTop[k].delta < gCswTop[low].delta) low = k;
			if (d > gCswTop[low].delta) {
				gCswTop[low].delta = d; gCswTop[low].pid = pid; gCswTop[low].tid = tid; gCswTop[low].fp = fp; gCswTop[low].pc = pc; gCswTop[low].slide = slide;
				strlcpy(gCswTop[low].name, name ? name : "?", sizeof(gCswTop[low].name)); gCswTop[low].tn[0] = 0;
				void *uth = get_bsdthread_info(thread); if (uth) { char tn[64] = ""; bsd_getthreadname(uth, tn); strlcpy(gCswTop[low].tn, tn, sizeof(gCswTop[low].tn)); }
			}
		}
		for (unsigned c = 0; c < 8; ++c) {
			unsigned h = 0;
			for (unsigned k = 0; k < 16; ++k) h += gSamp[c][k] == (uint64_t)(uintptr_t)thread;
			if (h > gSampBest[c].hits) {
				gSampBest[c].hits = h; gSampBest[c].pid = pid; gSampBest[c].tid = tid;
				strlcpy(gSampBest[c].name, name ? name : "?", sizeof(gSampBest[c].name));
				gSampBest[c].tn[0] = 0;
				void *uth = get_bsdthread_info(thread); if (uth) { char tn[64] = ""; bsd_getthreadname(uth, tn); strlcpy(gSampBest[c].tn, tn, sizeof(gSampBest[c].tn)); }
			}
		}
		if (delta) {
			struct fuxi_cpu_row crow;
			memset(&crow, 0, sizeof(crow));
			strlcpy(crow.name, name ? name : "?", sizeof(crow.name));
			crow.pid = pid;
			crow.tid = tid;
			crow.delta_mach = delta;
			crow.pc = pc;
			crow.fp = fp;
			crow.slide = slide;
			crow.trap = trap;
			crow.state = st;
			crow.pri = pri;
			crow.cont = cont ? (uint64_t)VM_KERNEL_UNSLIDE(cont) : 0;
			{ void *uth = get_bsdthread_info(thread); if (uth) { char tn[64] = ""; bsd_getthreadname(uth, tn); strlcpy(crow.tname, tn, sizeof(crow.tname)); } }
			insert_top_cpu(ctx, &crow);
		}

		if (wr) {
			wr->proc_delta_mach += delta;
			if (!strcmp(kWatchedProcs[widx], "locationd") && gLoc && gLocCount < 32) {
				gLoc[gLocCount].tid = tid; gLoc[gLocCount].pc = pc; gLoc[gLocCount].fp = fp; gLoc[gLocCount].delta = delta;
				gLoc[gLocCount].trap = trap; gLoc[gLocCount].st = (unsigned)st; ++gLocCount; gLocPid = pid; gLocSlide = slide;
			}
			if (st & TH_RUN) {
				++wr->running;
			}
			if (visited == 1) {
				wr->has_main = 1;
				wr->main_tid = tid;
				wr->main_delta_mach = delta;
				wr->main_state = st;
				wr->main_pri = pri;
				wr->main_hint = hint;
				wr->main_wait_ev = wait_ev;
				wr->main_cont = cont;
				wr->main_pc = pc;
				wr->main_lr = lr;
				wr->main_fp = fp;
				wr->main_trap = trap;
				wr->main_opt = opt;
				wr->main_dest_port = dest_port;
			} else if (delta > wr->hot_delta_mach) {
				wr->has_hot = 1;
				wr->hot_tid = tid;
				wr->hot_delta_mach = delta;
				wr->hot_state = st;
				wr->hot_pri = pri;
				wr->hot_trap = trap;
				wr->hot_pc = pc;
				wr->hot_lr = lr;
			}
		}
	}

	const unsigned dyRole = task->effective_policy.tep_role;
	task_unlock(task);

	/* DPU rate is display-wide. Only count consecutive foreground observations. */
	if (name && (!strcmp(name, "Aweme") || !strcmp(name, "Douyin") || !strcmp(name, "抖音"))) {
		static unsigned lastGen, lastLatch;
		static int lastPid;
		static uint64_t lastTick;
		const uint64_t tick = mach_absolute_time();
		const unsigned latch = __atomic_load_n(&fuxi_latch_count, __ATOMIC_ACQUIRE);
		const int fg = dyRole == TASK_FOREGROUND_APPLICATION;
		const int valid = fg && lastPid == pid && lastGen + 1 == ctx->gen && lastTick;
		const uint64_t ms = valid ? mach_to_ms(tick - lastTick) : 0;
		const unsigned frames = valid ? latch - lastLatch : 0;
		printf("[dy544] pid=%d role=%u fg=%d window_ms=%llu display_frames=%u display_fps_x10=%u cpu_ms=%llu mem_mb=%llu threads=%u\n",
		    pid, dyRole, fg, (unsigned long long)ms, frames,
		    ms ? (unsigned)(frames * 10000ULL / ms) : 0,
		    (unsigned long long)mach_to_ms(ctx->cur_proc_delta),
		    (unsigned long long)(fp_bytes >> 20), total_thr);
		lastGen = ctx->gen; lastPid = pid; lastLatch = latch; lastTick = fg ? tick : 0;
	}

	if (wr && wr->has_main && wr->main_trap == -47 && wr->main_dest_port && space) {
		ipc_port_t port = IP_NULL;
		if (ipc_port_translate_send(space, wr->main_dest_port, &port) == KERN_SUCCESS) {
			wr->main_peer_pid = ipc_port_get_receiver_task_locked(port, NULL);
			ip_mq_unlock(port);
		}
	}
	if (space) {
		is_release(space);
	}

	insert_top_mem(ctx, name, pid, fp_bytes, total_thr);
	ctx->all_fp += fp_bytes;
	if (pid != 0 || 1) {
		const uint64_t d = ctx->cur_proc_delta;
		ctx->all_delta += d;
		for (unsigned i = 0; d && i < FUXI_TOP_PCPU; ++i) {
			if (d > ctx->top_pcpu[i].fp_bytes) {
				for (unsigned j = FUXI_TOP_PCPU - 1; j > i; --j) ctx->top_pcpu[j] = ctx->top_pcpu[j - 1];
				strlcpy(ctx->top_pcpu[i].name, name ? name : "?", sizeof(ctx->top_pcpu[i].name));
				ctx->top_pcpu[i].pid = pid; ctx->top_pcpu[i].fp_bytes = d; ctx->top_pcpu[i].threads = total_thr;
				break;
			}
		}
	}
	return PROC_RETURNED;
}

void fuxi_stall_diag_tick(unsigned sec);

void
fuxi_stall_diag_tick(unsigned sec)
{
	if (__atomic_exchange_n(&gSnapBusy, 1, __ATOMIC_ACQUIRE)) {
		return;
	}
	memset(&gSnap, 0, sizeof(gSnap));
	memset(gSampBest, 0, sizeof(gSampBest));
	memset(gCswTop, 0, sizeof(gCswTop));
	gLocCount = 0;
	if (!gLoc) gLoc = kalloc_data(32 * sizeof(*gLoc), Z_WAITOK | Z_ZERO);
	if (&armcpu_sample[0][0]) for (unsigned c = 0; c < 8; ++c) for (unsigned k = 0; k < 16; ++k) gSamp[c][k] = armcpu_sample[c][k];
	gSnap.gen = ++gSnapGen;
	if (gSnap.gen == 1) printf("[dy544] ready\n");
	proc_iterate(PROC_ALLPROCLIST | PROC_NOWAITTRANS, scan_proc, &gSnap, NULL, NULL);

	printf("\n[fuxi-snap t=%us] gen=%u procs=%u busy=%u\n",
	    sec, gSnap.gen, gSnap.procs_seen, gSnap.busy_tasks);

	for (unsigned c = 0; c < 8; ++c)
		printf("[fuxi-cpusample] cpu%u %u/16 %s[%d] tid=%llu tn=%s\n", c, gSampBest[c].hits, gSampBest[c].name, gSampBest[c].pid,
		    (unsigned long long)gSampBest[c].tid, gSampBest[c].tn);
	for (unsigned k = 0; k < 8; ++k)
		if (gCswTop[k].delta)
			printf("[fuxi-csw] %u %s[%d] tid=%llu tn=%s\n", gCswTop[k].delta, gCswTop[k].name, gCswTop[k].pid,
			    (unsigned long long)gCswTop[k].tid, gCswTop[k].tn);
	for (unsigned k = 0; k < 8; ++k) {   /* fuxi r406 PROBE: a thread that wakes thousands of times a second: its user stack */
		static unsigned shown;
		if (gCswTop[k].delta > 5000 && gCswTop[k].pid && gCswTop[k].fp && shown++ < 24) {
			printf("[fuxi-ui]   slide=0x%x pc=0x%llx\n", gCswTop[k].slide, (unsigned long long)gCswTop[k].pc);
			fuxi_print_user_stack(gCswTop[k].name, gCswTop[k].pid, gCswTop[k].fp);
		}
	}
	/* Top 5 CPU threads over the last interval (skipped on baseline gen==1) */
	if (gSnap.gen > 1) {
		for (unsigned i = 0; i < FUXI_TOP_CPU; ++i) {
			const struct fuxi_cpu_row *r = &gSnap.top_cpu[i];
			if (!r->delta_mach) {
				break;
			}
			const uint64_t ms = mach_to_ms(r->delta_mach);
			if (ms < 50) {
				break;
			}
			printf("[fuxi-top] #%u %s[%d] tid=%llu cpu=%llums st=0x%x pri=%d trap=%lld pc=0x%llx tn=%s cont=0x%llx\n",
			    i + 1, r->name, r->pid, (unsigned long long)r->tid, (unsigned long long)ms,
			    r->state, r->pri, (long long)r->trap, (unsigned long long)r->pc, r->tname, (unsigned long long)r->cont);
			if (r->pid && r->fp && ms >= 3500) {   /* fuxi r392 PROBE: a thread that never stops: its user stack */
				static unsigned shown;
				if (shown++ < 24) {printf("[fuxi-ui]   slide=0x%x\n", r->slide); fuxi_print_user_stack(r->name, r->pid, r->fp);}
			}
		}
	}

	/* fuxi: CPU per process over the interval (ms of CPU time; kernel_task includes the idle threads) */
	if (gSnap.gen > 1) {
		printf("[fuxi-pcpu] all=%llums |", (unsigned long long)mach_to_ms(gSnap.all_delta));
		for (unsigned i = 0; i < FUXI_TOP_PCPU && gSnap.top_pcpu[i].fp_bytes; ++i)
			printf(" %s[%d]=%llums", gSnap.top_pcpu[i].name, gSnap.top_pcpu[i].pid, (unsigned long long)mach_to_ms(gSnap.top_pcpu[i].fp_bytes));
		printf("\n");
	}
	/* Top memory processes */
	printf("[fuxi-mem] all=%lluMB |", (unsigned long long)(gSnap.all_fp >> 20));
	for (unsigned i = 0; i < FUXI_TOP_MEM; ++i) {
		const struct fuxi_mem_row *m = &gSnap.top_mem[i];
		if (!m->fp_bytes) {
			break;
		}
		printf(" %s[%d]=%lluMB(%ut)",
		    m->name, m->pid, (unsigned long long)(m->fp_bytes >> 20), m->threads);
	}
	printf("\n");

	{
		static unsigned blocked, dumps;
		blocked = gLocCount && gLoc[0].trap != -47 ? blocked + 1 : 0;
		if (blocked >= 4 && dumps < 3) {
			++dumps; blocked = 0;
			printf("[fuxi-loc] locationd[%d] main blocked, %u threads, slide=0x%x\n", gLocPid, gLocCount, gLocSlide);
			for (unsigned k = 0; k < gLocCount; ++k) {
				printf("[fuxi-loc] #%u tid=%llu st=0x%x trap=%lld cpu=%llums pc=0x%llx\n", k, (unsigned long long)gLoc[k].tid, gLoc[k].st,
				    (long long)gLoc[k].trap, (unsigned long long)mach_to_ms(gLoc[k].delta), (unsigned long long)gLoc[k].pc);
				if (gLoc[k].fp) fuxi_print_user_stack("locationd", gLocPid, gLoc[k].fp);
			}
		}
	}
	/* Watched UI processes: main thread + any hot helper thread */
	for (unsigned i = 0; i < FUXI_WATCHED; ++i) {
		const struct fuxi_watch_row *w = &gSnap.watched[i];
		if (!w->present) {
			continue;
		}
		char peer_buf[20] = "-";
		if (w->main_peer_pid == 0) {
			strlcpy(peer_buf, "kernel", sizeof(peer_buf));
		} else if (w->main_peer_pid > 0) {
			proc_name(w->main_peer_pid, peer_buf, sizeof(peer_buf));
			if (!peer_buf[0]) {
				strlcpy(peer_buf, "?", sizeof(peer_buf));
			}
		}
		const uint64_t proc_ms = (gSnap.gen > 1) ? mach_to_ms(w->proc_delta_mach) : 0ULL;
		const uint64_t main_ms = (gSnap.gen > 1) ? mach_to_ms(w->main_delta_mach) : 0ULL;
		printf("[fuxi-ui] %s[%d] fp=%lluMB thr=%u run=%u dcpu=%llums slide=0x%x | main st=0x%x pri=%d cpu=%llums trap=%lld opt=0x%llx peer=%s[%d] hint=%u ev=0x%llx cont=0x%llx pc=0x%llx lr=0x%llx\n",
		    kWatchedProcs[i], w->pid, (unsigned long long)(w->fp_bytes >> 20),
		    w->threads, w->running, (unsigned long long)proc_ms, w->slide,
		    w->main_state, w->main_pri, (unsigned long long)main_ms,
		    (long long)w->main_trap, (unsigned long long)w->main_opt,
		    peer_buf, w->main_peer_pid, w->main_hint,
		    (unsigned long long)w->main_wait_ev, (unsigned long long)w->main_cont,
		    (unsigned long long)w->main_pc, (unsigned long long)w->main_lr);
		// Probe: the main thread's user call chain (frame records x29 -> {fp, lr}), read here without any lock held, to name what a
		// blocked main thread (Preferences waiting in mach_msg) waits for. Addresses are slid; subtract slide= to symbolize.
		if (w->fx[0]) {
			printf("[fuxi-ui]   %s[%d] %s\n", kWatchedProcs[i], w->pid, w->fx);
		}
		if (w->main_fp && (w->main_trap == -47 || !strcmp(kWatchedProcs[i], "AppStore"))) {
			fuxi_print_user_stack(kWatchedProcs[i], w->pid, w->main_fp);
		}
		if (gSnap.gen > 1 && w->has_hot) {
			const uint64_t hot_ms = mach_to_ms(w->hot_delta_mach);
			if (hot_ms >= 200) {
				printf("[fuxi-ui]   %s[%d] hot tid=%llu st=0x%x pri=%d cpu=%llums trap=%lld pc=0x%llx lr=0x%llx\n",
				    kWatchedProcs[i], w->pid, (unsigned long long)w->hot_tid,
				    w->hot_state, w->hot_pri, (unsigned long long)hot_ms,
				    (long long)w->hot_trap, (unsigned long long)w->hot_pc,
				    (unsigned long long)w->hot_lr);
			}
		}
	}

	__atomic_store_n(&gSnapBusy, 0, __ATOMIC_RELEASE);
}

// Sheng continuous-input profiling adapted to the fuxi task snapshot ABI.
// No scheduler locks or live stack reads. State and hint are advisory.
#include "FuxiWorker572.h"
void fuxi_profile571(uint32_t *out, struct Workers572 *workers, unsigned index) {
    for (unsigned k=0;k<2;k++,out+=4) {
        memset(out,0,4*sizeof(*out));
        int pid=__atomic_load_n(&profile_pid571[k],__ATOMIC_RELAXED);
        if(pid<=0) continue;
        proc_t p=proc_find(pid);
        if(!p) continue;
        task_t task=proc_task(p);
        if(task && watched_index(proc_best_name(p))==(int)k && task_lock_try(task)) {
            thread_t t;
            queue_iterate(&task->threads,t,thread_t,task_threads) {
                uint64_t ns=0;
                absolutetime_to_nanoseconds(recount_thread_time_mach(t),&ns);
                if(!out[0]) {
                    out[0]=(uint32_t)t->thread_id;
                    out[1]=((unsigned)t->state&255u)|(((unsigned)t->block_hint&255u)<<8);
                    out[2]=(uint32_t)(ns/1000);
                    out[3]=t->c_switch;
                    continue;
                }
                if(!workers || index>=128) break;
                unsigned slot=0;
                while(slot<workers->n && workers->w[slot].tid!=t->thread_id) ++slot;
                if(slot==128) {workers->overflow++;break;}
                struct Worker572 *w=&workers->w[slot];
                if(slot==workers->n) {
                    w->tid=t->thread_id; w->process=k;
                    void *uth=get_bsdthread_info(t);
                    if(uth) bsd_getthreadname(uth,w->name);
                    w->name[63]=0;
                    workers->n++;
                }
                unsigned cpu=(unsigned)(ns/1000), cs=t->c_switch;
                unsigned state=1;
                if(index && w->last==index) {
                    unsigned delta=cpu-w->cpu;
                    if(delta<1000000) {w->total+=delta; if(delta>100) state=3;}
                    if(state==1 && cs!=w->switches) state=2;
                }
                if(t->state & TH_RUN) state=4;
                w->samples[index]=state;
                w->last=index+1; w->cpu=cpu; w->switches=cs;
            }
            task_unlock(task);
        }
        proc_rele(p);
    }
}
