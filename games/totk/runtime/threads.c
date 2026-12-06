/* Adapted from pinned D2R Mobile host/hle_thread.c, MIT.
 * Game-specific diagnostics and optional timing accounting removed.
 * Core affinity is virtual bookkeeping; Darwin schedules pthreads. */
// Horizon 内核的线程与同步 SVC，原生实现：每个客体线程 = 一个宿主 pthread，跑在 SDK 给的客体栈上。
// SDK 的 nn::os 原样运行，只把它下面的「内核」换成宿主：
//   线程   0x08 CreateThread 0x09 StartThread 0x0A ExitThread 0x0B SleepThread 0x0C/0x0D 优先级 0x0E/0x0F 核掩码
//          0x10 GetCurrentProcessorNumber 0x25 GetThreadId 0x19 CancelSynchronization
//   锁     0x1A ArbitrateLock 0x1B ArbitrateUnlock（标签字 = 持有者句柄 | 0x40000000 有等待者）
//   条件   0x1C WaitProcessWideKeyAtomic 0x1D SignalProcessWideKey
//   地址   0x34 WaitForAddress 0x35 SignalToAddress
//   事件   0x45 CreateEvent 0x11 SignalEvent 0x12 ClearEvent 0x17 ResetSignal 0x18 WaitSynchronization 0x16 CloseHandle
// 语义按公开 Horizon 内核行为（Atmosphère mesosphère 的 KConditionVariable / KAddressArbiter / KSynchronization）。
// 所有等待挂在一把全局锁 G 上，每线程一个条件变量；先求正确，性能后量。
// Thread and synchronization SVCs of the Horizon kernel, implemented natively: each guest thread = one host pthread, running on the guest stack given by the SDK.
// The SDK's nn::os runs as is; only the "kernel" underneath it is replaced by the host:
//   Threads    0x08 CreateThread 0x09 StartThread 0x0A ExitThread 0x0B SleepThread 0x0C/0x0D priority 0x0E/0x0F core mask
//              0x10 GetCurrentProcessorNumber 0x25 GetThreadId 0x19 CancelSynchronization
//   Locks      0x1A ArbitrateLock 0x1B ArbitrateUnlock (tag word = owner handle | 0x40000000 has waiters)
//   Condition  0x1C WaitProcessWideKeyAtomic 0x1D SignalProcessWideKey
//   Address    0x34 WaitForAddress 0x35 SignalToAddress
//   Events     0x45 CreateEvent 0x11 SignalEvent 0x12 ClearEvent 0x17 ResetSignal 0x18 WaitSynchronization 0x16 CloseHandle
// Semantics follow the public Horizon kernel behavior (KConditionVariable / KAddressArbiter / KSynchronization of Atmosphère mesosphère).
// All waits hang on one global lock G, with one condition variable per thread; correctness first, performance to be measured later.
#define _DARWIN_C_SOURCE 1
#include "thread_compat.h"
#include "savestate.h"
#include "ipc.h"
#include <errno.h>
#include <sched.h>
#include <signal.h>
#include <stdatomic.h>
#include <sys/mman.h>
#include <sys/ucontext.h>
#include <time.h>
#include <mach/mach.h>
#include <pthread/qos.h>
#include <dlfcn.h>

__attribute__((weak)) pthread_key_t runtime_keys[8];
__attribute__((weak)) int runtime_thread_env_buffers(void **tls_out, size_t *tls_len_out, void **tlr_out, size_t *tlr_len_out) {
    if (tls_out) *tls_out = NULL;
    if (tls_len_out) *tls_len_out = 0;
    if (tlr_out) *tlr_out = NULL;
    if (tlr_len_out) *tlr_len_out = 0;
    return 0;
}
__attribute__((weak)) void runtime_thread_init_bare(void) { runtime_thread_init(); }
__attribute__((weak)) void dm_tls_ss_reconcile(const uintptr_t *tls_addrs, const uintptr_t *tlr_addrs, int count) { (void)tls_addrs; (void)tlr_addrs; (void)count; }
__attribute__((weak)) void dm_tls_ss_adopt_current(uintptr_t tls_addr, uintptr_t tlr_addr) { (void)tls_addr; (void)tlr_addr; }
__attribute__((weak)) void dm_tls_ss_disown_current(void) {}
__attribute__((weak)) void *dm_ipc_ss_recreate_session(const char *name) { (void)name; return NULL; }

#define R_TIMEOUT     0xEA01u   // 内核模块 1，描述 117 | Kernel module 1, description 117
#define R_CANCELLED   0xEC01u   // 118
#define R_BAD_HANDLE  0xE401u   // 114
#define R_BAD_STATE   0xFA01u   // 125
#define R_OUT_OF_RES  0xCE01u   // 103
#define WAITERS_BIT   0x40000000u
#define H_CUR_THREAD  0xFFFF8000u

enum { O_FREE, O_THREAD, O_EVENT_R, O_EVENT_W, O_SESSION, O_TMEM };   // O_SESSION / O_TMEM: IPC objects owned by ipc.c
typedef struct event { int signaled; int refs; } event_t;
typedef struct thr {
    uint32_t handle; uint64_t id;
    uint64_t entry, arg, stack_top; uint64_t host_context[2]; int prio, core; uint64_t mask;
    uint64_t born_ns, exit_ns; uint32_t born_tick, exit_tick;   // 建立 / 退出的时刻与当时的游戏拍（现场导出用：作业工人是不是在卡住前退的） | Time of creation / exit and the game tick at that time (for the state dump: did the job worker exit before the stall)
    int started, exited, cancel;
    pthread_t pt; pthread_cond_t cv;
    // 当前等待：kind 0=无 1=锁 2=条件 3=地址 4=同步对象
    // Current wait: kind 0=none 1=lock 2=condition 3=address 4=synchronization object
    int wkind, woke; uint64_t waddr, wkey; uint32_t wtag; int64_t wres;
    uint64_t wseq;             // 登记等待的先后序号：同优先级先到先醒（与 Horizon 内核 KThread 等待树同序） | Sequence number of wait registration: at equal priority first come, first woken (same order as the Horizon kernel's KThread wait tree)
    struct thr *next;          // 等待链 | Wait chain
    struct thr *all;           // 全部线程链（现场导出用） | All-threads chain (for the state dump)
    int last_svc; uint64_t last_lr, last_fp;
    int closed;                // 句柄已关：与 exited 同时成立才释放对象（Horizon：线程对象随最后一个引用消失） | Handle closed: the object is freed only when this holds together with exited (Horizon: the thread object goes away with the last reference)
    uint64_t nsvc;             // SVC 次数（现场导出用） | SVC count (for the state dump)
    mach_port_t mport;         // 宿主线程端口（取 CPU 时间） | Host thread port (to get CPU time)
    uint32_t qos;
    int cur_core;              // virtual core held while running guest code, -1 while blocked / not started
    int preempt;               // a higher-priority thread waits for this thread's core
    uint64_t cseq, core_since; struct thr *cnext;
    uint32_t wh[4]; int nwh;   // handles of the current WaitSynchronization (state dump)
    int last_hle;              // 1 + wrapper index of the last host call made while "hletrace" was on (state dump)
    uint64_t yrun_ns, yrun_svc;   // the current run of yields: when it started, and nsvc at its last yield (yield_backoff_ns)
    // Save-state stop-the-world / restore state (protected by G)
    pthread_cond_t pcv;
    int refs;
    _Atomic int pause_req;
    _Atomic int svc_state;     // bit 0 = inside SVC gate, bit 1 = pause requested
    uint64_t * _Atomic svc_regs;
    uint64_t svc_pc;
    int paused, sleeping;
    uintptr_t hle_stack_top;
    void *ss_tls_buf, *ss_tlr_buf;
    size_t ss_tls_len, ss_tlr_len;
    uint64_t ss_sleep_dl, ss_x18, ss_tls, ss_tlr;
    uint32_t ss_w_handles[64];
    int ss_wn;
    int ss_in_sig, ss_parked, ss_action, ss_wait_armed, ss_woken_p1;   // 0=resume, 1=kill, 2=restore_ctx, 3=restore_wait, 4=unstarted
    uint8_t *ss_tramp_stack;
    dm_ss_thr_snap_t *ss_restore;
    int ctx_ok;
    uint64_t ctx_x[29], ctx_fp, ctx_lr, ctx_sp, ctx_pc;
    uint32_t ctx_pstate, ctx_fpcr, ctx_fpsr;
    __uint128_t ctx_v[32];
} thr_t;
static thr_t *g_all;

static pthread_mutex_t G = PTHREAD_MUTEX_INITIALIZER;
static _Atomic int g_ss_world_stopped;
static pthread_cond_t g_ss_cv = PTHREAD_COND_INITIALIZER;
static pthread_once_t g_ss_pause_once = PTHREAD_ONCE_INIT;
static void ss_apply_action_locked(thr_t *t);   // caller holds G; never returns
static void ss_pause_install(void);
#define MAX_H 4096
static struct { int type; void *obj; } g_h[MAX_H];
static pthread_key_t g_keythr;
static uint64_t g_next_id = 0x51;
static thr_t *g_wait;          // 全部在等的线程（锁 / 条件 / 地址 / 同步） | All waiting threads (lock / condition / address / synchronization)

static uint32_t h_new(int type, void *obj) {     // 调用方持 G | Caller holds G
    for (int i = 1; i < MAX_H; i++) if (!g_h[i].type) { g_h[i].type = type; g_h[i].obj = obj; return 0x1000 + i; }
    die("句柄表满");
}
static void *h_peek(uint32_t h, int type) {      // 只查不报 | Lookup only, no report
    if (h == H_CUR_THREAD && type == O_THREAD) return (g_keythr ? pthread_getspecific(g_keythr) : NULL);
    unsigned i = h - 0x1000;
    if (i == 0 || i >= MAX_H || g_h[i].type != type) return NULL;
    return g_h[i].obj;
}
static void *h_get(uint32_t h, int type) {       // 查不到即报（句柄错是真错误） | Reports if not found (a wrong handle is a real error)
    void *o = h_peek(h, type);
    if (!o) LOG("句柄无效 %#x（要类型 %d）", h, type);
    return o;
}
static thr_t *cur(void) {
    thr_t *t = (g_keythr ? pthread_getspecific(g_keythr) : NULL);
    if (!t) die("非客体线程调用了线程 SVC");
    return t;
}

// ---------- 等待原语（持 G 调用）----------
// ---------- Wait primitives (called holding G) ----------
static void wait_unlink(thr_t *t) {
    for (thr_t **p = &g_wait; *p; p = &(*p)->next) if (*p == t) { *p = t->next; break; }
    t->next = NULL;
}
// 按内核顺序挑等待者：优先级数值小者优先，同优先级先登记者优先（持 G）。kind 1 按锁地址、2 按条件键、3 按地址匹配
// Pick a waiter in kernel order: numerically lower priority first, at equal priority the earlier registered first (holding G). kind 1 matches by lock address, 2 by condition key, 3 by address
static uint64_t g_wseq;
static thr_t *pick(int kind, uint64_t a) {
    thr_t *b = NULL;
    for (thr_t *t = g_wait; t; t = t->next) {
        if (t->wkind != kind || (kind == 2 ? t->wkey : t->waddr) != a) continue;
        if (!b || t->prio < b->prio || (t->prio == b->prio && t->wseq < b->wseq)) b = t;
    }
    return b;
}
static void wake(thr_t *t, int64_t res) { wait_unlink(t); t->wkind = 0; t->woke = 1; t->wres = res; pthread_cond_signal(&t->cv); }
// 挂起直到被唤醒或超时（ns<0 无限、0 立即超时）；返回 wres 或 R_TIMEOUT
// Suspend until woken or timed out (ns<0 infinite, 0 immediate timeout); returns wres or R_TIMEOUT
static int64_t block_inner(thr_t *t, int kind, int64_t ns);
// ---------- Virtual cores ----------
// Horizon runs at most one thread per core, and TOTK keys per-core data (allocators, job queues) by
// GetCurrentCoreNumber without locks. Guest threads therefore hold one of the three application cores while they
// run guest code; a core is given up only where Horizon would switch threads (waits, sleep, yield, exit, blocking
// host services) and handed to the best waiting thread (lowest priority value, then first come). A thread that a
// higher-priority waiter wants to preempt gives its core up at its next SVC. TOTK_FREE_CORES=1 disables this.
#define NCORE 3
static thr_t *g_core_owner[NCORE];
static thr_t *g_core_wait;
static int g_cores_on = -1;
static int cores_enabled(void) { if (g_cores_on < 0) g_cores_on = getenv("TOTK_FREE_CORES") ? 0 : 1; return g_cores_on; }
static int core_allowed(const thr_t *t, int c) { return (int)((t->mask >> c) & 1); }
static void core_grant(int c) {   // holding G: give free core c to the best waiter
    if (atomic_load_explicit(&g_ss_world_stopped, memory_order_acquire)) return;
    thr_t *b = NULL, **bp = NULL;
    for (thr_t **p = &g_core_wait; *p; p = &(*p)->cnext)
        if (core_allowed(*p, c) && (!b || (*p)->prio < b->prio || ((*p)->prio == b->prio && (*p)->cseq < b->cseq))) { b = *p; bp = p; }
    if (!b) return;
    *bp = b->cnext; b->cnext = NULL; b->cur_core = c; b->core_since = now_ns(); g_core_owner[c] = b; pthread_cond_signal(&b->cv);
}
static void core_wait_unlink(thr_t *t) {   // holding G
    for (thr_t **p = &g_core_wait; *p; p = &(*p)->cnext) if (*p == t) { *p = t->cnext; break; }
    t->cnext = NULL;
}
static void core_put(thr_t *t) {   // holding G
    if (t->cur_core < 0) return;
    int c = t->cur_core; t->cur_core = -1; t->preempt = 0; g_core_owner[c] = NULL; core_grant(c);
}
static void core_take(thr_t *t) {   // holding G; waits until a core in t's mask is handed over
    if (!cores_enabled() || t->cur_core >= 0) return;
    if (!(t->mask & ((1u << NCORE) - 1))) die("thread %#x core mask %#llx has no application core", t->handle, (unsigned long long)t->mask);
    int c = t->core >= 0 && t->core < NCORE && core_allowed(t, t->core) && !g_core_owner[t->core] ? t->core : -1;
    for (int i = 0; c < 0 && i < NCORE; i++) if (core_allowed(t, i) && !g_core_owner[i]) c = i;
    if (c >= 0 && !atomic_load_explicit(&g_ss_world_stopped, memory_order_acquire)) { t->cur_core = c; t->core_since = now_ns(); g_core_owner[c] = t; return; }
    t->cseq = ++g_wseq; t->cnext = g_core_wait; g_core_wait = t;
    for (int i = 0; i < NCORE; i++) if (core_allowed(t, i) && g_core_owner[i] && g_core_owner[i]->prio > t->prio) g_core_owner[i]->preempt = 1;
    while (t->cur_core < 0) {
        if (t->ss_action) { core_wait_unlink(t); t->ss_parked = 0; ss_apply_action_locked(t); }
        if (atomic_load(&t->pause_req)) { t->ss_parked = 1; pthread_cond_broadcast(&t->pcv); }
        pthread_cond_wait(&t->cv, &G);
        t->ss_parked = 0;
        if (t->ss_action) { core_wait_unlink(t); ss_apply_action_locked(t); }
    }
}
static thr_t *me_or_null(void) { return g_keythr ? pthread_getspecific(g_keythr) : NULL; }
void runtime_thread_note_hle(unsigned i) { thr_t *t = me_or_null(); if (t) t->last_hle = (int)i + 1; }   // hle_stack.c, while tracing
uint32_t runtime_thread_current_handle(void) { thr_t *t = me_or_null(); return t ? t->handle : 0; }
// Host services that wait for other threads or the GPU give the core up around the wait (no host locks held).
int runtime_core_away(void) {
    thr_t *t = me_or_null(); if (!t || t->cur_core < 0) return 0;
    pthread_mutex_lock(&G); core_put(t); pthread_mutex_unlock(&G); return 1;
}
void runtime_core_back(int *away) {
    thr_t *t = me_or_null(); if (!*away || !t) return;
    pthread_mutex_lock(&G); core_take(t); pthread_mutex_unlock(&G);
}
// Preemption point at SVC entry: a higher-priority thread waits for this core.
void runtime_core_checkpoint(void) {
    thr_t *t = me_or_null(); if (!t || !t->preempt) return;
    pthread_mutex_lock(&G); t->preempt = 0; core_put(t); core_take(t); pthread_mutex_unlock(&G);
}
int runtime_current_core(void) { thr_t *t = me_or_null(); return t ? (t->cur_core >= 0 ? t->cur_core : t->core) : -1; }

static int64_t block(thr_t *t,int kind,int64_t ns) {
    if (ns == 0) return block_inner(t, kind, ns);
    core_put(t); int64_t r = block_inner(t, kind, ns); core_take(t); return r;
}
static int64_t block_inner(thr_t *t, int kind, int64_t ns) {
    t->wkind = kind; t->woke = 0; t->next = g_wait; g_wait = t; t->wseq = ++g_wseq;
    if (!t->ss_wait_armed) { t->ss_wait_armed = 1; pthread_cond_broadcast(&g_ss_cv); }
    if (ns == 0) { wait_unlink(t); t->wkind = 0; return R_TIMEOUT; }
    struct timespec dl;
    int det_wait = ns > 0 && dm_detclock_enabled();
    uint64_t guest_deadline = det_wait ? guest_ns() + (uint64_t)ns : 0;
    t->ss_sleep_dl = 0;
    if (ns > 0 && !det_wait) {
        t->ss_sleep_dl = now_ns() + (uint64_t)ns;
        clock_gettime(CLOCK_REALTIME, &dl); dl.tv_sec += ns / 1000000000; dl.tv_nsec += ns % 1000000000;
        if (dl.tv_nsec >= 1000000000) { dl.tv_sec++; dl.tv_nsec -= 1000000000; }
    }
    while (!t->woke) {
        if (t->ss_action) { wait_unlink(t); t->wkind = 0; t->ss_sleep_dl = 0; ss_apply_action_locked(t); }
        int rc;
        if (det_wait) {
            uint64_t now = guest_ns();
            if (now >= guest_deadline) { wait_unlink(t); t->wkind = 0; t->ss_sleep_dl = 0; return R_TIMEOUT; }
            (void)(guest_deadline - now);
            rc = pthread_cond_wait(&t->cv, &G);
        } else rc = ns > 0 ? pthread_cond_timedwait(&t->cv, &G, &dl) : pthread_cond_wait(&t->cv, &G);
        if (t->ss_action) { wait_unlink(t); t->wkind = 0; t->ss_sleep_dl = 0; ss_apply_action_locked(t); }
        if (rc == ETIMEDOUT && !t->woke && (!det_wait || guest_ns() >= guest_deadline)) {
            if (atomic_load(&g_ss_world_stopped)) continue;
            wait_unlink(t); t->wkind = 0; t->ss_sleep_dl = 0; return R_TIMEOUT;
        }
    }
    t->ss_sleep_dl = 0;
    return t->wres;
}

// ---------- 锁 ----------
// ---------- Locks ----------
static inline uint32_t ld32(uint64_t a) { return __atomic_load_n((uint32_t *)a, __ATOMIC_SEQ_CST); }
static inline void st32(uint64_t a, uint32_t v) { __atomic_store_n((uint32_t *)a, v, __ATOMIC_SEQ_CST); }
static inline int cas32(uint64_t a, uint32_t *exp, uint32_t v) { return __atomic_compare_exchange_n((uint32_t *)a, exp, v, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST); }

// 释放 addr 处的锁：交给等在它上面的第一个线程，或清零（持 G）
// Release the lock at addr: hand it to the first thread waiting on it, or clear it to zero (holding G)
static void lock_handoff(uint64_t addr) {
    thr_t *w = pick(1, addr); int more = 0;
    if (!w) { st32(addr, 0); return; }
    for (thr_t *t = g_wait; t; t = t->next) if (t != w && t->wkind == 1 && t->waddr == addr) { more = 1; break; }
    st32(addr, w->wtag | (more ? WAITERS_BIT : 0));
    wake(w, 0);
}
// 让 t 去拿 addr 处的锁：空闲就直接拿到并唤醒，否则置等待者位并转为锁等待（持 G）
// Make t take the lock at addr: if free, it gets it directly and is woken, otherwise set the waiters bit and turn into a lock wait (holding G)
static void lock_acquire_for(thr_t *t, uint64_t addr, uint32_t tag) {
    uint32_t v = ld32(addr);
    for (;;) {
        if (v == 0) { if (cas32(addr, &v, tag)) { wake(t, 0); return; } continue; }
        if (cas32(addr, &v, v | WAITERS_BIT)) break;
    }
    t->wkind = 1; t->waddr = addr; t->wtag = tag;      // 仍在 g_wait 里，改为锁等待 | Still in g_wait, changed to a lock wait
    t->wseq = ++g_wseq;                                  // 内核把它新插进锁持有者的等待队列：同优先级排在已有锁等待者之后 | The kernel inserts it anew into the lock owner's wait queue: at equal priority it goes after the existing lock waiters
}

// ---------- 线程 ----------
// ---------- Threads ----------
extern void dm_thread_enter(uint64_t entry, uint64_t arg, uint64_t sp,uint64_t *host_context);
extern _Noreturn void runtime_thread_leave(const uint64_t *host_context,void *arg,void(*fn)(void *));   // entry.S
uint32_t (*dm_thread_tick_fn)(void);   // 取当前游戏拍；diag.c 初始化时登记（单测不登记，拍号记 0） | Gets the current game tick; registered when diag.c initializes (unit tests do not register it, the tick number is recorded as 0)
void crash_thread_init(void);
void guest_thread_init(void);   // thread.c：每线程 TSD 槽（门、x18、TLS、TLR）唯一设置点 | thread.c: the single place that sets the per-thread TSD slots (gate, x18, TLS, TLR)
__attribute__((weak)) void runtime_hle_stack_set(uintptr_t top) { (void)top; }   // standalone thread probe: no host-stack switch
static void *thread_main(void *p) {
    thr_t *t = p;
    pthread_setspecific(g_keythr, t);
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    qos_class_t qc = QOS_CLASS_UNSPECIFIED; int rp = 0;
    pthread_get_qos_class_np(pthread_self(), &qc, &rp); t->qos = (uint32_t)qc;
    t->mport = pthread_mach_thread_np(pthread_self());

    guest_thread_init();
    runtime_thread_env_buffers(&t->ss_tls_buf, &t->ss_tls_len, &t->ss_tlr_buf, &t->ss_tlr_len);
    t->ss_tls = runtime_keys[1] ? (uint64_t)(uintptr_t)pthread_getspecific(runtime_keys[1]) : 0;
    t->ss_tlr = runtime_keys[2] ? (uint64_t)(uintptr_t)pthread_getspecific(runtime_keys[2]) : 0;
    pthread_mutex_lock(&G);
    while (!t->started) {
        if (t->ss_action) ss_apply_action_locked(t);
        pthread_cond_wait(&t->cv, &G);
    }
    if (t->ss_action) ss_apply_action_locked(t);
    core_take(t);
    pthread_mutex_unlock(&G);
    { volatile char marker = 0; t->hle_stack_top = ((uintptr_t)&marker - 1024) & ~(uintptr_t)15; runtime_hle_stack_set(t->hle_stack_top); }   // host services of this thread run below this frame
    dm_thread_enter(t->entry, t->arg, t->stack_top,t->host_context);   // 不返回：客体须经 ExitThread 退出 | Does not return: the guest must exit through ExitThread
    die("客体线程入口返回");
}
static void thr_free(thr_t *t) {   // 持 G；从全部线程链摘下并释放 | Holding G; unlink from the all-threads chain and free
    for (thr_t **p = &g_all; *p; p = &(*p)->all) if (*p == t) { *p = t->all; break; }
    free(t->ss_tramp_stack);
    pthread_cond_destroy(&t->cv); pthread_cond_destroy(&t->pcv); free(t);
}
static void thr_put(thr_t *t) {   // holding G
    if (t->refs > 0) t->refs--;
    if (t->exited && t->closed && t->refs == 0) thr_free(t);
}

static _Noreturn void thread_exit_on_host(void *argument) {
    thr_t *t=argument;
    t->exit_ns = now_ns(); t->exit_tick = dm_thread_tick_fn ? dm_thread_tick_fn() : 0;
    // 这里不打日志：退出发生在客体线程自己的栈上（有的只有十几 KiB），带浮点的 printf 会把栈撑爆（真机冒烟：LibcurlResolver 退出时 SIGBUS，回溯 fprintf → __dtoa）。时刻只记下来，现场导出时再打
    // No logging here: the exit happens on the guest thread's own stack (some are only a dozen or so KiB), and a printf with floating point would blow the stack (real-device smoke test: SIGBUS when LibcurlResolver exits, backtrace fprintf → __dtoa). Only the time is recorded, and it is printed later in the state dump
    pthread_mutex_lock(&G);
    core_put(t);
    t->exited = 1;
    for (thr_t *w = g_wait; w; ) { thr_t *n = w->next; if (w->wkind == 4) wake(w, -1); w = n; }   // 同步等待者重查 | Synchronization waiters re-check
    pthread_setspecific(g_keythr, NULL);
    if (t->closed && t->refs == 0) thr_free(t);
    pthread_mutex_unlock(&G);
    pthread_exit(NULL);
}
static _Noreturn void thread_exit(thr_t *t) {
 if(t->host_context[0])runtime_thread_leave(t->host_context,t,thread_exit_on_host);
 thread_exit_on_host(t);
}
void dm_thread_returned(void) { die("客体线程入口函数返回（Horizon 要求 ExitThread）"); }

// 主线程登记，返回其句柄（交给 nnosInitialize 作主线程句柄）
// Register the main thread and return its handle (passed to nnosInitialize as the main thread handle)
uint32_t svc_thread_main_init(void) {
    pthread_key_create(&g_keythr, NULL);
    pthread_once(&g_ss_pause_once, ss_pause_install);
    thr_t *t = calloc(1, sizeof *t);
    pthread_cond_init(&t->cv, NULL);
    pthread_cond_init(&t->pcv, NULL);
    t->started = 1; t->prio = 44; t->core = 0; t->mask = 7; t->pt = pthread_self(); t->mport = pthread_mach_thread_np(t->pt);
    t->cur_core = -1;
    t->hle_stack_top = dm_hle_stack_current_top();
    pthread_mutex_lock(&G); t->handle = h_new(O_THREAD, t); t->id = g_next_id++; t->all = g_all; g_all = t; core_take(t); pthread_mutex_unlock(&G);
    pthread_setspecific(g_keythr, t);
    qos_class_t qc = QOS_CLASS_UNSPECIFIED; int rp = 0;
    pthread_get_qos_class_np(pthread_self(), &qc, &rp); t->qos = (uint32_t)qc;
    return t->handle;
}

static _Atomic uint64_t g_main_yield_n, g_main_yield_ns;   // 只有客体主线程写；诊断行在同一线程读 | Written only by the guest main thread; the diagnostic line reads it on the same thread
void dm_main_yield_stats(uint64_t *n, uint64_t *ns) { *n = g_main_yield_n; *ns = g_main_yield_ns; }
uint32_t dm_guest_work_qos(unsigned *count) {
    uint32_t qos = QOS_CLASS_UNSPECIFIED; unsigned n = 0;
    pthread_mutex_lock(&G);
    for (thr_t *t = g_all; t; t = t->all) {
        if (t->handle == 0x1001) continue;
        if (!n) qos = t->qos; else if (qos != t->qos) qos = UINT32_MAX;
        n++;
    }
    pthread_mutex_unlock(&G);
    if (count) *count = n;
    return qos;
}

// ---------- 同步对象 ----------
// ---------- Synchronization objects ----------
static int sig_obj(uint32_t h, int *bad) {    // 1=已触发（持 G） | 1 = signaled (holding G)
    unsigned i = h - 0x1000;
    if (h == H_CUR_THREAD) return 0;
    if (i == 0 || i >= MAX_H) { *bad = 1; return 0; }
    switch (g_h[i].type) {
    case O_THREAD: return ((thr_t *)g_h[i].obj)->exited;
    case O_EVENT_R: return ((event_t *)g_h[i].obj)->signaled;
    default: *bad = 1; return 0;
    }
}
static void wake_sync_waiters(void) {
    for (thr_t *w = g_wait; w; ) { thr_t *n = w->next; if (w->wkind == 4) wake(w, -1); w = n; }
}

static int64_t now_mono_ns(void) { struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts); return ts.tv_sec * 1000000000ll + ts.tv_nsec; }
void dm_guest_clock_advanced(void) {
    if (!dm_detclock_enabled()) return;
    pthread_mutex_lock(&G);
    for (thr_t *t = g_wait; t; t = t->next) if (t->wkind) pthread_cond_signal(&t->cv);
    pthread_mutex_unlock(&G);
}

// 处理线程 / 同步类 SVC；返回 1 = 已处理
// Handle thread / synchronization SVCs; returns 1 = handled
/* Yield back-off (after nxnative e06a8ec / b703be2). On the Switch a yield with nothing else runnable costs nothing; here
   a guest loop that polls and yields becomes a host busy spin (on the iPhone the system logged about 1,300 wake-ups a
   second for the game). A run of yields with no other SVC between them stays plain sched_yield for its first 2 ms:
   shorter waits are handoffs between working threads, such as the main thread waiting for its ModuleSystem workers on
   the frame's critical path (nxnative started at 200 µs and 1.4.3 then dropped itself to 20 fps). After that each yield
   sleeps an eighth of the run so far, 10 to 250 µs, with the virtual core given up, so a wait ends at most an eighth late.
   Off by default: on the Mac at about 100 fps (1.2.1 field save, 300 s each) it saved 3% CPU (708 -> 685 s) but frames
   dropped steadily, 10-15 per 300 instead of 0-3. TOTK_YIELD_BACKOFF=on turns it on (250:2000); =<cap µs>[:<start µs>]
   sets the cap and the start. Returns the sleep for a yield whose run started run_ns ago, 0 for a plain yield. */
static uint64_t yield_backoff_ns(uint64_t run_ns) {
    static int64_t cap = -1, start = 2000000;
    if (cap < 0) {
        const char *e = getenv("TOTK_YIELD_BACKOFF"); int64_t c = 0;
        if (e && !strcmp(e, "on")) c = 250000;
        else if (e && *e) { c = atoll(e) * 1000; const char *colon = strchr(e, ':'); if (colon) start = atoll(colon + 1) * 1000; }
        if (c) LOG("TOTK_YIELD_BACKOFF: a run of yields backs off after %lld us, sleeping at most %lld us", (long long)(start / 1000), (long long)(c / 1000));
        cap = c;
    }
    if (!cap || run_ns < (uint64_t)start) return 0;
    uint64_t s = run_ns / 8; if (s < 10000) s = 10000;
    return s < (uint64_t)cap ? s : (uint64_t)cap;
}

int svc_thread(int num, uint64_t *regs) {
    { thr_t *me = (g_keythr ? pthread_getspecific(g_keythr) : NULL); if (me) { me->last_svc = num; me->last_lr = regs[30]; me->last_fp = regs[29]; me->nsvc++; } }

    switch (num) {
    case 0x08: {  // CreateThread(→w1 句柄; x1 入口, x2 参数, x3 栈顶, w4 优先级, w5 核) | CreateThread(→w1 handle; x1 entry, x2 argument, x3 stack top, w4 priority, w5 core)
        if(!regs[1]||!regs[3]||(regs[3]&15)||(int)regs[4]<28||(int)regs[4]>59||(int)regs[5]<-3||(int)regs[5]>2){regs[0]=R_BAD_STATE;return 1;}
        thr_t *t = calloc(1, sizeof *t);
        if(!t)die("thread allocation");
        t->cur_core = -1;
        pthread_cond_init(&t->cv, NULL);
        pthread_cond_init(&t->pcv, NULL);
        t->entry = regs[1]; t->arg = regs[2]; t->stack_top = regs[3] & ~0xFull;
        t->prio = (int)regs[4]; t->core = (int)regs[5]; t->mask = t->core >= 0 ? 1ull << t->core : 7;
        t->born_ns = now_ns(); t->born_tick = dm_thread_tick_fn ? dm_thread_tick_fn() : 0;
        pthread_mutex_lock(&G); t->handle = h_new(O_THREAD, t); t->id = g_next_id++; t->all = g_all; g_all = t; pthread_mutex_unlock(&G);
        pthread_attr_t a; pthread_attr_init(&a); pthread_attr_setstacksize(&a, 8 << 20);   // also the host-service stack of this guest thread
        pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);   // 退出即回收宿主资源（客体经句柄等待，不 join） | Host resources are reclaimed on exit (the guest waits through the handle, no join)
        if (pthread_create(&t->pt, &a, thread_main, t)) die("pthread_create");
        pthread_attr_destroy(&a);
        LOG("CreateThread h=%#x entry=%#llx sp=%#llx", t->handle,t->entry,t->stack_top);
        regs[0] = 0; regs[1] = t->handle; return 1;
    }
    case 0x09: {  // StartThread(w0)
        pthread_mutex_lock(&G);
        thr_t *t = h_get((uint32_t)regs[0], O_THREAD);
        if (t) { t->started = 1; pthread_cond_signal(&t->cv); }
        pthread_mutex_unlock(&G);
        regs[0] = t ? 0 : R_BAD_HANDLE; return 1;
    }
    case 0x0A: thread_exit(cur()); return 1;
    case 0x0B: {  // SleepThread(x0 ns)；0/-1/-2 = 各类让出 | SleepThread(x0 ns); 0/-1/-2 = the various kinds of yield
        int64_t ns = (int64_t)regs[0];

        thr_t *self = cur();
        if (ns > 0) {
            pthread_mutex_lock(&G); core_put(self); self->sleeping = 1; self->ss_sleep_dl = now_ns() + (uint64_t)ns; pthread_mutex_unlock(&G);
            uint64_t dl = self->ss_sleep_dl;
            for (;;) {
                if (atomic_load_explicit(&g_ss_world_stopped, memory_order_acquire)) {
                    pthread_mutex_lock(&G);
                    self->ss_parked = 1;
                    pthread_cond_broadcast(&self->pcv);
                    while (atomic_load_explicit(&g_ss_world_stopped, memory_order_acquire)) {
                        if (self->ss_action) { self->sleeping = 0; self->ss_parked = 0; self->ss_sleep_dl = 0; ss_apply_action_locked(self); }
                        pthread_cond_wait(&self->pcv, &G);
                    }
                    self->ss_parked = 0;
                    if (self->ss_action) { self->sleeping = 0; self->ss_sleep_dl = 0; ss_apply_action_locked(self); }
                    pthread_mutex_unlock(&G);
                }
                uint64_t cur_ns = now_ns();
                if (cur_ns >= dl) break;
                uint64_t rem = dl - cur_ns;
                if (rem > 2000000ull) rem = 2000000ull;   /* 2 ms max chunk so world-stop parks quickly */
                struct timespec ts = {(time_t)(rem / 1000000000ull), (long)(rem % 1000000000ull)};
                nanosleep(&ts, 0);
            }
            pthread_mutex_lock(&G); self->sleeping = 0; self->ss_sleep_dl = 0; core_take(self); pthread_mutex_unlock(&G);
        }
        else {   // 让出（0 / -1 / -2）。主线程的让出次数与耗时记账：游戏渲染任务图「等全部做完」是纯轮询 + 让出（main+0x15ee898），量它占一帧多少 | Yield (0 / -1 / -2). Count and time of the main thread's yields are recorded: the game's render task graph "wait for everything to finish" is pure polling + yield (main+0x15ee898); measure how much of a frame it takes
            thr_t *me = (g_keythr ? pthread_getspecific(g_keythr) : NULL);
            uint64_t y0 = now_ns();
            if (me && me->nsvc != me->yrun_svc + 1) me->yrun_ns = y0;   // another SVC since the last yield: a new run
            if (me) me->yrun_svc = me->nsvc;
            pthread_mutex_lock(&G);   // Horizon yield: hand the core to a waiting thread of equal or higher priority
            int give = 0; for (thr_t *w = g_core_wait; w && !give; w = w->cnext) give = me->cur_core >= 0 && core_allowed(w, me->cur_core) && w->prio <= me->prio;
            if (give) { core_put(me); core_take(me); }
            pthread_mutex_unlock(&G);
            uint64_t backoff = !give && me ? yield_backoff_ns(y0 - me->yrun_ns) : 0;
            if (backoff) {   // a long poll: sleep with the core given up, as SleepThread(ns) does
                pthread_mutex_lock(&G); core_put(me); pthread_mutex_unlock(&G);
                struct timespec ts = {0, (long)backoff}; nanosleep(&ts, 0);
                pthread_mutex_lock(&G); core_take(me); pthread_mutex_unlock(&G);
            } else if (!give) sched_yield();
            if (me && me->handle == 0x1001) { g_main_yield_ns += now_ns() - y0; g_main_yield_n++; }
        }

        return 1;
    }
    case 0x0C: { pthread_mutex_lock(&G);thr_t *t = h_get((uint32_t)regs[1], O_THREAD); regs[0] = t ? 0 : R_BAD_HANDLE; regs[1] = t ? (uint64_t)t->prio : 0; pthread_mutex_unlock(&G);return 1; }
    case 0x0D: { if(regs[1]<28||regs[1]>59){regs[0]=R_BAD_STATE;return 1;}pthread_mutex_lock(&G);thr_t *t = h_get((uint32_t)regs[0], O_THREAD); if (t) t->prio = (int)regs[1]; regs[0] = t ? 0 : R_BAD_HANDLE;pthread_mutex_unlock(&G); return 1; }
    case 0x0E: { pthread_mutex_lock(&G);thr_t *t = h_get((uint32_t)regs[2], O_THREAD);
                 regs[0] = t ? 0 : R_BAD_HANDLE; regs[1] = t ? (uint64_t)(uint32_t)t->core : 0; regs[2] = t ? t->mask : 0;pthread_mutex_unlock(&G); return 1; }
    case 0x0F: {  // SetThreadCoreMask(w0, w1 理想核, x2 掩码)：-1 = 用进程缺省、-2/-3 = 不改理想核；宿主只记账 | SetThreadCoreMask(w0, w1 ideal core, x2 mask): -1 = use the process default, -2/-3 = leave the ideal core unchanged; the host only keeps the bookkeeping
        pthread_mutex_lock(&G);thr_t *t = h_get((uint32_t)regs[0], O_THREAD);
        if (t) { int c = (int)regs[1]; if (c >= 0) t->core = c; else if (c == -1) t->core = 0; if (regs[2]) t->mask = regs[2];
                 if (t == cur() && t->cur_core >= 0 && !core_allowed(t, t->cur_core)) { core_put(t); core_take(t); } }   // migrate off a core no longer allowed
        regs[0] = t ? 0 : R_BAD_HANDLE;pthread_mutex_unlock(&G); return 1;
    }
    case 0x10: { thr_t *t = cur(); regs[0] = (uint64_t)(uint32_t)(t->cur_core >= 0 ? t->cur_core : t->core); return 1; }   // GetCurrentProcessorNumber
    case 0x25: { pthread_mutex_lock(&G);thr_t *t = h_get((uint32_t)regs[1], O_THREAD); regs[0] = t ? 0 : R_BAD_HANDLE; regs[1] = t ? t->id : 0;pthread_mutex_unlock(&G); return 1; }

    case 0x1A: {  // ArbitrateLock(w0 持有者句柄, x1 地址, w2 本线程标签) | ArbitrateLock(w0 owner handle, x1 address, w2 this thread's tag)
        thr_t *t = cur(); uint64_t addr = regs[1];
        pthread_mutex_lock(&G);
        int64_t r = 0;
        if (ld32(addr) == ((uint32_t)regs[0] | WAITERS_BIT)) { t->waddr = addr; t->wtag = (uint32_t)regs[2]; r = block(t, 1, -1); }
        pthread_mutex_unlock(&G);
        regs[0] = (uint64_t)r; return 1;
    }
    case 0x1B: pthread_mutex_lock(&G); lock_handoff(regs[0]); pthread_mutex_unlock(&G); regs[0] = 0; return 1;
    case 0x1C: {  // WaitProcessWideKeyAtomic(x0 锁地址, x1 条件键, w2 标签, x3 超时) | WaitProcessWideKeyAtomic(x0 lock address, x1 condition key, w2 tag, x3 timeout)
        thr_t *t = cur(); uint64_t addr = regs[0], key = regs[1];
        pthread_mutex_lock(&G);
        // 顺序要紧：先置条件键 = 1，再放互斥锁。SDK 的 InternalConditionVariable::Signal 在用户态先读条件键、为 0 就不发 svc 0x1D；
        // 用户态抢互斥锁也不经过 G。原先先 lock_handoff 后置键：放锁后、置键前，别的线程可在用户态抢到锁、改完条件、读到键 0 就不唤醒，
        // 本线程随后挂上去永远等不到（并行负载下资源表读写锁 main+0x320e5e0 卡死：读者计数 0、锁空闲、写者条件键 1、写者仍在等）。
        // 挂进等待链在 block 里、仍持 G：svc 0x1D 要取 G，不会落在这之前
        // The order matters: first set the condition key = 1, then release the mutex. The SDK's InternalConditionVariable::Signal first reads the condition key in user mode, and does not issue svc 0x1D if it is 0;
        // grabbing the mutex in user mode does not go through G either. It used to do lock_handoff first and set the key after: after the release and before the key was set, another thread could grab the lock in user mode, change the condition, read key 0 and not wake anyone,
        // and this thread would then link itself in and wait forever (under parallel load the resource table read-write lock main+0x320e5e0 deadlocked: reader count 0, lock free, writer condition key 1, writer still waiting).
        // Linking into the wait chain happens inside block, still holding G: svc 0x1D has to take G, so it cannot land before this
#ifdef DM_TEST_HOOKS
#define CV_TEST_HOOK() { extern void (*dm_test_cv_after_release)(void); if (dm_test_cv_after_release) dm_test_cv_after_release(); }   // 单测：紧跟放锁之后、挂链之前 | Unit test: right after releasing the lock, before linking into the wait chain
#else
#define CV_TEST_HOOK()
#endif
#ifndef DM_TEST_CV_OLD_ORDER
        st32(key, 1);
        t->wkey = key; t->waddr = addr; t->wtag = (uint32_t)regs[2];
        lock_handoff(addr); CV_TEST_HOOK();
#else   // 仅单测 t_condvar 的负对照：还原修复前「先放锁、后置键」的顺序 | Negative control for the unit test t_condvar only: restores the pre-fix order "release the lock first, set the key after"
        lock_handoff(addr); CV_TEST_HOOK();
        st32(key, 1);
        t->wkey = key; t->waddr = addr; t->wtag = (uint32_t)regs[2];
#endif
        int64_t r = block(t, 2, (int64_t)regs[3]);   // 超时：不重新拿锁（用户态自己拿） | Timeout: the lock is not re-acquired (user mode takes it itself)
        pthread_mutex_unlock(&G);
        regs[0] = (uint64_t)r; return 1;
    }
    case 0x1D: {  // SignalProcessWideKey(x0 条件键, w1 个数，<=0 全部) | SignalProcessWideKey(x0 condition key, w1 count, <=0 all)
        uint64_t key = regs[0]; int cnt = (int)regs[1], n = 0;
        pthread_mutex_lock(&G);
        for (thr_t *w; (cnt <= 0 || n < cnt) && (w = pick(2, key)); n++) lock_acquire_for(w, w->waddr, w->wtag);   // 按内核顺序；转为锁等待或被唤醒后不再是 kind 2 | In kernel order; once turned into a lock wait or woken it is no longer kind 2
        int left = 0; for (thr_t *w = g_wait; w; w = w->next) if (w->wkind == 2 && w->wkey == key) { left = 1; break; }
        if (!left) st32(key, 0);
        pthread_mutex_unlock(&G);
        regs[0] = 0; return 1;
    }

    case 0x34: {  // WaitForAddress(x0 地址, w1 类型, w2 值, x3 超时)：0 小于则等、1 小于则减一再等、2 相等则等 | WaitForAddress(x0 address, w1 type, w2 value, x3 timeout): 0 wait if less than, 1 decrement if less than then wait, 2 wait if equal
        thr_t *t = cur(); uint64_t addr = regs[0]; int type = (int)regs[1]; int32_t val = (int32_t)regs[2];
        pthread_mutex_lock(&G);
        int64_t r; uint32_t v = ld32(addr);
        int ok = type == 2 ? (int32_t)v == val : (int32_t)v < val;
        if (ok && type == 1) { while (!cas32(addr, &v, v - 1)) if (!((int32_t)v < val)) { ok = 0; break; } }
        if (!ok) r = R_BAD_STATE;
        else { t->waddr = addr; r = block(t, 3, (int64_t)regs[3]); }
        pthread_mutex_unlock(&G);
        regs[0] = (uint64_t)r; return 1;
    }
    case 0x35: {  // SignalToAddress(x0 地址, w1 类型, w2 值, w3 个数)：0 唤醒、1 相等则加一并唤醒、2 相等则按等待数改值并唤醒 | SignalToAddress(x0 address, w1 type, w2 value, w3 count): 0 wake, 1 increment if equal and wake, 2 if equal modify the value by waiter count and wake
        uint64_t addr = regs[0]; int type = (int)regs[1]; int32_t val = (int32_t)regs[2]; int cnt = (int)regs[3];
        pthread_mutex_lock(&G);
        int nw = 0; for (thr_t *w = g_wait; w; w = w->next) if (w->wkind == 3 && w->waddr == addr) nw++;
        int64_t r = 0;
        if (type != 0) {
            int32_t nv = val + 1;
            if (type == 2) {
                if (cnt <= 0) nv = nw > 0 ? val - 1 : val + 1;
                else nv = nw == 0 ? val + 1 : nw <= cnt ? val - 1 : val;
            }
            uint32_t e = (uint32_t)val;
            if (!cas32(addr, &e, (uint32_t)nv)) r = R_BAD_STATE;
        }
        if (!r) { int n = 0;
            for (thr_t *w; (cnt <= 0 || n < cnt) && (w = pick(3, addr)); n++) wake(w, 0); }
        pthread_mutex_unlock(&G);
        regs[0] = (uint64_t)r; return 1;
    }

    case 0x45: {  // CreateEvent(→w1 写端, w2 读端) | CreateEvent(→w1 write end, w2 read end)
        event_t *e = calloc(1, sizeof *e); e->refs = 2;
        pthread_mutex_lock(&G); uint32_t hw = h_new(O_EVENT_W, e), hr = h_new(O_EVENT_R, e); pthread_mutex_unlock(&G);
        regs[0] = 0; regs[1] = hw; regs[2] = hr; return 1;
    }
    case 0x11: case 0x12: case 0x17: {  // SignalEvent(写端) / ClearEvent(任一端) / ResetSignal(读端，未触发报错) | SignalEvent(write end) / ClearEvent(either end) / ResetSignal(read end, error if not signaled)
        pthread_mutex_lock(&G);
        // SignalEvent 只认写端；ClearEvent 两端都认；ResetSignal 只认读端
        // SignalEvent accepts only the write end; ClearEvent accepts both ends; ResetSignal accepts only the read end
        uint32_t h = (uint32_t)regs[0];
        event_t *e = num == 0x11 ? h_peek(h, O_EVENT_W) : num == 0x17 ? h_peek(h, O_EVENT_R)
                   : (h_peek(h, O_EVENT_W) ? h_peek(h, O_EVENT_W) : h_peek(h, O_EVENT_R));
        int64_t r = 0;
        if (!e) { r = (num == 0x17 && h_peek(h, O_THREAD)) ? R_BAD_STATE : R_BAD_HANDLE;
                  if (r == R_BAD_HANDLE) LOG("事件 SVC %#x 句柄无效 %#x", num, h); }
        else if (num == 0x11) { e->signaled = 1; wake_sync_waiters(); }
        else if (num == 0x17 && !e->signaled) r = R_BAD_STATE;
        else e->signaled = 0;
        pthread_mutex_unlock(&G);
        regs[0] = (uint64_t)r; return 1;
    }
    case 0x18: {  // WaitSynchronization(→w1 下标; x1 句柄数组, w2 个数, x3 超时) | WaitSynchronization(→w1 index; x1 handle array, w2 count, x3 timeout)
        thr_t *t = cur(); const uint32_t *hs = (const uint32_t *)regs[1]; int n = (int)regs[2]; int64_t ns = (int64_t)regs[3];
        if(n<0||n>64||(!hs&&n)){regs[0]=R_BAD_STATE;return 1;}
        int64_t deadline = ns > 0 ? (dm_detclock_enabled() ? (int64_t)guest_ns() : now_mono_ns()) + ns : 0;
        pthread_mutex_lock(&G);
        t->nwh = n; for (int i = 0; i < n && i < 4; i++) t->wh[i] = hs[i];
        t->ss_wn = n; for (int i = 0; i < n && i < 64; i++) t->ss_w_handles[i] = hs[i];
        int64_t r; int idx = -1;
        for (;;) {
            if (t->cancel) { t->cancel = 0; r = R_CANCELLED; break; }
            int bad = 0;
            for (int i = 0; i < n && idx < 0; i++) if (sig_obj(hs[i], &bad)) idx = i;
            if (bad) { r = R_BAD_HANDLE; break; }
            if (idx >= 0) { r = 0; break; }
            int64_t left = ns < 0 ? -1 : ns == 0 ? 0 : deadline - (dm_detclock_enabled() ? (int64_t)guest_ns() : now_mono_ns());
            if (ns > 0 && left <= 0) { r = R_TIMEOUT; break; }
            if (block(t, 4, left) == R_TIMEOUT) { r = R_TIMEOUT; break; }
        }
        pthread_mutex_unlock(&G);
        regs[0] = (uint64_t)r; regs[1] = idx >= 0 ? (uint64_t)idx : 0; return 1;
    }
    case 0x19: {  // CancelSynchronization(w0 线程) | CancelSynchronization(w0 thread)
        pthread_mutex_lock(&G);
        thr_t *t = h_get((uint32_t)regs[0], O_THREAD);
        if (t) { t->cancel = 1; if (t->wkind == 4) wake(t, -1); }
        pthread_mutex_unlock(&G);
        regs[0] = t ? 0 : R_BAD_HANDLE; return 1;
    }
    case 0x16: {  // CloseHandle(w0)：事件两端都关才释放；线程句柄关闭后槽位回收，对象在线程也退出后释放 | CloseHandle(w0): an event is freed only when both ends are closed; after a thread handle is closed the slot is recycled, and the object is freed once the thread has also exited
        pthread_mutex_lock(&G);
        unsigned i = (uint32_t)regs[0] - 0x1000;int valid=0;
        if (i > 0 && i < MAX_H && (g_h[i].type == O_EVENT_R || g_h[i].type == O_EVENT_W)) {
            valid=1;event_t *e = g_h[i].obj; if (--e->refs == 0) free(e);
            g_h[i].type = O_FREE; g_h[i].obj = NULL;
        } else if (i > 0 && i < MAX_H && (g_h[i].type == O_SESSION || g_h[i].type == O_TMEM)) {
            valid=1;void *o = g_h[i].obj; int session = g_h[i].type == O_SESSION;
            g_h[i].type = O_FREE; g_h[i].obj = NULL;
            pthread_mutex_unlock(&G);
            if (session) runtime_ipc_session_closed(o); else runtime_ipc_tmem_closed(o);
            pthread_mutex_lock(&G);
        } else if (i > 0 && i < MAX_H && g_h[i].type == O_THREAD) {
            valid=1;thr_t *t = g_h[i].obj;
            g_h[i].type = O_FREE; g_h[i].obj = NULL;
            t->closed = 1;
            if (t->exited && t->refs == 0) thr_free(t);
        }
        pthread_mutex_unlock(&G);
        regs[0] = valid?0:R_BAD_HANDLE; return 1;
    }
    }
    return 0;
}

// ---------- 服务层的 SystemEvent ----------
// 真机：服务把内核事件的读端交给客户端，客体经 SDK nn::os 等待。宿主：在客体线程上调 SDK 自己的
// CreateSystemEvent(跨进程=true)，SDK 经 SVC 0x45 建出内核事件；记下写端句柄，之后任何线程（含宿主音频线程）都可触发。
// ---------- SystemEvent of the service layer ----------
// Real device: the service hands the read end of a kernel event to the client, and the guest waits on it through SDK nn::os. Host: on a guest thread, call the SDK's own
// CreateSystemEvent(inter-process=true), and the SDK creates the kernel event through SVC 0x45; the write-end handle is recorded, after which any thread (including the host audio thread) can signal it.
static struct { void *ev; uint32_t wh; } g_se[512];
static int g_nse;
static pthread_mutex_t g_se_lock = PTHREAD_MUTEX_INITIALIZER;
static uint32_t se_find(void *ev) {
    for (int i = 0; i < g_nse; i++) if (g_se[i].ev == ev) return g_se[i].wh;
    return 0;
}
void hle_bind_system_event(void *ev, int autoclear) {      // 必须在客体线程上调（要执行 SDK 代码） | Must be called on a guest thread (it has to execute SDK code)
    pthread_mutex_lock(&g_se_lock); uint32_t wh = se_find(ev); pthread_mutex_unlock(&g_se_lock);
    if (wh) return;
    if (!(g_keythr ? pthread_getspecific(g_keythr) : NULL)) die("hle_bind_system_event 须在客体线程上调用");
    static uint32_t (*create)(void *, int, int); static uint32_t (*getw)(const void *);
    if (!create) { create = guest_sym("_ZN2nn2os17CreateSystemEventEPNS0_15SystemEventTypeENS0_14EventClearModeEb");
                   getw = guest_sym("_ZN2nn2os30GetWritableHandleOfSystemEventEPKNS0_15SystemEventTypeE"); }
    uint32_t r = create(ev, autoclear, 1);
    if (r) die("CreateSystemEvent 失败 %#x", r);
    wh = getw(ev);
    pthread_mutex_lock(&g_se_lock);
    if (g_nse >= (int)(sizeof g_se / sizeof g_se[0])) die("SystemEvent 绑定表满");
    g_se[g_nse].ev = ev; g_se[g_nse++].wh = wh;
    pthread_mutex_unlock(&g_se_lock);
}
void hle_signal_system_event(void *ev) {   // 未绑定的按手动清除即时绑定（只能在客体线程上发生） | An unbound one is bound on the spot as manual-clear (can only happen on a guest thread)
    if (atomic_load_explicit(&g_ss_world_stopped, memory_order_acquire)) return;
    pthread_mutex_lock(&g_se_lock); uint32_t wh = se_find(ev); pthread_mutex_unlock(&g_se_lock);
    if (!wh) {
        if (!g_keythr || !pthread_getspecific(g_keythr)) return;
        hle_bind_system_event(ev, 0);
        pthread_mutex_lock(&g_se_lock); wh = se_find(ev); pthread_mutex_unlock(&g_se_lock);
    }
    pthread_mutex_lock(&G);
    event_t *e = h_peek(wh, O_EVENT_W);
    if (e) { e->signaled = 1; wake_sync_waiters(); }
    pthread_mutex_unlock(&G);
}

// ---------- IPC support (ipc.c): sessions, transfer memory and service-owned events ----------
// Weak fallbacks keep standalone thread tests linkable; the runtime links the real ipc.c versions.
__attribute__((weak)) void runtime_ipc_session_closed(void *s) { (void)s; die("IPC session closed without ipc.c"); }
__attribute__((weak)) void runtime_ipc_tmem_closed(void *t) { (void)t; die("transfer memory closed without ipc.c"); }
uint32_t runtime_handle_new(int session, void *obj) { pthread_mutex_lock(&G); uint32_t h = h_new(session ? O_SESSION : O_TMEM, obj); pthread_mutex_unlock(&G); return h; }
void *runtime_handle_get(uint32_t h, int session) { pthread_mutex_lock(&G); void *o = h_peek(h, session ? O_SESSION : O_TMEM); pthread_mutex_unlock(&G); return o; }
// Service-side event: returns the writable handle kept by the service.
uint32_t runtime_event_new(void) {
    event_t *e = calloc(1, sizeof *e); if (!e) die("event allocation"); e->refs = 1;
    pthread_mutex_lock(&G); uint32_t hw = h_new(O_EVENT_W, e); pthread_mutex_unlock(&G); return hw;
}
// Copy-handle transfer of the readable end: each call gives the client its own handle to the same event.
uint32_t runtime_event_readable(uint32_t hw) {
    pthread_mutex_lock(&G); event_t *e = h_get(hw, O_EVENT_W); if (!e) die("service event handle %#x", hw);
    e->refs++; uint32_t hr = h_new(O_EVENT_R, e); pthread_mutex_unlock(&G); return hr;
}
void runtime_event_signal(uint32_t hw) {
    if (atomic_load_explicit(&g_ss_world_stopped, memory_order_acquire)) return;
    pthread_mutex_lock(&G); event_t *e = h_peek(hw, O_EVENT_W);
    if (e) { e->signaled = 1; wake_sync_waiters(); }
    pthread_mutex_unlock(&G);
}

// ---------- Diagnostics: TOTK_DUMP_AFTER=<seconds> prints every guest thread's wait state and guest return chain ----------
#include "mach_vm_compat.h"
#include <unistd.h>
__attribute__((weak)) void runtime_describe_address(uint64_t a, char *out, size_t n) { snprintf(out, n, "%#llx", (unsigned long long)a); }   // loader.c names modules
__attribute__((weak)) uint64_t runtime_account_lock_owner(void) { return 0; }   // account.c is not linked into the thread probe
__attribute__((weak)) void runtime_hle_describe(unsigned i, char *out, size_t n) { snprintf(out, n, "wrapper %u", i); }   // hle_stack.c names it
static void dump_chain(uint64_t lr, uint64_t fp) {
    char where[96]; runtime_describe_address(lr, where, sizeof where); fprintf(stderr, "    %s", where);
    for (int i = 0; i < 10 && fp && !(fp & 15); i++) {
        uint64_t f[2]; mach_vm_size_t got = 0;
        if (mach_vm_read_overwrite(mach_task_self(), fp, 16, (mach_vm_address_t)(uintptr_t)f, &got) != KERN_SUCCESS || got != 16) break;
        runtime_describe_address(f[1], where, sizeof where); fprintf(stderr, " <- %s", where);
        if (f[0] == fp) break; fp = f[0];   // frames may move between the guest and host stacks
    }
    fputc('\n', stderr);
}
static void dump_threads(unsigned secs);
static void *dump_after(void *arg) { unsigned secs = (unsigned)(uintptr_t)arg; sleep(secs); dump_threads(secs); return NULL; }
/* TOTK_LISTCHECK=<heap-relative object offset>: watch the two intrusive lists at +0x48/+0x60 of one game allocator
   object (seen corrupted after the startup logo) and dump all threads the moment a node's next link is null. */
uint64_t runtime_heap_base(void) __attribute__((weak));
uint64_t runtime_heap_base(void) { return 0; }
static void *list_check(void *arg) {
    uint64_t off = (uint64_t)(uintptr_t)arg;
    for (;;) {
        usleep(200);
        uint64_t base = runtime_heap_base(); if (!base) continue;
        const uint64_t obj = base + off;
        for (int l = 0; l < 2; l++) {
            uint64_t sentinel = obj + (l ? 0x60 : 0x48), head[2]; mach_vm_size_t got = 0;
            if (mach_vm_read_overwrite(mach_task_self(), sentinel, 16, (mach_vm_address_t)(uintptr_t)head, &got) != KERN_SUCCESS) continue;
            uint64_t node = head[1];
            for (int n = 0; n < 100000 && node && node != sentinel; n++) {
                uint64_t link[2];
                if (mach_vm_read_overwrite(mach_task_self(), node, 16, (mach_vm_address_t)(uintptr_t)link, &got) != KERN_SUCCESS) break;
                if (!link[1]) {
                    usleep(50); uint64_t again[2];
                    if (mach_vm_read_overwrite(mach_task_self(), node, 16, (mach_vm_address_t)(uintptr_t)again, &got) == KERN_SUCCESS && !again[1]) {
                        fprintf(stderr, "[totk-listcheck] list +%#x node %#llx has null next (prev %#llx)\n", l ? 0x60 : 0x48, (unsigned long long)node, (unsigned long long)again[0]);
                        dump_threads(0); return NULL;
                    }
                    break;
                }
                node = link[1];
            }
        }
    }
}
static void dump_threads(unsigned secs) {
    int locked = 0; for (int i = 0; i < 100 && !(locked = pthread_mutex_trylock(&G) == 0); i++) usleep(10000);
    fprintf(stderr, "[totk-dump] global thread lock %s\n", locked ? "acquired" : "HELD BY ANOTHER THREAD (dumping without it)");
    fprintf(stderr, "[totk-dump] guest threads after %u s\n", secs);
    { fprintf(stderr, "[totk-dump] account lock owner host tid %llu\n", (unsigned long long)runtime_account_lock_owner()); }
    for (int c = 0; c < NCORE; c++) fprintf(stderr, "[totk-dump] core %d owner %#x for %.1f ms\n", c, g_core_owner[c] ? g_core_owner[c]->handle : 0,
                                            g_core_owner[c] ? (now_ns() - g_core_owner[c]->core_since) / 1e6 : 0.0);
    for (thr_t *w = g_core_wait; w; w = w->cnext) fprintf(stderr, "[totk-dump] core waiter %#x prio %d mask %#llx ideal %d\n", w->handle, w->prio, (unsigned long long)w->mask, w->core);
    thr_t *run[64]; int nrun = 0;
    for (thr_t *t = g_all; t; t = t->all) {
        uint32_t word = 0; if (t->wkind == 1 && t->waddr) memcpy(&word, (const void *)(uintptr_t)t->waddr, 4);
        uint64_t htid = 0; if (t->pt) pthread_threadid_np(t->pt, &htid);
        fprintf(stderr, "[totk-dump] tid=%llu ", (unsigned long long)htid);
        fprintf(stderr, "core=%d mask=%#llx ", t->cur_core, (unsigned long long)t->mask);
        fprintf(stderr, "h=%#x prio=%d %s wait=%d addr=%#llx key=%#llx tag=%#x word=%#x last_svc=%#x nsvc=%llu\n", t->handle, t->prio,
                t->exited ? "exited" : t->started ? "run" : "new", t->wkind, (unsigned long long)t->waddr, (unsigned long long)t->wkey, t->wtag, word, t->last_svc, (unsigned long long)t->nsvc);
        if (t->wkind == 4) { fprintf(stderr, "    waiting on %d handle(s):", t->nwh); for (int i = 0; i < t->nwh && i < 4; i++) fprintf(stderr, " %#x", t->wh[i]); fputc('\n', stderr); }
        if (t->last_hle) { char nm[256]; runtime_hle_describe((unsigned)t->last_hle - 1, nm, sizeof nm); fprintf(stderr, "    last host call while tracing: %s\n", nm); }
        dump_chain(t->last_lr, t->last_fp);
        if (!t->wkind && !t->exited && t->mport && nrun < 64) run[nrun++] = t;
    }
    if (locked) pthread_mutex_unlock(&G);
    for (int i = 0; i < nrun; i++) { thr_t *t = run[i]; fprintf(stderr, "[totk-dump] live h=%#x\n", t->handle);
            for (int k = 0; k < 3; k++) {
                arm_thread_state64_t st; mach_msg_type_number_t cnt = ARM_THREAD_STATE64_COUNT;
                thread_suspend(t->mport);
                kern_return_t kr = thread_get_state(t->mport, ARM_THREAD_STATE64, (thread_state_t)&st, &cnt);
                thread_resume(t->mport);
                if (kr != KERN_SUCCESS) break;
                char a[96], b[96]; runtime_describe_address(arm_thread_state64_get_pc(st), a, sizeof a); runtime_describe_address(arm_thread_state64_get_lr(st), b, sizeof b);
                fprintf(stderr, "    live pc=%s lr=%s x0=%#llx x1=%#llx x8=%#llx\n", a, b, (unsigned long long)st.__x[0], (unsigned long long)st.__x[1], (unsigned long long)st.__x[8]);
                dump_chain(arm_thread_state64_get_lr(st), arm_thread_state64_get_fp(st));
                usleep(20000);
            }
    }
}
void runtime_dump_threads(void) { dump_threads(0); }   // TOTK_INPUT_FILE "threads"
__attribute__((constructor)) static void dump_init(void) {
    const char *c = getenv("TOTK_LISTCHECK");
    if (c) { pthread_t th; pthread_create(&th, NULL, list_check, (void *)(uintptr_t)strtoull(c, NULL, 0)); pthread_detach(th); }
    const char *e = getenv("TOTK_DUMP_AFTER"); if (!e) return;
    pthread_t th; pthread_create(&th, NULL, dump_after, (void *)(uintptr_t)strtoul(e, NULL, 10)); pthread_detach(th);
}

// ---------- Save State Stop-the-World & Thread / Kernel Object Restore ----------
static void ss_sig_trampoline(thr_t *t) {
    pthread_mutex_lock(&G);
    ss_apply_action_locked(t);
}

static void ss_pause_sig_handler(int sig, siginfo_t *info, void *uctx) {
    (void)sig; (void)info;
    thr_t *t = g_keythr ? pthread_getspecific(g_keythr) : NULL;
    if (!t || !atomic_load_explicit(&t->pause_req, memory_order_acquire)) return;
    if (atomic_load_explicit(&t->svc_state, memory_order_acquire) & 1) return;
    if (t->sleeping) return;

    ucontext_t *uc = (ucontext_t *)uctx;
    /* Never capture a guest thread while it is transiently executing a host HLE call on its
       host pthread stack (which is outside guest memory and may hold host locks); return so
       the thread finishes its host call and gets caught cleanly back in guest code. */
    if (!dm_guest_as_contains((uintptr_t)__darwin_arm_thread_state64_get_sp(uc->uc_mcontext->__ss))) return;
    pthread_mutex_lock(&G);
    if (atomic_load_explicit(&t->pause_req, memory_order_acquire)) {
        const struct __darwin_arm_thread_state64 *ss = &uc->uc_mcontext->__ss;
        for (int i = 0; i < 29; i++) t->ctx_x[i] = ss->__x[i];
        t->ss_x18 = runtime_keys[0] ? (uint64_t)(uintptr_t)pthread_getspecific(runtime_keys[0]) : 0;
        t->ss_tls = runtime_keys[1] ? (uint64_t)(uintptr_t)pthread_getspecific(runtime_keys[1]) : 0;
        t->ss_tlr = runtime_keys[2] ? (uint64_t)(uintptr_t)pthread_getspecific(runtime_keys[2]) : 0;
        t->ctx_x[18] = t->ss_x18;
        t->ctx_fp = __darwin_arm_thread_state64_get_fp(*ss);
        t->ctx_lr = __darwin_arm_thread_state64_get_lr(*ss);
        t->ctx_sp = __darwin_arm_thread_state64_get_sp(*ss);
        t->ctx_pc = __darwin_arm_thread_state64_get_pc(*ss);
        t->ctx_pstate = ss->__cpsr;
        memcpy(t->ctx_v, uc->uc_mcontext->__ns.__v, sizeof t->ctx_v);
        t->ctx_fpcr = uc->uc_mcontext->__ns.__fpcr;
        t->ctx_fpsr = uc->uc_mcontext->__ns.__fpsr;
        t->ctx_ok = 1;
        t->ss_in_sig = 1;
        while (atomic_load_explicit(&t->pause_req, memory_order_acquire)) {
            t->paused = 1;
            pthread_cond_broadcast(&t->pcv);
            pthread_cond_wait(&t->pcv, &G);
        }
        t->paused = 0;
        t->ctx_ok = 0;
        t->ss_in_sig = 0;

        if (t->ss_action == 2 && t->ss_restore) {
            dm_ss_thr_snap_t *rs = t->ss_restore;
            t->ss_restore = NULL;
            t->ss_action = 0;
            struct __darwin_arm_thread_state64 *wss = &uc->uc_mcontext->__ss;
            for (int i = 0; i < 29; i++) if (i != 18) wss->__x[i] = rs->ctx.x[i];
            __darwin_arm_thread_state64_set_fp(*wss, rs->ctx.x[29]);
            __darwin_arm_thread_state64_set_lr_fptr(*wss, (void *)(uintptr_t)rs->ctx.x[30]);
            __darwin_arm_thread_state64_set_sp(*wss, rs->ctx.sp);
            __darwin_arm_thread_state64_set_pc_fptr(*wss, (void *)(uintptr_t)rs->ctx.pc);
            wss->__cpsr = (wss->__cpsr & 0x0FFFFFFFu) | (rs->ctx.cpsr & 0xF0000000u);
            memcpy(uc->uc_mcontext->__ns.__v, rs->ctx.v, sizeof rs->ctx.v);
            uc->uc_mcontext->__ns.__fpcr = rs->ctx.fpcr;
            uc->uc_mcontext->__ns.__fpsr = rs->ctx.fpsr;
            if (runtime_keys[0]) pthread_setspecific(runtime_keys[0], (void *)(uintptr_t)rs->ctx.x18_slot);
            if (runtime_keys[1]) pthread_setspecific(runtime_keys[1], (void *)(uintptr_t)rs->ctx.tls_slot);
            if (runtime_keys[2]) pthread_setspecific(runtime_keys[2], (void *)(uintptr_t)rs->ctx.tlr_slot);
            dm_tls_ss_adopt_current((uintptr_t)rs->ctx.tls_slot, (uintptr_t)rs->ctx.tlr_slot);
            if (t->hle_stack_top) runtime_hle_stack_set(t->hle_stack_top);
            free(rs);
            pthread_mutex_unlock(&G);
            return;
        }
        if (t->ss_action) {
            /* Return cleanly via kernel sigreturn (unmasking SIGUSR2 and leaving sigaltstack)
               onto a dedicated 64 KiB host stack before executing ss_apply_action_locked(t). */
            if (t->ss_tramp_stack) {
                struct __darwin_arm_thread_state64 *wss = &uc->uc_mcontext->__ss;
                wss->__x[0] = (uint64_t)(uintptr_t)t;
                __darwin_arm_thread_state64_set_fp(*wss, 0);
                __darwin_arm_thread_state64_set_lr_fptr(*wss, (void *)0);
                __darwin_arm_thread_state64_set_sp(*wss, ((uintptr_t)t->ss_tramp_stack + 65536 - 64) & ~(uintptr_t)15);
                __darwin_arm_thread_state64_set_pc_fptr(*wss, (void *)ss_sig_trampoline);
                pthread_mutex_unlock(&G);
                return;
            }
            ss_apply_action_locked(t);
        }
    }
    pthread_mutex_unlock(&G);
}

static void ss_pause_install(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = ss_pause_sig_handler;
    sa.sa_flags = SA_SIGINFO | SA_RESTART | SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGUSR2, &sa, NULL);
}

void thr_svc_enter(uint64_t *regs, uint64_t pc) {
    thr_t *t = g_keythr ? pthread_getspecific(g_keythr) : NULL;
    if (!t) return;
    t->svc_pc = pc;
    t->ss_x18 = runtime_keys[0] ? (uint64_t)(uintptr_t)pthread_getspecific(runtime_keys[0]) : 0;
    t->ss_tls = runtime_keys[1] ? (uint64_t)(uintptr_t)pthread_getspecific(runtime_keys[1]) : 0;
    t->ss_tlr = runtime_keys[2] ? (uint64_t)(uintptr_t)pthread_getspecific(runtime_keys[2]) : 0;
    atomic_store_explicit(&t->svc_regs, regs, memory_order_release);
    atomic_fetch_or_explicit(&t->svc_state, 1, memory_order_acq_rel);
}

void thr_svc_leave(void) {
    thr_t *t = g_keythr ? pthread_getspecific(g_keythr) : NULL;
    if (!t) return;
    if ((atomic_load_explicit(&t->svc_state, memory_order_acquire) & 2) == 0 &&
        !atomic_load_explicit(&t->pause_req, memory_order_acquire) &&
        !t->ss_action) {
        atomic_fetch_and_explicit(&t->svc_state, ~1, memory_order_release);
        atomic_store_explicit(&t->svc_regs, NULL, memory_order_release);
        return;
    }
    pthread_mutex_lock(&G);
    while (atomic_load_explicit(&t->pause_req, memory_order_acquire)) {
        t->paused = 1;
        pthread_cond_broadcast(&t->pcv);
        pthread_cond_wait(&t->pcv, &G);
    }
    t->paused = 0;
    atomic_fetch_and_explicit(&t->svc_state, ~1, memory_order_release);
    atomic_store_explicit(&t->svc_regs, NULL, memory_order_release);
    if (t->ss_action) ss_apply_action_locked(t);
    pthread_mutex_unlock(&G);
}

static void ss_restore_tls_slots(const dm_ss_thr_snap_t *rs) {
    if (runtime_keys[0]) pthread_setspecific(runtime_keys[0], (void *)(uintptr_t)rs->ctx.x18_slot);
    if (runtime_keys[1]) pthread_setspecific(runtime_keys[1], (void *)(uintptr_t)rs->ctx.tls_slot);
    if (runtime_keys[2]) pthread_setspecific(runtime_keys[2], (void *)(uintptr_t)rs->ctx.tlr_slot);
    dm_tls_ss_adopt_current((uintptr_t)rs->ctx.tls_slot, (uintptr_t)rs->ctx.tlr_slot);
}

static _Noreturn void ss_reenter_wait_and_resume(thr_t *t, dm_ss_thr_snap_t *rs) {
    ss_restore_tls_slots(rs);

    /* Reconstruct post-SVC CPU context from the saved gate.S 816-byte register frame */
    uint64_t rframe[102];
    memcpy(rframe, rs->svc_regs, sizeof rframe);
    dm_cpu_ctx_t ret_ctx = rs->ctx;
    for (int i = 0; i < 31; i++) ret_ctx.x[i] = rframe[i];
    memcpy(ret_ctx.v, &rframe[32], sizeof ret_ctx.v);
    ret_ctx.cpsr = (uint32_t)rframe[96];
    ret_ctx.fpsr = (uint32_t)rframe[97];
    ret_ctx.fpcr = (uint32_t)rframe[98];
    /* gate.S saved guest_sp - 16 at [sp + 800] (rframe[100]); popping x16/x17 adds +16 */
    ret_ctx.sp = rframe[100] ? (rframe[100] + 16) : rs->ctx.sp;
    ret_ctx.pc = rs->svc_pc ? rs->svc_pc : rs->ctx.pc;

    int64_t res = 0;
    int idx = -1;
    if (rs->wkind == 1 || rs->wkind == 2 || rs->wkind == 3) {
        pthread_mutex_lock(&G);
        t->waddr = rs->waddr;
        t->wkey = rs->wkey;
        t->wtag = rs->wtag;
        res = block(t, rs->wkind, rs->rem_timeout_ns);
        if (!t->ss_wait_armed) { t->ss_wait_armed = 1; pthread_cond_broadcast(&g_ss_cv); }
        pthread_mutex_unlock(&G);
    } else if (rs->wkind == 4) {
        int n = rs->wn;
        int64_t ns = rs->rem_timeout_ns;
        int64_t deadline = ns > 0 ? now_mono_ns() + ns : 0;
        pthread_mutex_lock(&G);
        t->nwh = n;
        for (int i = 0; i < n && i < 4; i++) t->wh[i] = rs->w_handles[i];
        t->ss_wn = n;
        for (int i = 0; i < n && i < 64; i++) t->ss_w_handles[i] = rs->w_handles[i];
        for (;;) {
            if (t->cancel) { t->cancel = 0; res = R_CANCELLED; break; }
            int bad = 0;
            for (int i = 0; i < n && idx < 0; i++) if (sig_obj(rs->w_handles[i], &bad)) idx = i;
            if (bad) { res = R_BAD_HANDLE; break; }
            if (idx >= 0) { res = 0; break; }
            int64_t left = ns < 0 ? -1 : ns == 0 ? 0 : deadline - now_mono_ns();
            if (ns > 0 && left <= 0) { res = R_TIMEOUT; break; }
            if (block(t, 4, left) == R_TIMEOUT) { res = R_TIMEOUT; break; }
        }
        if (!t->ss_wait_armed) { t->ss_wait_armed = 1; pthread_cond_broadcast(&g_ss_cv); }
        pthread_mutex_unlock(&G);
    } else if (rs->last_svc == 0x0B && rs->rem_timeout_ns > 0) {
        pthread_mutex_lock(&G);
        core_put(t); t->sleeping = 1; t->ss_sleep_dl = now_ns() + (uint64_t)rs->rem_timeout_ns;
        t->ss_wait_armed = 1; pthread_cond_broadcast(&g_ss_cv);
        pthread_mutex_unlock(&G);
        uint64_t dl = t->ss_sleep_dl;
        for (;;) {
            if (atomic_load_explicit(&g_ss_world_stopped, memory_order_acquire)) {
                pthread_mutex_lock(&G);
                t->ss_parked = 1;
                pthread_cond_broadcast(&t->pcv);
                while (atomic_load_explicit(&g_ss_world_stopped, memory_order_acquire)) {
                    if (t->ss_action) { t->sleeping = 0; t->ss_parked = 0; t->ss_sleep_dl = 0; free(rs); ss_apply_action_locked(t); }
                    pthread_cond_wait(&t->pcv, &G);
                }
                t->ss_parked = 0;
                if (t->ss_action) { t->sleeping = 0; t->ss_sleep_dl = 0; free(rs); ss_apply_action_locked(t); }
                pthread_mutex_unlock(&G);
            }
            uint64_t cur_ns = now_ns();
            if (cur_ns >= dl) break;
            uint64_t rem = dl - cur_ns;
            if (rem > 2000000ull) rem = 2000000ull;
            struct timespec ts = {(time_t)(rem / 1000000000ull), (long)(rem % 1000000000ull)};
            nanosleep(&ts, 0);
        }
        pthread_mutex_lock(&G); t->sleeping = 0; t->ss_sleep_dl = 0; core_take(t); pthread_mutex_unlock(&G);
    } else {
        pthread_mutex_lock(&G);
        t->ss_wait_armed = 1; pthread_cond_broadcast(&g_ss_cv);
        pthread_mutex_unlock(&G);
    }

    pthread_mutex_lock(&G);
    while (atomic_load_explicit(&t->pause_req, memory_order_acquire)) {
        t->paused = 1;
        pthread_cond_broadcast(&t->pcv);
        pthread_cond_wait(&t->pcv, &G);
    }
    t->paused = 0;
    atomic_fetch_and_explicit(&t->svc_state, ~1, memory_order_release);
    atomic_store_explicit(&t->svc_regs, NULL, memory_order_release);
    if (t->ss_action) { free(rs); ss_apply_action_locked(t); }
    core_take(t);
    pthread_mutex_unlock(&G);

    if (rs->last_svc != 0x0B) ret_ctx.x[0] = (uint64_t)res;
    if (rs->wkind == 4) ret_ctx.x[1] = idx >= 0 ? (uint64_t)idx : 0;
    if (t->hle_stack_top) runtime_hle_stack_set(t->hle_stack_top);
    free(rs);
    dm_ctx_restore(&ret_ctx);
}

static _Noreturn void ss_apply_action_locked(thr_t *t) {
    int act = t->ss_action;
    dm_ss_thr_snap_t *rs = t->ss_restore;
    t->ss_action = 0;
    t->ss_restore = NULL;
    t->paused = 0;
    t->ss_parked = 0;
    atomic_fetch_and_explicit(&t->svc_state, ~3, memory_order_release);
    atomic_store_explicit(&t->svc_regs, NULL, memory_order_release);

    if (act == 1) {   /* Kill post-snapshot thread cleanly without touching restored TLS slots */
        free(rs);
        core_put(t);
        t->exited = 1;
        t->closed = 1;
        dm_tls_ss_disown_current();
        pthread_setspecific(g_keythr, NULL);
        if (t->refs == 0) thr_free(t);
        pthread_mutex_unlock(&G);
        pthread_exit(NULL);
    }

    if (act == 4 && rs) {   /* Unstarted thread: wait until StartThread */
        free(rs);
        if (!runtime_keys[1] || !pthread_getspecific(runtime_keys[1])) guest_thread_init();
        core_put(t);
        while (!t->started && !t->closed) {
            if (t->ss_action) ss_apply_action_locked(t);
            pthread_cond_wait(&t->cv, &G);
        }
        int run = t->started;
        if (run) core_take(t);
        pthread_mutex_unlock(&G);
        if (!run) thread_exit(t);
        if (t->hle_stack_top) runtime_hle_stack_set(t->hle_stack_top);
        dm_thread_enter(t->entry, t->arg, t->stack_top, t->host_context);
        die("guest thread entry returned");
    }

    if (act == 3 && rs) {   /* Re-enter saved Horizon SVC wait */
        pthread_mutex_unlock(&G);
        ss_reenter_wait_and_resume(t, rs);
    }

    if (act == 2 && rs) {   /* Restore pure guest CPU context directly */
        dm_cpu_ctx_t ctx = rs->ctx;
        ss_restore_tls_slots(rs);
        int need_core = rs->cur_core >= 0;
        free(rs);
        if (need_core) core_take(t);
        pthread_mutex_unlock(&G);
        if (t->hle_stack_top) runtime_hle_stack_set(t->hle_stack_top);
        dm_ctx_restore(&ctx);
    }

    free(rs);
    dm_tls_ss_disown_current();
    pthread_mutex_unlock(&G);
    pthread_exit(NULL);
}

static void *ss_respawn_main(void *p) {
    thr_t *t = p;
    pthread_setspecific(g_keythr, t);
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    t->mport = pthread_mach_thread_np(pthread_self());
    runtime_thread_init_bare();
    { volatile char marker = 0; t->hle_stack_top = ((uintptr_t)&marker - 1024) & ~(uintptr_t)15; runtime_hle_stack_set(t->hle_stack_top); }
    pthread_mutex_lock(&G);
    t->ss_parked = 1;
    pthread_cond_broadcast(&t->pcv);
    pthread_cond_broadcast(&g_ss_cv);
    while (atomic_load_explicit(&g_ss_world_stopped, memory_order_acquire)) pthread_cond_wait(&t->pcv, &G);
    t->ss_parked = 0;
    ss_apply_action_locked(t);
    return NULL;
}

int dm_thr_ss_stop_world(dm_ss_world_t *out) {
    pthread_once(&g_ss_pause_once, ss_pause_install);
    if (out) memset(out, 0, sizeof *out);
    thr_t *me = g_keythr ? pthread_getspecific(g_keythr) : NULL;
    pthread_mutex_lock(&G);
    atomic_store_explicit(&g_ss_world_stopped, 1, memory_order_release);

    /* 1. Request pause on every live guest thread other than caller */
    for (thr_t *t = g_all; t; t = t->all) {
        if (t == me || t->exited) continue;
        t->refs++;
        atomic_store_explicit(&t->pause_req, 1, memory_order_release);
        int st = atomic_fetch_or_explicit(&t->svc_state, 2, memory_order_acq_rel);
        if ((st & 1) && t->wkind != 0) t->paused = 1;
        if (!t->started) t->paused = 1;
        pthread_cond_broadcast(&t->cv);   /* wake core_take waiters so they mark ss_parked */
    }

    /* 2. Wait until every guest thread is stopped cleanly */
    uint64_t t0 = now_ns();
    for (;;) {
        int pending = 0;
        for (thr_t *t = g_all; t; t = t->all) {
            if (t == me || t->exited) continue;
            if (t->paused || t->wkind != 0 || t->ss_parked || !t->started) continue;
            pending++;
            if (t->pt && !(atomic_load_explicit(&t->svc_state, memory_order_acquire) & 1) && !t->sleeping) {
                pthread_t pt = t->pt;
                pthread_mutex_unlock(&G);
                pthread_kill(pt, SIGUSR2);
                pthread_mutex_lock(&G);
            }
        }
        if (!pending) break;
        if (now_ns() - t0 > 3000000000ull) {
            LOG("savestate: stop-the-world timed out with %d active thread(s)", pending);
            atomic_store_explicit(&g_ss_world_stopped, 0, memory_order_release);
            for (thr_t *t = g_all; t; ) {
                thr_t *next = t->all;
                if (t != me && atomic_exchange(&t->pause_req, 0)) {
                    atomic_fetch_and(&t->svc_state, ~2);
                    t->paused = 0;
                    pthread_cond_broadcast(&t->pcv);
                    pthread_cond_broadcast(&t->cv);
                    thr_put(t);
                }
                t = next;
            }
            pthread_mutex_unlock(&G);
            return 0;
        }
        pthread_mutex_unlock(&G);
        usleep(200);
        pthread_mutex_lock(&G);
    }

    if (!out) {
        pthread_mutex_unlock(&G);
        return 1;
    }

    /* 3. Capture thread snapshots (including exited-but-unclosed thread handles!) */
    out->next_id = g_next_id;
    out->caller_handle = me ? me->handle : 0;
    int n_thr = 0;
    for (thr_t *t = g_all; t; t = t->all) if (!t->exited || !t->closed) n_thr++;
    if (n_thr > 0) {
        out->threads = calloc((size_t)n_thr, sizeof(dm_ss_thr_snap_t));
        int k = 0;
        uint64_t cur_ns = now_ns();
        for (thr_t *t = g_all; t && k < n_thr; t = t->all) {
            if (t->exited && t->closed) continue;
            dm_ss_thr_snap_t *s = &out->threads[k++];
            s->handle = t->handle;
            s->id = t->id;
            s->entry = t->entry; s->arg = t->arg; s->stack_top = t->stack_top;
            s->prio = t->prio; s->core = t->core; s->cur_core = t->cur_core; s->mask = t->mask;
            s->started = t->started; s->exited = t->exited;
            s->closed = t->closed; s->cancel = t->cancel;
            s->wkind = t->wkind; s->waddr = t->waddr; s->wkey = t->wkey; s->wtag = t->wtag;
            s->wn = t->ss_wn;
            if (s->wn > 64) s->wn = 64;
            if (s->wn > 0) memcpy(s->w_handles, t->ss_w_handles, (size_t)s->wn * sizeof(uint32_t));
            s->rem_timeout_ns = t->ss_sleep_dl ? (t->ss_sleep_dl > cur_ns ? (int64_t)(t->ss_sleep_dl - cur_ns) : 1) : -1;
            s->last_svc = t->last_svc;
            s->svc_pc = t->svc_pc;

            uint64_t *sregs = atomic_load_explicit(&t->svc_regs, memory_order_acquire);
            if (sregs) {
                memcpy(s->svc_regs, sregs, sizeof s->svc_regs);
                s->has_svc_regs = 1;
            }
            if (t->exited) {
                s->mode = DM_SS_THR_EXITED;
            } else if (t == me) {
                s->mode = DM_SS_THR_CALLER;
                s->ctx.x18_slot = runtime_keys[0] ? (uint64_t)(uintptr_t)pthread_getspecific(runtime_keys[0]) : 0;
                s->ctx.tls_slot = runtime_keys[1] ? (uint64_t)(uintptr_t)pthread_getspecific(runtime_keys[1]) : 0;
                s->ctx.tlr_slot = runtime_keys[2] ? (uint64_t)(uintptr_t)pthread_getspecific(runtime_keys[2]) : 0;
            } else if (!t->started) {
                s->mode = DM_SS_THR_UNSTARTED;
                s->ctx.tls_slot = t->ss_tls;
                s->ctx.tlr_slot = t->ss_tlr;
            } else if (t->wkind != 0 || t->sleeping || t->ss_parked) {
                s->mode = DM_SS_THR_SVC_WAIT;
                s->ctx.x18_slot = t->ss_x18; s->ctx.tls_slot = t->ss_tls; s->ctx.tlr_slot = t->ss_tlr;
            } else if (t->ctx_ok) {
                s->mode = DM_SS_THR_GUEST;
                for (int i = 0; i < 29; i++) s->ctx.x[i] = t->ctx_x[i];
                s->ctx.x[29] = t->ctx_fp;
                s->ctx.x[30] = t->ctx_lr;
                s->ctx.sp = t->ctx_sp;
                s->ctx.pc = t->ctx_pc;
                s->ctx.cpsr = t->ctx_pstate;
                s->ctx.fpcr = t->ctx_fpcr;
                s->ctx.fpsr = t->ctx_fpsr;
                s->ctx.x18_slot = t->ss_x18;
                s->ctx.tls_slot = t->ss_tls;
                s->ctx.tlr_slot = t->ss_tlr;
                memcpy(s->ctx.v, t->ctx_v, sizeof s->ctx.v);
            } else if (s->has_svc_regs) {
                s->mode = DM_SS_THR_SVC_LEAVE;
                for (int i = 0; i < 31; i++) s->ctx.x[i] = s->svc_regs[i];
                memcpy(s->ctx.v, &s->svc_regs[32], sizeof s->ctx.v);
                s->ctx.cpsr = (uint32_t)s->svc_regs[96];
                s->ctx.fpsr = (uint32_t)s->svc_regs[97];
                s->ctx.fpcr = (uint32_t)s->svc_regs[98];
                s->ctx.sp = s->svc_regs[100] ? (s->svc_regs[100] + 16) : 0;
                s->ctx.pc = s->svc_pc;
                s->ctx.x18_slot = t->ss_x18; s->ctx.tls_slot = t->ss_tls; s->ctx.tlr_slot = t->ss_tlr;
            }
            if (s->mode != DM_SS_THR_CALLER && s->mode != DM_SS_THR_EXITED && s->mode != DM_SS_THR_UNSTARTED) {
                uintptr_t chk_sp = (s->mode == DM_SS_THR_SVC_WAIT && s->has_svc_regs && s->svc_regs[100])
                    ? (uintptr_t)(s->svc_regs[100] + 16) : (uintptr_t)s->ctx.sp;
                if (chk_sp && !dm_guest_as_contains(chk_sp)) {
                    fprintf(stderr, "[totk-ss] WARNING: captured thread h=%#x mode=%d has non-guest sp=%#lx\n",
                            s->handle, s->mode, (unsigned long)chk_sp);
                }
            }
        }
        out->n_threads = k;
    }

    /* 4. Capture all Horizon kernel event handles, plus O_SESSION / O_TMEM IPC handles */
    event_t **seen_ev = calloc(MAX_H, sizeof(event_t *));
    dm_ss_evt_snap_t *ev_tmp = calloc(MAX_H, sizeof(dm_ss_evt_snap_t));
    int n_ev = 0, n_sess = 0, n_tmem = 0;
    for (int i = 1; i < MAX_H; i++) {
        if (g_h[i].type == O_SESSION) n_sess++;
        else if (g_h[i].type == O_TMEM) n_tmem++;
    }
    if (n_sess > 0) {
        out->sessions = calloc((size_t)n_sess, sizeof(dm_ss_ipc_sess_snap_t));
        if (out->sessions) {
            int si = 0;
            for (int i = 1; i < MAX_H && si < n_sess; i++) {
                if (g_h[i].type != O_SESSION) continue;
                IpcSession *s = (IpcSession *)g_h[i].obj;
                out->sessions[si].handle = (uint32_t)(0x1000 + i);
                if (s && s->name) strlcpy(out->sessions[si].name, s->name, sizeof out->sessions[si].name);
                si++;
            }
            out->n_sessions = si;
        }
    }
    if (n_tmem > 0) {
        out->tmems = calloc((size_t)n_tmem, sizeof(dm_ss_ipc_tmem_snap_t));
        if (out->tmems) {
            int ti = 0;
            for (int i = 1; i < MAX_H && ti < n_tmem; i++) {
                if (g_h[i].type != O_TMEM) continue;
                IpcTransferMemory *tm = (IpcTransferMemory *)g_h[i].obj;
                out->tmems[ti].handle = (uint32_t)(0x1000 + i);
                if (tm) { out->tmems[ti].addr = tm->addr; out->tmems[ti].size = tm->size; out->tmems[ti].perm = tm->perm; }
                ti++;
            }
            out->n_tmems = ti;
        }
    }
    if (seen_ev && ev_tmp) {
        for (int i = 1; i < MAX_H; i++) {
            if (g_h[i].type != O_EVENT_W && g_h[i].type != O_EVENT_R) continue;
            event_t *e = (event_t *)g_h[i].obj;
            int idx = -1;
            for (int j = 0; j < n_ev; j++) if (seen_ev[j] == e) { idx = j; break; }
            if (idx < 0) {
                idx = n_ev++;
                seen_ev[idx] = e;
                ev_tmp[idx].signaled = e->signaled;
                ev_tmp[idx].refs = e->refs;
            }
            uint32_t h = (uint32_t)(0x1000 + i);
            if (g_h[i].type == O_EVENT_W) ev_tmp[idx].handle_w = h;
            else if (ev_tmp[idx].n_handle_r < 8) ev_tmp[idx].handle_r[ev_tmp[idx].n_handle_r++] = h;
        }
        if (n_ev > 0) {
            out->events = malloc((size_t)n_ev * sizeof(dm_ss_evt_snap_t));
            if (out->events) {
                memcpy(out->events, ev_tmp, (size_t)n_ev * sizeof(dm_ss_evt_snap_t));
                out->n_events = n_ev;
            }
        }
    }
    free(seen_ev);
    free(ev_tmp);

    /* 5. Capture SystemEvent bindings (g_se) */
    pthread_mutex_lock(&g_se_lock);
    if (g_nse > 0) {
        out->se_list = calloc((size_t)g_nse, sizeof(dm_ss_se_snap_t));
        if (out->se_list) {
            for (int i = 0; i < g_nse; i++) {
                out->se_list[i].ev = (uint64_t)(uintptr_t)g_se[i].ev;
                out->se_list[i].wh = g_se[i].wh;
            }
            out->n_se = g_nse;
        }
    }
    pthread_mutex_unlock(&g_se_lock);

    pthread_mutex_unlock(&G);
    return 1;
}

static void ss_reloc_thr_snap(dm_ss_thr_snap_t *s, uint64_t img_lo, uint64_t img_hi, int64_t img_delta) {
    if (!img_delta || img_hi <= img_lo) return;
    if (s->entry >= img_lo && s->entry < img_hi) s->entry += (uint64_t)img_delta;
    if (s->svc_pc >= img_lo && s->svc_pc < img_hi) s->svc_pc += (uint64_t)img_delta;
    if (s->ctx.pc >= img_lo && s->ctx.pc < img_hi) s->ctx.pc += (uint64_t)img_delta;
    for (int k = 0; k < 31; k++) {
        if (s->ctx.x[k] >= img_lo && s->ctx.x[k] < img_hi) s->ctx.x[k] += (uint64_t)img_delta;
    }
    if (s->has_svc_regs) {
        for (int k = 0; k < 102; k++) {
            if (s->svc_regs[k] >= img_lo && s->svc_regs[k] < img_hi) s->svc_regs[k] += (uint64_t)img_delta;
        }
    }
}

int dm_thr_ss_restore_world(const dm_ss_world_t *snap, uint64_t saved_img_lo, uint64_t saved_img_hi, int64_t img_delta) {
    if (!snap) return 0;
    thr_t *me = g_keythr ? pthread_getspecific(g_keythr) : NULL;
    pthread_mutex_lock(&G);

    g_next_id = snap->next_id;

    /* 1. Reconcile thread, event, and IPC handles in g_h[].
     *    Preserve live event_t structs whose handle_w still matches snapshot so host-held
     *    references (vsync, audio, IPC) stay valid in-place! */
    event_t **live_by_w = calloc(MAX_H, sizeof(event_t *));
    uint8_t *kept_live = calloc(MAX_H, sizeof(uint8_t));
    for (int i = 1; i < MAX_H; i++) {
        if (g_h[i].type == O_EVENT_W) {
            if (live_by_w) live_by_w[i] = (event_t *)g_h[i].obj;
            g_h[i].type = O_FREE; g_h[i].obj = NULL;
        } else if (g_h[i].type == O_EVENT_R) {
            g_h[i].type = O_FREE; g_h[i].obj = NULL;
        } else if (g_h[i].type == O_THREAD) {
            g_h[i].type = O_FREE; g_h[i].obj = NULL;
        }
    }

    /* Restore saved O_SESSION handles (preserving existing matching sessions; recreating on cold boot) */
    for (int i = 0; i < snap->n_sessions; i++) {
        uint32_t h = snap->sessions[i].handle;
        if (h < 0x1001 || h - 0x1000 >= MAX_H) continue;
        unsigned slot = h - 0x1000;
        if (g_h[slot].type == O_SESSION) {
            IpcSession *cur_s = (IpcSession *)g_h[slot].obj;
            if (cur_s && cur_s->name && !strcmp(cur_s->name, snap->sessions[i].name)) continue;
        }
        void *ns = dm_ipc_ss_recreate_session(snap->sessions[i].name);
        if (ns) {
            g_h[slot].type = O_SESSION;
            g_h[slot].obj = ns;
        }
    }
    /* Restore saved O_TMEM handles */
    for (int i = 0; i < snap->n_tmems; i++) {
        uint32_t h = snap->tmems[i].handle;
        if (h < 0x1001 || h - 0x1000 >= MAX_H) continue;
        unsigned slot = h - 0x1000;
        if (g_h[slot].type == O_TMEM && g_h[slot].obj) {
            IpcTransferMemory *tm = (IpcTransferMemory *)g_h[slot].obj;
            tm->addr = snap->tmems[i].addr; tm->size = snap->tmems[i].size; tm->perm = snap->tmems[i].perm;
        } else {
            IpcTransferMemory *tm = malloc(sizeof *tm);
            if (tm) {
                *tm = (IpcTransferMemory){ snap->tmems[i].addr, snap->tmems[i].size, snap->tmems[i].perm };
                g_h[slot].type = O_TMEM;
                g_h[slot].obj = tm;
            }
        }
    }

    for (int i = 0; i < snap->n_events; i++) {
        const dm_ss_evt_snap_t *se = &snap->events[i];
        event_t *e = NULL;
        if (live_by_w && kept_live && se->handle_w >= 0x1001 && se->handle_w - 0x1000 < MAX_H && live_by_w[se->handle_w - 0x1000]) {
            e = live_by_w[se->handle_w - 0x1000];
            kept_live[se->handle_w - 0x1000] = 1;
        } else {
            e = calloc(1, sizeof *e);
        }
        if (!e) continue;
        e->signaled = se->signaled;
        e->refs = se->refs;
        if (se->handle_w >= 0x1001 && se->handle_w - 0x1000 < MAX_H) {
            g_h[se->handle_w - 0x1000].type = O_EVENT_W;
            g_h[se->handle_w - 0x1000].obj = e;
        }
        for (int r = 0; r < se->n_handle_r; r++) {
            uint32_t hr = se->handle_r[r];
            if (hr >= 0x1001 && hr - 0x1000 < MAX_H) {
                g_h[hr - 0x1000].type = O_EVENT_R;
                g_h[hr - 0x1000].obj = e;
            }
        }
    }
    if (live_by_w && kept_live) {
        for (int i = 1; i < MAX_H; i++) {
            if (live_by_w[i] && !kept_live[i]) free(live_by_w[i]);
        }
    }
    free(live_by_w);
    free(kept_live);

    /* Restore SystemEvent bindings */
    pthread_mutex_lock(&g_se_lock);
    g_nse = snap->n_se <= 512 ? snap->n_se : 512;
    for (int i = 0; i < g_nse; i++) {
        g_se[i].ev = (void *)(uintptr_t)snap->se_list[i].ev;
        g_se[i].wh = snap->se_list[i].wh;
    }
    pthread_mutex_unlock(&g_se_lock);

    /* Reconcile fixed TLS/TLR arena slot usage with the snapshot's live threads */
    {
        int cap = snap->n_threads + 16;
        uintptr_t *tls_a = calloc((size_t)cap, sizeof(uintptr_t));
        uintptr_t *tlr_a = calloc((size_t)cap, sizeof(uintptr_t));
        int cnt = 0;
        if (tls_a && tlr_a) {
            for (int i = 0; i < snap->n_threads && cnt < cap; i++) {
                if (snap->threads[i].mode == DM_SS_THR_EXITED) continue;
                tls_a[cnt] = (uintptr_t)snap->threads[i].ctx.tls_slot;
                tlr_a[cnt] = (uintptr_t)snap->threads[i].ctx.tlr_slot;
                cnt++;
            }
            dm_tls_ss_reconcile(tls_a, tlr_a, cnt);
        }
        free(tls_a);
        free(tlr_a);
    }

    /* Reset virtual core table cleanly */
    for (int c = 0; c < NCORE; c++) g_core_owner[c] = NULL;
    g_core_wait = NULL;

    /* Identify the snapshot's caller thread entry so `me` adopts its exact identity (even on cold boot!) */
    const dm_ss_thr_snap_t *caller_snap = NULL;
    for (int i = 0; i < snap->n_threads; i++) {
        if (snap->threads[i].mode == DM_SS_THR_CALLER) { caller_snap = &snap->threads[i]; break; }
    }
    if (!caller_snap && me) {
        for (int i = 0; i < snap->n_threads; i++) {
            if (snap->threads[i].id == me->id) { caller_snap = &snap->threads[i]; break; }
        }
    }

    uint8_t *matched_snap = calloc((size_t)(snap->n_threads ? snap->n_threads : 1), 1);

    /* 2. Match existing non-caller threads to non-caller snapshot entries; mark extras for clean exit */
    for (thr_t *t = g_all; t; ) {
        thr_t *next_t = t->all;
        if (t == me) { t = next_t; continue; }
        if (t->exited) {
            /* Reclaim stale exited-unclosed thread handles; snapshot's DM_SS_THR_EXITED entries are recreated below */
            t->closed = 1;
            if (t->refs == 0) thr_free(t);
            t = next_t;
            continue;
        }
        t->cur_core = -1;
        t->cnext = NULL;
        t->preempt = 0;
        int match_i = -1;
        for (int i = 0; i < snap->n_threads; i++) {
            if (matched_snap[i] || &snap->threads[i] == caller_snap) continue;
            if (snap->threads[i].mode == DM_SS_THR_EXITED) continue;
            if (snap->threads[i].id == t->id) { match_i = i; break; }
        }
        if (match_i < 0) {
            t->ss_action = 1;   /* kill post-snapshot / unrelated cold-boot thread */
            t->ss_restore = NULL;
            t->ss_wait_armed = 1;
            if (t->ss_in_sig && !t->ss_tramp_stack) t->ss_tramp_stack = malloc(65536);
            t = next_t;
            continue;
        }
        matched_snap[match_i] = 1;
        const dm_ss_thr_snap_t *match = &snap->threads[match_i];
        t->handle = match->handle;
        t->entry = match->entry; t->arg = match->arg; t->stack_top = match->stack_top;
        t->prio = match->prio; t->core = match->core; t->mask = match->mask;
        t->started = match->started; t->closed = match->closed; t->cancel = match->cancel;
        if (!match->closed && match->handle >= 0x1001 && match->handle - 0x1000 < MAX_H) {
            g_h[match->handle - 0x1000].type = O_THREAD;
            g_h[match->handle - 0x1000].obj = t;
        }
        dm_ss_thr_snap_t *copy = malloc(sizeof *copy);
        *copy = *match;
        ss_reloc_thr_snap(copy, saved_img_lo, saved_img_hi, img_delta);
        t->ss_restore = copy;
        if (match->mode == DM_SS_THR_UNSTARTED) t->ss_action = 4;
        else if (match->mode == DM_SS_THR_SVC_WAIT) t->ss_action = 3;
        else t->ss_action = 2;
        t->ss_wait_armed = (t->ss_action == 3) ? 0 : 1;
        if (t->ss_in_sig && t->ss_action != 2 && !t->ss_tramp_stack) t->ss_tramp_stack = malloc(65536);
        if (t->ss_action == 2 && match->cur_core >= 0 && match->cur_core < NCORE && !g_core_owner[match->cur_core]) {
            t->cur_core = match->cur_core;
            g_core_owner[match->cur_core] = t;
        }
        t = next_t;
    }

    /* Re-register caller thread `me` adopting caller_snap's exact id/handle/attributes/virtual core */
    if (me) {
        me->cur_core = -1; me->cnext = NULL; me->preempt = 0;
        if (caller_snap) {
            int ci = (int)(caller_snap - snap->threads);
            if (ci >= 0 && ci < snap->n_threads) matched_snap[ci] = 1;
            me->id = caller_snap->id;
            me->handle = caller_snap->handle;
            me->entry = caller_snap->entry;
            me->arg = caller_snap->arg;
            me->stack_top = caller_snap->stack_top;
            me->prio = caller_snap->prio;
            me->core = caller_snap->core;
            me->mask = caller_snap->mask;
            me->cancel = caller_snap->cancel;
            if (!caller_snap->closed && me->handle >= 0x1001 && me->handle - 0x1000 < MAX_H) {
                g_h[me->handle - 0x1000].type = O_THREAD;
                g_h[me->handle - 0x1000].obj = me;
            }
            if (caller_snap->cur_core >= 0 && caller_snap->cur_core < NCORE && !g_core_owner[caller_snap->cur_core]) {
                me->cur_core = caller_snap->cur_core;
                g_core_owner[me->cur_core] = me;
            }
        }
    }

    /* 3. Respawn any guest thread not matched to an existing thread (exited post-save or cold-boot!) */
    thr_t *spawned[128]; int n_spawned = 0;
    for (int i = 0; i < snap->n_threads; i++) {
        if (matched_snap[i]) continue;
        const dm_ss_thr_snap_t *s = &snap->threads[i];
        if (s == caller_snap || s->mode == DM_SS_THR_CALLER) continue;

        if (s->mode == DM_SS_THR_EXITED) {
            /* Recreate exited-but-unclosed thread handle so WaitThread / WaitSynchronization / CloseHandle succeed */
            if (!s->closed && s->handle >= 0x1001 && s->handle - 0x1000 < MAX_H) {
                thr_t *nt = calloc(1, sizeof *nt);
                pthread_cond_init(&nt->cv, NULL);
                pthread_cond_init(&nt->pcv, NULL);
                nt->cur_core = -1;
                nt->handle = s->handle; nt->id = s->id;
                nt->entry = s->entry; nt->arg = s->arg; nt->stack_top = s->stack_top;
                nt->prio = s->prio; nt->core = s->core; nt->mask = s->mask;
                nt->started = s->started; nt->exited = 1; nt->closed = 0;
                g_h[s->handle - 0x1000].type = O_THREAD;
                g_h[s->handle - 0x1000].obj = nt;
                nt->all = g_all; g_all = nt;
            }
            continue;
        }

        thr_t *nt = calloc(1, sizeof *nt);
        pthread_cond_init(&nt->cv, NULL);
        pthread_cond_init(&nt->pcv, NULL);
        nt->cur_core = -1;
        nt->handle = s->handle; nt->id = s->id;
        nt->entry = s->entry; nt->arg = s->arg; nt->stack_top = s->stack_top;
        nt->prio = s->prio; nt->core = s->core; nt->mask = s->mask;
        nt->started = s->started; nt->closed = s->closed; nt->cancel = s->cancel;
        nt->refs = 1;   /* dropped on resume_world */
        dm_ss_thr_snap_t *copy = malloc(sizeof *copy);
        *copy = *s;
        ss_reloc_thr_snap(copy, saved_img_lo, saved_img_hi, img_delta);
        nt->ss_restore = copy;
        if (s->mode == DM_SS_THR_UNSTARTED) nt->ss_action = 4;
        else if (s->mode == DM_SS_THR_SVC_WAIT) nt->ss_action = 3;
        else nt->ss_action = 2;
        nt->ss_wait_armed = (nt->ss_action == 3) ? 0 : 1;
        if (nt->ss_action == 2 && s->cur_core >= 0 && s->cur_core < NCORE && !g_core_owner[s->cur_core]) {
            nt->cur_core = s->cur_core;
            g_core_owner[s->cur_core] = nt;
        }
        if (!s->closed && s->handle >= 0x1001 && s->handle - 0x1000 < MAX_H) {
            g_h[s->handle - 0x1000].type = O_THREAD;
            g_h[s->handle - 0x1000].obj = nt;
        }
        nt->all = g_all; g_all = nt;
        pthread_attr_t a; pthread_attr_init(&a); pthread_attr_setstacksize(&a, 8 << 20);
        pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);
        pthread_t pt;
        if (pthread_create(&pt, &a, ss_respawn_main, nt) == 0) {
            nt->pt = pt;
            if (n_spawned < 128) spawned[n_spawned++] = nt;
        }
        pthread_attr_destroy(&a);
    }
    free(matched_snap);

    /* Wait for respawned threads to park at the barrier before resume_world releases everyone */
    for (int i = 0; i < n_spawned; i++) {
        while (!spawned[i]->ss_parked && !spawned[i]->exited) pthread_cond_wait(&spawned[i]->pcv, &G);
    }

    pthread_mutex_unlock(&G);
    return 1;
}

void dm_thr_ss_resume_world(void) {
    thr_t *me = g_keythr ? pthread_getspecific(g_keythr) : NULL;
    pthread_mutex_lock(&G);
    atomic_store_explicit(&g_ss_world_stopped, 0, memory_order_release);

    /* Phase 1: Wake SVC_WAIT (3), UNSTARTED (4), and KILL (1) threads first so every
       restored waiter re-links into g_wait before any guest thread can signal/unlock it. */
    int n_waiters = 0;
    for (thr_t *t = g_all; t; ) {
        thr_t *next = t->all;
        t->ss_woken_p1 = 0;
        if (t != me && (t->ss_action == 1 || t->ss_action == 3 || t->ss_action == 4)) {
            if (t->ss_action == 3) n_waiters++;
            t->ss_woken_p1 = 1;
            int had_ref = atomic_load(&t->pause_req) || t->ss_parked || t->ss_action;
            atomic_store_explicit(&t->pause_req, 0, memory_order_release);
            atomic_fetch_and_explicit(&t->svc_state, ~2, memory_order_release);
            t->paused = 0;
            pthread_cond_broadcast(&t->pcv);
            pthread_cond_broadcast(&t->cv);
            if (had_ref && t->refs > 0) thr_put(t);
        }
        t = next;
    }

    if (n_waiters > 0) {
        uint64_t t0 = now_ns();
        for (;;) {
            int pending = 0;
            for (thr_t *t = g_all; t; t = t->all) {
                if (t == me || t->exited) continue;
                if (t->ss_woken_p1 && !t->ss_wait_armed) pending++;
            }
            if (!pending || now_ns() - t0 > 500000000ull) break;
            struct timespec dl;
            clock_gettime(CLOCK_REALTIME, &dl);
            dl.tv_nsec += 500000;
            if (dl.tv_nsec >= 1000000000) { dl.tv_sec++; dl.tv_nsec -= 1000000000; }
            pthread_cond_timedwait(&g_ss_cv, &G, &dl);
        }
    }

    /* Phase 2: Release all remaining guest threads (ss_action == 0 or 2). */
    for (thr_t *t = g_all; t; ) {
        thr_t *next = t->all;
        if (t->ss_woken_p1) { t->ss_woken_p1 = 0; t = next; continue; }
        if (t != me) {
            int had_ref = atomic_load(&t->pause_req) || t->ss_parked || t->ss_action;
            atomic_store_explicit(&t->pause_req, 0, memory_order_release);
            atomic_fetch_and_explicit(&t->svc_state, ~2, memory_order_release);
            t->paused = 0;
            pthread_cond_broadcast(&t->pcv);
            if (t->ss_action || t->cur_core < 0) pthread_cond_broadcast(&t->cv);
            if (had_ref && t->refs > 0) thr_put(t);
        }
        t = next;
    }
    /* Grant any free virtual cores to waiting threads */
    for (int c = 0; c < NCORE; c++) if (!g_core_owner[c]) core_grant(c);
    pthread_cond_broadcast(&g_ss_cv);
    pthread_mutex_unlock(&G);
}

void dm_thr_ss_free_world(dm_ss_world_t *w) {
    if (!w) return;
    free(w->threads);
    free(w->events);
    free(w->se_list);
    free(w->sessions);
    free(w->tmems);
    memset(w, 0, sizeof *w);
}
