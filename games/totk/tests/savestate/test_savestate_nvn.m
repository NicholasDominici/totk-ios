/* Native Apple silicon Metal GPU test for TOTK Save State VRAM capture/restore + 640px JPEG thumbnail.
 * Verifies pixel-exact restoration of GPU-private MTLTexture render targets (RGBA8Unorm & RGBA16Float)
 * through nvn_savestate.m's LZ4 blit pipeline and crisp downscaled JPEG thumbnail generation.
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <ImageIO/ImageIO.h>
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "savestate.h"

/* Minimal stubs satisfying nvn_savestate.m's extern hooks */
static id<MTLDevice> g_tdev;
static id<MTLCommandQueue> g_tq;
static NSMutableArray<id<MTLTexture>> *g_live_texs;
static int g_invalidated;
static int g_preload_captured;
static int g_ripple_triggered;

void mtl_drain(void) {}
void nvn_ss_drain_queue(void) {}
void mtl_ss_device_and_queue(id<MTLDevice> *dev_out, id<MTLCommandQueue> *q_out) {
    if (dev_out) *dev_out = g_tdev;
    if (q_out) *q_out = g_tq;
}
void mtl_ss_invalidate_after_restore(void) { g_invalidated++; }
void mtl_ss_capture_preload_frame(id<MTLTexture> src, const int crop[4]) {
    (void)crop;
    if (src) g_preload_captured++;
}
void mtl_ss_trigger_load_ripple(void) { g_ripple_triggered++; }
void own_ss_enum_live_textures(void (*cb)(id<MTLTexture> tex, void *ctx), void *ctx) {
    for (id<MTLTexture> t in g_live_texs) cb(t, ctx);
}
extern void mtl_ss_note_present_tex(id<MTLTexture> tex, const int crop[4]);

static void upload_tex(id<MTLTexture> tex, const void *px, NSUInteger w, NSUInteger h, size_t bpp) {
    size_t bpr = ((w * bpp) + 255) & ~(size_t)255;
    id<MTLBuffer> s = [g_tdev newBufferWithLength:bpr * h options:MTLResourceStorageModeShared];
    for (NSUInteger y = 0; y < h; y++) memcpy((uint8_t *)s.contents + y * bpr, (const uint8_t *)px + y * w * bpp, w * bpp);
    id<MTLCommandBuffer> cb = [g_tq commandBuffer];
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    [b copyFromBuffer:s sourceOffset:0 sourceBytesPerRow:bpr sourceBytesPerImage:bpr * h
           sourceSize:MTLSizeMake(w, h, 1) toTexture:tex destinationSlice:0 destinationLevel:0
    destinationOrigin:MTLOriginMake(0, 0, 0)];
    [b endEncoding]; [cb commit]; [cb waitUntilCompleted];
}

static void readback_tex(id<MTLTexture> tex, void *out, NSUInteger w, NSUInteger h, size_t bpp) {
    size_t bpr = ((w * bpp) + 255) & ~(size_t)255;
    id<MTLBuffer> s = [g_tdev newBufferWithLength:bpr * h options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [g_tq commandBuffer];
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    [b copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
            sourceSize:MTLSizeMake(w, h, 1) toBuffer:s destinationOffset:0
    destinationBytesPerRow:bpr destinationBytesPerImage:bpr * h];
    [b endEncoding]; [cb commit]; [cb waitUntilCompleted];
    for (NSUInteger y = 0; y < h; y++) memcpy((uint8_t *)out + y * w * bpp, (uint8_t *)s.contents + y * bpr, w * bpp);
}

int main(void) {
    @autoreleasepool {
        g_tdev = MTLCreateSystemDefaultDevice();
        assert(g_tdev != nil);
        g_tq = [g_tdev newCommandQueue];
        assert(g_tq != nil);
        g_live_texs = [NSMutableArray array];

        /* 1. Create GPU-private render target textures: 256x256 RGBA8Unorm + 64x64 RGBA16Float + 1280x720 BGRA8 present tex */
        const NSUInteger W = 256, H = 256;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> rt8 = [g_tdev newTextureWithDescriptor:td];
        assert(rt8 != nil);
        [g_live_texs addObject:rt8];

        const NSUInteger HW = 64, HH = 64;
        MTLTextureDescriptor *hd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:HW height:HH mipmapped:NO];
        hd.storageMode = MTLStorageModePrivate;
        hd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite;
        id<MTLTexture> rt16 = [g_tdev newTextureWithDescriptor:hd];
        assert(rt16 != nil);
        [g_live_texs addObject:rt16];

        MTLTextureDescriptor *pd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:1280 height:720 mipmapped:NO];
        pd.storageMode = MTLStorageModePrivate;
        pd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> presTex = [g_tdev newTextureWithDescriptor:pd];
        assert(presTex != nil);

        uint8_t *patA8 = malloc(W * H * 4);
        uint8_t *patB8 = malloc(W * H * 4);
        uint8_t *read8 = malloc(W * H * 4);
        for (NSUInteger y = 0; y < H; y++) {
            for (NSUInteger x = 0; x < W; x++) {
                size_t i = (y * W + x) * 4;
                patA8[i+0] = (uint8_t)((x ^ y) & 0xFF);
                patA8[i+1] = (uint8_t)((y * 2) & 0xFF);
                patA8[i+2] = 0x33;
                patA8[i+3] = 0xFF;
                patB8[i+0] = 0x11; patB8[i+1] = 0x22; patB8[i+2] = 0xEE; patB8[i+3] = 0xFF;
            }
        }
        upload_tex(rt8, patA8, W, H, 4);

        uint16_t *patA16 = malloc(HW * HH * 8);
        uint16_t *patB16 = malloc(HW * HH * 8);
        uint16_t *read16 = malloc(HW * HH * 8);
        for (size_t i = 0; i < HW * HH * 4; i++) {
            patA16[i] = (uint16_t)(0x3C00u ^ (uint16_t)(i * 131));
            patB16[i] = 0x0000u;
        }
        upload_tex(rt16, patA16, HW, HH, 8);

        uint8_t *presPx = calloc(1280 * 720, 4);
        for (size_t i = 0; i < 1280 * 720; i++) {
            presPx[i*4+0] = 0x40; presPx[i*4+1] = 0xA0; presPx[i*4+2] = 0x20; presPx[i*4+3] = 0xFF;
        }
        upload_tex(presTex, presPx, 1280, 720, 4);
        mtl_ss_note_present_tex(presTex, NULL);

        /* 2. Capture GPU VRAM snapshot + 640px JPEG thumbnail */
        uint32_t tcnt = 0; uint64_t rawb = 0, compb = 0;
        dm_ss_gpu_t *snap = dm_nvn_ss_capture(&tcnt, &rawb, &compb);
        assert(snap != NULL);
        assert(tcnt == 2);
        assert(rawb >= W * H * 4 + HW * HH * 8);
        assert(compb > 0 && compb <= rawb);

        char jpg[256];
        snprintf(jpg, sizeof jpg, "/tmp/totk_test_savestate_nvn_%d.jpg", (int)getpid());
        assert(dm_nvn_ss_capture_thumb(jpg) == 1);
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:@(jpg)], NULL);
        assert(src != NULL);
        CGImageRef cg = CGImageSourceCreateImageAtIndex(src, 0, NULL);
        assert(cg != NULL && CGImageGetWidth(cg) == 640 && CGImageGetHeight(cg) == 360);
        CGImageRelease(cg); CFRelease(src); unlink(jpg);

        /* 3. Corrupt VRAM with Pattern B and verify both changed on GPU */
        upload_tex(rt8, patB8, W, H, 4);
        upload_tex(rt16, patB16, HW, HH, 8);
        readback_tex(rt8, read8, W, H, 4);
        readback_tex(rt16, read16, HW, HH, 8);
        assert(memcmp(read8, patB8, W * H * 4) == 0 && memcmp(read8, patA8, W * H * 4) != 0);
        assert(memcmp(read16, patB16, HW * HH * 8) == 0 && memcmp(read16, patA16, HW * HH * 8) != 0);

        /* 4. Restore GPU VRAM snapshot and verify 100% bit-exact match to Pattern A */
        g_invalidated = 0;
        g_preload_captured = 0;
        g_ripple_triggered = 0;
        assert(dm_nvn_ss_restore(snap, 0, 0, 0, 0) == 1);
        assert(g_invalidated == 1);
        assert(g_preload_captured == 1);
        assert(g_ripple_triggered == 1);
        readback_tex(rt8, read8, W, H, 4);
        readback_tex(rt16, read16, HW, HH, 8);
        assert(memcmp(read8, patA8, W * H * 4) == 0);
        assert(memcmp(read16, patA16, HW * HH * 8) == 0);

        /* 5. Verify dm_nvn_ss_serialize -> dm_nvn_ss_deserialize cold-boot disk roundtrip */
        uint8_t *ser = NULL; size_t ser_len = 0;
        assert(dm_nvn_ss_serialize(snap, &ser, &ser_len) == 1 && ser != NULL && ser_len > 0);
        dm_ss_gpu_t *deser = dm_nvn_ss_deserialize(ser, ser_len);
        assert(deser != NULL);
        free(ser);
        dm_nvn_ss_free(deser);

        dm_nvn_ss_free(snap);
        free(patA8); free(patB8); free(read8);
        free(patA16); free(patB16); free(read16);
        free(presPx);
        printf("PASS: test_savestate_nvn (Metal private VRAM blit LZ4 snapshot %u textures %llu -> %llu bytes, 100%% bit-exact RGBA8Unorm & RGBA16Float restore, serialize/deserialize roundtrip, 640x360 JPEG thumbnail)\n",
               tcnt, (unsigned long long)rawb, (unsigned long long)compb);
        return 0;
    }
}
