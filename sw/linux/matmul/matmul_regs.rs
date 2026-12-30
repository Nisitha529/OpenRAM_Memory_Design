// SPDX-License-Identifier: GPL-2.0

//! The registers of the matmul accelerator (`rtl/accel/matmul_accel.v`) and what a job needs.
//!
//! Nothing here depends on the kernel. The Linux driver (`matmul_accel.rs`) and the bare-metal
//! test (`sw/rust/src/bin/accel_test.rs`) both include this file, each with its own [`Bus`], so
//! the register logic can be tested in seconds without booting Linux.
//!
//! A job computes C = A x B, where A is m x k, B is k x p and C is m x p. A and B hold signed
//! 16-bit numbers, C signed 64-bit ones (exact: the accelerator adds up in 40 bits). All
//! matrices are row-major. There are two ways to run one:
//!
//! - through registers: [`Regs::write_a`], [`Regs::write_b`], [`Regs::start`], wait,
//!   [`Regs::read_c`]
//! - with DMA: fill a [`Buffers`] that the accelerator can reach, [`Regs::start_dma`], wait, and
//!   read `Buffers::c`. From the start until the end of the job the CPU must not touch it.
//!
//! To wait, poll [`Regs::status`], or turn on the interrupt and call [`Regs::take_interrupt`] in
//! its handler.

/// Size of the register window in bytes.
#[allow(dead_code)] // the bare-metal test does not map it
pub(crate) const SIZE: usize = 0x2000;

/// The largest m, k and p.
pub(crate) const MAX_DIM: usize = 16;

/// The most elements a matrix can have.
pub(crate) const MAX_ELEMS: usize = MAX_DIM * MAX_DIM;

// Register offsets
const CTRL: usize = 0x0000;
const STATUS: usize = 0x0004;
const DIMS: usize = 0x0008;
const BASE_A: usize = 0x000c;
const BASE_B: usize = 0x0010;
const BASE_C: usize = 0x0014;
const ID: usize = 0x0018;
const CONFIG: usize = 0x001c;
const IRQ_EN: usize = 0x0020;
const IRQ_PEND: usize = 0x0024;
const WINDOW_A: usize = 0x0400; // A[i][k] at + 4 * (16 * i + k), write-only
const WINDOW_B: usize = 0x0800; // B[k][j] at + 4 * (16 * k + j), write-only
const WINDOW_C: usize = 0x1000; // C[i][j] at + 8 * (16 * i + j), low word first, read-only

// CTRL
const START: u32 = 1 << 0;
const DMA: u32 = 1 << 1;
const STOP: u32 = 1 << 2;

// ID
const MAGIC: u32 = 0x4d4d; // "MM"
const MAJOR: u32 = 1;

// CONFIG
const DATA_INT16: u32 = 0;

/// The accelerator can move the matrices itself (a bit of [`Info::features`]).
pub(crate) const HAS_DMA: u32 = 1 << 0;
/// It can interrupt the CPU at the end of a job.
pub(crate) const HAS_INTERRUPT: u32 = 1 << 1;
/// A job can be stopped.
pub(crate) const HAS_STOP: u32 = 1 << 2;

/// Access to the 32-bit registers, by byte offset from the start of the window.
///
/// Every offset used here is a multiple of 4 below [`SIZE`]. A write must reach the accelerator
/// after all earlier writes to memory, and a read must finish before any later access to memory:
/// a DMA job relies on both.
pub(crate) trait Bus {
    /// Reads a register.
    fn read(&self, offset: usize) -> u32;
    /// Writes a register.
    fn write(&self, offset: usize, value: u32);
}

/// The size of a job. Always one the accelerator can run: m, k and p are 1 to [`MAX_DIM`].
#[derive(Clone, Copy)]
pub(crate) struct Dims {
    m: usize,
    k: usize,
    p: usize,
}

impl Dims {
    /// `None` if one of the three is 0 or too large.
    pub(crate) fn new(m: u32, k: u32, p: u32) -> Option<Self> {
        let ok = |n: u32| (1..=MAX_DIM as u32).contains(&n);
        if ok(m) && ok(k) && ok(p) {
            Some(Self {
                m: m as usize,
                k: k as usize,
                p: p as usize,
            })
        } else {
            None
        }
    }

    /// The number of elements of A.
    pub(crate) fn len_a(&self) -> usize {
        self.m * self.k
    }

    /// The number of elements of B.
    pub(crate) fn len_b(&self) -> usize {
        self.k * self.p
    }

    /// The number of elements of C.
    pub(crate) fn len_c(&self) -> usize {
        self.m * self.p
    }
}

/// The matrices of a DMA job, in the layout the accelerator reads and writes.
///
/// The DMA moves whole 16-byte lines, so the three parts start on one and fill whole ones; if C
/// has an odd number of elements, the 8 bytes behind it become 0. The structure has no padding
/// and is exactly one 4 KB page.
#[repr(C, align(16))]
pub(crate) struct Buffers {
    /// A, one element in each 32-bit word (the accelerator uses the low 16 bits).
    pub(crate) a: [i32; MAX_ELEMS],
    /// B, in the same way.
    pub(crate) b: [i32; MAX_ELEMS],
    /// C, written by the accelerator.
    pub(crate) c: [i64; MAX_ELEMS],
}

impl Buffers {
    /// Byte offset of `b`.
    pub(crate) const OFFSET_B: u32 = core::mem::offset_of!(Buffers, b) as u32;
    /// Byte offset of `c`.
    pub(crate) const OFFSET_C: u32 = core::mem::offset_of!(Buffers, c) as u32;
}

/// What the accelerator says about itself.
#[derive(Clone, Copy)]
pub(crate) struct Info {
    /// Major version in bits 15:8, minor version in bits 7:0.
    pub(crate) version: u32,
    /// The array has this many rows and columns of multipliers.
    pub(crate) array_size: u32,
    /// The largest m, k and p.
    pub(crate) max_dim: u32,
    /// Bits `HAS_*`.
    pub(crate) features: u32,
}

/// Why a job has no result.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum JobError {
    /// The accelerator refused the size. [`Dims`] rules this out.
    BadSize,
    /// The DMA was sent to an address outside RAM.
    BadAddress,
    /// [`Regs::stop`] ended the job.
    Stopped,
}

/// The value of the STATUS register.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) struct Status(u32);

impl Status {
    /// The last job that was started has ended, with or without a result.
    pub(crate) fn is_done(self) -> bool {
        self.0 & (1 << 1) != 0
    }

    /// A job is running.
    #[allow(dead_code)]
    pub(crate) fn is_busy(self) -> bool {
        self.0 & (1 << 0) != 0
    }

    /// How the last job ended.
    pub(crate) fn result(self) -> Result<(), JobError> {
        if self.0 & (1 << 3) != 0 {
            Err(JobError::BadSize)
        } else if self.0 & (1 << 2) != 0 {
            Err(JobError::BadAddress)
        } else if self.0 & (1 << 4) != 0 {
            Err(JobError::Stopped)
        } else {
            Ok(())
        }
    }
}

/// The accelerator, seen through a [`Bus`]. It runs one job at a time: the callers make sure
/// that only one of them uses it.
pub(crate) struct Regs<B: Bus>(pub(crate) B);

impl<B: Bus> Regs<B> {
    /// Checks that an accelerator this code can drive is there, and returns what it is.
    pub(crate) fn identify(&self) -> Option<Info> {
        let id = self.0.read(ID);
        let config = self.0.read(CONFIG);
        let info = Info {
            version: id & 0xffff,
            array_size: config & 0xff,
            max_dim: (config >> 8) & 0xff,
            features: config >> 24,
        };
        let known = id >> 16 == MAGIC
            && info.version >> 8 == MAJOR
            && (config >> 16) & 0xff == DATA_INT16
            && info.max_dim == MAX_DIM as u32;
        known.then_some(info)
    }

    /// Writes A (m x k, row-major) into the accelerator. No job may be running. The elements are
    /// 16-bit numbers, but may be stored in 32 bits.
    pub(crate) fn write_a<T: Copy + Into<i32>>(&self, dims: Dims, a: &[T]) {
        self.write_matrix(WINDOW_A, dims.k, &a[..dims.len_a()]);
    }

    /// Writes B (k x p, row-major) into the accelerator, in the same way as A.
    pub(crate) fn write_b<T: Copy + Into<i32>>(&self, dims: Dims, b: &[T]) {
        self.write_matrix(WINDOW_B, dims.p, &b[..dims.len_b()]);
    }

    fn write_matrix<T: Copy + Into<i32>>(&self, window: usize, columns: usize, values: &[T]) {
        for (i, row) in values.chunks_exact(columns).enumerate() {
            for (j, &value) in row.iter().enumerate() {
                let value: i32 = value.into();
                self.0.write(window + 4 * (MAX_DIM * i + j), value as u32);
            }
        }
    }

    /// Reads C (m x p, row-major) from the accelerator, after a job through registers.
    pub(crate) fn read_c(&self, dims: Dims, c: &mut [i64]) {
        for (i, row) in c[..dims.len_c()].chunks_exact_mut(dims.p).enumerate() {
            for (j, value) in row.iter_mut().enumerate() {
                let offset = WINDOW_C + 8 * (MAX_DIM * i + j);
                let low = u64::from(self.0.read(offset));
                let high = u64::from(self.0.read(offset + 4));
                *value = (high << 32 | low) as i64;
            }
        }
    }

    /// Starts a job on the matrices in the accelerator.
    pub(crate) fn start(&self, dims: Dims) {
        self.set_dims(dims);
        self.0.write(CTRL, START);
    }

    /// Starts a DMA job on the [`Buffers`] at physical address `buffers`, a multiple of 16.
    pub(crate) fn start_dma(&self, dims: Dims, buffers: u32) {
        self.set_dims(dims);
        self.0.write(BASE_A, buffers);
        self.0.write(BASE_B, buffers + Buffers::OFFSET_B);
        self.0.write(BASE_C, buffers + Buffers::OFFSET_C);
        self.0.write(CTRL, START | DMA);
    }

    fn set_dims(&self, dims: Dims) {
        let value = dims.p << 16 | dims.k << 8 | dims.m;
        self.0.write(DIMS, value as u32);
    }

    /// Reads STATUS.
    pub(crate) fn status(&self) -> Status {
        Status(self.0.read(STATUS))
    }

    /// Ends the running job early; it is over within a few memory accesses.
    pub(crate) fn stop(&self) {
        self.0.write(CTRL, STOP);
    }

    /// Turns the interrupt at the end of a job on or off. An interrupt left over from an earlier
    /// job is dropped.
    pub(crate) fn enable_interrupt(&self, on: bool) {
        self.0.write(IRQ_PEND, 1);
        self.0.write(IRQ_EN, u32::from(on));
    }

    /// For the interrupt handler: `true` if a job has ended since the last call. The accelerator
    /// then stops asking for the interrupt.
    pub(crate) fn take_interrupt(&self) -> bool {
        let pending = self.0.read(IRQ_PEND) & 1 != 0;
        if pending {
            self.0.write(IRQ_PEND, 1);
        }
        pending
    }
}
