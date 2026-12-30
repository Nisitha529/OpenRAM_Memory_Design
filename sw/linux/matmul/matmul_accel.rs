// SPDX-License-Identifier: GPL-2.0

//! Driver for the matmul accelerator of the RV32 SoC (`rtl/accel/matmul_accel.v`).
//!
//! It binds to the device tree node `rv32soc,matmul-accel` and creates `/dev/matmul0`. A program
//! hands it a job with an ioctl and gets the product back (`matmul.h` describes the interface).
//!
//! What happens to a job:
//!
//! 1. The program's A and B are copied into a page of memory that the accelerator can reach
//!    ([`Buffers`]).
//! 2. The accelerator is started. It reads A and B from that page by DMA, computes, and writes C.
//! 3. The program sleeps until the accelerator's interrupt says that the job has ended.
//! 4. C is copied from the page to the program.
//!
//! From the start to the end of the job the page belongs to the accelerator, otherwise to the
//! CPU. Nothing else is needed: the SoC keeps its DMA coherent with the data cache
//! (`dma-coherent` in the device tree).
//!
//! For comparison and for testing, a program can choose slower ways: polling instead of the
//! interrupt, and registers instead of DMA (then the CPU moves the matrices between the page and
//! the accelerator).
//!
//! The accelerator runs one job at a time, so a lock is held from step 1 to step 4. The register
//! code is in `matmul_regs.rs`, which knows nothing about the kernel and is also tested without
//! it.

use kernel::{
    bindings, c_str, container_of,
    device::{Bound, Core, Device},
    devres::Devres,
    dma::{CoherentAllocation, Device as _, DmaMask},
    error::code::{EIO, ETIMEDOUT},
    fs::File,
    io::{mem::IoMem, poll::read_poll_timeout, Io},
    ioctl::{_IOR, _IOWR},
    irq::{self, IrqReturn},
    miscdevice::{MiscDevice, MiscDeviceOptions, MiscDeviceRegistration},
    new_mutex, of, platform,
    prelude::*,
    sync::{aref::ARef, Arc, ArcBorrow, Mutex},
    time::{msecs_to_jiffies, Delta, Instant, Monotonic},
    transmute::{AsBytes, FromBytes},
    types::Opaque,
    uaccess::{UserPtr, UserSlice, UserSliceReader},
};

mod matmul_regs;
use matmul_regs::{
    Buffers, Bus, Dims, JobError, Regs, Status, HAS_DMA, HAS_INTERRUPT, HAS_STOP, MAX_ELEMS,
};

/// The longest job takes about 3000 clock cycles, a third of a millisecond at 10 MHz. If one is
/// not over after this time, something is broken.
const TIME_LIMIT_MS: u32 = 1000;

// ---------------- the interface (matmul.h) ----------------

/// `struct matmul_info`
#[repr(C)]
struct UserInfo {
    version: u32,
    array_size: u32,
    max_dim: u32,
    features: u32,
}
// SAFETY: four `u32`: no padding, no interior mutability.
unsafe impl AsBytes for UserInfo {}

/// `struct matmul_job`
#[repr(C)]
struct UserJob {
    m: u32,
    k: u32,
    p: u32,
    flags: u32,
    a: u64,
    b: u64,
    c: u64,
    wait_ns: u64,
}
// SAFETY: four `u32` and four `u64` behind them: no padding, no interior mutability.
unsafe impl AsBytes for UserJob {}
// SAFETY: every bit pattern is a valid `u32` or `u64`.
unsafe impl FromBytes for UserJob {}

const FLAG_POLL: u32 = 1 << 0;
const FLAG_REGISTERS: u32 = 1 << 1;

const IOC_INFO: u32 = _IOR::<UserInfo>(0xE0, 0);
const IOC_RUN: u32 = _IOWR::<UserJob>(0xE0, 1);

/// The memory of the current program at `address`, an address from [`UserJob`].
fn user_memory(address: u64, size: usize) -> Result<UserSlice> {
    let address = usize::try_from(address).map_err(|_| EFAULT)?;
    Ok(UserSlice::new(UserPtr::from_addr(address), size))
}

// ---------------- registers ----------------

/// The register window, mapped into the kernel's address space.
struct Mmio<'a>(&'a Io<{ matmul_regs::SIZE }>);

impl Bus for Mmio<'_> {
    // These are the kernel's readl and writel, which have the ordering that `Bus` asks for. An
    // offset outside the window does not occur (see `Bus`), so there is no error to pass on.
    fn read(&self, offset: usize) -> u32 {
        self.0.try_read32(offset).unwrap_or(0)
    }

    fn write(&self, offset: usize, value: u32) {
        let _ = self.0.try_write32(value, offset);
    }
}

// ---------------- the end of a job, from the interrupt handler to the waiting program ----------

/// A completion that can be used for one job after the other, with a time limit for the wait.
/// The kernel's own `sync::Completion` can do neither yet (6.18).
#[pin_data]
struct JobEnded {
    #[pin]
    inner: Opaque<bindings::completion>,
}

// SAFETY: a `struct completion` has its own lock, and may be used from any thread.
unsafe impl Send for JobEnded {}
// SAFETY: as above.
unsafe impl Sync for JobEnded {}

impl JobEnded {
    fn new() -> impl PinInit<Self> {
        pin_init!(Self {
            inner <- Opaque::ffi_init(|slot: *mut bindings::completion| {
                // SAFETY: `slot` is valid for writes, and stays where it is.
                unsafe { bindings::init_completion(slot) }
            }),
        })
    }

    /// Forgets the last job. Called with the accelerator's lock held and its interrupt off, so
    /// nobody waits and no handler signals.
    fn reset(&self) {
        // SAFETY: `inner` was initialised in `new`. This is C's reinit_completion().
        unsafe { (&raw mut (*self.inner.get()).done).write_volatile(0) };
    }

    /// Wakes up the program that waits. Can be called from an interrupt handler.
    fn signal(&self) {
        // SAFETY: `inner` was initialised in `new`.
        unsafe { bindings::complete(self.inner.get()) };
    }

    /// Sleeps until [`JobEnded::signal`]. Returns `false` if that takes too long.
    fn wait(&self) -> bool {
        let limit = msecs_to_jiffies(TIME_LIMIT_MS);
        // SAFETY: `inner` was initialised in `new`, and this is not called from atomic context.
        unsafe { bindings::wait_for_completion_timeout(self.inner.get(), limit) != 0 }
    }
}

// ---------------- memory ----------------

// SAFETY: arrays of integers without padding (see `Buffers`), no interior mutability.
unsafe impl AsBytes for Buffers {}
// SAFETY: every bit pattern is valid for arrays of integers.
unsafe impl FromBytes for Buffers {}

/// A page of memory that the CPU and the accelerator take turns with.
struct Page(CoherentAllocation<Buffers>);

impl Page {
    /// The contents, for the CPU.
    ///
    /// # Safety
    ///
    /// The accelerator must not be running a DMA job for as long as the reference is in use.
    unsafe fn for_cpu(&mut self) -> Result<&mut Buffers> {
        // SAFETY: the caller keeps the accelerator away, and `&mut self` every other thread.
        let pages = unsafe { self.0.as_slice_mut(0, 1)? };
        pages.first_mut().ok_or(EINVAL)
    }

    /// The address, for the accelerator.
    fn for_accelerator(&self) -> u32 {
        self.0.dma_handle()
    }
}

/// The memory a job needs. There is one set of it, for one job at a time.
struct Memory {
    page: Page,
    /// Holds a program's A or B for a moment, before each element gets its own 32-bit word.
    packed: KVec<i16>,
}

/// Copies a program's matrix of 16-bit numbers into 32-bit words, by way of `packed`.
fn copy_in(mut from: UserSliceReader, packed: &mut [i16], to: &mut [i32]) -> Result {
    let packed = &mut packed[..from.len() / size_of::<i16>()];
    from.read_slice(packed.as_bytes_mut())?;
    for (word, &value) in to.iter_mut().zip(packed.iter()) {
        *word = i32::from(value);
    }
    Ok(())
}

// ---------------- the accelerator ----------------

/// The accelerator, shared by the driver, the interrupt handler and every open file.
#[pin_data]
struct Accel {
    dev: ARef<Device>,
    /// The registers. They are unmapped when the driver is removed, even if a program still has
    /// the device open; from then on the access fails.
    #[pin]
    io: Devres<IoMem<{ matmul_regs::SIZE }>>,
    /// Locked for a whole job. `None` when the driver has been removed.
    #[pin]
    memory: Mutex<Option<Memory>>,
    #[pin]
    job_ended: JobEnded,
}

impl Accel {
    fn new(pdev: &platform::Device<Core>) -> Result<Arc<Self>> {
        let request = pdev.io_request_by_index(0).ok_or(ENODEV)?;
        let zeroed = GFP_KERNEL | __GFP_ZERO;
        let memory = Memory {
            page: Page(CoherentAllocation::alloc_coherent(
                pdev.as_ref(),
                1,
                zeroed,
            )?),
            packed: KVec::from_elem(0, MAX_ELEMS, GFP_KERNEL)?,
        };
        Arc::pin_init(
            try_pin_init!(Self {
                dev: ARef::from(pdev.as_ref()),
                io <- request.iomap_sized(),
                memory <- new_mutex!(Some(memory)),
                job_ended <- JobEnded::new(),
            }),
            GFP_KERNEL,
        )
    }

    /// Does something with the registers, unless the driver has been removed. `f` must not sleep.
    fn with_regs<R>(&self, f: impl FnOnce(Regs<Mmio<'_>>) -> R) -> Result<R> {
        self.io
            .try_access_with(|io| f(Regs(Mmio(io))))
            .ok_or(ENODEV)
    }

    /// Runs one job for the current program.
    fn run(&self, job: &mut UserJob) -> Result {
        if job.flags & !(FLAG_POLL | FLAG_REGISTERS) != 0 {
            return Err(EINVAL);
        }
        let poll = job.flags & FLAG_POLL != 0;
        let dma = job.flags & FLAG_REGISTERS == 0;
        let dims = Dims::new(job.m, job.k, job.p).ok_or(EINVAL)?;
        let user_a = user_memory(job.a, dims.len_a() * size_of::<i16>())?;
        let user_b = user_memory(job.b, dims.len_b() * size_of::<i16>())?;
        let user_c = user_memory(job.c, dims.len_c() * size_of::<i64>())?;

        let mut guard = self.memory.lock();
        let memory = guard.as_mut().ok_or(ENODEV)?;

        // SAFETY: we hold the lock, and the last job has ended.
        let page = unsafe { memory.page.for_cpu()? };
        copy_in(user_a.reader(), &mut memory.packed, &mut page.a)?;
        copy_in(user_b.reader(), &mut memory.packed, &mut page.b)?;
        if !dma {
            self.with_regs(|regs| {
                regs.write_a(dims, &page.a);
                regs.write_b(dims, &page.b);
            })?;
        }

        // From here to the end of the job the page belongs to the accelerator.
        let address = memory.page.for_accelerator();
        self.job_ended.reset();
        let started = Instant::<Monotonic>::now();
        self.with_regs(|regs| {
            regs.enable_interrupt(!poll);
            if dma {
                regs.start_dma(dims, address);
            } else {
                regs.start(dims);
            }
        })?;
        let ended = if poll {
            self.wait_polling()
        } else {
            self.wait_sleeping()
        };
        job.wait_ns = started.elapsed().as_nanos() as u64;
        let status = match ended {
            Ok(status) => status,
            Err(e) => {
                dev_err!(self.dev, "a job did not end: {:?}\n", e);
                if !self.stop() {
                    // It could still write to the page: never use or free that memory again.
                    dev_err!(
                        self.dev,
                        "the accelerator cannot be stopped, giving up on it\n"
                    );
                    core::mem::forget(guard.take());
                }
                return Err(e);
            }
        };
        status.result().map_err(|e| {
            dev_err!(self.dev, "a job failed: {:?}\n", e);
            match e {
                JobError::BadSize => EINVAL,
                JobError::BadAddress | JobError::Stopped => EIO,
            }
        })?;

        // SAFETY: we hold the lock, and the job has ended.
        let page = unsafe { memory.page.for_cpu()? };
        if !dma {
            self.with_regs(|regs| regs.read_c(dims, &mut page.c))?;
        }
        user_c
            .writer()
            .write_slice(page.c[..dims.len_c()].as_bytes())
    }

    /// Reads STATUS again and again until the job has ended.
    fn wait_polling(&self) -> Result<Status> {
        read_poll_timeout(
            || self.with_regs(|regs| regs.status()),
            |status| status.is_done(),
            Delta::ZERO,
            Delta::from_millis(i64::from(TIME_LIMIT_MS)),
        )
    }

    /// Lets other programs run until the interrupt says that the job has ended.
    fn wait_sleeping(&self) -> Result<Status> {
        let signalled = self.job_ended.wait();
        let status = self.with_regs(|regs| regs.status())?;
        if !signalled {
            if !status.is_done() {
                return Err(ETIMEDOUT);
            }
            dev_warn!(self.dev, "a job ended without an interrupt\n");
        }
        Ok(status)
    }

    /// Ends a job that takes too long. Returns `false` if even that does not work.
    fn stop(&self) -> bool {
        self.with_regs(|regs| {
            regs.enable_interrupt(false);
            regs.stop();
        })
        .and_then(|()| self.wait_polling())
        .is_ok()
    }

    /// Waits for the running job, and makes all later ones fail with `ENODEV`.
    fn shut_down(&self) {
        let memory = self.memory.lock().take();
        let _ = self.with_regs(|regs| regs.enable_interrupt(false));
        drop(memory);
    }
}

impl irq::Handler for Accel {
    fn handle(&self, dev: &Device<Bound>) -> IrqReturn {
        let Ok(io) = self.io.access(dev) else {
            return IrqReturn::None;
        };
        if Regs(Mmio(io)).take_interrupt() {
            self.job_ended.signal();
            IrqReturn::Handled
        } else {
            IrqReturn::None
        }
    }
}

// ---------------- /dev/matmul0 ----------------

#[vtable]
impl MiscDevice for Accel {
    type Ptr = Arc<Accel>;

    fn open(_file: &File, misc: &MiscDeviceRegistration<Self>) -> Result<Arc<Accel>> {
        // SAFETY: the only registration of this type is the field `miscdev` of a `MatmulDriver`,
        // so the result points to one. It is alive: removing the driver first removes the
        // device, and that waits for this function. Its field `accel` was filled in before the
        // device was registered.
        let accel = unsafe {
            let driver = container_of!(core::ptr::from_ref(misc).cast_mut(), MatmulDriver, miscdev);
            &(*driver).accel
        };
        // The module must stay loaded while a file is open. For a C driver the kernel does this
        // itself (`fops.owner`), but the Rust misc device of 6.18 does not fill that in.
        // SAFETY: `THIS_MODULE` is this module.
        if !unsafe { bindings::try_module_get(crate::THIS_MODULE.as_ptr()) } {
            return Err(ENODEV);
        }
        Ok(accel.clone())
    }

    fn release(accel: Arc<Accel>, _file: &File) {
        drop(accel);
        // From here on the module could be unloaded while the last instructions of this function
        // still run. That needs a second CPU or a preemptible kernel; this SoC has neither.
        // SAFETY: `open` took the reference.
        unsafe { bindings::module_put(crate::THIS_MODULE.as_ptr()) };
    }

    fn ioctl(accel: ArcBorrow<'_, Accel>, _file: &File, cmd: u32, arg: usize) -> Result<isize> {
        let arg = UserPtr::from_addr(arg);
        match cmd {
            IOC_INFO => {
                let info = accel.with_regs(|regs| regs.identify())?.ok_or(EIO)?;
                let info = UserInfo {
                    version: info.version,
                    array_size: info.array_size,
                    max_dim: info.max_dim,
                    features: info.features,
                };
                UserSlice::new(arg, size_of::<UserInfo>())
                    .writer()
                    .write(&info)?;
            }
            IOC_RUN => {
                let (mut reader, mut writer) =
                    UserSlice::new(arg, size_of::<UserJob>()).reader_writer();
                let mut job = reader.read::<UserJob>()?;
                accel.run(&mut job)?;
                writer.write(&job)?;
            }
            _ => return Err(ENOTTY),
        }
        Ok(0)
    }
}

// ---------------- the driver ----------------

/// What belongs to a bound device. When the driver is removed, the fields go in this order.
#[pin_data]
struct MatmulDriver {
    #[pin]
    miscdev: MiscDeviceRegistration<Accel>,
    #[pin]
    irq: irq::Registration<Arc<Accel>>,
    accel: Arc<Accel>,
}

kernel::of_device_table!(
    OF_TABLE,
    MODULE_OF_TABLE,
    <MatmulDriver as platform::Driver>::IdInfo,
    [(of::DeviceId::new(c_str!("rv32soc,matmul-accel")), ())]
);

impl platform::Driver for MatmulDriver {
    type IdInfo = ();
    const OF_ID_TABLE: Option<of::IdTable<Self::IdInfo>> = Some(&OF_TABLE);

    fn probe(pdev: &platform::Device<Core>, _: Option<&Self::IdInfo>) -> Result<Pin<KBox<Self>>> {
        let dev = pdev.as_ref();
        // The accelerator has 32-bit DMA addresses.
        // SAFETY: nothing uses the DMA functions for this device yet.
        unsafe { pdev.dma_set_mask_and_coherent(DmaMask::new::<32>())? };

        let accel = Accel::new(pdev)?;
        let needed = HAS_DMA | HAS_INTERRUPT | HAS_STOP;
        let info = Regs(Mmio(accel.io.access(dev)?)).identify();
        let Some(info) = info.filter(|info| info.features & needed == needed) else {
            dev_err!(dev, "no accelerator that this driver knows\n");
            return Err(ENODEV);
        };

        let driver = KBox::pin_init(
            try_pin_init!(Self {
                accel,
                irq <- pdev.request_irq_by_index(
                    irq::Flags::TRIGGER_NONE,
                    0,
                    c_str!("matmul"),
                    Ok(accel.clone()),
                )?,
                // The last one: from here on programs can open the device.
                miscdev <- MiscDeviceRegistration::register(MiscDeviceOptions {
                    name: c_str!("matmul0"),
                }),
            }),
            GFP_KERNEL,
        )?;
        dev_info!(
            dev,
            "/dev/matmul0: version {}.{}, {} x {} array, matrices up to {} x {}\n",
            info.version >> 8,
            info.version & 0xff,
            info.array_size,
            info.array_size,
            info.max_dim,
            info.max_dim
        );
        Ok(driver)
    }

    fn unbind(_: &platform::Device<Core>, this: Pin<&Self>) {
        this.accel.shut_down();
    }
}

kernel::module_platform_driver! {
    type: MatmulDriver,
    name: "matmul_accel",
    authors: ["The rv32soc project"],
    description: "Matrix-multiply accelerator of the RV32 SoC",
    license: "GPL",
}
