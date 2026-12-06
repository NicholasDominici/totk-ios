// TOTK: NVN physical / virtual memory pools.
// A virtual pool is a host VM range whose 64 KiB pages alias pages of physical pools via mach_vm_remap
// (copy=FALSE), so CPU and GPU writes through either view hit the same physical pages.
// Physical pools marked CPU_NO_ACCESS cannot be observed except through virtual mappings, so they get
// 16 KiB-aligned host storage (game storage may be only 4/8 KiB aligned, which Darwin cannot remap).
// CPU-visible physical pools must alias the game storage itself and therefore must be 16 KiB aligned.
#include "totk_vpool.h"
#include "nvn_mtl.h"
#include "nvn_dirty.h"
#include "../../host/hle.h"
#include "../../../../runtime/savestate.h"
#include <mach/mach.h>
#include "mach_vm_compat.h"
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define F_CPU_NO_ACCESS NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS
#define F_GPU_NO_ACCESS NVN_MEMORY_POOL_FLAGS_GPU_NO_ACCESS
#define F_PHYSICAL NVN_MEMORY_POOL_FLAGS_PHYSICAL
#define F_VIRTUAL NVN_MEMORY_POOL_FLAGS_VIRTUAL
#define POOL_MAGIC MAGIC('P', 'O', 'O', 'L')

static pthread_mutex_t g_map_mu = PTHREAD_MUTEX_INITIALIZER;

static uint64_t host_page(void) { return (uint64_t)getpagesize(); }
static uint64_t round_up(uint64_t v, uint64_t a) { return (v + a - 1) & ~(a - 1); }

/* Deterministic fixed VA range for TOTK physical/virtual pools (0x7300000000..0x7400000000 = 4 GiB)
   so GPU addresses stored in guest RAM remain valid across cold-boot save state restores. */
#define VPOOL_VA_LO 0x7300000000ULL
#define VPOOL_VA_HI 0x7400000000ULL
static uintptr_t g_vpool_cursor = VPOOL_VA_LO;
typedef struct { uintptr_t host; uint64_t span; uint32_t flags; uint32_t _pad; } vpool_rec_t;
static vpool_rec_t g_vpools[256];
static int g_nvpools;

static uint8_t *vm_fresh(uint64_t span) {
    uint64_t step = round_up(span, TOTK_VPOOL_PAGE);
    if (g_vpool_cursor + step <= VPOOL_VA_HI) {
        mach_vm_address_t req = (mach_vm_address_t)g_vpool_cursor;
        if (mach_vm_allocate(mach_task_self(), &req, span, VM_FLAGS_FIXED) == KERN_SUCCESS) {
            g_vpool_cursor += (uintptr_t)step;
            return (uint8_t *)(uintptr_t)req;
        }
    }
    mach_vm_address_t a = 0;
    kern_return_t kr = mach_vm_allocate(mach_task_self(), &a, span, VM_FLAGS_ANYWHERE);
    if (kr != KERN_SUCCESS) { LOG("【红】vpool: mach_vm_allocate(%#llx) failed kr=%d", span, kr); return NULL; }
    return (uint8_t *)(uintptr_t)a;
}

int totk_vpool_init(pool_t *o) {
    int phys = (o->flags & F_PHYSICAL) != 0, virt = (o->flags & F_VIRTUAL) != 0;
    o->game_mem = o->mem; o->host = NULL; o->span = 0;
    if (phys == virt) { LOG("【红】vpool: pool flags %#x must be exactly one of PHYSICAL/VIRTUAL", o->flags); return 0; }
    if (!o->size || o->size % TOTK_VPOOL_PAGE) { LOG("【红】vpool: pool size %#llx not a multiple of 64 KiB", o->size); return 0; }
    if (virt && o->mem) { LOG("【红】vpool: virtual pool given storage %p", (void *)o->mem); return 0; }
    if (phys && !o->mem) { LOG("【红】vpool: physical pool without storage"); return 0; }
    if (phys && !(o->flags & F_CPU_NO_ACCESS)) {
        if ((uintptr_t)o->mem % host_page()) { LOG("【红】vpool: CPU-visible physical pool %p not %#llx aligned; cannot alias", (void *)o->mem, host_page()); return 0; }
        return 1;   // aliases the game storage directly
    }
    o->span = round_up(o->size, host_page());
    pthread_mutex_lock(&g_map_mu);
    o->host = vm_fresh(o->span);
    if (o->host && g_nvpools < 256) {
        g_vpools[g_nvpools++] = (vpool_rec_t){ (uintptr_t)o->host, o->span, o->flags, 0 };
    }
    pthread_mutex_unlock(&g_map_mu);
    if (!o->host) return 0;
    o->mem = o->host;
    return 1;
}

int totk_vpool_fini(pool_t *o) {
    if (!o->host) return 0;
    pthread_mutex_lock(&g_map_mu);
    for (int i = 0; i < g_nvpools; i++) {
        if (g_vpools[i].host == (uintptr_t)o->host) { g_vpools[i] = g_vpools[--g_nvpools]; break; }
    }
    pthread_mutex_unlock(&g_map_mu);
    mach_vm_deallocate(mach_task_self(), (mach_vm_address_t)(uintptr_t)o->host, o->span);
    o->host = NULL; o->mem = o->game_mem; o->span = 0;
    return 1;
}

static int check_request(const pool_t *v, const totk_mapping_request *r, int i) {
    uint64_t end = (uint64_t)r->virtual_offset + r->size;
    if (r->virtual_offset < 0 || r->physical_offset < 0 || !r->size) { LOG("【红】vpool: request %d negative/empty range", i); return 0; }
    if ((r->virtual_offset | r->physical_offset | r->size) % TOTK_VPOOL_PAGE) { LOG("【红】vpool: request %d not 64 KiB aligned (v=%#llx p=%#llx n=%#llx)", i, r->virtual_offset, r->physical_offset, r->size); return 0; }
    if (end < r->size || end > v->size) { LOG("【红】vpool: request %d exceeds virtual pool (%#llx > %#llx)", i, end, v->size); return 0; }
    if (!r->physical_pool) return 1;   // unmap
    const pool_t *p = (const pool_t *)(const void *)r->physical_pool;
    if (p->magic != POOL_MAGIC || !(p->flags & F_PHYSICAL)) { LOG("【红】vpool: request %d source %p is not a physical pool", i, (const void *)p); return 0; }
    uint64_t pend = (uint64_t)r->physical_offset + r->size;
    if (pend < r->size || pend > p->size) { LOG("【红】vpool: request %d exceeds physical pool (%#llx > %#llx)", i, pend, p->size); return 0; }
    return 1;
}

// TOTK diagnostics: mapping table (virtual range -> CPU address of the physical backing) so a watch on a GPU
// address can protect the pages the CPU actually touches (the game reads/writes physical pools through their own view).
typedef struct { uintptr_t va, cpu; uint64_t size; } vmap_ent;
static vmap_ent g_vmap[512]; static int g_nvmap;
static void vmap_note(uintptr_t va, uint64_t size, uintptr_t cpu) {
    for (int i = 0; i < g_nvmap; i++) if (g_vmap[i].va == va) { g_vmap[i] = (vmap_ent){va, cpu, size}; return; }
    if (g_nvmap < 512) g_vmap[g_nvmap++] = (vmap_ent){va, cpu, size};
}
int totk_vpool_backing(uintptr_t va, uint64_t len, uintptr_t *cpu) {
    pthread_mutex_lock(&g_map_mu); int r = 0;
    for (int i = 0; i < g_nvmap; i++) { const vmap_ent *e = &g_vmap[i]; if (e->cpu && va >= e->va && va + len <= e->va + e->size) { *cpu = e->cpu + (va - e->va); r = 1; break; } }
    pthread_mutex_unlock(&g_map_mu); return r;
}
static int apply_request(pool_t *v, const totk_mapping_request *r) {
    mach_vm_address_t dst = (mach_vm_address_t)(uintptr_t)(v->mem + r->virtual_offset);
    kern_return_t kr;
    if (!r->physical_pool) {
        kr = mach_vm_allocate(mach_task_self(), &dst, r->size, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE);
    } else {
        const pool_t *p = (const pool_t *)(const void *)r->physical_pool;
        vm_prot_t cur, max;
        kr = mach_vm_remap(mach_task_self(), &dst, r->size, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE, mach_task_self(),
                           (mach_vm_address_t)(uintptr_t)(p->mem + r->physical_offset), FALSE, &cur, &max, VM_INHERIT_NONE);
        if (kr == KERN_SUCCESS && (cur & (VM_PROT_READ | VM_PROT_WRITE)) != (VM_PROT_READ | VM_PROT_WRITE)) { LOG("【红】vpool: alias lost RW (prot=%d)", cur); return 0; }
        if (kr == KERN_SUCCESS) vmap_note((uintptr_t)(v->mem + r->virtual_offset), r->size, (uintptr_t)(p->mem + r->physical_offset));
    }
    if (!r->physical_pool && kr == KERN_SUCCESS) vmap_note((uintptr_t)(v->mem + r->virtual_offset), r->size, 0);
    if (kr != KERN_SUCCESS || dst != (mach_vm_address_t)(uintptr_t)(v->mem + r->virtual_offset)) {
        LOG("【红】vpool: remap at %#llx size %#llx failed kr=%d", (unsigned long long)dst, r->size, kr);
        return 0;
    }
    return 1;
}

int totk_vpool_map(pool_t *v, int count, const totk_mapping_request *r) {
    if (!v || v->magic != POOL_MAGIC || !(v->flags & F_VIRTUAL) || !v->mem) { LOG("【红】vpool: MapVirtual target %p is not a virtual pool", (void *)v); return 0; }
    if (count < 0 || (count && !r)) { LOG("【红】vpool: invalid request count %d", count); return 0; }
    for (int i = 0; i < count; i++) if (!check_request(v, &r[i], i)) return 0;
    pthread_mutex_lock(&g_map_mu);
    // GPU page tables of the old zero-copy buffer and dirty-page protections refer to the replaced pages.
    nvn_dirty_remove_range(v->mem);
    mtl_pool_del(v->mem);
    int ok = 1;
    for (int i = 0; ok && i < count; i++) ok = apply_request(v, &r[i]);
    mtl_pool_add(v->mem, v->size);
    nvn_dirty_add_range(v->mem, v->size);
    pthread_mutex_unlock(&g_map_mu);
    if (!ok) die("vpool: mapping failed after validation; virtual pool %p is inconsistent", (void *)v);
    return 1;
}

/* ---------- Save State vpool span enumeration + cold-boot VM allocation & remap restore ---------- */
int totk_vpool_ss_enum_spans(dm_ss_mem_span_t *out, int max_spans) {
    if (!out || max_spans <= 0) return 0;
    int n = 0;
    pthread_mutex_lock(&g_map_mu);
    for (int i = 0; i < g_nvpools && n < max_spans; i++) {
        if (g_vpools[i].flags & F_VIRTUAL) continue; /* virtual pools alias physical storage */
        if (g_vpools[i].host && g_vpools[i].span) {
            out[n++] = (dm_ss_mem_span_t){ g_vpools[i].host, (size_t)g_vpools[i].span, 8 };
        }
    }
    pthread_mutex_unlock(&g_map_mu);
    return n;
}

int totk_vpool_ss_save(uint8_t **buf_out, size_t *len_out) {
    if (buf_out) *buf_out = NULL;
    if (len_out) *len_out = 0;
    pthread_mutex_lock(&g_map_mu);
    uint32_t np = (uint32_t)g_nvpools, nm = (uint32_t)g_nvmap;
    size_t tot = 8 + (size_t)np * sizeof(vpool_rec_t) + (size_t)nm * sizeof(vmap_ent);
    uint8_t *buf = malloc(tot);
    if (buf) {
        memcpy(buf, &np, 4);
        memcpy(buf + 4, &nm, 4);
        size_t off = 8;
        if (np) { memcpy(buf + off, g_vpools, (size_t)np * sizeof(vpool_rec_t)); off += (size_t)np * sizeof(vpool_rec_t); }
        if (nm) { memcpy(buf + off, g_vmap, (size_t)nm * sizeof(vmap_ent)); off += (size_t)nm * sizeof(vmap_ent); }
        *buf_out = buf; *len_out = off;
    }
    pthread_mutex_unlock(&g_map_mu);
    return buf != NULL;
}

int totk_vpool_ss_restore(const uint8_t *buf, size_t len) {
    if (!buf || len < 8) return 1;
    uint32_t np = 0, nm = 0;
    memcpy(&np, buf, 4); memcpy(&nm, buf + 4, 4);
    if (np > 256 || nm > 512 || 8 + (size_t)np * sizeof(vpool_rec_t) + (size_t)nm * sizeof(vmap_ent) > len) return 0;
    const vpool_rec_t *precs = (const vpool_rec_t *)(buf + 8);
    const vmap_ent *mrecs = (const vmap_ent *)(buf + 8 + (size_t)np * sizeof(vpool_rec_t));

    pthread_mutex_lock(&g_map_mu);
    /* Ensure every saved physical/virtual host VM range exists at its exact fixed VA */
    for (uint32_t i = 0; i < np; i++) {
        int have = 0;
        for (int j = 0; j < g_nvpools; j++) {
            if (g_vpools[j].host == precs[i].host && g_vpools[j].span == precs[i].span) { have = 1; break; }
        }
        if (!have && precs[i].host && precs[i].span) {
            mach_vm_address_t req = (mach_vm_address_t)precs[i].host;
            kern_return_t kr = mach_vm_allocate(mach_task_self(), &req, precs[i].span, VM_FLAGS_FIXED);
            if (kr == KERN_SUCCESS && g_nvpools < 256) {
                g_vpools[g_nvpools++] = precs[i];
                uintptr_t end = (uintptr_t)round_up(precs[i].host + precs[i].span, TOTK_VPOOL_PAGE);
                if (end > g_vpool_cursor && end <= VPOOL_VA_HI) g_vpool_cursor = end;
            }
        }
    }
    /* Replay virtual -> physical alias mappings */
    g_nvmap = 0;
    for (uint32_t i = 0; i < nm; i++) {
        mach_vm_address_t dst = (mach_vm_address_t)mrecs[i].va;
        if (!dst || !mrecs[i].size) continue;
        if (!mrecs[i].cpu) {
            mach_vm_allocate(mach_task_self(), &dst, mrecs[i].size, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE);
        } else {
            vm_prot_t cur = 0, max = 0;
            mach_vm_remap(mach_task_self(), &dst, mrecs[i].size, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE,
                          mach_task_self(), (mach_vm_address_t)mrecs[i].cpu, FALSE, &cur, &max, VM_INHERIT_NONE);
        }
        vmap_note(mrecs[i].va, mrecs[i].size, mrecs[i].cpu);
    }
    pthread_mutex_unlock(&g_map_mu);
    return 1;
}
