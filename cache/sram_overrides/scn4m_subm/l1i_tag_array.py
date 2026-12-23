# With the default words_per_row = 1, the 18-bit tag array (64 MB of RAM, milestone 3)
# fails LVS at the top level (net mismatches), as l2_tag_array did at 20 bits. Two words
# per row changes the column layout and gives a clean macro.
words_per_row = 2
