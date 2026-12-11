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
# Needs root (it runs uproot.sh as user 'seed' via runuser), so run it in a
# throwaway debian:stable container, see README. Every fixture, log, command
# wrapper, and uproot state/cache file lives under a fresh temporary directory;
# outside it, the suite only installs missing packages and creates 'seed'.
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
UPROOT=$HERE/uproot.sh
[[ $(id -u) == 0 ]] || { echo "run.sh: must run as root, in a throwaway container (see README)" >&2; exit 1; }
missing=()
for c in whiptail jq expect shellcheck git; do command -v "$c" >/dev/null || missing+=("$c"); done
if (( ${#missing[@]} )); then
	export DEBIAN_FRONTEND=noninteractive
	apt-get update -qq >/dev/null && apt-get install -y -qq "${missing[@]}" >/dev/null 2>&1 || { echo "apt failed"; exit 1; }
fi
id seed >/dev/null 2>&1 || useradd -m seed
T=$(mktemp -d /tmp/uproot-test.XXXXXX) || exit 1
trap 'rm -rf -- "$T"' EXIT
export UPROOT UPROOT_TEST_DIR=$T RAD=$T/bin/rad RAD_HOME=$T/radicle \
	XDG_STATE_HOME=$T/state XDG_CACHE_HOME=$T/cache PATH=$T/bin:$PATH
mkdir "$T/bin"
install -m755 "$HERE/test/rad-stub" "$RAD"
for c in du git; do   # log every call, then run the real command
	printf '#!/bin/sh\necho "%s $*" >> "%s/%s.log"\nexec /usr/bin/%s "$@"\n' "$c" "$T" "$c" "$c" > "$T/bin/$c"; chmod 755 "$T/bin/$c"
done
S=$RAD_HOME/storage
LOG=$XDG_STATE_HOME/uproot/deletions.log
CACHE=$XDG_CACHE_HOME/uproot/dates.tsv
PASS=0 FAIL=0
L=(A B C D E F G H J K)       # A=50M, B=45M ... K=5M
declare -A YEAR=([A]=2025 [B]=2019 [C]=2024 [D]=2018 [E]=2023 [F]=2017 [G]=2022 [H]=2021 [J]=2020 [K]="")
rid() { echo "zTest${1}abcdefghijkmnopqrstuvwxyz12"; }

reset() {
	rm -rf -- "${RAD_HOME:?}" "${XDG_STATE_HOME:?}" "${XDG_CACHE_HOME:?}" "$T/rad-calls.log" "$T/blocked.list" "$T/du.log"
	mkdir -p "$S"
	local i=0
	for l in "${L[@]}"; do
		d=$S/$(rid "$l"); /usr/bin/git init -q --bare -b main "$d"; : > "$d/packed-refs"
		if [[ -n ${YEAR[$l]} ]]; then   # one commit at a fixed date; K has no commit (unreadable HEAD)
			t=$(/usr/bin/git --git-dir="$d" mktree </dev/null)
			c=$(GIT_AUTHOR_DATE="${YEAR[$l]}-06-01T00:00:00Z" GIT_COMMITTER_DATE="${YEAR[$l]}-06-01T00:00:00Z" \
				GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t \
				/usr/bin/git --git-dir="$d" commit-tree -m x "$t")
			/usr/bin/git --git-dir="$d" update-ref refs/heads/main "$c"
		fi
		head -c $(( (50 - i*5) * 1024 * 1024 - 48*1024 )) /dev/urandom > "$d/junk.bin"; i=$((i+1))
	done
	mkdir "$S/not-a-repo"; head -c 99M /dev/zero > "$S/not-a-repo/big"; echo hi > "$S/stray.txt"
	chown -R seed:seed "$T"
	rm -f "$T/git.log"
}
remaining() { local out=""; for l in "${L[@]}"; do [[ -d $S/$(rid "$l") ]] && out+=$l; done; echo "$out"; }
check() { # name expected_exit actual_exit expected_remaining
	local ok=1 r; r=$(remaining)
	[[ $2 == "$3" ]] || ok=0
	[[ $4 == "$r" ]] || ok=0
	[[ -d $S/not-a-repo && -f $S/stray.txt ]] || ok=0
	grep -q "ORDER VIOLATION" "$T/rad-calls.log" 2>/dev/null && ok=0
	if (( ok )); then echo "PASS  $1"; PASS=$((PASS+1)); else echo "FAIL  $1 (exit $3 want $2; remaining '$r' want '$4')"; FAIL=$((FAIL+1)); fi
}
drive() { expect "$HERE/test/drive.exp" "$@" > "$T/last.out" 2>&1; echo $?; }


reset; e=$(drive "" "--top 3" p y);                 check "--top 3 deletes A,B,C" 0 "$e" DEFGHJK
if [[ $(wc -l < $LOG) == 3 ]]; then echo "PASS  deletion log has 3 lines"; PASS=$((PASS+1)); else echo "FAIL  deletion log"; FAIL=$((FAIL+1)); fi
reset; e=$(drive "" "--top 3" p+ p y);              check "--top 3, keep A -> top-up deletes B,C,D" 0 "$e" AEFGHJK
reset; e=$(drive "" "--top 2" p+ pdown+ p y);       check "--top 2, keep A then B -> deletes C,D" 0 "$e" ABEFGHJK
reset; e=$(drive "" "--max-size 31M" p y);          check "--max-size 31M deletes A-D (E=30M+refs kept)" 0 "$e" EFGHJK
reset; e=$(drive "" "--max-size 31M" p+ y);         check "--max-size 31M, keep A -> no top-up" 0 "$e" AEFGHJK
reset; e=$(drive "" "--free-space 100" p y);        check "--free-space 100 (MiB) deletes A,B,C" 0 "$e" DEFGHJK
reset; e=$(drive "" "--free-space=0.09G" p y);      check "--free-space=0.09G deletes A,B" 0 "$e" CDEFGHJK
reset; e=$(drive "" "--free-space 2G" p y);         check "--free-space 2G deletes all (shortfall)" 0 "$e" ""
if grep -q "WARNING: only" "$T/last.out"; then echo "PASS  shortfall warning shown"; PASS=$((PASS+1)); else echo "FAIL  shortfall warning"; FAIL=$((FAIL+1)); fi
reset; e=$(drive "" "--top 3" pesc);                check "Esc in picker aborts" 1 "$e" ABCDEFGHJK
reset; e=$(drive "" "--top 3" p n);                 check "answer n aborts" 1 "$e" ABCDEFGHJK
reset; e=$(drive "RAD_FAIL_BLOCK=$(rid B)" "--top 3" p y); check "block failure on B -> B kept, exit 2" 2 "$e" BDEFGHJK
reset; e=$(drive "" "--max-size 1G");               check "--max-size 1G: nothing matches" 0 "$e" ABCDEFGHJK
for a in "" "--top 3 --free-space 1G" "--over 1G --max-size 1G" "--by seeds" "--by bogus" "--top 3 --by size --by date" "--top 0" "--top x" "--max-size 5B" "--max-size abc" "--bogus" "--top"; do
	reset; e=$(drive "" "$a");                      check "bad args '$a' -> exit 1" 1 "$e" ABCDEFGHJK
done
reset; "$UPROOT" --top 1 >/dev/null 2>&1; check "running as root refused" 1 "$?" ABCDEFGHJK
reset; runuser -u seed -- flock "$RAD_HOME/.uproot.lock" sleep 5 & sleep 0.5
e=$(drive "" "--top 1"); grep -q "already running" "$T/last.out" && check "lock prevents concurrent run" 1 "$e" ABCDEFGHJK || check "lock prevents concurrent run" x "$e" ABCDEFGHJK; wait
ok() { if eval "$2"; then echo "PASS  $1"; PASS=$((PASS+1)); else echo "FAIL  $1"; FAIL=$((FAIL+1)); fi; }
kib() { /usr/bin/du -sk "$S" | cut -f1; }
hr() { numfmt --to=iec $(( $1 * 1024 )); }
reset; before=$(kib); e=$(drive "" "--top 3" p y); check "default run" 0 "$e" DEFGHJK
ok "default run: exactly 1 du walk" '[[ $(grep -c . "$T/du.log") == 1 ]]'
ok "default run: before total matches du -sk" 'grep -aq "Storage before:  $(hr $before)" "$T/last.out"'
ok "default run: after marked as estimate" 'grep -aq "Storage after:   ~" "$T/last.out"'
reset; e=$(drive "" "--top 3 --verify" p y); check "--verify run" 0 "$e" DEFGHJK
ok "--verify: exactly 2 du walks" '[[ $(grep -c . "$T/du.log") == 2 ]]'
ok "--verify: after total is exact" 'grep -aq "Storage after:   $(hr $(kib))\b" "$T/last.out"'
reset; e=$(drive "" "--verify"); check "--verify alone is a usage error" 1 "$e" ABCDEFGHJK
gitcalls() { cat "$T/git.log" 2>/dev/null | grep -c "log -1"; }
reset; e=$(drive "" "--top 3 --by seeds" p y);           check "--top 3 --by seeds deletes G6,B5,E4 (self not counted)" 0 "$e" ACDFHJK
ok "--by seeds: picker shows seed counts" 'grep -aq "6 seeds" "$T/last.out"'
ok "--by seeds: one routing call" '[[ $(grep -c "node routing" "$T/rad-calls.log") == 1 ]]'
reset; e=$(drive "" "--top 9 --by-seeds" p y);           check "--top 9 --by-seeds: 0-seed C,K sort last (K kept)" 0 "$e" K
reset; e=$(drive "" "--top 2 --by seeds --over 31M" p y); check "--top 2 --by seeds --over 31M deletes B5,D3 only" 0 "$e" ACEFGHJK
reset; e=$(drive "" "--top 3 --by date" p y);            check "--top 3 --by date deletes F2017,D2018,B2019" 0 "$e" ACEGHJK
ok "--by date: picker shows HEAD date" 'grep -aq "HEAD 2017-06-01" "$T/last.out"'
reset; e=$(drive "" "--top 9 --by=date" p y);            check "--top 9 --by=date: unreadable HEAD (K) sorts last" 0 "$e" K
reset; e=$(drive "" "--free-space 50M --by date" p y);   check "--free-space 50M --by date deletes F,D" 0 "$e" ABCEGHJK
reset; e=$(drive "" "--top 1 --by date --over 31M" p y); check "--top 1 --by date --over 31M deletes D" 0 "$e" ABCEFGHJK
ok "--over: dates read only for filtered repos" '[[ $(gitcalls) == 4 ]]'
reset; e=$(drive "" "--over 31M" p y);                   check "--over 31M alone == old --max-size" 0 "$e" EFGHJK
reset; e=$(drive "" "--top 3 --by seeds" p+ p y);        check "--by seeds top-up: keep G -> deletes B,E,D" 0 "$e" ACFGHJK
reset
e=$(drive "" "--top 1 --by date" pesc);  ok "cache: first run reads 10 dates" '[[ $(gitcalls) == 10 ]]'
rm -f "$T/git.log"; e=$(drive "" "--top 1 --by date" pesc); ok "cache: second run reads 0 dates" '[[ $(gitcalls) == 0 ]]'
touch -d "+1 minute" "$S/$(rid J)/refs/heads/main"
rm -f "$T/git.log"; e=$(drive "" "--top 1 --by date" pesc); ok "cache: changed ref re-reads exactly 1" '[[ $(gitcalls) == 1 ]]'
rm -f "$T/git.log"; e=$(drive "" "--top 1 --by date" p y);  check "cache: deletion with cached dates deletes F" 0 "$e" ABCDEGHJK
rm -f "$T/git.log"; e=$(drive "" "--top 1 --by date" pesc); ok "cache: deleted repo pruned from cache" '! grep -q "$(rid F)" "$CACHE" && [[ $(gitcalls) == 0 ]]'
# --- regressions
sg() { runuser -u seed -- "$@"; }
reset; e=$(drive "RAD_DASH_NAME=A" "--top 3" p+ p y);   check "option-like project name '-h' still shows picker" 0 "$e" AEFGHJK
reset; chmod 000 "$S/$(rid C)/refs"; e=$(drive "" "--top 3" p y); chmod 755 "$S/$(rid C)/refs"
check "unreadable subtree: du error aborts before picker" 1 "$e" ABCDEFGHJK
ok "unreadable subtree: error explained" 'grep -aq "du could not read all" "$T/last.out"'
reset; sg mkdir -p "$XDG_STATE_HOME"; sg touch "$XDG_STATE_HOME/uproot"; e=$(drive "" "--top 3" p y)
check "unusable log dir: abort before anything is blocked" 1 "$e" ABCDEFGHJK
ok "unusable log dir: no rad block call" '! grep -qs "^block" "$T/rad-calls.log"'
reset; sg mkdir -p "$XDG_STATE_HOME/uproot"; ln -s /dev/full "$LOG"; e=$(drive "" "--top 3" p y)
check "log write fails (ENOSPC): all deletions still run, exit 2" 2 "$e" DEFGHJK
ok "log write fails: each unlogged deletion reported" '[[ $(grep -ac "deleted, but could not write" "$T/last.out") == 3 ]]'
reset; sg mkdir -p "$XDG_CACHE_HOME"; sg touch "$XDG_CACHE_HOME/uproot"; e=$(drive "" "--top 3 --by date" p y)
check "unwritable date cache: warns and continues" 0 "$e" ACEGHJK
ok "unwritable date cache: warning shown" 'grep -aq "could not update date cache" "$T/last.out"'
reset; d=$S/$(rid A)
c=$(GIT_AUTHOR_DATE=2010-06-01T00:00:00Z GIT_COMMITTER_DATE=2010-06-01T00:00:00Z GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t \
	GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t sg /usr/bin/git --git-dir="$d" commit-tree -m old "$(sg /usr/bin/git --git-dir="$d" mktree </dev/null)")
sg /usr/bin/git --git-dir="$d" update-ref refs/heads/old "$c"; sg /usr/bin/git --git-dir="$d" pack-refs --all
e=$(drive "" "--top 1 --by date" pesc)                   # warm cache: A is 2025
sg /usr/bin/git --git-dir="$d" symbolic-ref HEAD refs/heads/old; touch -r "$d/packed-refs" "$d/HEAD"
rm -f "$T/git.log"; e=$(drive "" "--top 1 --by date" p y); check "cache: HEAD switched between packed branches -> A (2010) deleted" 0 "$e" BCDEFGHJK
ok "cache: switched HEAD re-read exactly 1" '[[ $(gitcalls) == 1 ]]'
hdr() { awk '/^# Copyright/ { f = 1 } f && !/^#/ { exit } f { sub(/^# ?/, ""); print } /OR IN CONNECTION/ { exit }' "$1"; }
for f in "$UPROOT" "$HERE"/test/*; do
	ok "license header in ${f#"$HERE"/} matches LICENSE.txt" 'diff -q <(hdr "$f") "$HERE/LICENSE.txt" >/dev/null'
done
ok "--version prints name, version and license" '[[ $("$UPROOT" --version | head -1) == "uproot v"* ]] && diff -q <("$UPROOT" -V | tail -n +3) "$HERE/LICENSE.txt" >/dev/null'
if shellcheck "$UPROOT"; then echo "PASS  shellcheck"; PASS=$((PASS+1)); else echo "FAIL  shellcheck"; FAIL=$((FAIL+1)); fi
ok "suite left the real seed paths alone" '[[ ! -e /home/seed/.radicle && ! -e /home/seed/.local/state/uproot && ! -e /home/seed/.cache/uproot && ! -e /usr/local/bin/du && ! -e /usr/local/bin/git ]]'
echo; echo "== $PASS passed, $FAIL failed"
(( FAIL == 0 ))   # exit status for CI
