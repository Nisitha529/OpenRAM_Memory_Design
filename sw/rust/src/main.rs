//! Milestone 3 (docs/ROADMAP.md): a bare-metal Rust program on the RV32IMA SoC.
//!
//! 1. It prints over the UART (16550 at 0x1000_0000).
//! 2. It receives a typed line by interrupt: the UART asks the PLIC (source 1), the PLIC
//!    interrupts the core in machine mode (context 0, mcause 0x8000_000b), and the handler
//!    claims, takes every character into a ring buffer, and completes.
//! 3. It tests the RAM from 0x8004_0000 to its end at 0x8400_0000 (with the "quick" feature,
//!    1 MB). Every word gets a value made from its own address, all are read back, then the
//!    same with every bit inverted: each bit holds a 0 and a 1, and no two addresses can
//!    share a word unnoticed. Below 0x8004_0000 are this program, its stack and the word the
//!    testbench watches (tohost).
//!
//! At the end it stores the result to tohost: 1 = pass, 3 = no typed line, 5 = RAM errors.
#![no_std]
#![no_main]

use core::arch::{asm, global_asm};
use core::cell::UnsafeCell;
use core::fmt::{self, Write};
use core::panic::PanicInfo;
use core::ptr::{read_volatile, write_volatile};
use core::sync::atomic::{AtomicU32, AtomicUsize, Ordering};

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
const UART: usize = 0x1000_0000; // 16550, registers 4 bytes apart
const RBR: usize = 0; //            receive buffer (read)
const THR: usize = 0; //            transmit holding register (write)
const IER: usize = 1; //            interrupt enable; DLM while LCR.DLAB = 1
const FCR: usize = 2; //            FIFO control (write)
const LCR: usize = 3; //            line control
const MCR: usize = 4; //            modem control
const LSR: usize = 5; //            line status
const LSR_DATA_READY: u32 = 0x01;
const LSR_THR_EMPTY: u32 = 0x20;

const PLIC: usize = 0x0c00_0000;
const PLIC_PRIORITY: usize = PLIC; //             + 4 x source
const PLIC_ENABLE0: usize = PLIC + 0x2000; //     context 0: hart 0, machine mode
const PLIC_THRESHOLD0: usize = PLIC + 0x20_0000;
const PLIC_CLAIM0: usize = PLIC + 0x20_0004;
const UART_SOURCE: u32 = 1;

const CLINT_MTIME: usize = 0x0200_bff8; // counts clock cycles
const TOHOST: usize = 0x8003_ff00;

const RAM_TEST_START: usize = 0x8004_0000;
#[cfg(not(feature = "quick"))]
const RAM_TEST_END: usize = 0x8400_0000;
#[cfg(feature = "quick")]
const RAM_TEST_END: usize = RAM_TEST_START + (1 << 20);

fn write_reg(addr: usize, value: u32) {
    unsafe { write_volatile(addr as *mut u32, value) }
}
fn read_reg(addr: usize) -> u32 {
    unsafe { read_volatile(addr as *const u32) }
}
fn uart_write(reg: usize, value: u32) {
    write_reg(UART + 4 * reg, value)
}
fn uart_read(reg: usize) -> u32 {
    read_reg(UART + 4 * reg)
}

// ---------------- console ----------------
struct Console;

fn putc(c: u8) {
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
        let _ = writeln!(Console, $($arg)*);
    }};
}

// ---------------- received characters ----------------
// Filled by the interrupt handler, emptied by rust_main: each index has one writer.
struct Ring {
    buf: UnsafeCell<[u8; 256]>,
    head: AtomicUsize, // next free place (the handler moves it)
    tail: AtomicUsize, // oldest character (rust_main moves it)
}
unsafe impl Sync for Ring {}

impl Ring {
    fn push(&self, c: u8) {
        let head = self.head.load(Ordering::Relaxed);
        let next = (head + 1) % 256;
        if next != self.tail.load(Ordering::Acquire) {
            // full: the character is lost
            unsafe { (*self.buf.get())[head] = c };
            self.head.store(next, Ordering::Release);
        }
    }
    fn pop(&self) -> Option<u8> {
        let tail = self.tail.load(Ordering::Relaxed);
        if tail == self.head.load(Ordering::Acquire) {
            return None;
        }
        let c = unsafe { (*self.buf.get())[tail] };
        self.tail.store((tail + 1) % 256, Ordering::Release);
        Some(c)
    }
}

static RX: Ring = Ring {
    buf: UnsafeCell::new([0; 256]),
    head: AtomicUsize::new(0),
    tail: AtomicUsize::new(0),
};
static INTERRUPTS: AtomicU32 = AtomicU32::new(0); // written by the handler only

// ---------------- traps ----------------
#[no_mangle]
extern "C" fn trap_handler(mcause: u32, mepc: u32, mtval: u32) {
    if mcause == 0x8000_000b {
        // machine external interrupt: ask the PLIC who it is
        let source = read_reg(PLIC_CLAIM0);
        if source == UART_SOURCE {
            while uart_read(LSR) & LSR_DATA_READY != 0 {
                RX.push(uart_read(RBR) as u8);
            }
        }
        write_reg(PLIC_CLAIM0, source); // complete
        INTERRUPTS.store(INTERRUPTS.load(Ordering::Relaxed) + 1, Ordering::Relaxed);
    } else {
        println!("unexpected trap: mcause {:#x}, mepc {:#010x}, mtval {:#010x}", mcause, mepc, mtval);
        finish(99);
    }
}

fn mhartid() -> u32 {
    let x: u32;
    unsafe { asm!("csrr {0}, mhartid", out(reg) x) };
    x
}
fn misa() -> u32 {
    let x: u32;
    unsafe { asm!("csrr {0}, misa", out(reg) x) };
    x
}
fn enable_external_interrupts() {
    unsafe { asm!("li {t}, 0x800", "csrs mie, {t}", "csrsi mstatus, 8", t = out(reg) _) };
}
fn disable_interrupts() {
    unsafe { asm!("csrci mstatus, 8") };
}

/// 0 = pass; anything else is a failure code for the testbench
fn finish(code: u32) -> ! {
    write_reg(TOHOST, (code << 1) | 1);
    loop {}
}

// ---------------- RAM test ----------------
fn pattern(addr: usize) -> u32 {
    (addr as u32).rotate_left(7) ^ 0x9e37_79b9 // different for every address
}

fn ram_test(start: usize, end: usize) -> bool {
    let mut errors = 0u32;
    for pass in 0..2u32 {
        let invert = if pass == 0 { 0 } else { u32::MAX };
        let mut a = start;
        while a < end {
            unsafe { write_volatile(a as *mut u32, pattern(a) ^ invert) };
            a += 4;
        }
        let mut a = start;
        while a < end {
            let got = unsafe { read_volatile(a as *const u32) };
            let want = pattern(a) ^ invert;
            if got != want {
                if errors < 5 {
                    println!("RAM error at {:#010x}: wrote {:#010x}, read {:#010x}", a, want, got);
                }
                errors += 1;
            }
            a += 4;
        }
        println!(
            "RAM test, pass {} of 2 ({}): {} KB written and read back, {} errors so far",
            pass + 1,
            if pass == 0 { "address pattern" } else { "inverted" },
            (end - start) >> 10,
            errors
        );
    }
    errors == 0
}

// ---------------- the program ----------------
#[no_mangle]
extern "C" fn rust_main() -> ! {
    // UART: divisor 1 (the fastest rate; the testbench follows it), 8N1, FIFOs on
    uart_write(LCR, 0x80);
    uart_write(RBR, 1); // DLL
    uart_write(IER, 0); // DLM
    uart_write(LCR, 0x03);
    uart_write(FCR, 0x07);
    uart_write(MCR, 0x08); // OUT2, as Linux sets it

    println!("Milestone 3: bare-metal Rust on the RV32IMA SoC");
    println!("hart {}, misa {:#010x}", mhartid(), misa());

    // 1. a typed line, by interrupt
    write_reg(PLIC_PRIORITY + 4 * UART_SOURCE as usize, 1);
    write_reg(PLIC_ENABLE0, 1 << UART_SOURCE);
    write_reg(PLIC_THRESHOLD0, 0);
    uart_write(IER, 0x01); // interrupt on received data
    enable_external_interrupts();
    println!("Type a line:");
    let mut line = [0u8; 80];
    let mut n = 0;
    let start = read_reg(CLINT_MTIME);
    loop {
        if let Some(c) = RX.pop() {
            if c == b'\n' || c == b'\r' {
                break;
            }
            if n < line.len() {
                line[n] = c;
                n += 1;
            }
        } else if read_reg(CLINT_MTIME).wrapping_sub(start) > 4_000_000 {
            println!("(nothing typed)");
            break;
        }
    }
    disable_interrupts();
    uart_write(IER, 0);
    let interrupts = INTERRUPTS.load(Ordering::Relaxed);
    println!(
        "You typed \"{}\": {} characters, received in {} interrupts",
        core::str::from_utf8(&line[..n]).unwrap_or("(not text)"),
        n,
        interrupts
    );
    let typed = n > 0 && interrupts > 0;

    // 2. the RAM
    println!("RAM test from {:#010x} to {:#010x}", RAM_TEST_START, RAM_TEST_END);
    let ram_ok = ram_test(RAM_TEST_START, RAM_TEST_END);

    println!(
        "Result: console works, typed line {}, RAM {}",
        if typed { "received" } else { "MISSING" },
        if ram_ok { "passed" } else { "FAILED" }
    );
    finish(if !typed { 1 } else if !ram_ok { 2 } else { 0 })
}

#[panic_handler]
fn panic(info: &PanicInfo) -> ! {
    println!("panic: {}", info);
    finish(98)
}
