#!/bin/sh
# SPDX-License-Identifier: GPL-2.0
#
# matmul_busy - the accelerator's test while other programs run (milestone 9).
#
#	matmul_busy [-q]
#
# The main program is matmul_test, which multiplies random matrices of every size by DMA (with -q:
# only some sizes). For as long as it runs, four others run next to it:
#
#	jobs1, jobs2	two more matmul_test with other matrices, so that three programs want the
#			accelerator at the same time
#	reader		reads a file again and again; its checksum must stay the same
#	writer		copies that file again and again; the copy must be equal
#
# The reader and the writer move data through the caches and the memory while the accelerator does
# the same. If a job touched anything but its own page, one of the checks would fail. The last line
# says PASS or FAIL, and so does the exit code.

file=/bin/busybox
dir=/tmp/matmul_busy.$$
mkdir "$dir" || exit 2
: > "$dir/go"			# the others stop when this is gone
: > "$dir/bad"			# a line for everything that went wrong

multiply() {			# NAME SEED
	n=0
	while [ -e "$dir/go" ]; do
		matmul_test -q -s $(($2 + n)) dma > "$dir/$1.out" 2>&1 ||
			sed "s/^/$1: /" "$dir/$1.out" >> "$dir/bad"
		n=$((n + 1))
	done
	echo $n > "$dir/$1"
}

reader() {
	n=0
	while [ -e "$dir/go" ]; do
		[ "$(md5sum < $file)" = "$sum" ] || echo "reader: another checksum" >> "$dir/bad"
		n=$((n + 1))
	done
	echo $n > "$dir/reader"
}

writer() {
	n=0
	while [ -e "$dir/go" ]; do
		cp $file "$dir/copy"
		cmp $file "$dir/copy" >> "$dir/bad" 2>&1
		rm "$dir/copy"
		n=$((n + 1))
	done
	echo $n > "$dir/writer"
}

interrupts() {
	awk '/matmul/ { print $2 }' /proc/interrupts
}

sum=$(md5sum < $file)
before=$(interrupts)
multiply jobs1 1000 &
multiply jobs2 2000 &
reader &
writer &
matmul_test "$@" dma || echo "the main test failed" >> "$dir/bad"
rm "$dir/go"
wait

echo "next to it: $(cat "$dir/jobs1") + $(cat "$dir/jobs2") quick tests," \
	"file read $(cat "$dir/reader") times, copied $(cat "$dir/writer") times"
echo "interrupts of the accelerator: $(($(interrupts) - before))"
if [ -s "$dir/bad" ]; then
	head -20 "$dir/bad"
	echo "matmul_busy: FAIL"
	result=1
else
	echo "matmul_busy: PASS"
	result=0
fi
rm -r "$dir"
exit $result
