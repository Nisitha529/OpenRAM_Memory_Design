// Start-up code for the official tests with a timer interrupt every few hundred cycles
// (milestone 2: rv32ui, rv32um and rv32ua must still pass while a timer interrupts).
// riscv-tests' own timer version ("pt") is out of date, so this is env/p/riscv_test.h
// with two changes (its licence: ../LICENSE):
//   - reset: mscratch points to a small save area, the CLINT's first interrupt comes 50
//     cycles after the test starts, and the test runs with mie.MTIE and mstatus.MIE on
//   - trap entry: a timer interrupt is handled before anything else and changes nothing
//     the test can see. It saves the two registers it needs, sets the next interrupt
//     150 to 405 cycles later, counts it, and returns with mret. Every other trap goes on
//     to env/p's code as before.
// Used by: make ENV=timer (Makefile), sim/run.sh official and spike.
#include "../env/p/riscv_test.h"

#define TIMER_SAVE      0x8003fe00  /* t1, t2, random number, count: free memory below tohost */
#define TIMER_MTIMECMP  0x02004000
#define TIMER_MTIME     0x0200bff8

#undef RVTEST_CODE_BEGIN
#define RVTEST_CODE_BEGIN                                               \
        .section .text.init;                                            \
        .align  6;                                                      \
        .weak stvec_handler;                                            \
        .weak mtvec_handler;                                            \
        .globl _start;                                                  \
_start:                                                                 \
        /* reset vector */                                              \
        j reset_vector;                                                 \
        .align 2;                                                       \
trap_vector:                                                            \
        /* a timer interrupt is handled first, without a trace */       \
        csrrw t0, mscratch, t0;                                         \
        sw t1, 0(t0);                                                   \
        csrr t1, mcause;                                                \
        bltz t1, timer_interrupt;                                       \
        lw t1, 0(t0);                                                   \
        csrrw t0, mscratch, t0;                                         \
        /* test whether the test came from pass/fail */                 \
        csrr t5, mcause;                                                \
        li t6, CAUSE_USER_ECALL;                                        \
        beq t5, t6, write_tohost;                                       \
        li t6, CAUSE_SUPERVISOR_ECALL;                                  \
        beq t5, t6, write_tohost;                                       \
        li t6, CAUSE_MACHINE_ECALL;                                     \
        beq t5, t6, write_tohost;                                       \
        /* if an mtvec_handler is defined, jump to it */                \
        la t5, mtvec_handler;                                           \
        beqz t5, 1f;                                                    \
        jr t5;                                                          \
        /* was it an interrupt or an exception? */                      \
  1:    csrr t5, mcause;                                                \
        bgez t5, handle_exception;                                      \
        INTERRUPT_HANDLER;                                              \
handle_exception:                                                       \
        /* we don't know how to handle whatever the exception was */    \
  other_exception:                                                      \
        /* some unhandlable exception occurred */                       \
  1:    ori TESTNUM, TESTNUM, 1337;                                     \
  write_tohost:                                                         \
        sw TESTNUM, tohost, t5;                                         \
        sw zero, tohost + 4, t5;                                        \
        j write_tohost;                                                 \
timer_interrupt:                                                        \
        /* the next one 150 to 405 cycles from now (xorshift) */        \
        sw t2, 4(t0);                                                   \
        lw t1, 8(t0);                                                   \
        slli t2, t1, 13;                                                \
        xor t1, t1, t2;                                                 \
        srli t2, t1, 17;                                                \
        xor t1, t1, t2;                                                 \
        slli t2, t1, 5;                                                 \
        xor t1, t1, t2;                                                 \
        sw t1, 8(t0);                                                   \
        andi t1, t1, 255;                                               \
        addi t1, t1, 150;                                               \
        li t2, TIMER_MTIME;                                             \
        lw t2, 0(t2);                                                   \
        add t1, t1, t2;                                                 \
        li t2, TIMER_MTIMECMP;                                          \
        sw t1, 0(t2);                                                   \
        lw t1, 12(t0);                                                  \
        addi t1, t1, 1;                                                 \
        sw t1, 12(t0);                                                  \
        lw t2, 4(t0);                                                   \
        lw t1, 0(t0);                                                   \
        csrrw t0, mscratch, t0;                                         \
        mret;                                                           \
reset_vector:                                                           \
        INIT_XREG;                                                      \
        RISCV_MULTICORE_DISABLE;                                        \
        INIT_RNMI;                                                      \
        INIT_SATP;                                                      \
        INIT_PMP;                                                       \
        DELEGATE_NO_TRAPS;                                              \
        li TESTNUM, 0;                                                  \
        la t0, trap_vector;                                             \
        csrw mtvec, t0;                                                 \
        CHECK_XLEN;                                                     \
        /* if an stvec_handler is defined, delegate exceptions to it */ \
        la t0, stvec_handler;                                           \
        beqz t0, 1f;                                                    \
        csrw stvec, t0;                                                 \
        li t0, (1 << CAUSE_LOAD_PAGE_FAULT) |                           \
               (1 << CAUSE_STORE_PAGE_FAULT) |                          \
               (1 << CAUSE_FETCH_PAGE_FAULT) |                          \
               (1 << CAUSE_MISALIGNED_FETCH) |                          \
               (1 << CAUSE_USER_ECALL) |                                \
               (1 << CAUSE_BREAKPOINT);                                 \
        csrw medeleg, t0;                                               \
1:      csrwi mstatus, 0;                                               \
        init;                                                           \
        EXTRA_INIT;                                                     \
        EXTRA_INIT_TIMER;                                               \
        /* timer: mscratch points to the save area, the first */        \
        /* interrupt comes 50 cycles from now, MIE = 1 in the test */   \
        li t0, TIMER_SAVE;                                              \
        csrw mscratch, t0;                                              \
        li t1, 0x2545f491;                                              \
        sw t1, 8(t0);                                                   \
        sw zero, 12(t0);                                                \
        li t1, TIMER_MTIME;                                             \
        lw t1, 0(t1);                                                   \
        addi t1, t1, 50;                                                \
        li t2, TIMER_MTIMECMP;                                          \
        sw t1, 0(t2);                                                   \
        sw zero, 4(t2);                                                 \
        li t1, MIP_MTIP;                                                \
        csrw mie, t1;                                                   \
        li t1, MSTATUS_MPIE;                                            \
        csrs mstatus, t1;                                               \
        la t0, 1f;                                                      \
        csrw mepc, t0;                                                  \
        csrr a0, mhartid;                                               \
        mret;                                                           \
1:
