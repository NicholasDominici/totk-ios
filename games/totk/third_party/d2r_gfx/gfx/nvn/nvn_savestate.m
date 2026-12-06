/* NVN / Metal GPU state snapshot & VRAM blit restore for Save States (runtime/savestate.h).
 * Captures GPU-written / render-target / shader-write MTLTexture contents via Metal blit
 * encoders into LZ4-compressed memory, restores them cleanly on Load State, and captures
 * crisp 640px JPEG thumbnails directly from the most recently presented Metal texture.
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <compression.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include "nvn_mtl.h"
#include "../../../../runtime/savestate.h"

typedef struct {
    id<MTLTexture> tex;
    uint64_t serial;
    uint8_t stor_key[64];
    uint32_t stor_key_len;
    uint8_t is_pkg;
    uint64_t pkg_lo;
    uint64_t pkg_hi;
} ss_mtl_tex_info_t;

extern void own_ss_enum_live_textures(void (*cb)(id<MTLTexture> tex, void *ctx), void *ctx);
__attribute__((weak)) void own_ss_enum_live_textures_ex(void (*cb)(const ss_mtl_tex_info_t *info, void *ctx), void *ctx) {
    (void)cb; (void)ctx;
}
__attribute__((weak)) id<MTLTexture> mtl_ss_ensure_vram_tex(const uint8_t *skey, uint32_t skey_len, uint64_t serial,
                                                            uint8_t is_pkg, uint64_t pkg_lo, uint64_t pkg_hi,
                                                            NSUInteger tex_type, NSUInteger pixel_fmt,
                                                            NSUInteger width, NSUInteger height, NSUInteger depth,
                                                            NSUInteger mip_count, NSUInteger array_len,
                                                            NSUInteger sample_count, NSUInteger usage) {
    (void)skey; (void)skey_len; (void)serial; (void)is_pkg; (void)pkg_lo; (void)pkg_hi;
    (void)tex_type; (void)pixel_fmt; (void)width; (void)height; (void)depth;
    (void)mip_count; (void)array_len; (void)sample_count; (void)usage;
    return nil;
}
__attribute__((weak)) void *mtl_ss_save_registries(size_t *out_len) { if (out_len) *out_len = 0; return NULL; }
__attribute__((weak)) int   mtl_ss_restore_registries(const void *buf, size_t len, int is_cold_boot) { (void)buf; (void)len; (void)is_cold_boot; return 1; }
__attribute__((weak)) void *dm_nvn_hle_ss_save(size_t *out_len) { if (out_len) *out_len = 0; return NULL; }
__attribute__((weak)) int   dm_nvn_hle_ss_restore(const void *buf, size_t len) { (void)buf; (void)len; return 1; }
extern void mtl_ss_device_and_queue(id<MTLDevice> *dev_out, id<MTLCommandQueue> *q_out);
extern void mtl_ss_invalidate_after_restore(void);
extern void mtl_ss_capture_preload_frame(id<MTLTexture> src, const int crop[4]);
extern void mtl_ss_trigger_load_ripple(void);
extern void nvn_ss_drain_queue(void);

/* Track the most recently presented swapchain texture for synchronous thumbnail capture. */
static pthread_mutex_t g_pres_mu = PTHREAD_MUTEX_INITIALIZER;
static id<MTLTexture> g_last_pres_tex;
static int g_last_pres_crop[4];
static int g_last_pres_has_crop;

void mtl_ss_note_present_tex(id<MTLTexture> tex, const int crop[4]) {
    if (!tex) return;
    pthread_mutex_lock(&g_pres_mu);
    g_last_pres_tex = tex;
    if (crop) {
        memcpy(g_last_pres_crop, crop, sizeof g_last_pres_crop);
        g_last_pres_has_crop = 1;
    } else {
        g_last_pres_has_crop = 0;
    }
    pthread_mutex_unlock(&g_pres_mu);
}

/* Pixel format byte-per-pixel lookup for standard color render-target / compute-write formats. */
static size_t pf_bpp(MTLPixelFormat pf) {
    switch (pf) {
    case MTLPixelFormatR8Unorm: case MTLPixelFormatR8Snorm:
    case MTLPixelFormatR8Uint: case MTLPixelFormatR8Sint:
    case MTLPixelFormatA8Unorm:
        return 1;
    case MTLPixelFormatR16Unorm: case MTLPixelFormatR16Snorm:
    case MTLPixelFormatR16Uint: case MTLPixelFormatR16Sint:
    case MTLPixelFormatR16Float:
    case MTLPixelFormatRG8Unorm: case MTLPixelFormatRG8Snorm:
    case MTLPixelFormatRG8Uint: case MTLPixelFormatRG8Sint:
    case MTLPixelFormatB5G6R5Unorm: case MTLPixelFormatA1BGR5Unorm:
    case MTLPixelFormatABGR4Unorm: case MTLPixelFormatBGR5A1Unorm:
        return 2;
    case MTLPixelFormatR32Uint: case MTLPixelFormatR32Sint: case MTLPixelFormatR32Float:
    case MTLPixelFormatRG16Unorm: case MTLPixelFormatRG16Snorm:
    case MTLPixelFormatRG16Uint: case MTLPixelFormatRG16Sint: case MTLPixelFormatRG16Float:
    case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB:
    case MTLPixelFormatRGBA8Snorm: case MTLPixelFormatRGBA8Uint: case MTLPixelFormatRGBA8Sint:
    case MTLPixelFormatBGRA8Unorm: case MTLPixelFormatBGRA8Unorm_sRGB:
    case MTLPixelFormatRGB10A2Unorm: case MTLPixelFormatRGB10A2Uint:
    case MTLPixelFormatRG11B10Float: case MTLPixelFormatRGB9E5Float:
    case MTLPixelFormatBGR10A2Unorm:
        return 4;
    case MTLPixelFormatRG32Uint: case MTLPixelFormatRG32Sint: case MTLPixelFormatRG32Float:
    case MTLPixelFormatRGBA16Unorm: case MTLPixelFormatRGBA16Snorm:
    case MTLPixelFormatRGBA16Uint: case MTLPixelFormatRGBA16Sint: case MTLPixelFormatRGBA16Float:
        return 8;
    case MTLPixelFormatRGBA32Uint: case MTLPixelFormatRGBA32Sint: case MTLPixelFormatRGBA32Float:
        return 16;
    default:
        return 0;
    }
}

typedef struct {
    __strong id<MTLTexture> tex;
    uint64_t serial;
    uint8_t stor_key[64];
    uint32_t stor_key_len;
    uint8_t is_pkg;
    uint64_t pkg_lo, pkg_hi;
    NSUInteger tex_type, pixel_fmt;
    NSUInteger width, height, depth, mip_count, array_len, slice_count, sample_count, usage;
    size_t bpp;
    size_t raw_size;
    size_t lz4_size;
    uint8_t *lz4_data;
} ss_gpu_tex_t;

struct dm_ss_gpu {
    int n_tex;
    ss_gpu_tex_t *texs;
    uint64_t total_raw;
    uint64_t total_comp;
    uint8_t *hle_blob;
    size_t   hle_len;
    uint8_t *reg_blob;
    size_t   reg_len;
};

static size_t tex_total_bytes(id<MTLTexture> t, size_t bpp, NSUInteger slices) {
    size_t total = 0;
    NSUInteger w = t.width, h = t.height, d = t.depth;
    for (NSUInteger m = 0; m < t.mipmapLevelCount; m++) {
        NSUInteger mw = w > 0 ? w : 1;
        NSUInteger mh = h > 0 ? h : 1;
        NSUInteger md = d > 0 ? d : 1;
        size_t bpr = ((mw * bpp) + 255) & ~(size_t)255;
        size_t bpi = bpr * mh;
        total += bpi * md * slices;
        w >>= 1; h >>= 1; d >>= 1;
    }
    return total;
}

static NSUInteger tex_slice_count(id<MTLTexture> t) {
    NSUInteger s = t.arrayLength;
    if (t.textureType == MTLTextureTypeCube || t.textureType == MTLTextureTypeCubeArray) s *= 6;
    return s > 0 ? s : 1;
}

typedef struct {
    ss_mtl_tex_info_t *items;
    size_t n, cap;
} enum_ctx_t;

static void collect_gpu_tex_ex_cb(const ss_mtl_tex_info_t *info, void *ctx_) {
    enum_ctx_t *c = (enum_ctx_t *)ctx_;
    id<MTLTexture> tex = info ? info->tex : nil;
    if (!tex || tex.parentTexture || tex.buffer) return;
    if (tex.storageMode == MTLStorageModeMemoryless) return;
    if (tex.sampleCount > 1) return;
    if (pf_bpp(tex.pixelFormat) == 0) return;
    if (tex.width == 0 || tex.height == 0) return;
    size_t bytes = tex_total_bytes(tex, pf_bpp(tex.pixelFormat), tex_slice_count(tex));
    if (bytes == 0 || bytes > (64u << 20)) return;
    if (c->n == c->cap) {
        size_t ncap = c->cap ? c->cap * 2 : 64;
        ss_mtl_tex_info_t *nv = calloc(ncap, sizeof *nv);
        if (!nv) return;
        for (size_t i = 0; i < c->n; i++) { nv[i] = c->items[i]; c->items[i].tex = nil; }
        free(c->items);
        c->items = nv;
        c->cap = ncap;
    }
    c->items[c->n++] = *info;
}

static void collect_gpu_tex_cb(id<MTLTexture> tex, void *ctx_) {
    ss_mtl_tex_info_t info = {0};
    info.tex = tex;
    collect_gpu_tex_ex_cb(&info, ctx_);
}

void dm_nvn_ss_drain(void) {
    nvn_ss_drain_queue();
    mtl_drain();
}

dm_ss_gpu_t *dm_nvn_ss_capture(uint32_t *tex_count_out, uint64_t *raw_bytes_out, uint64_t *comp_bytes_out) {
    if (tex_count_out) *tex_count_out = 0;
    if (raw_bytes_out) *raw_bytes_out = 0;
    if (comp_bytes_out) *comp_bytes_out = 0;

    @autoreleasepool {
        id<MTLDevice> dev = nil;
        id<MTLCommandQueue> q = nil;
        mtl_ss_device_and_queue(&dev, &q);
        if (!dev || !q) return NULL;

        dm_ss_gpu_t *g = calloc(1, sizeof *g);
        if (!g) return NULL;

        if (dm_nvn_hle_ss_save) {
            g->hle_blob = dm_nvn_hle_ss_save(&g->hle_len);
        }
        if (mtl_ss_save_registries) {
            g->reg_blob = mtl_ss_save_registries(&g->reg_len);
        }

        enum_ctx_t ectx = {0};
        own_ss_enum_live_textures_ex(collect_gpu_tex_ex_cb, &ectx);
        if (ectx.n == 0) {
            own_ss_enum_live_textures(collect_gpu_tex_cb, &ectx);
        }

        if (ectx.n > 0) {
            g->texs = calloc(ectx.n, sizeof(ss_gpu_tex_t));
            size_t max_bytes = 0;
            for (size_t i = 0; i < ectx.n; i++) {
                id<MTLTexture> t = ectx.items[i].tex;
                size_t b = tex_total_bytes(t, pf_bpp(t.pixelFormat), tex_slice_count(t));
                if (b > max_bytes) max_bytes = b;
            }
            id<MTLBuffer> stage = (g->texs && max_bytes > 0)
                ? [dev newBufferWithLength:max_bytes options:MTLResourceStorageModeShared]
                : nil;

            for (size_t i = 0; stage && i < ectx.n; i++) {
                const ss_mtl_tex_info_t *info = &ectx.items[i];
                id<MTLTexture> t = info->tex;
                size_t bpp = pf_bpp(t.pixelFormat);
                NSUInteger slices = tex_slice_count(t);
                size_t raw_sz = tex_total_bytes(t, bpp, slices);

                id<MTLCommandBuffer> cb = [q commandBuffer];
                id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
                size_t off = 0;
                NSUInteger w = t.width, h = t.height, d = t.depth;
                for (NSUInteger m = 0; m < t.mipmapLevelCount; m++) {
                    NSUInteger mw = w > 0 ? w : 1;
                    NSUInteger mh = h > 0 ? h : 1;
                    NSUInteger md = d > 0 ? d : 1;
                    size_t bpr = ((mw * bpp) + 255) & ~(size_t)255;
                    size_t bpi = bpr * mh;
                    for (NSUInteger sl = 0; sl < slices; sl++) {
                        [blit copyFromTexture:t
                                  sourceSlice:sl
                                  sourceLevel:m
                                 sourceOrigin:MTLOriginMake(0, 0, 0)
                                   sourceSize:MTLSizeMake(mw, mh, md)
                                     toBuffer:stage
                            destinationOffset:off
                       destinationBytesPerRow:bpr
                     destinationBytesPerImage:bpi];
                        off += bpi * md;
                    }
                    w >>= 1; h >>= 1; d >>= 1;
                }
                [blit endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                if (cb.status != MTLCommandBufferStatusCompleted) continue;

                size_t dst_cap = raw_sz + (raw_sz / 16) + 4096;
                uint8_t *comp = malloc(dst_cap);
                if (!comp) continue;
                size_t csz = compression_encode_buffer(comp, dst_cap, stage.contents, raw_sz, NULL, COMPRESSION_LZ4);
                if (csz == 0 || csz >= raw_sz) {
                    memcpy(comp, stage.contents, raw_sz);
                    csz = raw_sz;
                }
                uint8_t *shrunk = realloc(comp, csz ? csz : 1);
                if (shrunk) comp = shrunk;

                ss_gpu_tex_t *rec = &g->texs[g->n_tex++];
                rec->tex = t;
                rec->serial = info->serial;
                rec->stor_key_len = info->stor_key_len <= sizeof(rec->stor_key) ? info->stor_key_len : 0;
                if (rec->stor_key_len) memcpy(rec->stor_key, info->stor_key, rec->stor_key_len);
                rec->is_pkg = info->is_pkg;
                rec->pkg_lo = info->pkg_lo;
                rec->pkg_hi = info->pkg_hi;
                rec->tex_type = t.textureType;
                rec->pixel_fmt = t.pixelFormat;
                rec->width = t.width;
                rec->height = t.height;
                rec->depth = t.depth;
                rec->mip_count = t.mipmapLevelCount;
                rec->array_len = t.arrayLength;
                rec->slice_count = slices;
                rec->sample_count = t.sampleCount;
                rec->usage = t.usage;
                rec->bpp = bpp;
                rec->raw_size = raw_sz;
                rec->lz4_size = csz;
                rec->lz4_data = comp;
                g->total_raw += raw_sz;
                g->total_comp += csz;
            }
        }
        for (size_t i = 0; i < ectx.n; i++) ectx.items[i].tex = nil;
        free(ectx.items);

        if (tex_count_out) *tex_count_out = (uint32_t)g->n_tex;
        if (raw_bytes_out) *raw_bytes_out = g->total_raw;
        if (comp_bytes_out) *comp_bytes_out = g->total_comp;
        return g;
    }
}

int dm_nvn_ss_restore(const dm_ss_gpu_t *g, int is_cold_boot,
                      uint64_t saved_img_lo, uint64_t saved_img_hi, int64_t img_delta) {
    (void)saved_img_lo; (void)saved_img_hi; (void)img_delta;
    /* Snapshot the currently displayed frame before restoring GPU state so the present shader
     * can ripple-refract smoothly from the pre-load screen into the restored state. */
    {
        pthread_mutex_lock(&g_pres_mu);
        id<MTLTexture> prev_tex = g_last_pres_tex;
        int has_crop = g_last_pres_has_crop;
        int prev_crop[4];
        memcpy(prev_crop, g_last_pres_crop, sizeof prev_crop);
        pthread_mutex_unlock(&g_pres_mu);
        if (prev_tex) mtl_ss_capture_preload_frame(prev_tex, has_crop ? prev_crop : NULL);
    }
    if (!g) { mtl_ss_invalidate_after_restore(); mtl_ss_trigger_load_ripple(); return 1; }
    @autoreleasepool {
        id<MTLDevice> dev = nil;
        id<MTLCommandQueue> q = nil;
        mtl_ss_device_and_queue(&dev, &q);
        if (!dev || !q) return 0;

        /* 1. Restore NVN HLE state (fixed cmd/pin arena, g_cbk, g_pin_tab, g_live_mem, counters) */
        if (g->hle_blob && g->hle_len > 0 && dm_nvn_hle_ss_restore) {
            if (!dm_nvn_hle_ss_restore(g->hle_blob, g->hle_len)) return 0;
        }
        /* 2. Restore Metal registries (pools, treg, sreg, gpu_owned, dead_serial; unconditionally
              clears stale texture caches while keeping external swapchain serials >= 1<<62) */
        if (g->reg_blob && g->reg_len > 0 && mtl_ss_restore_registries) {
            if (!mtl_ss_restore_registries(g->reg_blob, g->reg_len, is_cold_boot)) return 0;
        }

        /* 3. Recreate / resolve VRAM textures via mtl_ss_ensure_vram_tex and blit pixels */
        size_t max_bytes = 0;
        for (int i = 0; i < g->n_tex; i++) if (g->texs[i].raw_size > max_bytes) max_bytes = g->texs[i].raw_size;
        if (max_bytes > 0) {
            id<MTLBuffer> stage = [dev newBufferWithLength:max_bytes options:MTLResourceStorageModeShared];
            if (!stage) return 0;

            for (int i = 0; i < g->n_tex; i++) {
                const ss_gpu_tex_t *rec = &g->texs[i];
                if (!rec->lz4_data) continue;

                id<MTLTexture> dst = nil;
                if (rec->stor_key_len != 0 || rec->serial != 0) {
                    dst = mtl_ss_ensure_vram_tex(
                        rec->stor_key_len ? rec->stor_key : NULL, rec->stor_key_len,
                        rec->serial, rec->is_pkg, rec->pkg_lo, rec->pkg_hi,
                        rec->tex_type, rec->pixel_fmt,
                        rec->width, rec->height, rec->depth,
                        rec->mip_count, rec->array_len,
                        rec->sample_count, rec->usage);
                }
                if (!dst) dst = rec->tex;
                if (!dst) continue;

                if (rec->lz4_size == rec->raw_size) {
                    memcpy(stage.contents, rec->lz4_data, rec->raw_size);
                } else {
                    size_t dec = compression_decode_buffer(stage.contents, rec->raw_size, rec->lz4_data, rec->lz4_size, NULL, COMPRESSION_LZ4);
                    if (dec != rec->raw_size) continue;
                }

                id<MTLCommandBuffer> cb = [q commandBuffer];
                id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
                size_t off = 0;
                NSUInteger w = rec->width, h = rec->height, d = rec->depth;
                for (NSUInteger m = 0; m < rec->mip_count; m++) {
                    NSUInteger mw = w > 0 ? w : 1;
                    NSUInteger mh = h > 0 ? h : 1;
                    NSUInteger md = d > 0 ? d : 1;
                    size_t bpr = ((mw * rec->bpp) + 255) & ~(size_t)255;
                    size_t bpi = bpr * mh;
                    for (NSUInteger sl = 0; sl < rec->slice_count; sl++) {
                        [blit copyFromBuffer:stage
                                sourceOffset:off
                           sourceBytesPerRow:bpr
                         sourceBytesPerImage:bpi
                                  sourceSize:MTLSizeMake(mw, mh, md)
                                   toTexture:dst
                            destinationSlice:sl
                            destinationLevel:m
                           destinationOrigin:MTLOriginMake(0, 0, 0)];
                        off += bpi * md;
                    }
                    w >>= 1; h >>= 1; d >>= 1;
                }
                [blit endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
            }
        }
        mtl_ss_invalidate_after_restore();
        mtl_ss_trigger_load_ripple();
        return 1;
    }
}

void dm_nvn_ss_free(dm_ss_gpu_t *g) {
    if (!g) return;
    for (int i = 0; i < g->n_tex; i++) {
        g->texs[i].tex = nil;
        free(g->texs[i].lz4_data);
    }
    free(g->texs);
    free(g->hle_blob);
    free(g->reg_blob);
    free(g);
}

#define GPU_SER_MAGIC 0x54555047u /* "GPUT" */
#define GPU_SER_VER   1u
typedef struct {
    uint32_t magic;
    uint32_t version;
    uint32_t n_tex;
    uint32_t pad0;
    uint64_t total_raw;
    uint64_t total_comp;
    uint64_t hle_len;
    uint64_t reg_len;
} ss_gpu_ser_hdr_t;

typedef struct {
    uint64_t serial;
    uint8_t  stor_key[64];
    uint32_t stor_key_len;
    uint8_t  is_pkg;
    uint8_t  pad[3];
    uint64_t pkg_lo;
    uint64_t pkg_hi;
    uint32_t tex_type, pixel_fmt;
    uint32_t width, height, depth, mip_count, array_len, slice_count, sample_count, usage;
    uint32_t bpp;
    uint32_t pad1;
    uint64_t raw_size;
    uint64_t lz4_size;
} ss_gpu_ser_tex_t;

int dm_nvn_ss_serialize(const dm_ss_gpu_t *g, uint8_t **out_buf, size_t *out_len) {
    if (out_buf) *out_buf = NULL;
    if (out_len) *out_len = 0;
    if (!g) return 1;
    size_t total = sizeof(ss_gpu_ser_hdr_t) + g->hle_len + g->reg_len;
    for (int i = 0; i < g->n_tex; i++) {
        total += sizeof(ss_gpu_ser_tex_t) + g->texs[i].lz4_size;
    }
    uint8_t *buf = malloc(total);
    if (!buf) return 0;

    ss_gpu_ser_hdr_t hdr = {
        .magic = GPU_SER_MAGIC,
        .version = GPU_SER_VER,
        .n_tex = (uint32_t)g->n_tex,
        .total_raw = g->total_raw,
        .total_comp = g->total_comp,
        .hle_len = g->hle_len,
        .reg_len = g->reg_len,
    };
    uint8_t *p = buf;
    memcpy(p, &hdr, sizeof hdr); p += sizeof hdr;
    if (g->hle_len && g->hle_blob) { memcpy(p, g->hle_blob, g->hle_len); p += g->hle_len; }
    if (g->reg_len && g->reg_blob) { memcpy(p, g->reg_blob, g->reg_len); p += g->reg_len; }
    for (int i = 0; i < g->n_tex; i++) {
        const ss_gpu_tex_t *t = &g->texs[i];
        ss_gpu_ser_tex_t tr;
        memset(&tr, 0, sizeof tr);
        tr.serial = t->serial;
        tr.stor_key_len = t->stor_key_len;
        if (t->stor_key_len) memcpy(tr.stor_key, t->stor_key, t->stor_key_len);
        tr.is_pkg = t->is_pkg;
        tr.pkg_lo = t->pkg_lo;
        tr.pkg_hi = t->pkg_hi;
        tr.tex_type = (uint32_t)t->tex_type;
        tr.pixel_fmt = (uint32_t)t->pixel_fmt;
        tr.width = (uint32_t)t->width;
        tr.height = (uint32_t)t->height;
        tr.depth = (uint32_t)t->depth;
        tr.mip_count = (uint32_t)t->mip_count;
        tr.array_len = (uint32_t)t->array_len;
        tr.slice_count = (uint32_t)t->slice_count;
        tr.sample_count = (uint32_t)t->sample_count;
        tr.usage = (uint32_t)t->usage;
        tr.bpp = (uint32_t)t->bpp;
        tr.raw_size = (uint64_t)t->raw_size;
        tr.lz4_size = (uint64_t)t->lz4_size;
        memcpy(p, &tr, sizeof tr); p += sizeof tr;
        if (t->lz4_size && t->lz4_data) { memcpy(p, t->lz4_data, t->lz4_size); p += t->lz4_size; }
    }
    if (out_buf) *out_buf = buf;
    if (out_len) *out_len = (size_t)(p - buf);
    return 1;
}

dm_ss_gpu_t *dm_nvn_ss_deserialize(const uint8_t *buf, size_t len) {
    if (!buf || len < sizeof(ss_gpu_ser_hdr_t)) return NULL;
    ss_gpu_ser_hdr_t hdr;
    memcpy(&hdr, buf, sizeof hdr);
    if (hdr.magic != GPU_SER_MAGIC || hdr.version != GPU_SER_VER) return NULL;

    const uint8_t *p = (const uint8_t *)buf + sizeof(ss_gpu_ser_hdr_t);
    const uint8_t *end = (const uint8_t *)buf + len;
    if ((size_t)(end - p) < hdr.hle_len + hdr.reg_len) return NULL;

    dm_ss_gpu_t *g = calloc(1, sizeof *g);
    if (!g) return NULL;
    g->total_raw = hdr.total_raw;
    g->total_comp = hdr.total_comp;

    if (hdr.hle_len) {
        g->hle_blob = malloc((size_t)hdr.hle_len);
        if (!g->hle_blob) { dm_nvn_ss_free(g); return NULL; }
        memcpy(g->hle_blob, p, (size_t)hdr.hle_len);
        g->hle_len = (size_t)hdr.hle_len;
        p += hdr.hle_len;
    }
    if (hdr.reg_len) {
        g->reg_blob = malloc((size_t)hdr.reg_len);
        if (!g->reg_blob) { dm_nvn_ss_free(g); return NULL; }
        memcpy(g->reg_blob, p, (size_t)hdr.reg_len);
        g->reg_len = (size_t)hdr.reg_len;
        p += hdr.reg_len;
    }
    if (hdr.n_tex > 0) {
        g->texs = calloc(hdr.n_tex, sizeof(ss_gpu_tex_t));
        if (!g->texs) { dm_nvn_ss_free(g); return NULL; }
        for (uint32_t i = 0; i < hdr.n_tex; i++) {
            if ((size_t)(end - p) < sizeof(ss_gpu_ser_tex_t)) { dm_nvn_ss_free(g); return NULL; }
            ss_gpu_ser_tex_t tr;
            memcpy(&tr, p, sizeof tr); p += sizeof tr;
            if ((size_t)(end - p) < tr.lz4_size) { dm_nvn_ss_free(g); return NULL; }
            ss_gpu_tex_t *t = &g->texs[g->n_tex++];
            t->serial = tr.serial;
            t->stor_key_len = tr.stor_key_len <= sizeof(t->stor_key) ? tr.stor_key_len : 0;
            if (t->stor_key_len) memcpy(t->stor_key, tr.stor_key, t->stor_key_len);
            t->is_pkg = tr.is_pkg;
            t->pkg_lo = tr.pkg_lo;
            t->pkg_hi = tr.pkg_hi;
            t->tex_type = tr.tex_type;
            t->pixel_fmt = tr.pixel_fmt;
            t->width = tr.width;
            t->height = tr.height;
            t->depth = tr.depth;
            t->mip_count = tr.mip_count;
            t->array_len = tr.array_len;
            t->slice_count = tr.slice_count;
            t->sample_count = tr.sample_count;
            t->usage = tr.usage;
            t->bpp = tr.bpp;
            t->raw_size = (size_t)tr.raw_size;
            t->lz4_size = (size_t)tr.lz4_size;
            if (tr.lz4_size) {
                t->lz4_data = malloc((size_t)tr.lz4_size);
                if (!t->lz4_data) { dm_nvn_ss_free(g); return NULL; }
                memcpy(t->lz4_data, p, (size_t)tr.lz4_size);
                p += tr.lz4_size;
            }
        }
    }
    return g;
}

/* Synchronously capture the most recently presented frame as a crisp JPEG thumbnail (~640px wide). */
int dm_nvn_ss_capture_thumb(const char *path_jpg) {
    if (!path_jpg || !*path_jpg) return 0;
    @autoreleasepool {
        id<MTLDevice> dev = nil;
        id<MTLCommandQueue> q = nil;
        mtl_ss_device_and_queue(&dev, &q);
        if (!dev || !q) return 0;

        pthread_mutex_lock(&g_pres_mu);
        id<MTLTexture> src = g_last_pres_tex;
        int has_crop = g_last_pres_has_crop;
        int crop[4]; memcpy(crop, g_last_pres_crop, sizeof crop);
        pthread_mutex_unlock(&g_pres_mu);
        if (!src || src.width == 0 || src.height == 0) return 0;

        size_t bpp = pf_bpp(src.pixelFormat);
        if (bpp != 4) return 0;

        NSUInteger cx = 0, cy = 0, cw = src.width, ch = src.height;
        if (has_crop && crop[2] > 0 && crop[3] > 0 &&
            (NSUInteger)(crop[0] + crop[2]) <= src.width &&
            (NSUInteger)(crop[1] + crop[3]) <= src.height) {
            cx = (NSUInteger)crop[0]; cy = (NSUInteger)crop[1];
            cw = (NSUInteger)crop[2]; ch = (NSUInteger)crop[3];
        }

        size_t bpr = ((cw * 4) + 255) & ~(size_t)255;
        id<MTLBuffer> buf = [dev newBufferWithLength:bpr * ch options:MTLResourceStorageModeShared];
        if (!buf) return 0;

        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:src
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(cx, cy, 0)
                   sourceSize:MTLSizeMake(cw, ch, 1)
                     toBuffer:buf
            destinationOffset:0
       destinationBytesPerRow:bpr
     destinationBytesPerImage:bpr * ch];
        [blit endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.status != MTLCommandBufferStatusCompleted) return 0;

        BOOL is_bgra = (src.pixelFormat == MTLPixelFormatBGRA8Unorm || src.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB);
        CGBitmapInfo bmi = is_bgra
            ? (kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst)
            : (kCGBitmapByteOrder32Big | kCGImageAlphaNoneSkipLast);

        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGDataProviderRef prov = CGDataProviderCreateWithData(NULL, buf.contents, bpr * ch, NULL);
        CGImageRef full = CGImageCreate(cw, ch, 8, 32, bpr, cs, bmi, prov, NULL, true, kCGRenderingIntentDefault);
        CGDataProviderRelease(prov);
        if (!full) { CGColorSpaceRelease(cs); return 0; }

        size_t tw = cw > 640 ? 640 : cw;
        size_t th = (size_t)((double)ch * ((double)tw / (double)cw) + 0.5);
        if (th < 1) th = 1;
        CGContextRef ctx = CGBitmapContextCreate(NULL, tw, th, 8, tw * 4, cs, kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(cs);
        if (!ctx) { CGImageRelease(full); return 0; }
        CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
        CGContextDrawImage(ctx, CGRectMake(0, 0, tw, th), full);
        CGImageRef thumb = CGBitmapContextCreateImage(ctx);
        CGContextRelease(ctx);
        CGImageRelease(full);
        if (!thumb) return 0;

        NSURL *url = [NSURL fileURLWithPath:@(path_jpg)];
        CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)url, (__bridge CFStringRef)UTTypeJPEG.identifier, 1, NULL);
        int ok = 0;
        if (dest) {
            NSDictionary *opts = @{ (__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @0.86 };
            CGImageDestinationAddImage(dest, thumb, (__bridge CFDictionaryRef)opts);
            ok = CGImageDestinationFinalize(dest) ? 1 : 0;
            CFRelease(dest);
        }
        CGImageRelease(thumb);
        return ok;
    }
}
