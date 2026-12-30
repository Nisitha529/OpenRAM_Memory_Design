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

use core::cell::UnsafeCell;
use core::ptr::{read_volatile, write_volatile};
use core::sync::atomic::{AtomicU32, AtomicUsize, Ordering};

#[macro_use]
mod rt; // start-up code, console, devices
use rt::*;

const RAM_TEST_START: usize = 0x8004_0000;
#[cfg(not(feature = "quick"))]
const RAM_TEST_END: usize = 0x8400_0000;
#[cfg(feature = "quick")]
const RAM_TEST_END: usize = RAM_TEST_START + (1 << 20);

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
