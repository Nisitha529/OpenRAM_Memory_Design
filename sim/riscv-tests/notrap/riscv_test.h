// Start-up code for the official RISC-V tests on a core without traps.
//
// The official version (env/p/riscv_test.h) sets up the trap registers and ends every
// test with ecall, so it needs traps (docs/ROADMAP.md, milestone 1). The user-level
// suites rv32ui, rv32um and rv32ua need only this: clear the registers, run the test,
// and store the result in tohost, where the testbench watches for it.
// tohost = 1 means pass, (n << 1) | 1 means check n failed, as in sw/common.h.
#ifndef NOTRAP_RISCV_TEST_H
#define NOTRAP_RISCV_TEST_H

#define RVTEST_RV32U
#define RVTEST_RV64U

#define TESTNUM gp

#define RVTEST_CODE_BEGIN                                               \
        .section .text.init;                                            \
        .globl _start;                                                  \
_start:                                                                 \
        .irp r, 1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,     \
                21,22,23,24,25,26,27,28,29,30,31;                       \
        li x\r, 0;                                                      \
        .endr;

#define RVTEST_PASS                                                     \
        li TESTNUM, 1;                                                  \
        j write_tohost;

#define RVTEST_FAIL                                                     \
        sll TESTNUM, TESTNUM, 1;                                        \
        or TESTNUM, TESTNUM, 1;                                         \
        j write_tohost;

#define RVTEST_CODE_END                                                 \
write_tohost:                                                           \
        fence;                                                          \
        la t5, tohost;                                                  \
        sw TESTNUM, 0(t5);                                              \
1:      j 1b;

#define RVTEST_DATA_BEGIN  .align 4; .global begin_signature; begin_signature:
#define RVTEST_DATA_END    .align 4; .global end_signature; end_signature:

#endif
