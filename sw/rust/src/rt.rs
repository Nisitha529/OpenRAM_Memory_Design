//! What the bare-metal programs share: start-up code and trap entry, the devices, a console on
//! the UART, and the end of a run. Each program has its own `rust_main` and `trap_handler`.
#![allow(dead_code)] // no program uses everything

use core::arch::{asm, global_asm};
use core::fmt::{self, Write};
use core::panic::PanicInfo;
use core::ptr::{read_volatile, write_volatile};

// ---------------- start-up and trap entry ----------------
// The stack, an empty .bss, the trap vector, then rust_main. A trap saves the registers a
// Rust function may change (the others it keeps itself) and calls trap_handler.
global_asm!(
    r#"
    .section .text.init, "ax"
    .globl _start
_start:
    la   sp, _stack_top
    la   t0, _bss_start
    la   t1, _bss_end
1:  bgeu t0, t1, 2f
    sw   zero, 0(t0)
    addi t0, t0, 4
    j    1b
2:  la   t0, trap_entry
    csrw mtvec, t0
    call rust_main
3:  j    3b

    .balign 4
trap_entry:
    addi sp, sp, -64
    sw   ra, 0(sp)
    sw   t0, 4(sp)
    sw   t1, 8(sp)
    sw   t2, 12(sp)
    sw   a0, 16(sp)
    sw   a1, 20(sp)
    sw   a2, 24(sp)
    sw   a3, 28(sp)
    sw   a4, 32(sp)
    sw   a5, 36(sp)
    sw   a6, 40(sp)
    sw   a7, 44(sp)
    sw   t3, 48(sp)
    sw   t4, 52(sp)
    sw   t5, 56(sp)
    sw   t6, 60(sp)
    csrr a0, mcause
    csrr a1, mepc
    csrr a2, mtval
    call trap_handler
    lw   ra, 0(sp)
    lw   t0, 4(sp)
    lw   t1, 8(sp)
    lw   t2, 12(sp)
    lw   a0, 16(sp)
    lw   a1, 20(sp)
    lw   a2, 24(sp)
    lw   a3, 28(sp)
    lw   a4, 32(sp)
    lw   a5, 36(sp)
    lw   a6, 40(sp)
    lw   a7, 44(sp)
    lw   t3, 48(sp)
    lw   t4, 52(sp)
    lw   t5, 56(sp)
    lw   t6, 60(sp)
    addi sp, sp, 64
    mret
"#
);

// ---------------- devices (docs: rtl/soc/addr_map.v) ----------------
pub const UART: usize = 0x1000_0000; // 16550, registers 4 bytes apart
pub const RBR: usize = 0; //            receive buffer (read)
pub const THR: usize = 0; //            transmit holding register (write)
pub const IER: usize = 1; //            interrupt enable; DLM while LCR.DLAB = 1
pub const FCR: usize = 2; //            FIFO control (write)
pub const LCR: usize = 3; //            line control
pub const MCR: usize = 4; //            modem control
pub const LSR: usize = 5; //            line status
pub const LSR_DATA_READY: u32 = 0x01;
pub const LSR_THR_EMPTY: u32 = 0x20;

pub const PLIC: usize = 0x0c00_0000;
pub const PLIC_PRIORITY: usize = PLIC; //             + 4 x source
pub const PLIC_ENABLE0: usize = PLIC + 0x2000; //     context 0: hart 0, machine mode
pub const PLIC_THRESHOLD0: usize = PLIC + 0x20_0000;
pub const PLIC_CLAIM0: usize = PLIC + 0x20_0004;
pub const UART_SOURCE: u32 = 1;
pub const ACCEL_SOURCE: u32 = 2;

pub const CLINT_MTIME: usize = 0x0200_bff8; // counts clock cycles
pub const TOHOST: usize = 0x8003_ff00;

pub fn write_reg(addr: usize, value: u32) {
    unsafe { write_volatile(addr as *mut u32, value) }
}
pub fn read_reg(addr: usize) -> u32 {
    unsafe { read_volatile(addr as *const u32) }
}
pub fn uart_write(reg: usize, value: u32) {
    write_reg(UART + 4 * reg, value)
}
pub fn uart_read(reg: usize) -> u32 {
    read_reg(UART + 4 * reg)
}

// ---------------- console ----------------
pub struct Console;

pub fn putc(c: u8) {
    while uart_read(LSR) & LSR_THR_EMPTY == 0 {}
    uart_write(THR, c as u32);
}

impl Write for Console {
    fn write_str(&mut self, s: &str) -> fmt::Result {
        for b in s.bytes() {
            if b == b'\n' {
                putc(b'\r');
            }
            putc(b);
        }
        Ok(())
    }
}

macro_rules! println {
    ($($arg:tt)*) => {{
        use core::fmt::Write as _;
        let _ = writeln!($crate::rt::Console, $($arg)*);
    }};
}

// ---------------- the core ----------------
pub fn mhartid() -> u32 {
    let x: u32;
    unsafe { asm!("csrr {0}, mhartid", out(reg) x) };
    x
}
pub fn misa() -> u32 {
    let x: u32;
    unsafe { asm!("csrr {0}, misa", out(reg) x) };
    x
}
pub fn enable_external_interrupts() {
    unsafe { asm!("li {t}, 0x800", "csrs mie, {t}", "csrsi mstatus, 8", t = out(reg) _) };
}
pub fn disable_interrupts() {
    unsafe { asm!("csrci mstatus, 8") };
}

/// 0 = pass; anything else is a failure code for the testbench
pub fn finish(code: u32) -> ! {
    write_reg(TOHOST, (code << 1) | 1);
    loop {}
}

#[panic_handler]
fn panic(info: &PanicInfo) -> ! {
    println!("panic: {}", info);
    finish(98)
}
