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

extern void own_ss_enum_live_textures(void (*cb)(id<MTLTexture> tex, void *ctx), void *ctx);
extern void mtl_ss_device_and_queue(id<MTLDevice> *dev_out, id<MTLCommandQueue> *q_out);
extern void mtl_ss_invalidate_after_restore(void);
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
    NSUInteger width, height, depth, mip_count, slice_count;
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
    NSMutableArray<id<MTLTexture>> *list;
} enum_ctx_t;

static void collect_gpu_tex_cb(id<MTLTexture> tex, void *ctx_) {
    enum_ctx_t *c = (enum_ctx_t *)ctx_;
    if (!tex || tex.parentTexture || tex.buffer) return;
    if (tex.sampleCount > 1) return;
    MTLTextureUsage u = tex.usage;
    if (!(u & (MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite))) return;
    if (pf_bpp(tex.pixelFormat) == 0) return;
    if (tex.width == 0 || tex.height == 0) return;
    size_t bytes = tex_total_bytes(tex, pf_bpp(tex.pixelFormat), tex_slice_count(tex));
    if (bytes == 0 || bytes > (64u << 20)) return;
    [c->list addObject:tex];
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

        enum_ctx_t ectx = { .list = [NSMutableArray array] };
        own_ss_enum_live_textures(collect_gpu_tex_cb, &ectx);
        NSUInteger count = ectx.list.count;
        if (count == 0) return NULL;

        dm_ss_gpu_t *g = calloc(1, sizeof *g);
        if (!g) return NULL;
        g->texs = calloc(count, sizeof(ss_gpu_tex_t));
        if (!g->texs) { free(g); return NULL; }

        size_t max_bytes = 0;
        for (id<MTLTexture> t in ectx.list) {
            size_t b = tex_total_bytes(t, pf_bpp(t.pixelFormat), tex_slice_count(t));
            if (b > max_bytes) max_bytes = b;
        }
        if (!max_bytes) { free(g->texs); free(g); return NULL; }

        id<MTLBuffer> stage = [dev newBufferWithLength:max_bytes options:MTLResourceStorageModeShared];
        if (!stage) { free(g->texs); free(g); return NULL; }

        for (id<MTLTexture> t in ectx.list) {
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
            rec->width = t.width;
            rec->height = t.height;
            rec->depth = t.depth;
            rec->mip_count = t.mipmapLevelCount;
            rec->slice_count = slices;
            rec->bpp = bpp;
            rec->raw_size = raw_sz;
            rec->lz4_size = csz;
            rec->lz4_data = comp;
            g->total_raw += raw_sz;
            g->total_comp += csz;
        }

        if (tex_count_out) *tex_count_out = (uint32_t)g->n_tex;
        if (raw_bytes_out) *raw_bytes_out = g->total_raw;
        if (comp_bytes_out) *comp_bytes_out = g->total_comp;
        return g;
    }
}

int dm_nvn_ss_restore(const dm_ss_gpu_t *g) {
    if (!g) { mtl_ss_invalidate_after_restore(); return 1; }
    @autoreleasepool {
        id<MTLDevice> dev = nil;
        id<MTLCommandQueue> q = nil;
        mtl_ss_device_and_queue(&dev, &q);
        if (!dev || !q) return 0;

        size_t max_bytes = 0;
        for (int i = 0; i < g->n_tex; i++) if (g->texs[i].raw_size > max_bytes) max_bytes = g->texs[i].raw_size;
        if (max_bytes > 0) {
            id<MTLBuffer> stage = [dev newBufferWithLength:max_bytes options:MTLResourceStorageModeShared];
            if (!stage) return 0;

            for (int i = 0; i < g->n_tex; i++) {
                const ss_gpu_tex_t *rec = &g->texs[i];
                if (!rec->tex || !rec->lz4_data) continue;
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
                                   toTexture:rec->tex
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
    free(g);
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
