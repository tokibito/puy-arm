// Entry, exception vectors and what C cannot say, for tests/kernel/main.c
    .section .text.start, "ax"
    .global _start
_start:
    adr x9, stack_top
    msr spsel, #1
    mov sp, x9
    adr x9, vectors
    msr vbar_el1, x9
    isb
    bl main
off:
    ldr x0, =0x84000008
    hvc #0
    b .

    // Saves x0-x30, SP_EL0, ELR and SPSR, and calls handle(frame, vector)
    .macro vector number
    .balign 128
    sub sp, sp, #288
    stp x0, x1, [sp]
    mov x1, #\number
    b common
    .endm
    .balign 2048
vectors:
    .irp n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15
    vector \n
    .endr
common:
    stp x2, x3, [sp, #16]
    stp x4, x5, [sp, #32]
    stp x6, x7, [sp, #48]
    stp x8, x9, [sp, #64]
    stp x10, x11, [sp, #80]
    stp x12, x13, [sp, #96]
    stp x14, x15, [sp, #112]
    stp x16, x17, [sp, #128]
    stp x18, x19, [sp, #144]
    stp x20, x21, [sp, #160]
    stp x22, x23, [sp, #176]
    stp x24, x25, [sp, #192]
    stp x26, x27, [sp, #208]
    stp x28, x29, [sp, #224]
    mrs x2, sp_el0
    stp x30, x2, [sp, #240]
    mrs x2, elr_el1
    mrs x3, spsr_el1
    stp x2, x3, [sp, #256]
    mov x0, sp
    bl handle
    ldp x2, x3, [sp, #256]
    msr elr_el1, x2
    msr spsr_el1, x3
    ldp x30, x2, [sp, #240]
    msr sp_el0, x2
    ldp x28, x29, [sp, #224]
    ldp x26, x27, [sp, #208]
    ldp x24, x25, [sp, #192]
    ldp x22, x23, [sp, #176]
    ldp x20, x21, [sp, #160]
    ldp x18, x19, [sp, #144]
    ldp x16, x17, [sp, #128]
    ldp x14, x15, [sp, #112]
    ldp x12, x13, [sp, #96]
    ldp x10, x11, [sp, #80]
    ldp x8, x9, [sp, #64]
    ldp x6, x7, [sp, #48]
    ldp x4, x5, [sp, #32]
    ldp x2, x3, [sp, #16]
    ldp x0, x1, [sp]
    add sp, sp, #288
    eret

    // enter_user(pc, sp): returns when the user program calls svc #99
    .global enter_user, leave_user
enter_user:
    stp x29, x30, [sp, #-96]!
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    stp x23, x24, [sp, #48]
    stp x25, x26, [sp, #64]
    stp x27, x28, [sp, #80]
    adr x9, kernel_sp
    mov x10, sp
    str x10, [x9]
    msr elr_el1, x0
    msr sp_el0, x1
    mov x9, #0x80000000        // N set, no masks, EL0t
    msr spsr_el1, x9
    eret
leave_user:
    adr x9, kernel_sp
    ldr x10, [x9]
    mov sp, x10
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x23, x24, [sp, #48]
    ldp x25, x26, [sp, #64]
    ldp x27, x28, [sp, #80]
    ldp x29, x30, [sp], #96
    ret

    // On SP_EL0, to see the first vectors
    .global on_user_stack
on_user_stack:
    adr x9, other_stack_top
    msr spsel, #0
    mov x10, sp
    mov sp, x9
    brk #7
    mov sp, x10
    msr spsel, #1
    ret

    .balign 8
kernel_sp: .quad 0

    // The program of EL0; the kernel copies it to a page of its own
    .balign 4096
    .global user_start, user_end
user_start:
    mrs x0, nzcv               // from SPSR
    svc #1
    mrs x0, tpidr_el0
    svc #1
    ldr x1, =0x600000          // read-only: the handler makes it writable
    ldr x0, [x1]
    svc #1
    mov x2, #77
    str x2, [x1]
    ldr x0, [x1]
    svc #1
    mov x3, #1
    mov x4, #2
    ldr x1, =0x601ff8          // the second half is in a page that is not mapped yet
    stp x3, x4, [x1]
    ldp x5, x6, [x1]
    add x0, x5, x6
    svc #1
    str x3, [x1, #4]!          // crosses the boundary, with write-back
    ldr x0, [x1]
    svc #1
    and x0, x1, #0xffff
    svc #1
    ldr x1, =0x700000          // only for EL1
    ldr x0, [x1]
    strb w3, [x1]
    mrs x0, sctlr_el1          // undefined at EL0
    msr daifset, #2            // a trap
    mrs x0, daif
    .word 0                    // UDF
    brk #12
    fmov d0, #1.0              // floating point is off: the handler turns it on
    fmov x0, d0
    svc #1
    ldr x1, =0x603000          // no execution
    blr x1
    ldr x1, =0x500002          // misaligned
    blr x1
    eret
    svc #99
    .ltorg
user_end:

    .bss
    .balign 16
    .space 16384
stack_top:
    .space 4096
other_stack_top:
