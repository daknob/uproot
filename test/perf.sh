#!/bin/bash
#
# Copyright (c) 2026 Antonis Chariton <daknob@daknob.net>
#
# Permission to use, copy, modify, and distribute this software for any
# purpose with or without fee is hereby granted, provided that the above
# copyright notice and this permission notice appear in all copies.
#
# THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
# WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
# MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
# ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
# WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
# ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
# OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.
#
# Benchmarks the seed-counting awk program from uproot.sh (--by seeds) on a
# synthetic routing table of 104,213 rows (~5,000 repos x ~21 seeds), the
# size of a real one. Needs bash 4+ and awk: bash test/perf.sh
set -euo pipefail
UPROOT=${UPROOT:-$(dirname "$0")/../uproot.sh}
awk 'BEGIN{for(i=0;i<104213;i++){s=sprintf("│ rad:z12dPTxbQDyLdo8LYURqV%07d    z6MkfQqVpWaKWbdeyD1RXRmGoD1bHAR2hYW9pbj2kK9q%04d │", int(i/21), i%21); gsub(/0/,"o",s); print s}}' > /tmp/routing.txt
prog=$(sed -n "/done < <(awk -v self=\"\$self\" '/,/END { for (r in c)/p" "$UPROOT" | sed '1s/.*awk -v self="$self" .//; $s/'"'"' <<<.*//')
[[ $prog == *'END { for (r in c)'* ]] || { echo "perf.sh: could not extract the awk program from $UPROOT; update the sed patterns" >&2; exit 1; }
time { out=$(cat /tmp/routing.txt); declare -A S=(); while read -r r n; do S[$r]=$n; done < <(awk -v self=x "$prog" <<<"$out"); echo "repos: ${#S[@]}"; }
