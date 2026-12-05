#!/bin/bash
# Root-only helper for measure.py --ghz-file.
# Usage: sudo PowerMode/Benchmark/ghz_sampler.sh [output] [samples]
set -u
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
out=${1:-/tmp/atb_cpu_ghz}
samples=${2:-3600}
trap 'rm -f -- "$out.tmp"' EXIT
for ((i = 0; i < samples; i++)); do
    /usr/bin/powermetrics --samplers cpu_power -n 1 -i 1000 2>/dev/null |
        /usr/bin/awk '/System Average frequency as fraction/{gsub(/[^0-9.]/, "", $(NF-1)); printf "%.2f\n", $(NF-1) / 1000; exit}' \
        > "$out.tmp"
    mv -f -- "$out.tmp" "$out"
done
