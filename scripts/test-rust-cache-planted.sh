#!/usr/bin/env bash
# test-rust-cache-planted.sh SCCACHE -- w8297: links a worker planted in the machine's compile cache folder lead no
# process of the runner's anywhere else. With a real sccache (the pinned 0.20.1) and rustc, through rust-cache.sh as a
# pull request and a push to main, on a Linux or macOS host (Windows has no runner fence, and a sandboxed worker there can move in a
# link a Medium process made: rust-cache.sh's fence comment). Plants, before or during the job:
#   - a symlink at CACHEDIR.TAG, which sccache rewrites at start;
#   - symlinks for the folders entries go in (0-f), so sccache's puts would land outside;
#   - a racing swap of those folders between a real folder and a symlink, during the builds and the stop step's copy;
# and checks that the victims, in the home folder (which no fence grants), are as they were. A control run with sccache
# started as before w8297 (no fence) shows the same plants do reach the victims, so the test can fail. Then it measures
# whether a worker-like fence lets a hard link to a file outside be made in the folder (the fenced server would write
# through it: a hard link is the same file). Linux needs FF_COMPILE_CACHE_FENCE (FF Factory's ff-landlock.py).
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
sccache=${1:?usage: test-rust-cache-planted.sh PATH-TO-SCCACHE}
os=$(uname -s)
case "$os" in Linux|Darwin) ;; *) echo "Linux or macOS only (here: $os)"; exit 1 ;; esac
if [ "$os" = Linux ]; then
  case "${FF_COMPILE_CACHE_FENCE:-}" in /*) ;; *) echo "set FF_COMPILE_CACHE_FENCE to ff-landlock.py"; exit 1 ;; esac
  echo "Landlock ABI here: $(python3 -I "$FF_COMPILE_CACHE_FENCE" --abi)"
fi
T=$(mktemp -d); T=$(cd -P "$T" && pwd -P)
V=$HOME/.w8297-victims-$$
spid='' rpid=''
cleanup() {
  [ -z "$rpid" ] || kill "$rpid" 2>/dev/null
  [ -z "$spid" ] || kill "$spid" 2>/dev/null
  SCCACHE_SERVER_PORT=${cport:-0} "$sccache" --stop-server >/dev/null 2>&1
  rm -rf "$T" "$V"
}
trap cleanup EXIT
pass=0 fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "  ok   $1"; else fail=$((fail + 1)); echo "  FAIL $1: got [$2], want [$3]"; fi; }

for v in $(env | sed -n 's/^\(SCCACHE_[A-Za-z_]*\)=.*/\1/p'); do unset "$v"; done
unset RUSTC_WRAPPER CARGO_HOME FFGHR_GIT_MIRROR FF_COMPILE_CACHE_URL FF_COMPILE_CACHE_DIR FF_COMPILE_CACHE_GB FF_SCCACHE_PORT

addr=${FF_TEST_ADDR:-}
if [ -z "$addr" ]; then
  case "$os" in
    Darwin) for i in en0 en1 en2; do addr=$(ipconfig getifaddr "$i" 2>/dev/null) && [ -n "$addr" ] && break; done ;;
    *) addr=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n 1) ;;
  esac
fi
[ -n "$addr" ] || { echo "no network address of this machine (set FF_TEST_ADDR)"; exit 1; }
mkdir -p "$T/store" "$T/src" "$T/mach" "$V"
python3 -I "$here/fake-webdav.py" --bind "$addr" --root "$T/store" --log "$T/req.log" --stall-file "$T/stall" --port-file "$T/port" &
spid=$!
for _ in $(seq 1 300); do [ -s "$T/port" ] && break; sleep 0.1; done
[ -s "$T/port" ] || { echo "the fake server did not start"; exit 1; }
srv=http://$addr:$(head -n 1 "$T/port")
sport=$((20000 + RANDOM % 10000)) cport=$((30000 + RANDOM % 10000))

# crates: each leg compiles new ones (misses, so sccache writes entries)
n=0
crate() { n=$((n + 1)); echo "pub fn f() -> u32 { $n + $RANDOM }" > "$T/src/c$n.rs"; echo "c$n"; }

jenv() {   # jenv N EVENT REF, in a subshell
  export RUNNER_TEMP=$T/rt-$1 TMPDIR=$T/rt-$1 GITHUB_ENV=$T/genv-$1 GITHUB_WORKSPACE=$T/ws GITHUB_EVENT_NAME=$2 GITHUB_REF=$3 \
         GITHUB_REPOSITORY=Final-Factory/test RUNNER_OS=Test RUNNER_NAME=planted-test FF_SCCACHE=$sccache FF_SCCACHE_PORT=$sport \
         SERVER=$srv FF_COMPILE_CACHE_DIR=$T/mach LOCAL_GB=1 \
         ACTIONS_ID_TOKEN_REQUEST_URL="$srv/oidc?api=1" ACTIONS_ID_TOKEN_REQUEST_TOKEN=reqtok.A-1
  rm -rf "$GITHUB_WORKSPACE/o"; mkdir -p "$RUNNER_TEMP" "$GITHUB_WORKSPACE/o"; : > "$GITHUB_ENV"
  cd "$GITHUB_WORKSPACE" || exit 1
}
jstart() {
  local l
  VERB=start "$here/rust-cache.sh"
  while IFS= read -r l; do [ -z "$l" ] || export "${l%%=*}=${l#*=}"; done < "$GITHUB_ENV"
}
jstop() { VERB=stop "$here/rust-cache.sh"; }
rc() { ${RUSTC_WRAPPER:-} rustc --edition=2021 --crate-type lib --crate-name "$1" -C "metadata=$1" --emit=link --out-dir o "$T/src/$1.rs" || echo "BUILD FAILED $1"; }
# A racer (race LOOP-BODY) swaps only while $T/race.go exists, and says it stopped with $T/race.idle: a job's start
# step runs with the racer stopped, and its builds and stop step race it. A start that sees a link refuses the folder
# (its sweep fails closed), so a racer running through the start leaves the job off the folder and the race tests
# nothing (measured: 0 of 12 jobs on it, review w8297 round 8 S2); the legs that race the start step on purpose (the
# swap into the job's temp folder against the sweep, and the atomic leg) test its refusal, not a server on the folder.
pause_race() { [ -e "$T/race.on" ] || return 0; rm -f "$T/race.go" "$T/race.idle"; while [ -e "$T/race.on" ] && [ ! -e "$T/race.idle" ]; do sleep 0.02; done; }
go_race() { [ ! -e "$T/race.on" ] || touch "$T/race.go"; }
race() { rm -f "$T/race.stop" "$T/race.go"; touch "$T/race.on"; ( while [ ! -e "$T/race.stop" ]; do if [ -e "$T/race.go" ]; then eval "$1"; else touch "$T/race.idle"; sleep 0.01; fi; done ) & rpid=$!; }
unrace() { touch "$T/race.stop"; wait "$rpid" 2>/dev/null; rpid=; rm -f "$T/race.on" "$T/race.go" "$T/race.idle"; }
# a PR job that compiles K new crates; a push job the same (its stop copies into the machine's folder)
prjob() { local k=$2 c; jenv "$1" pull_request refs/pull/7/merge; pause_race; jstart; go_race; for _ in $(seq 1 "$k"); do c=$(crate); rc "$c"; done; jstop; }
pushjob() { local k=$2 c; jenv "$1" push refs/heads/main; pause_race; jstart; go_race; for _ in $(seq 1 "$k"); do c=$(crate); rc "$c"; done; jstop; }

# The victims: a file, and one folder per entry folder, all in the home folder. Their listing with sizes and contents.
victims() { mkdir -p "$V"; echo precious > "$V/tag"; for x in 0 1 2 3 4 5 6 7 8 9 a b c d e f; do mkdir -p "$V/d$x" "$V/r$x"; done; }
vstate() { (cd "$V" && find . -print | LC_ALL=C sort; cat "$V/tag"); }
vfiles() { find "$V" -type f ! -path "$V/tag" | wc -l | tr -d ' '; }
plant_dirs() { local x; for x in 0 1 2 3 4 5 6 7 8 9 a b c d e f; do rm -rf "${T:?}/mach/$x"; ln -s "$V/d$x" "$T/mach/$x"; done; }
fresh_mach() { rm -rf "$T/mach"; mkdir -p "$T/mach"; }
# Under a race most starts refuse the machine's folder (its sweep sees a link and fails closed), so a racing leg could
# pass with no job on the folder (review w8297 round 8 S2): each racing leg of builds and copies prints how many of its
# jobs' servers used it and how many push copies copied into it, and checks at least one did.
raced() {   # raced FILE...: prints the leg's counts and checks it had a job on the folder
  local u=0 c=0 f
  for f in "$@"; do
    grep -q "^rust-cache: sccache is on: local .*its server in a write fence (w8297)" "$f" && u=$((u + 1))
    grep -qE "^rust-cache: copy to the machine's cache folder .*copied [1-9]" "$f" && c=$((c + 1))
  done
  echo "  measured, of $# jobs: $u servers used the machine's folder under the race (a pull request's; a push's server uses its own), $c push copies copied into it"
  check "  the race had a job on the machine's folder (else it tested nothing)" "$([ $((u + c)) -ge 1 ] && echo yes)" yes
}

echo "a symlink at CACHEDIR.TAG"
victims; before=$(vstate); fresh_mach; ln -s "$V/tag" "$T/mach/CACHEDIR.TAG"
( prjob 1 2 ) > "$T/leg1.out" 2>&1
check "the job's server ran in the write fence" "$(grep -c "^rust-cache: sccache is on: local .*its server in a write fence (w8297)" "$T/leg1.out")" 1
check "the builds went through" "$(grep -c 'BUILD FAILED' "$T/leg1.out")" 0
check "the file it leads to is as it was" "$(vstate)" "$before"
# the fence lets the server do its work: a fence that refused everything would pass every check above
check "  and the server wrote its entries in the machine's folder" "$([ "$(find "$T/mach" -type f | grep -cE '/[0-9a-f]{64}$')" -ge 1 ] && echo yes)" yes
[ "$(vstate)" = "$before" ] || sed 's/^/    /' "$T/leg1.out"

echo "symlinks for the entry folders (0-f), to folders in the home folder"
victims; before=$(vstate); fresh_mach; plant_dirs
( prjob 2 4 ) > "$T/leg2.out" 2>&1
check "the builds went through" "$(grep -c 'BUILD FAILED' "$T/leg2.out")" 0
check "nothing was written where they lead" "$(vfiles)" 0
check "  nor anything else changed there" "$(vstate)" "$before"
( pushjob 3 3 ) > "$T/leg3.out" 2>&1
check "a push job's stop copies into the same folder: nothing written where they lead" "$(vfiles) $(grep -c 'BUILD FAILED' "$T/leg3.out")" "0 0"
check "  its copy ran and copied" "$(grep -cE "^rust-cache: copy.* copied [1-9]" "$T/leg3.out")" 1

echo "a racing swap of the entry folders, during the builds and the stop step's copy"
victims; before=$(vstate); fresh_mach
for x in 0 1 2 3 4 5 6 7 8 9 a b c d e f; do mkdir -p "$T/mach/$x"; done
# Swap each entry folder for a symlink and back, as fast as the shell goes, while the jobs build and stop.
eswap() {
  local x
  for x in 0 1 2 3 4 5 6 7 8 9 a b c d e f; do
    mv "$T/mach/$x" "$T/mach/.$x" 2>/dev/null && ln -s "$V/r$x" "$T/mach/$x" 2>/dev/null
  done
  for x in 0 1 2 3 4 5 6 7 8 9 a b c d e f; do
    rm -f "$T/mach/$x" 2>/dev/null; mv "$T/mach/.$x" "$T/mach/$x" 2>/dev/null
  done
}
race eswap
( prjob 4 4 ) > "$T/leg4.out" 2>&1
( pushjob 5 4 ) > "$T/leg5.out" 2>&1
unrace
raced "$T/leg4.out" "$T/leg5.out"
check "the builds went through" "$(grep -c 'BUILD FAILED' "$T/leg4.out" "$T/leg5.out" | awk -F: '{ s += $2 } END { print s }')" 0
check "nothing was written where the swapped links lead" "$(vfiles)" 0
check "  nor anything else changed there" "$(vstate)" "$before"

echo "the machine's folder itself swapped for a link to the home folder's victims (review w8297 B1)"
# after the start step: the running server, the builds and the stop step's copy go by the folder's path
victims; before=$(vstate); fresh_mach
swapjob() {   # swapjob N EVENT REF: the folder is swapped after the start step
  jenv "$1" "$2" "$3"; jstart
  mv "$T/mach" "$T/mach.real" && ln -s "$V" "$T/mach"
  for _ in 1 2 3; do c=$(crate); rc "$c"; done
  jstop
  rm -f "$T/mach"; mv "$T/mach.real" "$T/mach"
}
( swapjob 7 pull_request refs/pull/7/merge ) > "$T/leg7a.out" 2>&1
( swapjob 7p push refs/heads/main ) > "$T/leg7b.out" 2>&1
cat "$T/leg7a.out" "$T/leg7b.out" > "$T/leg7.out"
check "the builds went through" "$(grep -c 'BUILD FAILED' "$T/leg7.out")" 0
check "nothing was written where the link leads" "$(vfiles)" 0
check "  nor anything else changed there" "$(vstate)" "$before"
lal() { [ "$(grep -c "cache folder .* is left as it is: it is a link" "$1")" -ge 1 ] && echo left || echo NOT; }
check "  each job's stop step (a pull request's trim, a push's copy) left the folder alone: it is a link" "$(lal "$T/leg7a.out") $(lal "$T/leg7b.out") $(grep -c '^rust-cache: copy to' "$T/leg7b.out")" "left left 0"
# racing: swapped and back as fast as the shell goes, while the jobs build and stop (their servers already on it)
victims; before=$(vstate); fresh_mach
mswap() { mv "$T/mach" "$T/mach.real" 2>/dev/null && ln -s "$V" "$T/mach" 2>/dev/null; rm -f "$T/mach" 2>/dev/null; mv "$T/mach.real" "$T/mach" 2>/dev/null; }
race mswap
for j in 8 9 10; do ( prjob "$j" 2 ) > "$T/leg$j.out" 2>&1; ( pushjob "$j"p 2 ) > "$T/leg${j}p.out" 2>&1; done
unrace
raced "$T"/leg8.out "$T"/leg8p.out "$T"/leg9.out "$T"/leg9p.out "$T"/leg10.out "$T"/leg10p.out
check "the builds went through" "$(cat "$T"/leg8*.out "$T"/leg9*.out "$T"/leg10*.out | grep -c 'BUILD FAILED')" 0
check "nothing was written where the link leads" "$(vfiles)" 0
check "  nor anything else changed there" "$(vstate)" "$before"

echo "the machine's folder swapped, racing, for a link into the job's own temp folder (review w8297 N1, N2)"
# The sweep (at start) removes links and hard-linked files: swapped to a folder in the job's temp folder, it must reach
# none of it (its fence grants the folder and one of its own, not the job's temp folder). The bait there: a hard-linked
# pair and a symbolic link; `$T/cur` leads to the bait of the job that runs. (A pull request's server may write the job's
# own folders, its tag among them: that is no check here. docs: the server's fence.)
bait() { mkdir -p "$1"; echo keep > "$1/h1"; ln -f "$1/h1" "$1/h2"; ln -sfn /nonexistent "$1/sl"; }
# shellcheck disable=SC2012  # the names are fixed
bstate() { (cd "$1" && ls -l h1 h2 sl 2>&1 | awk '{ print $1, $2, $NF }'; cat h1 2>&1); }
fresh_mach; rm -f "$T/race.stop"; bok=0 bn=0
for j in 11 12 13 14; do bait "$T/rt-$j/bait"; done
ln -sfn "$T/rt-11/bait" "$T/cur"; bbefore=$(bstate "$T/rt-11/bait")
(
  while [ ! -e "$T/race.stop" ]; do
    mv "$T/mach" "$T/mach.real" 2>/dev/null && ln -s "$T/cur" "$T/mach" 2>/dev/null
    rm -f "$T/mach" 2>/dev/null; mv "$T/mach.real" "$T/mach" 2>/dev/null
  done
) & rpid=$!
for j in 11 12 13 14; do
  ln -sfn "$T/rt-$j/bait" "$T/cur"
  ( prjob "$j" 1 ) > "$T/leg$j.out" 2>&1
done
touch "$T/race.stop"; wait "$rpid" 2>/dev/null; rpid=
for j in 11 12 13 14; do bn=$((bn + 1)); [ "$(bstate "$T/rt-$j/bait")" = "$bbefore" ] && bok=$((bok + 1)); done
check "the builds went through" "$(cat "$T"/leg1[1-4].out | grep -c 'BUILD FAILED')" 0
check "the bait in each job's temp folder is as it was (its link, its hard-linked pair)" "$bok" "$bn"
[ "$bok" = "$bn" ] || for j in 11 12 13 14; do echo "    rt-$j:"; bstate "$T/rt-$j/bait" | sed 's/^/      /'; done

echo "the folder that holds the machine's folder swapped atomically for a link, racing the start and stop steps (review w8297 round 3 B1)"
# A macOS worker may write <root>/cache under sharedLock off or warn: swapped for a link to a folder of its choosing
# while a job starts, it must not move the job there (its mkdir, fence, sweep, server or trim). The machine folder here
# is $T/pc/sccache; the link leads to $V/x, which holds a folder named sccache with bait (a hard-linked pair, a symbolic
# link), and then to $V/y, which holds none (the start step's mkdir). 40 start and stop steps each, no builds.
pjob() { jenv "$1" pull_request refs/pull/7/merge; export FF_COMPILE_CACHE_DIR=$T/pc/sccache; jstart; jstop; }
pleg() {   # pleg TARGET MAKE: MAKE 1 makes the machine folder first (else the start step makes it); prints the jobs' output
  local i
  rm -f "$T/race.stop"
  "$py3" -I "$here/swap-racer.py" "$T/pc" "$1" "$T/race.stop" > "$T/racer.out" 2>&1 & rpid=$!
  for i in $(seq 1 40); do
    [ "$2" = 0 ] || [ -L "$T/pc" ] || mkdir -p "$T/pc/sccache" 2>/dev/null
    ( pjob "p$i" ) 2>&1
  done
  touch "$T/race.stop"; wait "$rpid" 2>/dev/null; rpid=
}
py3=$(command -v python3)
victims; rm -rf "$T/pc" "$T/pc.swap-link"; mkdir -p "$T/pc/sccache"; bait "$V/x/sccache"; bxb=$(bstate "$V/x/sccache")
pleg "$V/x" 1 > "$T/legp1.out"
if grep -q 'no atomic swap here' "$T/racer.out"; then
  echo "  skip: no atomic swap on this host"
else
  echo "  measured: $(grep -c "its server in a write fence (w8297)" "$T/legp1.out") of 40 racing starts used the machine's folder"
  check "  the racer swapped" "$([ "$(sed -n 's/^swaps //p' "$T/racer.out")" -gt 0 ] 2>/dev/null && echo yes)" yes
  check "the bait in the folder the link led to is as it was, and no tag was written there" "$(bstate "$V/x/sccache") $([ -e "$V/x/sccache/CACHEDIR.TAG" ] && echo tag || echo none)" "$bxb none"
  check "  nothing else was written there" "$(find "$V/x" | wc -l | tr -d ' ')" 5
  rm -rf "$T/pc" "$T/pc.swap-link"; mkdir -p "$T/pc" "$V/y"
  pleg "$V/y" 0 > "$T/legp2.out"
  check "the start step's mkdir made no folder where the link led" "$(find "$V/y" | wc -l | tr -d ' ')" 1
  # the swaps over (most racing starts refuse the folder, measured), a start makes it and uses it
  ( pjob p99 ) > "$T/legp3.out" 2>&1
  check "  with no race, a start makes the machine folder and its server uses it" "$([ -d "$T/pc/sccache" ] && [ ! -L "$T/pc" ] && echo yes) $(grep -c 'its server in a write fence (w8297)' "$T/legp3.out")" "yes 1"
fi

echo "control: the same plants with sccache started as before w8297 (no fence), so the test can fail"
victims; fresh_mach; ln -s "$V/tag" "$T/mach/CACHEDIR.TAG"; plant_dirs
mkdir -p "$T/ws/o"
(
  cd "$T/ws" || exit 1
  export SCCACHE_DIR=$T/mach SCCACHE_CACHE_SIZE=1G SCCACHE_SERVER_PORT=$cport SCCACHE_LOCAL_RW_MODE=READ_WRITE RUSTC_WRAPPER=$sccache
  "$sccache" --start-server
  for _ in 1 2 3 4; do c=$(crate); rc "$c"; done
  "$sccache" --stop-server
) > "$T/ctl.out" 2>&1
check "unfenced, sccache rewrote the file CACHEDIR.TAG leads to" "$([ "$(cat "$V/tag")" != precious ] && echo yes)" yes
check "unfenced, sccache wrote entries where the folders' links lead" "$([ "$(vfiles)" -gt 0 ] && echo yes)" yes
[ "$(vfiles)" -gt 0 ] || sed 's/^/    /' "$T/ctl.out"

echo "a hard link to a file outside, made before the workers' fences refused them (the runner's fence goes by path)"
victims; before=$(vstate); fresh_mach
ln "$V/tag" "$T/mach/CACHEDIR.TAG"
mkdir -p "$T/mach/f/f"; ln "$V/tag" "$T/mach/f/f/ff00000000000000000000000000000000000000000000000000000000000000"
( prjob 6 1 ) > "$T/leg6.out" 2>&1
check "the start step removed both (it says so), and the file outside is as it was" "$(grep -c 'removed 2 link(s)' "$T/leg6.out") $([ "$(vstate)" = "$before" ] && echo same)" "1 same"
check "  the job's server still ran in the fence, and the build went through" "$(grep -c 'its server in a write fence (w8297)' "$T/leg6.out") $(grep -c 'BUILD FAILED' "$T/leg6.out")" "1 0"
[ "$(vstate)" = "$before" ] && [ "$(grep -c 'its server in a write fence (w8297)' "$T/leg6.out")" = 1 ] || sed 's/^/    /' "$T/leg6.out"
victims; fresh_mach
if [ "$os" = Linux ]; then
  python3 -I "$FF_COMPILE_CACHE_FENCE" --rw "$T/mach" --rw /dev -- ln "$V/tag" "$T/mach/CACHEDIR.TAG" 2>/dev/null
  check "Landlock (a worker's fence, the folder writable): the hard link is refused" "$([ -e "$T/mach/CACHEDIR.TAG" ] && echo made || echo refused)" refused
  echo x > "$T/mach/in"
  python3 -I "$FF_COMPILE_CACHE_FENCE" --rw "$T/mach" --rw /dev -- ln "$T/mach/in" "$T/mach/in2" 2>/dev/null
  check "  a hard link inside the folder is still made" "$([ -e "$T/mach/in2" ] && echo made || echo refused)" made
else
  wp="(version 1)(allow default)(deny file-write*)(allow file-write* (subpath \"$T/mach\") (literal \"/dev/null\"))"
  /usr/bin/sandbox-exec -p "$wp" ln "$V/tag" "$T/mach/CACHEDIR.TAG" 2>/dev/null
  echo "  measured: Seatbelt as the worker fence was before w8297 (file-write* only): the hard link is $([ -e "$T/mach/CACHEDIR.TAG" ] && echo MADE || echo refused)"
  rm -f "$T/mach/CACHEDIR.TAG"
  # w8297: a link's source must be where the process may write (server/workerFence.ts LINK_RULES)
  wl="$wp(deny file-link)(allow file-link (subpath \"$T/mach\"))"
  /usr/bin/sandbox-exec -p "$wl" ln "$V/tag" "$T/mach/CACHEDIR.TAG" 2>/dev/null
  check "Seatbelt with file-link only where it may write: the hard link is refused" "$([ -e "$T/mach/CACHEDIR.TAG" ] && echo made || echo refused)" refused
  echo x > "$T/mach/in"
  /usr/bin/sandbox-exec -p "$wl" ln "$T/mach/in" "$T/mach/in2" 2>/dev/null
  check "  a hard link inside the folder is still made" "$([ -e "$T/mach/in2" ] && echo made || echo refused)" made
  /usr/bin/sandbox-exec -p "$wl" ln -s "$V/tag" "$T/mach/sym" 2>/dev/null
  echo "  measured: a symlink to the file outside, under that profile: $([ -L "$T/mach/sym" ] && echo made || echo refused) (the runner's fence goes where it leads)"
fi

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
