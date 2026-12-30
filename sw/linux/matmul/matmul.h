/* SPDX-License-Identifier: GPL-2.0 WITH Linux-syscall-note */
/*
 * /dev/matmul0: matrix products on the SoC's accelerator, through the driver matmul_accel.rs.
 *
 * C = A x B, where A is m x k, B is k x p and C is m x p, each of m, k and p from 1 to max_dim.
 * All matrices are row-major. A and B hold signed 16-bit numbers, C holds signed 64-bit ones and
 * is exact. Any number of programs can use the device at the same time; the driver runs their
 * jobs one after the other.
 *
 *	int fd = open("/dev/matmul0", O_RDWR);
 *	struct matmul_job job = {
 *		.m = 2, .k = 3, .p = 4,
 *		.a = (uintptr_t)a, .b = (uintptr_t)b, .c = (uintptr_t)c,
 *	};
 *	if (ioctl(fd, MATMUL_IOC_RUN, &job))
 *		perror("matmul");
 */
#ifndef _MATMUL_H
#define _MATMUL_H

#include <linux/ioctl.h>
#include <linux/types.h>

struct matmul_info {
	__u32 version;		/* of the accelerator: major << 8 | minor */
	__u32 array_size;	/* it has array_size x array_size multipliers */
	__u32 max_dim;		/* the largest m, k and p */
	__u32 features;		/* MATMUL_HAS_* */
};

#define MATMUL_HAS_DMA		(1 << 0)
#define MATMUL_HAS_INTERRUPT	(1 << 1)
#define MATMUL_HAS_STOP		(1 << 2)

struct matmul_job {
	__u32 m, k, p;
	__u32 flags;		/* 0 (the fastest way) or MATMUL_POLL, MATMUL_REGISTERS */
	__u64 a;		/* address of __s16 a[m][k] */
	__u64 b;		/* address of __s16 b[k][p] */
	__u64 c;		/* address of __s64 c[m][p], filled in by the job */
	__u64 wait_ns;		/* filled in: from the start of the job until the driver saw its end */
};

/* The default is to move the matrices by DMA, and to sleep until the accelerator's interrupt. */
#define MATMUL_POLL		(1 << 0)	/* poll the status register instead of sleeping */
#define MATMUL_REGISTERS	(1 << 1)	/* copy the matrices through registers instead of DMA */

/*
 * RUN fails with
 *	EINVAL		m, k or p is 0 or above max_dim, or a flag is unknown
 *	EFAULT		a, b or c is not the program's memory
 *	EIO, ETIMEDOUT	the accelerator reported an error, or did not finish
 *	ENODEV		the driver was removed
 */
#define MATMUL_IOC_INFO	_IOR(0xE0, 0, struct matmul_info)
#define MATMUL_IOC_RUN	_IOWR(0xE0, 1, struct matmul_job)

#endif
