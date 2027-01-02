//! The accelerator from bare-metal Rust (milestone 8), with the register code of the Linux
//! driver (`sw/linux/matmul/matmul_regs.rs`): the same code, tested in seconds instead of after
//! a Linux boot.
//!
//! 1. It finds the accelerator (ID and CONFIG registers).
//! 2. It multiplies random matrices of many sizes in four ways, and compares every element of C
//!    with a product computed in software:
//!      registers + polling, registers + interrupt, DMA + polling, DMA + interrupt
//!    The full program does every m, k and p from 1 to 16 (4096 sizes); with the "quick" feature
//!    the 16 cubes and 48 random sizes.
//! 3. Errors: bad sizes, DMA buffers outside RAM, a job stopped halfway. After each, a normal job
//!    must work.
//!
//! The interrupt goes through the PLIC (source 2, context 0) as a machine external interrupt.
//! Result in tohost: 1 = pass, otherwise the failed part * 2 + 1.
#![no_std]
#![no_main]

use core::arch::asm;
use core::cell::UnsafeCell;
use core::sync::atomic::{AtomicBool, AtomicU32, Ordering};

#[macro_use]
#[path = "../rt.rs"]
mod rt; // start-up code, console, devices
use rt::*;

#[path = "../../../linux/matmul/matmul_regs.rs"]
mod matmul_regs;
use matmul_regs::{
    Buffers, Bus, Dims, JobError, Regs, HAS_DMA, HAS_INTERRUPT, HAS_STOP, MAX_ELEMS,
};

const ACCEL: usize = 0x4000_0000;

/// The registers at their physical address.
struct Mmio;

impl Bus for Mmio {
    // The fences are what Linux's readl and writel have: earlier stores to memory reach it before
    // the accelerator is told, and later loads wait for the answer.
    fn read(&self, offset: usize) -> u32 {
        let value = read_reg(ACCEL + offset);
        unsafe { asm!("fence i, r") };
        value
    }
    fn write(&self, offset: usize, value: u32) {
        unsafe { asm!("fence w, o") };
        write_reg(ACCEL + offset, value);
    }
}

static REGS: Regs<Mmio> = Regs(Mmio);

// ---------------- interrupts ----------------
static JOB_ENDED: AtomicBool = AtomicBool::new(false); // set by the handler
static INTERRUPTS: AtomicU32 = AtomicU32::new(0);

#[no_mangle]
extern "C" fn trap_handler(mcause: u32, mepc: u32, mtval: u32) {
    if mcause != 0x8000_000b {
        println!("unexpected trap: mcause {:#x}, mepc {:#010x}, mtval {:#010x}", mcause, mepc, mtval);
        finish(99);
    }
    let source = read_reg(PLIC_CLAIM0);
    if source == ACCEL_SOURCE && REGS.take_interrupt() {
        JOB_ENDED.store(true, Ordering::Release);
        INTERRUPTS.store(INTERRUPTS.load(Ordering::Relaxed) + 1, Ordering::Relaxed);
    } else {
        println!("unexpected interrupt from source {}", source);
        finish(97);
    }
    write_reg(PLIC_CLAIM0, source); // complete
}

/// Sleeps until the handler has seen the end of a job.
fn wait_for_interrupt() {
    loop {
        // With interrupts off, nothing can come between the check and wfi; wfi wakes up for a
        // pending interrupt all the same, and it is taken once they are on again.
        unsafe { asm!("csrci mstatus, 8") };
        let ended = JOB_ENDED.load(Ordering::Acquire);
        if !ended {
            unsafe { asm!("wfi") };
        }
        unsafe { asm!("csrsi mstatus, 8") };
        if ended {
            JOB_ENDED.store(false, Ordering::Relaxed);
            return;
        }
    }
}

// ---------------- matrices ----------------
struct Shared<T>(UnsafeCell<T>);
unsafe impl<T> Sync for Shared<T> {}

struct Matrices {
    a: [i16; MAX_ELEMS],
    b: [i16; MAX_ELEMS],
    want: [i64; MAX_ELEMS],
    got: [i64; MAX_ELEMS],
}

static MATRICES: Shared<Matrices> = Shared(UnsafeCell::new(Matrices {
    a: [0; MAX_ELEMS],
    b: [0; MAX_ELEMS],
    want: [0; MAX_ELEMS],
    got: [0; MAX_ELEMS],
}));
static BUFFERS: Shared<Buffers> = Shared(UnsafeCell::new(Buffers {
    a: [0; MAX_ELEMS],
    b: [0; MAX_ELEMS],
    c: [0; MAX_ELEMS],
}));

struct Random(u32);

impl Random {
    fn next(&mut self) -> u32 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 17;
        self.0 ^= self.0 << 5;
        self.0
    }
    fn size(&mut self) -> u32 {
        (self.next() >> 7) % 16 + 1
    }
    /// Mostly any value; sometimes the largest and smallest, where the sums get longest.
    fn fill(&mut self, values: &mut [i16]) {
        let extreme = self.next() % 8 == 0;
        for v in values {
            let r = self.next();
            *v = if extreme {
                if r & 0x100 == 0 { i16::MIN } else { i16::MAX }
            } else {
                (r >> 9) as i16
            };
        }
    }
}

fn software_product(m: usize, k: usize, p: usize, a: &[i16], b: &[i16], c: &mut [i64]) {
    for i in 0..m {
        for j in 0..p {
            let mut sum = 0i64;
            for l in 0..k {
                sum += (a[i * k + l] as i32 * b[l * p + j] as i32) as i64;
            }
            c[i * p + j] = sum;
        }
    }
}

// ---------------- jobs ----------------
#[derive(Clone, Copy)]
struct Way {
    name: &'static str,
    dma: bool,
    interrupt: bool,
}

const WAYS: [Way; 4] = [
    Way { name: "registers, polling  ", dma: false, interrupt: false },
    Way { name: "registers, interrupt", dma: false, interrupt: true },
    Way { name: "DMA, polling        ", dma: true, interrupt: false },
    Way { name: "DMA, interrupt      ", dma: true, interrupt: true },
];

fn now() -> u32 {
    read_reg(CLINT_MTIME) // clock cycles
}

/// Runs one job and copies its result into `m.got`. Returns the cycles from the start of the job
/// to its end, and from the first copy to the last.
fn run(way: Way, dims: Dims, m: &mut Matrices, buffers: &mut Buffers) -> Result<(u32, u32), JobError> {
    let begin = now();
    REGS.enable_interrupt(way.interrupt);
    if way.dma {
        for (word, &v) in buffers.a.iter_mut().zip(&m.a[..dims.len_a()]) {
            *word = v as i32;
        }
        for (word, &v) in buffers.b.iter_mut().zip(&m.b[..dims.len_b()]) {
            *word = v as i32;
        }
    } else {
        REGS.write_a(dims, &m.a);
        REGS.write_b(dims, &m.b);
    }
    let started = now();
    if way.dma {
        REGS.start_dma(dims, buffers as *mut Buffers as u32);
    } else {
        REGS.start(dims);
    }
    if way.interrupt {
        wait_for_interrupt();
    } else {
        while !REGS.status().is_done() {}
    }
    let ended = now();
    REGS.status().result()?;
    if way.dma {
        let c = &buffers.c[..dims.len_c()];
        m.got[..c.len()].copy_from_slice(c);
    } else {
        REGS.read_c(dims, &mut m.got);
    }
    Ok((ended - started, now() - begin))
}

struct Totals {
    products: u32,
    wrong: u32,
}

/// Random matrices of one size, multiplied in all four ways.
fn check_size(size: (u32, u32, u32), random: &mut Random, totals: &mut Totals, show_times: bool) {
    let (m, k, p) = size;
    let dims = Dims::new(m, k, p).expect("a size from 1 to 16");
    let matrices = unsafe { &mut *MATRICES.0.get() };
    let buffers = unsafe { &mut *BUFFERS.0.get() };
    random.fill(&mut matrices.a[..dims.len_a()]);
    random.fill(&mut matrices.b[..dims.len_b()]);
    let begin = now();
    software_product(m as usize, k as usize, p as usize, &matrices.a, &matrices.b, &mut matrices.want);
    let software = now() - begin;
    if show_times {
        println!("{} x {} x {}: software {} cycles", m, k, p, software);
    }
    for way in WAYS {
        matrices.got.fill(0x5555_5555_5555_5555);
        let result = run(way, dims, matrices, buffers);
        let right = result.is_ok() && matrices.got[..dims.len_c()] == matrices.want[..dims.len_c()];
        totals.products += 1;
        if !right {
            totals.wrong += 1;
            if totals.wrong <= 5 {
                println!("WRONG: {} x {} x {}, {}: {:?}", m, k, p, way.name, result);
            }
        }
        if show_times {
            if let Ok((job, all)) = result {
                println!("  {}: job {} cycles, with copying {}", way.name, job, all);
            }
        }
    }
}

/// A 16 x 16 x 16 DMA job that is stopped after `delay` reads of the timer.
fn stopped_job(delay: u32) -> Result<(), JobError> {
    let buffers = unsafe { &mut *BUFFERS.0.get() };
    REGS.enable_interrupt(false);
    REGS.start_dma(Dims::new(16, 16, 16).unwrap(), buffers as *mut Buffers as u32);
    for _ in 0..delay {
        now();
    }
    REGS.stop();
    while !REGS.status().is_done() {}
    REGS.status().result()
}

#[no_mangle]
extern "C" fn rust_main() -> ! {
    // UART: divisor 1 (the fastest rate; the testbench follows it), 8N1, FIFOs on
    uart_write(LCR, 0x80);
    uart_write(RBR, 1); // DLL
    uart_write(IER, 0); // DLM
    uart_write(LCR, 0x03);
    uart_write(FCR, 0x07);

    // 1. who is there
    let info = match REGS.identify() {
        Some(info) => info,
        None => {
            println!("no accelerator found");
            finish(1);
        }
    };
    println!(
        "Accelerator {}.{}: {} x {} array, matrices up to {} x {}, features {:#05b}",
        info.version >> 8,
        info.version & 0xff,
        info.array_size,
        info.array_size,
        info.max_dim,
        info.max_dim,
        info.features
    );
    let needed = HAS_DMA | HAS_INTERRUPT | HAS_STOP;
    if info.features & needed != needed {
        println!("this test needs DMA, the interrupt and stop");
        finish(1);
    }

    // interrupts: only the accelerator
    write_reg(PLIC_PRIORITY + 4 * ACCEL_SOURCE as usize, 1);
    write_reg(PLIC_ENABLE0, 1 << ACCEL_SOURCE);
    write_reg(PLIC_THRESHOLD0, 0);
    enable_external_interrupts();

    // 2. results
    let mut random = Random(0x1234_5678);
    let mut totals = Totals { products: 0, wrong: 0 };
    check_size((16, 16, 16), &mut random, &mut totals, false); // fills the caches
    check_size((16, 16, 16), &mut random, &mut totals, true);
    if cfg!(feature = "quick") {
        for n in 1..=16 {
            check_size((n, n, n), &mut random, &mut totals, false);
        }
        for _ in 0..48 {
            let size = (random.size(), random.size(), random.size());
            check_size(size, &mut random, &mut totals, false);
        }
    } else {
        for m in 1..=16 {
            for k in 1..=16 {
                for p in 1..=16 {
                    check_size((m, k, p), &mut random, &mut totals, false);
                }
            }
        }
    }
    let interrupts = INTERRUPTS.load(Ordering::Relaxed);
    println!("{} products, {} wrong; {} interrupts", totals.products, totals.wrong, interrupts);
    if totals.wrong != 0 {
        finish(2);
    }
    if interrupts != totals.products / 2 {
        println!("one interrupt for every second product was expected");
        finish(3);
    }

    // 3. errors
    let one = Dims::new(1, 1, 1).unwrap();
    let mut failed = false;
    for bad in [0, 17, 31, 32, 33, 255] {
        for shift in [0, 8, 16] {
            // Dims does not allow these, so write the registers directly: DIMS, then CTRL
            Mmio.write(0x08, 0x04_04_04 & !(0xff << shift) | bad << shift);
            Mmio.write(0x00, 3);
            let status = REGS.status();
            failed |= !status.is_done() || status.result() != Err(JobError::BadSize);
        }
    }
    println!("bad sizes: {}", if failed { "NOT refused" } else { "refused" });
    REGS.enable_interrupt(false);
    REGS.start_dma(one, 0x9000_0000); // nothing is there
    while !REGS.status().is_done() {}
    let outside = REGS.status().result() == Err(JobError::BadAddress);
    println!("DMA outside RAM: {}", if outside { "refused" } else { "NOT refused" });
    failed |= !outside;
    let mut stops = 0;
    for delay in [0, 1, 2, 5, 10, 30, 60, 100, 150, 5000] {
        match stopped_job(delay) {
            Err(JobError::Stopped) if delay < 5000 => stops += 1,
            Ok(()) if delay == 5000 => (), // long over: the stop is ignored
            other => {
                println!("a job stopped after {} timer reads: {:?}", delay, other);
                failed = true;
            }
        }
        let before = totals.wrong;
        check_size((3, 5, 7), &mut random, &mut totals, false);
        failed |= totals.wrong != before;
    }
    println!("{} jobs stopped halfway, the ones after them right", stops);
    if failed {
        println!("Result: FAILED");
        finish(4);
    }
    println!("Result: all products right, errors reported");
    finish(0)
}
