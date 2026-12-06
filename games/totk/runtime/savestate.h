/* Native Save States for Tears of the Kingdom (Apple silicon macOS & iOS).
 * Captures and restores live ARM64 guest threads, guest memory (LZ4-compressed
 * resident-page diff, restored in-place to keep zero-copy Metal pools coherent),
 * Horizon kernel objects/clock, NVN/Metal GPU VRAM render targets, APFS-cloned
 * save data, and crisp 640px JPEG screenshot thumbnails.
 */
#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define DM_SS_MAX_SLOTS 8         /* Slots 1..8 visible in the floating strip; slot 0 reserved */
#define DM_SS_QUICK_SLOT 0

/* Exact ARM64 user-space register context shared with thread_enter.S (_dm_ctx_capture / _dm_ctx_restore). */
typedef struct __attribute__((aligned(16))) dm_cpu_ctx {
    uint64_t x[31];               /* +0x000: x0..x30 (x18 holds guest x18 slot value, never loaded into HW x18) */
    uint64_t sp;                  /* +0x0F8 */
    uint64_t pc;                  /* +0x100 */
    uint32_t cpsr;                /* +0x108 (NZCV flags in bits 31..28) */
    uint32_t fpcr;                /* +0x10C */
    uint32_t fpsr;                /* +0x110 */
    uint32_t _pad;                /* +0x114 */
    uint64_t x18_slot;            /* +0x118 (runtime_keys[0]) */
    uint64_t tls_slot;            /* +0x120 (runtime_keys[1]) */
    uint64_t tlr_slot;            /* +0x128 (runtime_keys[2]) */
    __uint128_t v[32];            /* +0x130: q0..q31 (512 bytes -> ends at +0x330) */
} dm_cpu_ctx_t;

_Static_assert(__builtin_offsetof(dm_cpu_ctx_t, x) == 0x000, "dm_cpu_ctx x offset");
_Static_assert(__builtin_offsetof(dm_cpu_ctx_t, sp) == 0x0F8, "dm_cpu_ctx sp offset");
_Static_assert(__builtin_offsetof(dm_cpu_ctx_t, pc) == 0x100, "dm_cpu_ctx pc offset");
_Static_assert(__builtin_offsetof(dm_cpu_ctx_t, cpsr) == 0x108, "dm_cpu_ctx cpsr offset");
_Static_assert(__builtin_offsetof(dm_cpu_ctx_t, fpcr) == 0x10C, "dm_cpu_ctx fpcr offset");
_Static_assert(__builtin_offsetof(dm_cpu_ctx_t, fpsr) == 0x110, "dm_cpu_ctx fpsr offset");
_Static_assert(__builtin_offsetof(dm_cpu_ctx_t, v) == 0x130, "dm_cpu_ctx v offset");
_Static_assert(sizeof(dm_cpu_ctx_t) == 0x330, "dm_cpu_ctx size");

/* Assembly primitives in thread_enter.S (pure userspace ARM64, no JIT required). */
int dm_ctx_capture(dm_cpu_ctx_t *ctx);                            /* returns 0 on capture, 1 when resumed via dm_ctx_restore */
__attribute__((noreturn)) void dm_ctx_restore(const dm_cpu_ctx_t *ctx);
__attribute__((noreturn)) void dm_stack_call(void *stack_top, void (*fn)(void *), void *arg);

/* Slot metadata returned to UI layers (iOS UIKit / macOS AppKit). */
typedef struct dm_ss_slot_info {
    int slot;                     /* 1..DM_SS_MAX_SLOTS */
    int occupied;                 /* 1 if a snapshot exists on disk or in session cache */
    int live_session;             /* 1 if instant full-state resume is live in this session */
    uint64_t timestamp_unix;      /* UTC unix seconds when saved */
    uint64_t guest_ns;            /* Guest monotonic time (ns) at capture */
    uint64_t frame_count;         /* Presented frame number at capture */
    uint64_t compressed_bytes;    /* Snapshot payload size (bytes) */
    uint64_t raw_bytes;           /* Uncompressed guest RAM + GPU bytes captured */
    uint32_t thread_count;        /* Live guest threads captured */
    uint32_t gpu_tex_count;       /* GPU-writable Metal textures captured */
    char thumb_path[1024];        /* Absolute path to JPEG/PPM screenshot thumbnail */
    char title[128];              /* Game title */
    char label[128];              /* Short slot label */
} dm_ss_slot_info_t;

typedef void (*dm_ss_cb_t)(int slot, int is_load, int ok, const char *msg, void *user);

void dm_ss_init(const char *dir, const char *title_id, const char *game_title);
int dm_ss_request_save(int slot, dm_ss_cb_t cb, void *user);
int dm_ss_request_load(int slot, dm_ss_cb_t cb, void *user);
int dm_ss_delete_slot(int slot);

int dm_ss_get_slot_info(int slot, dm_ss_slot_info_t *out);
int dm_ss_list_slots(dm_ss_slot_info_t *out, int max_slots);
int dm_ss_find_next_empty_slot(void);
int dm_ss_last_slot(void);

/* Present-boundary safepoint called by hle_nvn.c (nvnQueuePresentTexture). */
void dm_ss_present_safepoint(void);

/* Direct synchronous capture/restore (for unit tests; caller must be on a guest thread). */
int dm_ss_save_now(int slot, const uint8_t *rgba_thumb, int thumb_w, int thumb_h);
int dm_ss_load_now(int slot);

typedef void (*dm_ss_notify_fn)(int slot, int is_load, int ok, const char *msg);
void dm_ss_set_notify(dm_ss_notify_fn fn);

/* Gamepad navigation & controller shortcut hooks (ZL + ZR + Minus toggles the strip) */
void dm_ss_input_hold(int on);
void dm_ss_input_peek(uint64_t *buttons, int32_t axes[4]);
void dm_ss_register_toggle_cb(void (*cb)(void));
void dm_ss_check_pad_shortcut(uint64_t raw_buttons);

/* ---- Internal subsystem hooks ---- */

/* Clock (time_host.c) */
typedef struct dm_ss_clock_state {
    uint64_t guest_ns;
    uint64_t frame_count;
    int64_t steady_s;
    int64_t posix_s;
} dm_ss_clock_state_t;

uint64_t runtime_guest_now_ns(void);
void runtime_clock_freeze_savestate(int on);
void dm_clock_ss_save(dm_ss_clock_state_t *out);
void dm_clock_ss_restore(const dm_ss_clock_state_t *st);

/* Guest memory spans & SVC mapping state (services.c + loader.c) */
typedef struct dm_ss_mem_span {
    uintptr_t base;
    size_t size;
    uint32_t kind;                /* 1=mod_data, 2=heap, 3=stack, 4=alias, 6=main_stack, 7=tls_arena, 8=vpool */
} dm_ss_mem_span_t;

typedef struct dm_ss_mod_rec {
    char name[16];
    uint64_t base;
    uint64_t size;
} dm_ss_mod_rec_t;

typedef struct dm_ss_svc_state {
    size_t heap_size;
    uint64_t alias_bytes;
    uint32_t nstack_maps;
    void *stack_maps_copy;        /* malloc'd copy of stack_maps[0..nstack_maps-1] */
    size_t stack_maps_bytes;
    uint32_t alias_page_count;    /* highest non-zero 4K page index + 1 */
    uint64_t *alias_pages_bits;   /* bitset of alias_pages[0..alias_page_count-1] */
    uint64_t *alias_stale_bits;   /* bitset of alias_stale[0..alias_page_count-1] */
} dm_ss_svc_state_t;

int runtime_module_ss_enum_spans(dm_ss_mem_span_t *out, int max_spans);
uint32_t runtime_ss_get_modules(dm_ss_mod_rec_t *out, uint32_t max_mods);
void loader_reapply_host_relocs(void);
int runtime_thread_env_buffers(void **tls_out, size_t *tls_len_out, void **tlr_out, size_t *tlr_len_out);
int dm_svc_ss_enum_spans(dm_ss_mem_span_t *out, int max_spans);
int dm_svc_ss_save(dm_ss_svc_state_t *out);
int dm_svc_ss_restore(const dm_ss_svc_state_t *st);
void dm_svc_ss_free(dm_ss_svc_state_t *st);
uintptr_t dm_svc_as_base(void);
size_t dm_svc_as_size(void);
uintptr_t dm_svc_alias_base(void);
size_t dm_svc_alias_size(void);
void *dm_svc_main_stack_top(void);
uintptr_t dm_svc_main_stack_base(void);
int dm_guest_as_contains(uintptr_t addr);

/* Fixed TLS/TLR + UserExc arena helpers (loader.c) */
void *dm_tls_user_exc_addr(void);
uintptr_t dm_tls_arena_base(void);
void dm_tls_arena_range(uintptr_t *base, size_t *committed_bytes);
void dm_tls_ss_reconcile(const uintptr_t *tls_addrs, const uintptr_t *tlr_addrs, int count);
void dm_tls_ss_adopt_current(uintptr_t tls_addr, uintptr_t tlr_addr);
void dm_tls_ss_disown_current(void);
void runtime_thread_init_bare(void);

/* Host HLE stack helpers (hle_stack.c) */
uintptr_t dm_hle_stack_current_top(void);
uintptr_t dm_hle_stack_ensure(void);

/* Thread & Horizon kernel handle snapshot/restore (threads.c) */
enum {
    DM_SS_THR_GUEST = 0,          /* stopped in guest code via SIGUSR2 (full ucontext) */
    DM_SS_THR_SVC_LEAVE = 1,      /* stopped exiting an SVC (svc_regs frame) */
    DM_SS_THR_SVC_WAIT = 2,       /* blocked inside Horizon SVC wait (wkind 1..4 or sleep) */
    DM_SS_THR_CALLER = 3,         /* the calling thread itself (restored via caller_ctx) */
    DM_SS_THR_UNSTARTED = 4,      /* created via CreateThread, StartThread not yet called */
    DM_SS_THR_EXITED = 5,         /* already exited via ExitThread, handle still open for WaitThread/CloseHandle */
};

typedef struct dm_ss_thr_snap {
    uint32_t handle;
    uint64_t id;
    uint64_t entry, arg, stack_top;
    int prio, core, cur_core;
    uint64_t mask;
    int started, exited, closed, cancel;
    int mode;                     /* DM_SS_THR_* */
    int wkind;
    uint64_t waddr, wkey;
    uint32_t wtag;
    uint32_t w_handles[64];       /* for wkind == 4 (WaitSynchronization) */
    int wn;
    int64_t rem_timeout_ns;       /* <0 infinite, >=0 remaining ns at snapshot time */
    int last_svc;
    uint64_t svc_pc;
    uint64_t svc_regs[102];       /* 816-byte gate.S frame (x0..x30, q0..q31, nzcv/fpsr/fpcr, guest_sp, hle_top) */
    int has_svc_regs;
    dm_cpu_ctx_t ctx;
} dm_ss_thr_snap_t;

typedef struct dm_ss_evt_snap {
    uint32_t handle_w;            /* write handle (0 if closed) */
    uint32_t handle_r[8];         /* readable handles (supports service copy-handle transfers) */
    int n_handle_r;
    int signaled;
    int refs;
} dm_ss_evt_snap_t;

typedef struct dm_ss_se_snap {
    uint64_t ev;
    uint32_t wh;
    uint32_t _pad;
} dm_ss_se_snap_t;

typedef struct dm_ss_ipc_sess_snap {
    uint32_t handle;
    char name[32];
} dm_ss_ipc_sess_snap_t;

typedef struct dm_ss_ipc_tmem_snap {
    uint32_t handle;
    uint32_t perm;
    uint64_t addr;
    uint64_t size;
} dm_ss_ipc_tmem_snap_t;

typedef struct dm_ss_world {
    uint64_t next_id;
    uint32_t caller_handle;
    int n_threads;
    dm_ss_thr_snap_t *threads;
    int n_events;
    dm_ss_evt_snap_t *events;
    int n_se;
    dm_ss_se_snap_t *se_list;
    int n_sessions;
    dm_ss_ipc_sess_snap_t *sessions;
    int n_tmems;
    dm_ss_ipc_tmem_snap_t *tmems;
} dm_ss_world_t;

void thr_svc_enter(uint64_t *regs, uint64_t pc);
void thr_svc_leave(void);
int dm_thr_ss_stop_world(dm_ss_world_t *out);
int dm_thr_ss_restore_world(const dm_ss_world_t *snap, uint64_t saved_img_lo, uint64_t saved_img_hi, int64_t img_delta);
void dm_thr_ss_resume_world(void);
void dm_thr_ss_free_world(dm_ss_world_t *w);

/* Filesystem save-dir APFS snapshot/restore & mount/fd/RomFS state (fs_host.c, romfs.c) */
int dm_fs_ss_save(const char *slot_dir);
int dm_fs_ss_restore(const char *slot_dir);
int dm_fs_ss_save_state(uint8_t **buf_out, size_t *len_out);
int dm_fs_ss_restore_mounts(const uint8_t *buf, size_t len);
int dm_fs_ss_restore_fds(const uint8_t *buf, size_t len);
int dm_romfs_ss_save(uint8_t **buf_out, size_t *len_out);
int dm_romfs_ss_restore(const uint8_t *buf, size_t len);

/* Audio / Opus / VI vsync hooks (weak defaults in savestate.c for minimal tests) */
void dm_audio_ss_pause(int on);
int dm_audio_ss_save(uint8_t **buf_out, size_t *len_out);
int dm_audio_ss_restore(const uint8_t *buf, size_t len);
int dm_opus_ss_save(uint8_t **buf_out, size_t *len_out);
int dm_opus_ss_restore(const uint8_t *buf, size_t len);
uint64_t dm_vi_ss_get_vsync(void);
void dm_vi_ss_set_vsync(uint64_t ev);

/* NVN / Metal GPU state snapshot/restore (nvn_savestate.m; weak no-ops in host-only unit tests) */
typedef struct dm_ss_gpu dm_ss_gpu_t;
void dm_nvn_ss_drain(void);
dm_ss_gpu_t *dm_nvn_ss_capture(uint32_t *tex_count_out, uint64_t *raw_bytes_out, uint64_t *comp_bytes_out);
int dm_nvn_ss_restore(const dm_ss_gpu_t *gpu, int is_cold_boot, uint64_t saved_img_lo, uint64_t saved_img_hi, int64_t img_delta);
int dm_nvn_ss_serialize(const dm_ss_gpu_t *gpu, uint8_t **out_buf, size_t *out_len);
dm_ss_gpu_t *dm_nvn_ss_deserialize(const uint8_t *buf, size_t len);
void dm_nvn_ss_free(dm_ss_gpu_t *gpu);
int dm_nvn_ss_capture_thumb(const char *path_jpg);

/* Test helper: drop in-RAM cache for a slot so the next load exercises cold-boot disk reload from state.bin */
void dm_ss_evict_ram_for_test(int slot);

#ifdef __cplusplus
}
#endif
