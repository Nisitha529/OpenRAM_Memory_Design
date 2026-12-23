# L1 data cache: 512 B, direct-mapped, write-through
#   line = 4 x 32b = 128b, rows = 32 -> index 5b, offset 2b, tag 17b (+valid)
# Write-through: every store also goes to the L2, so the L2 always holds the latest
# data for instruction fetch (fence.i), the accelerator's DMA and, later, the page-table
# walker. The tags need no dirty bit, and there is nothing to flush.
total_size = 4096
word_size = 32
words_per_line = 4
address_size = 24          # word address: 64 MB of RAM (0x8000_0000 - 0x83FF_FFFF)
num_ways = 1
write_policy = "write-through"
# Byte write mask (wmask[3:0]) for sb / sh. OpenCache merges the masked bytes
# into the line it has read (read-modify-write in the controller), so the data
# array (sram_128x32_1r1w) itself needs no write mask.
write_size = 8

output_path = "/media/nisitha/My_Passport/MOODLE/OpenRAM_Project/OpenRAM_Memory_Design/cache/output/"
output_name = "l1d"
data_array_name = "sram_128x32_1r1w"
