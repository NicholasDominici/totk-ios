/* D2R Mobile entry.S thread entry, MIT. */
.text
    .globl _dm_thread_enter
    .p2align 2
_dm_thread_enter:
    mov x4, sp
    stp x4, x29, [x3]
    mov sp, x2
    mov x29, #0
    mov x16, x0
    mov x0, x1
    adr x30, 1f
    br x16
1:  bl _dm_thread_returned
    brk #0

// Restore the owning pthread stack before signaling completion / pthread_exit.
.globl _runtime_thread_leave
.p2align 2
_runtime_thread_leave:
    ldp x4, x29, [x0]
    mov sp, x4
    mov x0, x1
    br x2

// Save-state ARM64 context primitives (savestate.h):
// dm_ctx_capture(ctx): saves full ARM64 user-space register state and returns 0.
// When later resumed via dm_ctx_restore(ctx), execution returns here with x0 = 1.
    .globl _dm_ctx_capture
    .p2align 2
_dm_ctx_capture:
    mov x9, #1
    stp x9, x1, [x0, #0x000]
    stp x2, x3, [x0, #0x010]
    stp x4, x5, [x0, #0x020]
    stp x6, x7, [x0, #0x030]
    stp x8, x9, [x0, #0x040]
    stp x10, x11, [x0, #0x050]
    stp x12, x13, [x0, #0x060]
    stp x14, x15, [x0, #0x070]
    stp x16, x17, [x0, #0x080]
    stp x18, x19, [x0, #0x090]
    stp x20, x21, [x0, #0x0A0]
    stp x22, x23, [x0, #0x0B0]
    stp x24, x25, [x0, #0x0C0]
    stp x26, x27, [x0, #0x0D0]
    stp x28, x29, [x0, #0x0E0]
    str x30, [x0, #0x0F0]
    mov x9, sp
    str x9, [x0, #0x0F8]           // sp
    str x30, [x0, #0x100]          // pc = return address of dm_ctx_capture
    mrs x9, nzcv
    str w9, [x0, #0x108]           // cpsr (nzcv)
    mrs x9, fpcr
    str w9, [x0, #0x10C]           // fpcr
    mrs x9, fpsr
    str w9, [x0, #0x110]           // fpsr
    stp q0, q1, [x0, #0x130]
    stp q2, q3, [x0, #0x150]
    stp q4, q5, [x0, #0x170]
    stp q6, q7, [x0, #0x190]
    stp q8, q9, [x0, #0x1B0]
    stp q10, q11, [x0, #0x1D0]
    stp q12, q13, [x0, #0x1F0]
    stp q14, q15, [x0, #0x210]
    stp q16, q17, [x0, #0x230]
    stp q18, q19, [x0, #0x250]
    stp q20, q21, [x0, #0x270]
    stp q22, q23, [x0, #0x290]
    stp q24, q25, [x0, #0x2B0]
    stp q26, q27, [x0, #0x2D0]
    stp q28, q29, [x0, #0x2F0]
    stp q30, q31, [x0, #0x310]
    mov x0, #0
    ret

// dm_ctx_restore(ctx): restores full ARM64 user-space register state (leaving Apple platform x18 untouched)
// and branches directly to ctx->pc. Uses x16 as the base pointer and x17 as target pc.
    .globl _dm_ctx_restore
    .p2align 2
_dm_ctx_restore:
    mov x16, x0
    ldp q0, q1, [x16, #0x130]
    ldp q2, q3, [x16, #0x150]
    ldp q4, q5, [x16, #0x170]
    ldp q6, q7, [x16, #0x190]
    ldp q8, q9, [x16, #0x1B0]
    ldp q10, q11, [x16, #0x1D0]
    ldp q12, q13, [x16, #0x1F0]
    ldp q14, q15, [x16, #0x210]
    ldp q16, q17, [x16, #0x230]
    ldp q18, q19, [x16, #0x250]
    ldp q20, q21, [x16, #0x270]
    ldp q22, q23, [x16, #0x290]
    ldp q24, q25, [x16, #0x2B0]
    ldp q26, q27, [x16, #0x2D0]
    ldp q28, q29, [x16, #0x2F0]
    ldp q30, q31, [x16, #0x310]
    ldr w9, [x16, #0x10C]
    msr fpcr, x9
    ldr w9, [x16, #0x110]
    msr fpsr, x9
    ldr w9, [x16, #0x108]
    msr nzcv, x9
    ldr x9, [x16, #0x0F8]
    mov sp, x9
    ldp x0, x1, [x16, #0x000]
    ldp x2, x3, [x16, #0x010]
    ldp x4, x5, [x16, #0x020]
    ldp x6, x7, [x16, #0x030]
    ldp x8, x9, [x16, #0x040]
    ldp x10, x11, [x16, #0x050]
    ldp x12, x13, [x16, #0x060]
    ldp x14, x15, [x16, #0x070]
    // Skip x18 (Apple platform register; guest x18 lives in runtime_keys[0])
    ldr x19, [x16, #0x098]
    ldp x20, x21, [x16, #0x0A0]
    ldp x22, x23, [x16, #0x0B0]
    ldp x24, x25, [x16, #0x0C0]
    ldp x26, x27, [x16, #0x0D0]
    ldp x28, x29, [x16, #0x0E0]
    ldr x30, [x16, #0x0F0]
    ldr x17, [x16, #0x100]         // target pc
    br x17

// dm_stack_call(stack_top, fn, arg): switch sp to a host scratch stack and call fn(arg) (never returns).
    .globl _dm_stack_call
    .p2align 2
_dm_stack_call:
    and x0, x0, #~15
    mov sp, x0
    mov x29, #0
    mov x16, x1
    mov x0, x2
    br x16
