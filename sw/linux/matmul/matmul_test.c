// SPDX-License-Identifier: GPL-2.0
/*
 * matmul_test - checks the matmul accelerator through its Linux driver (/dev/matmul0).
 *
 *	matmul_test [-q] [-s SEED] [MODE...]
 *
 * It multiplies random matrices of every size, m, k and p from 1 to 16 (4096 sizes), and compares
 * each product with one computed in software. Then it checks that the driver refuses wrong
 * requests, and measures the time of the largest job. The last line says PASS or FAIL, and so
 * does the exit code.
 *
 *	MODE	how the driver runs the jobs, any of
 *			dma		DMA, sleep until the interrupt (the driver's default)
 *			dma-poll	DMA, poll the status register
 *			regs		matrices copied through registers, interrupt
 *			regs-poll	matrices copied through registers, polling
 *		Without a MODE: all four, one after the other on the same matrices.
 *	-q	quick: only the cubes (1 x 1 x 1 to 16 x 16 x 16) and 100 random sizes
 *	-s SEED	other random numbers (default 1)
 */
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <time.h>
#include <unistd.h>

#include "matmul.h"

#define MAX_DIM		16
#define MAX_ELEMS	(MAX_DIM * MAX_DIM)
#define DEVICE		"/dev/matmul0"

static const struct mode {
	const char *name;
	unsigned int flags;
} modes[] = {
	{ "dma", 0 },
	{ "dma-poll", MATMUL_POLL },
	{ "regs", MATMUL_REGISTERS },
	{ "regs-poll", MATMUL_REGISTERS | MATMUL_POLL },
};
#define MODES	(sizeof(modes) / sizeof(modes[0]))

static int fd;
static unsigned int selected;		/* a bit for each of modes[] */
static unsigned int products, wrong, failures;

static int16_t a[MAX_ELEMS], b[MAX_ELEMS];
static int64_t expected[MAX_ELEMS];
static int64_t c[MAX_ELEMS + 1];	/* one more, to see if a job writes too much */
#define UNTOUCHED	0x5a5a5a5a5a5a5a5aLL

static uint32_t random_state;

static uint32_t random32(void)
{
	random_state ^= random_state << 13;
	random_state ^= random_state >> 17;
	random_state ^= random_state << 5;
	return random_state;
}

/* Random numbers, or for one matrix in four only the extreme ones, for the largest sums. */
static void fill(int16_t *x, int n)
{
	static const int16_t extreme[4] = { INT16_MIN, INT16_MAX, -1, INT16_MIN };
	int only_extreme = random32() % 4 == 0;

	for (int i = 0; i < n; i++) {
		uint32_t r = random32() >> 8;

		x[i] = only_extreme ? extreme[r % 4] : (int16_t)r;
	}
}

static void multiply(int m, int k, int p)
{
	for (int i = 0; i < m; i++)
		for (int j = 0; j < p; j++) {
			int64_t sum = 0;

			for (int l = 0; l < k; l++)
				sum += (int32_t)a[i * k + l] * b[l * p + j];
			expected[i * p + j] = sum;
		}
}

static uint64_t now_ns(void)
{
	struct timespec t;

	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec * 1000000000ULL + t.tv_nsec;
}

static struct matmul_job new_job(int m, int k, int p, unsigned int flags)
{
	return (struct matmul_job){
		.m = m, .k = k, .p = p, .flags = flags,
		.a = (uintptr_t)a, .b = (uintptr_t)b, .c = (uintptr_t)c,
	};
}

/* Runs the job in every selected mode, and compares C with the expected product. */
static void check(int m, int k, int p)
{
	int n = m * p;

	fill(a, m * k);
	fill(b, k * p);
	multiply(m, k, p);
	for (unsigned int i = 0; i < MODES; i++) {
		struct matmul_job job = new_job(m, k, p, modes[i].flags);

		if (!(selected & 1u << i))
			continue;
		for (int e = 0; e <= n; e++)
			c[e] = UNTOUCHED;
		products++;
		if (ioctl(fd, MATMUL_IOC_RUN, &job)) {
			if (wrong++ < 10)
				printf("%d x %d x %d, %s: %s\n", m, k, p, modes[i].name, strerror(errno));
			continue;
		}
		if (memcmp(c, expected, n * sizeof(c[0])) == 0 && c[n] == UNTOUCHED)
			continue;
		if (wrong++ < 10)
			for (int e = 0; e <= n; e++) {
				long long right = e < n ? expected[e] : UNTOUCHED;

				if (c[e] != right) {
					printf("%d x %d x %d, %s: C[%d] is %lld instead of %lld\n",
					       m, k, p, modes[i].name, e, (long long)c[e], right);
					break;
				}
			}
	}
}

/* A request that must fail with the given error. */
static void refuse(const char *what, unsigned long request, struct matmul_job job, int error)
{
	errno = 0;
	if (ioctl(fd, request, &job) != -1 || errno != error) {
		printf("%s: \"%s\" instead of \"%s\"\n", what, strerror(errno), strerror(error));
		failures++;
	}
}

static void check_errors(void)
{
	const struct matmul_job good = new_job(2, 3, 4, 0);
	struct matmul_job job;
	const int bad_sizes[] = { 0, MAX_DIM + 1, 0x101, 1 << 30, -1 };

	for (unsigned int i = 0; i < sizeof(bad_sizes) / sizeof(bad_sizes[0]); i++) {
		job = good;
		job.m = bad_sizes[i];
		refuse("bad m", MATMUL_IOC_RUN, job, EINVAL);
		job = good;
		job.k = bad_sizes[i];
		refuse("bad k", MATMUL_IOC_RUN, job, EINVAL);
		job = good;
		job.p = bad_sizes[i];
		refuse("bad p", MATMUL_IOC_RUN, job, EINVAL);
	}
	job = good;
	job.flags = 1 << 2;
	refuse("unknown flag", MATMUL_IOC_RUN, job, EINVAL);

	/* no memory there, the kernel's own memory, and an address that a 32-bit CPU cannot have */
	const uint64_t bad_addresses[] = { 0, 0xc0400000, 0x100000000ULL + (uintptr_t)a };

	for (unsigned int i = 0; i < sizeof(bad_addresses) / sizeof(bad_addresses[0]); i++) {
		job = good;
		job.a = bad_addresses[i];
		refuse("bad address of A", MATMUL_IOC_RUN, job, EFAULT);
		job = good;
		job.b = bad_addresses[i];
		refuse("bad address of B", MATMUL_IOC_RUN, job, EFAULT);
		job = good;
		job.c = bad_addresses[i];
		refuse("bad address of C", MATMUL_IOC_RUN, job, EFAULT);
	}
	refuse("unknown request", _IO(0xE0, 9), good, ENOTTY);
	if (ioctl(fd, MATMUL_IOC_RUN, NULL) != -1 || errno != EFAULT) {
		printf("no job: not refused\n");
		failures++;
	}
	check(2, 3, 4);			/* and the next good job works */
}

/*
 * The kernel's timer interrupt comes every 4 ms and takes more than 1 ms on this SoC. Without this
 * pause of 0 to 4 ms, runs of about the same length can all meet one.
 */
static void random_pause(void)
{
	uint64_t end = now_ns() + random32() % 4000000;

	while (now_ns() < end)
		;
}

/* The largest job, in the best of 20 runs. The clock runs at 10 MHz, one tick per CPU cycle. */
static void measure(void)
{
	uint64_t start, best;

	fill(a, MAX_ELEMS);
	fill(b, MAX_ELEMS);
	start = now_ns();
	multiply(MAX_DIM, MAX_DIM, MAX_DIM);
	printf("16 x 16 x 16 in clock cycles:\n  %-10s %7llu (with timer interrupts)\n", "software",
	       (unsigned long long)(now_ns() - start) / 100);
	for (unsigned int i = 0; i < MODES; i++) {
		uint64_t wait = 0;

		if (!(selected & 1u << i))
			continue;
		best = UINT64_MAX;
		for (int run = 0; run < 20; run++) {
			struct matmul_job job = new_job(MAX_DIM, MAX_DIM, MAX_DIM, modes[i].flags);
			uint64_t t;

			random_pause();
			start = now_ns();
			if (ioctl(fd, MATMUL_IOC_RUN, &job)) {
				perror("16 x 16 x 16");
				failures++;
				return;
			}
			t = now_ns() - start;
			if (t < best) {
				best = t;
				wait = job.wait_ns;
			}
		}
		printf("  %-10s %7llu, of which from start to end %llu\n", modes[i].name,
		       (unsigned long long)best / 100, (unsigned long long)wait / 100);
	}
}

int main(int argc, char **argv)
{
	struct matmul_info info;
	uint32_t seed = 1;
	int quick = 0, opt;

	while ((opt = getopt(argc, argv, "qs:")) != -1) {
		if (opt == 'q') {
			quick = 1;
		} else if (opt == 's') {
			seed = strtoul(optarg, NULL, 0);
		} else {
			fprintf(stderr, "usage: matmul_test [-q] [-s SEED] [dma] [dma-poll] [regs] [regs-poll]\n");
			return 2;
		}
	}
	for (; optind < argc; optind++) {
		unsigned int i = 0;

		while (i < MODES && strcmp(argv[optind], modes[i].name))
			i++;
		if (i == MODES) {
			fprintf(stderr, "matmul_test: unknown mode %s\n", argv[optind]);
			return 2;
		}
		selected |= 1u << i;
	}
	if (!selected)
		selected = (1u << MODES) - 1;
	random_state = seed * 2654435761u | 1;	/* anything but 0 */

	fd = open(DEVICE, O_RDWR);
	if (fd < 0) {
		perror(DEVICE);
		return 1;
	}
	if (ioctl(fd, MATMUL_IOC_INFO, &info)) {
		perror("MATMUL_IOC_INFO");
		return 1;
	}
	printf("accelerator %u.%u: %u x %u array, matrices up to %u x %u, features 0x%x\n",
	       info.version >> 8, info.version & 0xff, info.array_size, info.array_size,
	       info.max_dim, info.max_dim, info.features);

	if (quick) {
		for (int n = 1; n <= MAX_DIM; n++)
			check(n, n, n);
		for (int i = 0; i < 100; i++) {
			uint32_t r = random32() >> 8;

			check(1 + r % 16, 1 + (r >> 4) % 16, 1 + (r >> 8) % 16);
		}
	} else {
		for (int m = 1; m <= MAX_DIM; m++)
			for (int k = 1; k <= MAX_DIM; k++)
				for (int p = 1; p <= MAX_DIM; p++)
					check(m, k, p);
	}
	check_errors();
	measure();
	close(fd);
	if (wrong || failures) {
		printf("matmul_test: FAIL (seed %u): %u of %u products wrong, %u other errors\n",
		       (unsigned int)seed, wrong, products, failures);
		return 1;
	}
	printf("matmul_test: PASS (seed %u): %u products, all right\n", (unsigned int)seed, products);
	return 0;
}
