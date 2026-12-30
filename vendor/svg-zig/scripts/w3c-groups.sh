#!/bin/sh
# Mean difference per group of the W3C suite, worst first. usage: w3c-groups.sh OUT_DIR
awk -F'\t' '{split($1, a, "-"); g = a[1]; if ($2 == "error" || $2 == "size") next; s[g] += $2; n[g]++}
    END { for (g in s) printf "%.1f %s (%d)\n", s[g] / n[g], g, n[g] }' "$1/results.tsv" | sort -rn
