#!/usr/bin/env bash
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
# uproot.sh — free disk space on a Radicle seed node by blocking and
# deleting repositories in $RAD_HOME/storage.
#
# Selection is filter -> sort -> limit:
#   --over N / --max-size N      only repos larger than N
#   --by size|seeds|date         order (default: size, largest first)
#   --top N | --free-space N     how many to take (default: all that match)
#
# Sizes accept IEC suffixes (500M, 1.5G, 2GiB); a bare number means MiB.
# Repos are shown in a whiptail checklist: [*] = KEEP, [ ] = DELETE.
set -euo pipefail
shopt -s nullglob

SEED_USER=${SEED_USER:-seed}
RAD_HOME=${RAD_HOME:-/home/seed/.radicle}
export RAD_HOME
STORAGE="$RAD_HOME/storage"
LOG_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/uproot"
LOG_FILE="$LOG_DIR/deletions.log"
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/uproot"
DATE_CACHE="$CACHE_DIR/dates.tsv"
RID_RE='^z[1-9A-HJ-NP-Za-km-z]+$'
RAD=${RAD:-/usr/bin/rad}

PROG=${0##*/}
VERSION=0.5.0

die()  { printf '%s: error: %s\n' "$PROG" "$*" >&2; exit 1; }
warn() { printf '%s: warning: %s\n' "$PROG" "$*" >&2; }
info() { printf '%s\n' "$*" >&2; }

usage() {
	cat <<EOF
Usage: $PROG [--top N | --free-space N] [--over N] [--by size|seeds|date] [--verify]

Block and delete Radicle repositories from $STORAGE.

Filter:
  --over N         only consider repos larger than N
  --max-size N     same as --over N (kept for compatibility)
Order (candidates are taken from the top of this list):
  --by size        largest first (default)
  --by seeds       most other seeding nodes first (from 'rad node routing');
                   repos no other node announces come last
  --by date        oldest canonical HEAD commit first; unreadable HEADs last
                   (dates are cached in $DATE_CACHE)
                   --by-size, --by-seeds, --by-date are accepted too
Limit:
  --top N          take the first N repos
  --free-space N   take repos until at least N would be freed
                   (no limit: take every repo that passes --over)
Other:
  --verify         re-run du on storage after deleting for an exact total
                   (default: estimate from the initial scan, no extra walk)
  -h, --help       show this help
  -V, --version    show version and license (also: --license)

At least one of --over/--max-size, --top, --free-space is required.
Examples:
  $PROG --top 10 --by seeds --over 1G
  $PROG --free-space 20G --by date
  $PROG --over 5G

You get a checklist of candidates: Space toggles [*] = KEEP. With --top or
--free-space, kept repos are replaced by the next ones in order and the list
is shown again. Nothing is deleted until you confirm.

Environment: RAD_HOME (default /home/seed/.radicle), SEED_USER (default seed)
Deletion log: $LOG_FILE
EOF
}

# print the license from this file's own header (single copy, no drift)
version() {
	printf 'uproot v%s\n\n' "$VERSION"
	awk '/^# Copyright/ { f = 1 } f && !/^#/ { exit } f { sub(/^# ?/, ""); print } /OR IN CONNECTION/ { exit }' \
		"${BASH_SOURCE[0]}" 2>/dev/null || echo "See LICENSE.txt (ISC)."
}

# KiB -> human readable (1.2G)
hr() { numfmt --to=iec "$(( $1 * 1024 ))"; }

# "500M" / "1.5G" / "2GiB" / "500" (MiB) -> KiB, rounded up
parse_size_kib() {
	local v=${1^^} bytes
	[[ $v =~ ^[0-9.]+B$ ]] && die "invalid size '$1' (use K, M, G, T suffixes)"
	v=${v%IB}; v=${v%B}
	[[ $v =~ ^[0-9]+(\.[0-9]+)?$ ]] && v+=M
	[[ $v =~ ^[0-9]+(\.[0-9]+)?[KMGTP]$ ]] || die "invalid size '$1'"
	bytes=$(numfmt --from=iec "$v" 2>/dev/null) || die "invalid size '$1'"
	(( bytes > 0 )) || die "size must be greater than zero"
	echo $(( (bytes + 1023) / 1024 ))
}

# ---------------------------------------------------------------- arguments
LIMIT_MODE="" LIMIT_RAW="" LIMIT="" OVER_RAW="" OVER_OPT="" OVER="" BY="" VERIFY=0
set_limit() {
	[[ -z $LIMIT_MODE ]] || die "--$LIMIT_MODE and --$1 are mutually exclusive"
	[[ -n ${2:-} ]] || die "--$1 needs a value"
	LIMIT_MODE=$1 LIMIT_RAW=$2
}
set_over() {
	[[ -z $OVER_OPT ]] || die "--$OVER_OPT and --$1 are mutually exclusive"
	[[ -n ${2:-} ]] || die "--$1 needs a value"
	OVER_OPT=$1 OVER_RAW=$2
}
set_by() {
	case ${1:-} in size|seeds|date) ;; *) die "--by must be one of: size, seeds, date" ;; esac
	[[ -z $BY || $BY == "$1" ]] || die "conflicting orders: --by $BY and --by $1"
	BY=$1
}
while (( $# )); do
	case $1 in
		-h|--help) usage; exit 0 ;;
		-V|--version|--license) version; exit 0 ;;
		--verify) VERIFY=1; shift ;;
		--top|--free-space) set_limit "${1#--}" "${2:-}"; shift 2 ;;
		--top=*|--free-space=*) opt=${1%%=*}; set_limit "${opt#--}" "${1#*=}"; shift ;;
		--over|--max-size) set_over "${1#--}" "${2:-}"; shift 2 ;;
		--over=*|--max-size=*) opt=${1%%=*}; set_over "${opt#--}" "${1#*=}"; shift ;;
		--by) set_by "${2:-}"; shift 2 ;;
		--by=*) set_by "${1#*=}"; shift ;;
		--by-size|--by-seeds|--by-date) set_by "${1#--by-}"; shift ;;
		*) usage >&2; die "unknown argument '$1'" ;;
	esac
done
[[ -n $LIMIT_MODE || -n $OVER_OPT ]] || { usage >&2; die "need at least one of --top, --free-space, --over/--max-size"; }
BY=${BY:-size}

if [[ $LIMIT_MODE == top ]]; then
	[[ $LIMIT_RAW =~ ^[1-9][0-9]*$ ]] || die "--top needs a positive integer"
	LIMIT=$LIMIT_RAW
elif [[ $LIMIT_MODE == free-space ]]; then
	LIMIT=$(parse_size_kib "$LIMIT_RAW")
fi
[[ -n $OVER_OPT ]] && OVER=$(parse_size_kib "$OVER_RAW")

# ---------------------------------------------------------------- preflight
[[ $(id -un) == "$SEED_USER" ]] || die "must run as '$SEED_USER' (try: sudo -u $SEED_USER $0 ...)"
needed=("$RAD" whiptail numfmt flock du find stat)
[[ $BY == date ]] && needed+=(git)
for cmd in "${needed[@]}"; do
	command -v "$cmd" >/dev/null || die "required command not found: $cmd"
done
HAVE_JQ=1
command -v jq >/dev/null || { HAVE_JQ=0; warn "jq not found; repo names/descriptions will show as '?'"; }
[[ -d $STORAGE ]] || die "storage directory not found: $STORAGE"
{ : </dev/tty; } 2>/dev/null || die "an interactive terminal is required"

exec 9>"$RAD_HOME/.uproot.lock"
flock -n 9 || die "another $PROG is already running"

# Open the deletion log now, so an unusable log location fails before anything
# is blocked. Later write errors (e.g. disk full) are reported, not fatal.
{ mkdir -p -- "$LOG_DIR" && exec 8>>"$LOG_FILE"; } 2>/dev/null || die "cannot open deletion log $LOG_FILE"

# ---------------------------------------------------------------- scan
storage_kib() { du -sk -- "$STORAGE" | awk '{print $1}'; }

# One walk of the tree: du prints every top-level dir, then the storage total.
info "Scanning $STORAGE ..."
TOTAL_BEFORE=""
repo_lines=()
while IFS=$'\t' read -r size path; do
	if [[ $path == "$STORAGE" ]]; then
		TOTAL_BEFORE=$size
	elif [[ ${path##*/} =~ $RID_RE ]]; then
		repo_lines+=("$size ${path##*/}")
	fi
done < <(du -k --max-depth=1 -- "$STORAGE")
wait $! || die "du could not read all of $STORAGE (see above); fix ownership/permissions and retry"
[[ -n $TOTAL_BEFORE ]] || die "du did not report a total for $STORAGE"
(( ${#repo_lines[@]} )) || { info "No repositories found in $STORAGE."; exit 0; }

RIDS=()                 # sorted by size, largest first
declare -A SIZE_OF=()   # rid -> KiB
while read -r size rid; do
	RIDS+=("$rid")
	SIZE_OF[$rid]=$size
done < <(printf '%s\n' "${repo_lines[@]}" | sort -rn -k1,1)

info "Found ${#RIDS[@]} repositories, $(hr "$TOTAL_BEFORE") total."

# ---------------------------------------------------------------- filter
ORDER=()   # candidates in priority order; starts as size-desc, filtered by --over
for rid in "${RIDS[@]}"; do
	if [[ -z $OVER ]] || (( SIZE_OF[$rid] > OVER )); then ORDER+=("$rid"); fi
done
if [[ -n $OVER ]]; then info "${#ORDER[@]} repositories are larger than $(hr "$OVER")."; fi

# ---------------------------------------------------------------- seeds
# One 'rad node routing' call for the whole table. Each line holding a repo id
# and a node id (z6Mk...) is one (repo, node) pair; our own node is not counted.
declare -A SEEDS=()
load_seeds() {
	local self out rid n
	self=$("$RAD" self --nid 2>/dev/null) || { self=""; warn "could not read own NID; it will be counted as a seed"; }
	self=${self//[[:space:]]/}
	info "Reading routing table ..."
	out=$("$RAD" node routing 2>&1) || die "'rad node routing' failed: ${out//$'\n'/ }"
	while read -r rid n; do
		SEEDS[$rid]=$n
	done < <(awk -v self="$self" '
		{
			n = split($0, t, /[^1-9A-HJ-NP-Za-km-z]+/); rid = ""; nid = ""
			for (i = 1; i <= n; i++) {
				if (t[i] ~ /^z6Mk/ && length(t[i]) > 40) nid = t[i]
				else if (t[i] ~ /^z/ && length(t[i]) >= 20) rid = t[i]
			}
			if (rid == "" || nid == "" || nid == self) next
			if (!seen[rid SUBSEP nid]++) c[rid]++
		}
		END { for (r in c) print r, c[r] }' <<<"$out")
	info "Routing table: ${#SEEDS[@]} repositories announced by other nodes."
}

# ---------------------------------------------------------------- dates
# Canonical HEAD commit date per repo, cached by the mtime of the file that
# holds HEAD's ref (loose ref or packed-refs). One batched stat for all repos;
# git runs only for repos whose ref changed since the last run.
declare -A DATE_OF=()   # rid -> epoch, or "-" if unreadable
load_dates() {
	local rid d head ref f stamp mtime path epoch total=${#ORDER[@]} done_n=0 hits=0 misses=0
	declare -A c_stamp=() c_date=() stamp_file=() stamp_ref=() mtime_of=()
	if [[ -r $DATE_CACHE ]]; then
		while IFS=$'\t' read -r rid stamp epoch; do
			c_stamp[$rid]=$stamp c_date[$rid]=$epoch
		done <"$DATE_CACHE"
	fi
	for rid in "${ORDER[@]}"; do
		d=$STORAGE/$rid; f=$d/HEAD; ref=""
		if [[ -r $d/HEAD ]] && IFS= read -r head <"$d/HEAD" && [[ $head == "ref: "* ]]; then
			ref=${head#ref: }
			if [[ -f $d/$ref ]]; then f=$d/$ref; else f=$d/packed-refs; fi
		fi
		stamp_file[$rid]=$f stamp_ref[$rid]=${ref:-HEAD}
	done
	while IFS=$'\t' read -r mtime path; do
		mtime_of[$path]=$mtime
	done < <(printf '%s\0' "${stamp_file[@]}" | xargs -0 -r stat -c $'%Y\t%n' -- 2>/dev/null || true)

	info "Reading HEAD commit dates for $total repositories ..."
	for rid in "${ORDER[@]}"; do
		f=${stamp_file[$rid]}
		# key includes HEAD's ref name: switching HEAD between packed branches leaves packed-refs untouched
		stamp="${mtime_of[$f]:-0}:${f#"$STORAGE/$rid/"}:${stamp_ref[$rid]}"
		if [[ ${c_stamp[$rid]:-} == "$stamp" ]]; then
			DATE_OF[$rid]=${c_date[$rid]}; hits=$(( hits + 1 ))
		else
			epoch=$(git --git-dir="$STORAGE/$rid" log -1 --format=%ct HEAD 2>/dev/null) || epoch=""
			[[ $epoch =~ ^[0-9]+$ ]] || epoch="-"
			DATE_OF[$rid]=$epoch; misses=$(( misses + 1 ))
			c_stamp[$rid]=$stamp c_date[$rid]=$epoch
		fi
		done_n=$(( done_n + 1 ))
		if (( done_n % 200 == 0 )); then info "  dates: $done_n/$total ($hits cached)"; fi
	done
	info "  dates: $total/$total ($hits cached, $misses read)"

	# The cache is an optimisation: failing to write it (e.g. disk full) must not stop the run.
	local tmp=""
	if mkdir -p -- "$CACHE_DIR" 2>/dev/null && tmp=$(mktemp "$DATE_CACHE.XXXXXX" 2>/dev/null) \
		&& (for rid in "${!c_stamp[@]}"; do
			if [[ -n ${SIZE_OF[$rid]+x} ]]; then printf '%s\t%s\t%s\n' "$rid" "${c_stamp[$rid]}" "${c_date[$rid]}" || exit 1; fi
		done) 2>/dev/null >"$tmp" \
		&& mv -f -- "$tmp" "$DATE_CACHE" 2>/dev/null; then
		:
	else
		[[ -n $tmp ]] && rm -f -- "$tmp"
		warn "could not update date cache $DATE_CACHE"
	fi
}

# ---------------------------------------------------------------- sort
if (( ${#ORDER[@]} )); then
	case $BY in
		seeds)
			load_seeds
			mapfile -t ORDER < <(for r in "${ORDER[@]}"; do echo "${SEEDS[$r]:-0} ${SIZE_OF[$r]} $r"; done \
				| sort -k1,1nr -k2,2nr | awk '{print $3}') ;;
		date)
			load_dates
			mapfile -t ORDER < <(for r in "${ORDER[@]}"; do
					e=${DATE_OF[$r]}; [[ $e == - ]] && e=9999999999
					echo "$e ${SIZE_OF[$r]} $r"
				done | sort -k1,1n -k2,2nr | awk '{print $3}') ;;
	esac
fi

# Short label for the active sort key, shown in the picker and confirm table.
sort_label() {
	case $BY in
		seeds) echo "${SEEDS[$1]:-0} seeds" ;;
		date)  if [[ ${DATE_OF[$1]} == - ]]; then echo "HEAD ?"; else echo "HEAD $(date -d "@${DATE_OF[$1]}" +%F)"; fi ;;
		*)     echo "" ;;
	esac
}

# ---------------------------------------------------------------- metadata
declare -A M_NAME=() M_DESC=() M_DELS=() M_MOD=()
load_meta() {
	local rid=$1 out ts name="?" desc="" dels="?" mod="?"
	[[ -n ${M_NAME[$rid]+x} ]] && return 0
	if (( HAVE_JQ )) && out=$(timeout 15 "$RAD" inspect "rad:$rid" --payload 2>/dev/null); then
		name=$(jq -r '.["xyz.radicle.project"].name // "?" | gsub("[\\n\\r\\t]"; " ")' <<<"$out" 2>/dev/null) || name="?"
		desc=$(jq -r '.["xyz.radicle.project"].description // "" | gsub("[\\n\\r\\t]"; " ")' <<<"$out" 2>/dev/null) || desc=""
	fi
	if out=$(timeout 15 "$RAD" inspect "rad:$rid" --delegates 2>/dev/null); then
		dels=$(grep -c . <<<"$out" || true)
	fi
	ts=$(find "$STORAGE/$rid/refs" "$STORAGE/$rid/packed-refs" -printf '%T@\n' 2>/dev/null \
		| sort -rn | head -n1 | cut -d. -f1) || true
	[[ -n $ts ]] && mod=$(date -d "@$ts" +%F)
	(( ${#desc} > 40 )) && desc="${desc:0:39}..."
	M_NAME[$rid]=${name:-?} M_DESC[$rid]=$desc M_DELS[$rid]=$dels M_MOD[$rid]=$mod
}

# ---------------------------------------------------------------- selection
declare -A KEEP=()
CAND=()
select_candidates() {
	local rid sum=0 n=0
	CAND=()
	for rid in "${ORDER[@]}"; do
		[[ -n ${KEEP[$rid]+x} ]] && continue
		case $LIMIT_MODE in
			top)
				if (( n >= LIMIT )); then break; fi
				CAND+=("$rid"); n=$(( n + 1 )) ;;
			free-space)
				if (( sum >= LIMIT )); then break; fi
				CAND+=("$rid"); sum=$(( sum + SIZE_OF[$rid] )) ;;
			*)  CAND+=("$rid") ;;
		esac
	done
}

sum_kib() { local r s=0; for r in "$@"; do s=$(( s + SIZE_OF[$r] )); done; echo "$s"; }

case $LIMIT_MODE in
	top)        MODE_DESC="delete the top $LIMIT repos" ;;
	free-space) MODE_DESC="free at least $(hr "$LIMIT")" ;;
	*)          MODE_DESC="delete all repos" ;;
esac
[[ -n $OVER ]] && MODE_DESC+=" larger than $(hr "$OVER")"
case $BY in
	size)  MODE_DESC+=", largest first" ;;
	seeds) MODE_DESC+=", most-seeded first" ;;
	date)  MODE_DESC+=", oldest HEAD first" ;;
esac

# ---------------------------------------------------------------- picker
while :; do
	select_candidates
	if (( ${#CAND[@]} == 0 && ${#KEEP[@]} == 0 )); then
		info "Nothing matches: $MODE_DESC."
		exit 0
	fi

	declare -A IS_CAND=()
	for r in "${CAND[@]}"; do IS_CAND[$r]=1; done

	shown=()
	for r in "${ORDER[@]}"; do
		if [[ -n ${KEEP[$r]+x} || -n ${IS_CAND[$r]+x} ]]; then shown+=("$r"); fi
	done
	info "Reading metadata for ${#shown[@]} repositories ..."

	rows=$(tput lines 2>/dev/null || echo 24); cols=$(tput cols 2>/dev/null || echo 80)
	h=$(( rows - 2 )); w=$(( cols - 4 )); (( h > 30 )) && h=30
	list_h=$(( h - 9 )); (( list_h < 3 )) && list_h=3
	item_w=$(( w - 12 ))

	args=()
	for r in "${shown[@]}"; do
		load_meta "$r"
		item="${M_NAME[$r]} ($(hr "${SIZE_OF[$r]}")) - rad:$r"
		key=$(sort_label "$r"); if [[ -n $key ]]; then item+=" | $key"; fi
		item+=" | ${M_DELS[$r]} del | ${M_MOD[$r]}"
		if [[ -n ${M_DESC[$r]} ]]; then item+=" | ${M_DESC[$r]}"; fi
		if (( ${#item} > item_w )); then item="${item:0:item_w-3}..."; fi
		status=OFF; [[ -n ${KEEP[$r]+x} ]] && status=ON
		args+=("$r" "$item" "$status")
	done

	cand_kib=$(sum_kib "${CAND[@]}")
	text="Goal: $MODE_DESC.  Storage: $(hr "$TOTAL_BEFORE").
Unchecked repos will be BLOCKED and DELETED ($(hr "$cand_kib") from ${#CAND[@]} repos).
SPACE marks [*] = KEEP.  ENTER = continue.  ESC = abort."

	if ! picked=$(whiptail --title "uproot" --notags --separate-output \
			--checklist -- "$text" "$h" "$w" "$list_h" "${args[@]}" 3>&1 1>&2 2>&3); then
		info "Aborted. Nothing was deleted."
		exit 1
	fi

	declare -A NEW_KEEP=()
	while IFS= read -r r; do if [[ -n $r ]]; then NEW_KEEP[$r]=1; fi; done <<<"$picked"

	changed=0
	(( ${#NEW_KEEP[@]} != ${#KEEP[@]} )) && changed=1
	for r in "${!NEW_KEEP[@]}"; do if [[ -z ${KEEP[$r]+x} ]]; then changed=1; fi; done

	KEEP=()
	for r in "${!NEW_KEEP[@]}"; do KEEP[$r]=1; done
	unset NEW_KEEP IS_CAND

	# Without a limit the set is fixed: no top-up. Otherwise re-show until stable.
	if [[ -z $LIMIT_MODE || $changed == 0 ]]; then break; fi
done

select_candidates
DELETE=("${CAND[@]}")
if (( ${#DELETE[@]} == 0 )); then
	info "All candidates kept. Nothing to delete."
	exit 0
fi

# ---------------------------------------------------------------- confirm
del_kib=$(sum_kib "${DELETE[@]}")
printf '\nRepositories to BLOCK and DELETE:\n\n'
printf '  %8s  %-48s  %-16s %s\n' SIZE RID "$( [[ $BY == size ]] || echo "${BY^^}")" NAME
for r in "${DELETE[@]}"; do
	load_meta "$r"
	printf '  %8s  %-48s  %-16s %s\n' "$(hr "${SIZE_OF[$r]}")" "rad:$r" "$(sort_label "$r")" "${M_NAME[$r]}"
done
if (( ${#KEEP[@]} )); then
	printf '\nKept (%d): ' "${#KEEP[@]}"
	for r in "${!KEEP[@]}"; do printf '%s ' "${M_NAME[$r]:-$r}"; done
	printf '\n'
fi
printf '\n  Repos to delete:  %d\n' "${#DELETE[@]}"
printf '  Space to free:    %s\n' "$(hr "$del_kib")"
printf '  Storage now:      %s\n' "$(hr "$TOTAL_BEFORE")"
printf '  Storage after:    ~%s\n' "$(hr $(( TOTAL_BEFORE - del_kib )))"
if [[ $LIMIT_MODE == free-space ]] && (( del_kib < LIMIT )); then
	printf '  WARNING: only %s of the requested %s can be freed.\n' "$(hr "$del_kib")" "$(hr "$LIMIT")"
fi
printf '\n'
read -r -p "Proceed? [y/N] " ans </dev/tty
[[ $ans =~ ^[Yy]([Ee][Ss])?$ ]] || { info "Aborted. Nothing was deleted."; exit 1; }

# ---------------------------------------------------------------- execute
FAILED=()
BLOCKED=()
info ""
info "Phase 1/2: blocking ${#DELETE[@]} repos ..."
for r in "${DELETE[@]}"; do
	if out=$("$RAD" block "rad:$r" 2>&1); then
		BLOCKED+=("$r")
		info "  blocked  rad:$r"
	else
		FAILED+=("rad:$r: rad block failed: ${out//$'\n'/ }")
		info "  FAILED   rad:$r (will not delete)"
	fi
done

storage_real=$(realpath -e -- "$STORAGE")
DELETED=0 DELETED_KIB=0
info "Phase 2/2: deleting ${#BLOCKED[@]} repos ..."
for r in "${BLOCKED[@]}"; do
	target=$(realpath -e -- "$STORAGE/$r" 2>/dev/null) || { FAILED+=("rad:$r: directory vanished"); continue; }
	if [[ ! ${r} =~ $RID_RE || $target != "$storage_real/$r" ]]; then
		FAILED+=("rad:$r: refusing to delete unexpected path $target")
		continue
	fi
	if rm -rf --one-file-system -- "$target"; then
		DELETED=$(( DELETED + 1 ))
		DELETED_KIB=$(( DELETED_KIB + SIZE_OF[$r] ))
		printf '%s\trad:%s\t%s\t%s\n' "$(date -Is)" "$r" "${M_NAME[$r]:-?}" "${SIZE_OF[$r]}" >&8 2>/dev/null \
			|| FAILED+=("rad:$r: deleted, but could not write to $LOG_FILE")
		info "  deleted  rad:$r ($(hr "${SIZE_OF[$r]}"))"
	else
		FAILED+=("rad:$r: rm failed")
	fi
done

# ---------------------------------------------------------------- report
if (( VERIFY )); then
	info "Measuring $STORAGE again (--verify) ..."
	TOTAL_AFTER=$(storage_kib)
	freed=$(( TOTAL_BEFORE - TOTAL_AFTER ))
	(( freed < 0 )) && freed=0
	approx=""
else
	freed=$DELETED_KIB
	TOTAL_AFTER=$(( TOTAL_BEFORE - freed ))
	approx="~"
fi
printf '\nDone. Deleted %d of %d repos.\n' "$DELETED" "${#DELETE[@]}"
printf '  Storage before:  %s\n' "$(hr "$TOTAL_BEFORE")"
printf '  Storage after:   %s%s\n' "$approx" "$(hr "$TOTAL_AFTER")"
printf '  Freed:           %s%s\n' "$approx" "$(hr "$freed")"
[[ -n $approx ]] && printf '  (estimated from the initial scan; use --verify to re-measure)\n'
printf '  Log:             %s\n' "$LOG_FILE"
if (( ${#FAILED[@]} )); then
	printf '\nFailures:\n'
	printf '  %s\n' "${FAILED[@]}"
	exit 2
fi
