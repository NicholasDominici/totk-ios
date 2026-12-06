/* Native Apple silicon unit test for TOTK Save States engine:
 * verifies ARM64 full context capture/restore, 256 KiB scratch-stack trampoline,
 * LZ4 resident-page diff & zero-page cleanup, guest monotonic clock rollback,
 * Horizon kernel event rollback, TSD slot restoration, multi-slot hop-in (Slot 1 <-> Slot 2),
 * live worker thread stop-the-world pause/resume, and post-snapshot thread cleanup.
 */
#define _DARWIN_C_SOURCE 1
#include "runtime.h"
#include "savestate.h"
#include <assert.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#define R_BAD_STATE 0xFA01u

/* Runtime stubs satisfied by this standalone host test */
pthread_key_t runtime_keys[8];

_Noreturn void runtime_fail(const char *message) {
    fprintf(stderr, "FAIL: %s\n", message);
    exit(1);
}
void *runtime_symbol(const char *name) {
    (void)name;
    runtime_fail("unexpected guest symbol lookup in test_savestate");
}
void runtime_thread_init(void) {
    /* Install host altstack just like loader.c so SIGUSR2 never runs on a guest stack being restored. */
    void *alt = malloc(64 * 1024);
    assert(alt != NULL);
    stack_t ss = { .ss_sp = alt, .ss_size = 64 * 1024, .ss_flags = 0 };
    assert(sigaltstack(&ss, NULL) == 0);
}
void runtime_thread_init_bare(void) { runtime_thread_init(); }
void dm_tls_ss_reconcile(const uintptr_t *tls_addrs, const uintptr_t *tlr_addrs, int count) { (void)tls_addrs; (void)tlr_addrs; (void)count; }
void dm_tls_ss_disown_current(void) {}
uint64_t runtime_now_ns(void) {
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    return (uint64_t)((__uint128_t)mach_absolute_time() * tb.numer / tb.denom);
}

/* Synthetic guest heap & guest stack spans exposed to savestate.c */
static uint8_t *g_test_heap;
static const size_t g_test_heap_sz = 4 * 1024 * 1024;
static uint8_t *g_test_stack;
static const size_t g_test_stack_sz = 256 * 1024;
static uint8_t *g_wk_stacks[4];
static int g_wk_stack_cnt;

int dm_svc_ss_enum_spans(dm_ss_mem_span_t *out, int max_spans) {
    int n = 0;
    if (n < max_spans) out[n++] = (dm_ss_mem_span_t){ (uintptr_t)g_test_heap, g_test_heap_sz, 2 };
    if (n < max_spans) out[n++] = (dm_ss_mem_span_t){ (uintptr_t)g_test_stack, g_test_stack_sz, 3 };
    for (int i = 0; i < g_wk_stack_cnt && n < max_spans; i++) {
        out[n++] = (dm_ss_mem_span_t){ (uintptr_t)g_wk_stacks[i], 64 * 1024, 3 };
    }
    return n;
}
int dm_svc_ss_save(dm_ss_svc_state_t *out) { memset(out, 0, sizeof *out); return 1; }
int dm_svc_ss_restore(const dm_ss_svc_state_t *st) { (void)st; return 1; }
void dm_svc_ss_free(dm_ss_svc_state_t *st) { if (st) memset(st, 0, sizeof *st); }

/* Test state (stored in host globals outside guest spans to observe across time travel) */
static _Atomic uint64_t g_wk_ticks;
static _Atomic int g_wk_stop;
static _Atomic int g_extra_alive;
static _Atomic int g_test_done;
static _Atomic int g_test_ok;
static int g_phase;
static int g_loads_done;
static uint64_t g_saved_ns_slot1;
static uint32_t g_evt_w, g_evt_r;
static uint32_t g_exited_thr_h;
static _Atomic int g_short_exited;
static int (*g_wrapped_save_fn)(int slot, const uint8_t *thumb, int w, int h);
static void (*g_wrapped_clobber_fn)(void);

__attribute__((noinline)) static void clobber_hle_stack_frame(void) {
    volatile uint8_t trash[16 * 1024];
    memset((void *)trash, 0xCC, sizeof trash);
    assert(trash[0] == 0xCC && trash[sizeof(trash) - 1] == 0xCC);
}

__attribute__((noinline)) static int host_save_wrapper(int slot, const uint8_t *thumb, int w, int h) {
    /* Deliberately keep a stack-protected local buffer to verify -fstack-protector-strong survival */
    volatile char guard_buf[64];
    guard_buf[0] = (char)slot;
    int rc = dm_ss_save_now(slot, thumb, w, h);
    assert(guard_buf[0] == (char)slot);
    return rc;
}

static void short_lived_worker_fn(uint64_t arg) {
    (void)arg;
    atomic_store(&g_short_exited, 1);
    uint64_t er[31] = { 0 };
    svc_thread(0x0A, er); /* ExitThread */
}

static void worker_fn(uint64_t arg) {
    (void)arg;
    pthread_setspecific(runtime_keys[0], (void *)0x18181818ull);
    pthread_setspecific(runtime_keys[1], (void *)0x22220000ull);
    pthread_setspecific(runtime_keys[2], (void *)0x33330000ull);
    while (!atomic_load(&g_wk_stop)) {
        atomic_fetch_add(&g_wk_ticks, 1);
        for (volatile int k = 0; k < 200; k++) {}
    }
    uint64_t er[31] = { 0 };
    svc_thread(0x0A, er); /* ExitThread */
}

static void extra_worker_fn(uint64_t arg) {
    (void)arg;
    atomic_store(&g_extra_alive, 1);
    while (!atomic_load(&g_wk_stop)) {
        for (volatile int k = 0; k < 200; k++) {}
    }
    uint64_t er[31] = { 0 };
    svc_thread(0x0A, er);
}

static uint32_t spawn_test_worker(void (*fn)(uint64_t)) {
    uint8_t *stk = mmap(NULL, 64 * 1024, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(stk != MAP_FAILED);
    g_wk_stacks[g_wk_stack_cnt++] = stk;
    uint64_t r[31] = { 0 };
    r[1] = (uint64_t)(uintptr_t)fn;
    r[3] = (uint64_t)(uintptr_t)(stk + 64 * 1024 - 64);
    r[4] = 44;
    r[5] = (uint64_t)(int64_t)-2;
    svc_thread(0x08, r); /* CreateThread */
    assert(r[0] == 0 && r[1] != 0);
    uint32_t th = (uint32_t)r[1];
    uint64_t sr[31] = { 0 };
    sr[0] = th;
    svc_thread(0x09, sr); /* StartThread */
    assert(sr[0] == 0);
    return th;
}

static void run_guest_scenario(void *unused) {
    (void)unused;
    runtime_thread_init();
    uint32_t main_h = svc_thread_main_init();
    assert(main_h != 0);

    pthread_setspecific(runtime_keys[0], (void *)0xAAAABBBBCCCCDDDDull);
    pthread_setspecific(runtime_keys[1], (void *)0x11110000ull);
    pthread_setspecific(runtime_keys[2], (void *)0x44440000ull);

    /* Create a Horizon kernel event (unsignaled at Slot 1) */
    uint64_t er[31] = { 0 };
    svc_thread(0x45, er);
    assert(er[0] == 0 && er[1] != 0 && er[2] != 0);
    g_evt_w = (uint32_t)er[1];
    g_evt_r = (uint32_t)er[2];

    /* Start a short-lived worker that exits BEFORE Slot 1 save (keeps handle open -> DM_SS_THR_EXITED) */
    g_exited_thr_h = spawn_test_worker(short_lived_worker_fn);
    while (!atomic_load(&g_short_exited)) usleep(500);
    {
        uint64_t wr[31] = { 0 };
        wr[1] = (uint64_t)(uintptr_t)&g_exited_thr_h;
        wr[2] = 1;
        wr[3] = (uint64_t)(int64_t)-1;
        svc_thread(0x18, wr); /* WaitSynchronization: confirm exited */
        assert(wr[0] == 0);
    }

    /* Start a live background guest worker thread */
    spawn_test_worker(worker_fn);
    while (atomic_load(&g_wk_ticks) < 3) usleep(1000);

    /* Fill first 2 MiB of guest heap with deterministic Pattern A; leave upper 2 MiB zero */
    uint32_t *hp = (uint32_t *)g_test_heap;
    for (size_t i = 0; i < (2 * 1024 * 1024) / 4; i++) {
        hp[i] = 0xA5000000u ^ (uint32_t)(i * 2654435761u);
    }
    memset(g_test_heap + 2 * 1024 * 1024, 0, 2 * 1024 * 1024);

    /* Synthetic 32x20 RGBA thumbnail */
    uint8_t thumb[32 * 20 * 4];
    memset(thumb, 0x7F, sizeof thumb);

    volatile int local_counter = 100;
    g_saved_ns_slot1 = runtime_guest_now_ns();

    /* Invoke dm_ss_save_now through real _runtime_hle_switch (on host HLE stack) */
    int rc = g_wrapped_save_fn(1, thumb, 32, 20);
    assert(rc == 1 || rc == 2);

    if (rc == 1) {
        /* Initial save succeeded! Verify slot metadata */
        dm_ss_slot_info_t info;
        assert(dm_ss_get_slot_info(1, &info) == 1);
        assert(info.occupied == 1 && info.live_session == 1);
        assert(info.raw_bytes >= 2 * 1024 * 1024);
        assert(info.compressed_bytes > 0);
        assert(info.thread_count >= 3);

        /* Clobber 16 KiB of the host HLE stack with 0xCC to prove HLE stack snapshot/restore works under -fstack-protector-strong */
        g_wrapped_clobber_fn();

        /* Mutate everything: heap, zero region, local stack var, kernel event, clock, extra thread */
        local_counter = 999;
        for (size_t i = 0; i < g_test_heap_sz / 4; i++) hp[i] = 0xDEADBEEFu ^ (uint32_t)i;
        uint64_t sr[31] = { 0 };
        sr[0] = g_evt_w;
        svc_thread(0x11, sr); /* SignalEvent -> signaled = 1 */
        assert(sr[0] == 0);
        spawn_test_worker(extra_worker_fn);
        while (!atomic_load(&g_extra_alive)) usleep(500);
        usleep(60000); /* advance clock 60ms */

        /* Save Slot 2 at mutated state */
        int rc2 = g_wrapped_save_fn(2, thumb, 32, 20);
        assert(rc2 == 1 || rc2 == 2);
        if (rc2 == 1) {
            /* Hop back to Slot 1! Never returns here -- teleports to rc == 2 above */
            g_phase = 1;
            dm_ss_load_now(1);
            assert(0 && "dm_ss_load_now must not return");
        } else {
            /* Teleported forward to Slot 2! Verify Slot 2 state */
            assert(local_counter == 999);
            assert(hp[0] == (0xDEADBEEFu ^ 0u));
            assert(hp[(3 * 1024 * 1024) / 4] == (0xDEADBEEFu ^ (uint32_t)((3 * 1024 * 1024) / 4)));
            g_phase = 3;
            /* Evict Slot 1 from RAM so the final reload exercises cold-boot disk deserialization from slot_01/state.bin */
            dm_ss_evict_ram_for_test(1);
            dm_ss_load_now(1);
            assert(0);
        }
    } else {
        /* Resumed from Load State Slot 1 (rc == 2) */
        g_loads_done++;
        /* 1. Local stack variable rolled back to 100 */
        assert(local_counter == 100);
        /* 2. First 2 MiB of guest heap is 100% bit-exact Pattern A */
        for (size_t i = 0; i < (2 * 1024 * 1024) / 4; i++) {
            assert(hp[i] == (0xA5000000u ^ (uint32_t)(i * 2654435761u)));
        }
        /* 3. Upper 2 MiB (dirtied with 0xDEADBEEF after Slot 1) was re-zeroed */
        for (size_t i = (2 * 1024 * 1024) / 4; i < g_test_heap_sz / 4; i++) {
            assert(hp[i] == 0);
        }
        /* 4. Kernel event rolled back to UNSIGNALED (ResetSignal returns R_BAD_STATE) */
        uint64_t rr[31] = { 0 };
        rr[0] = g_evt_r;
        svc_thread(0x17, rr);
        assert(rr[0] == R_BAD_STATE);
        /* 5. Exited-but-unclosed thread handle (DM_SS_THR_EXITED) still valid for WaitSynchronization! */
        {
            uint64_t wr[31] = { 0 };
            wr[1] = (uint64_t)(uintptr_t)&g_exited_thr_h;
            wr[2] = 1;
            wr[3] = 0;
            svc_thread(0x18, wr);
            assert(wr[0] == 0);
        }
        /* 6. Guest clock rolled back (within 50ms of saved time, NOT 60ms+ ahead) */
        uint64_t now_g = runtime_guest_now_ns();
        uint64_t dt_ns = now_g > g_saved_ns_slot1 ? now_g - g_saved_ns_slot1 : 0;
        assert(dt_ns < 50000000ull);
        /* 7. TSD slots restored */
        assert((uintptr_t)pthread_getspecific(runtime_keys[0]) == 0xAAAABBBBCCCCDDDDull);
        assert((uintptr_t)pthread_getspecific(runtime_keys[1]) == 0x11110000ull);
        assert((uintptr_t)pthread_getspecific(runtime_keys[2]) == 0x44440000ull);
        /* 8. Original worker thread is still making progress after resume */
        uint64_t before = atomic_load(&g_wk_ticks);
        usleep(10000);
        assert(atomic_load(&g_wk_ticks) > before);

        if (g_phase == 1) {
            /* Test hopping forward to Slot 2 */
            g_phase = 2;
            dm_ss_load_now(2);
            assert(0);
        }
        /* Phase 3 (cold-boot disk reload): close exited thread handle & delete slot 2 */
        {
            uint64_t cr[31] = { 0 };
            cr[0] = g_exited_thr_h;
            svc_thread(0x16, cr); /* CloseHandle */
            assert(cr[0] == 0);
        }
        assert(dm_ss_delete_slot(2) == 1);
        dm_ss_slot_info_t gone;
        assert(dm_ss_get_slot_info(2, &gone) == 1 && gone.occupied == 0);

        atomic_store(&g_wk_stop, 1);
        usleep(15000);
        atomic_store(&g_test_ok, 1);
        atomic_store(&g_test_done, 1);
        pthread_exit(NULL);
    }
}

static void *guest_launcher(void *arg) {
    (void)arg;
    /* Register this pthread's own host stack as the HLE stack, just like loader.c:boot() */
    uintptr_t hle_top = ((uintptr_t)__builtin_frame_address(0) - 256u) & ~(uintptr_t)15u;
    runtime_hle_stack_set(hle_top);
    dm_stack_call(g_test_stack + g_test_stack_sz - 64, run_guest_scenario, NULL);
}

int main(void) {
    for (int i = 0; i < 8; i++) assert(pthread_key_create(&runtime_keys[i], NULL) == 0);
    runtime_hle_stack_init((uint64_t)runtime_keys[4] * 8);
    g_wrapped_save_fn = (int (*)(int, const uint8_t *, int, int))runtime_hle_wrap((void *)host_save_wrapper);
    g_wrapped_clobber_fn = (void (*)(void))runtime_hle_wrap((void *)clobber_hle_stack_frame);

    g_test_heap = mmap(NULL, g_test_heap_sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    g_test_stack = mmap(NULL, g_test_stack_sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(g_test_heap != MAP_FAILED && g_test_stack != MAP_FAILED);

    char dir[256];
    snprintf(dir, sizeof dir, "/tmp/totk_test_savestate_%d", (int)getpid());
    dm_ss_init(dir, "0100F2C0115B6000", "The Legend of Zelda: Tears of the Kingdom");

    pthread_t th;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 2 << 20);
    assert(pthread_create(&th, &attr, guest_launcher, NULL) == 0);
    pthread_attr_destroy(&attr);
    pthread_join(th, NULL);

    assert(atomic_load(&g_test_done) == 1);
    assert(atomic_load(&g_test_ok) == 1);
    assert(g_loads_done == 2);
    assert(dm_ss_delete_slot(1) == 1);
    printf("PASS: test_savestate (HLE stack clobber under -fstack-protector-strong, DM_SS_THR_EXITED handle survival, cold-boot state.bin v3 disk reload, memory LZ4 diff, clock/event rollback, multi-slot hop-in, worker pause/resume)\n");
    return 0;
}
