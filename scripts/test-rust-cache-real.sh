#!/usr/bin/env bash
# test-rust-cache-real.sh SCCACHE -- rust-cache.sh with a real sccache (the pinned 0.20.1) and rustc against
# fake-webdav.py, a fake of the shared cache server on this machine's network address (not loopback: that is the
# folder-cache route). Builds a few tiny crates through the action as a push to main, then as pull requests, and
# reads the server's request log: what the offline test with its fake sccache cannot show. Needs python3, rustc and curl.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
sccache=${1:?usage: test-rust-cache-real.sh PATH-TO-SCCACHE}
T=$(mktemp -d); spid=
cleanup() { [ -z "$spid" ] || kill "$spid" 2>/dev/null; rm -rf "$T"; }
trap cleanup EXIT
pass=0 fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "  ok   $1"; else fail=$((fail + 1)); echo "  FAIL $1: got [$2], want [$3]"; fi; }
within() { if [ "$2" -le "$3" ]; then pass=$((pass + 1)); echo "  ok   $1 ($2 s, at most $3)"; else fail=$((fail + 1)); echo "  FAIL $1: $2 s, at most $3"; fi; }

for v in $(env | sed -n 's/^\(SCCACHE_[A-Za-z_]*\)=.*/\1/p'); do unset "$v"; done
unset RUSTC_WRAPPER CARGO_HOME FFGHR_GIT_MIRROR FF_COMPILE_CACHE_URL FF_COMPILE_CACHE_DIR FF_COMPILE_CACHE_GB FF_SCCACHE_PORT

# This machine's address on the network: a 127.x one would be the route of a folder cache.
addr=${FF_TEST_ADDR:-}
if [ -z "$addr" ]; then
  case "$(uname -s)" in
    Darwin) for i in en0 en1 en2; do addr=$(ipconfig getifaddr "$i" 2>/dev/null) && [ -n "$addr" ] && break; done ;;
    *) addr=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n 1)
       [ -n "$addr" ] || addr=$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+(\.[0-9]+){3}$' | grep -v '^127\.' | head -n 1) ;;
  esac
fi
[ -n "$addr" ] || { echo "no network address of this machine (set FF_TEST_ADDR)"; exit 1; }

mkdir -p "$T/store" "$T/src" "$T/mach"
python3 -I "$here/fake-webdav.py" --bind "$addr" --root "$T/store" --log "$T/req.log" --stall-file "$T/stall" --port-file "$T/port" &
spid=$!
for _ in $(seq 1 300); do [ -s "$T/port" ] && break; sleep 0.1; done
[ -s "$T/port" ] || { echo "the fake server did not start"; exit 1; }
srv=http://$addr:$(head -n 1 "$T/port")
sport=$((20000 + RANDOM % 10000))
: > "$T/req.log"

# The crates: a b c on their own, and a chain k1 -> k2 -> ... -> k6, each one using the one before.
for n in a b c; do echo "pub fn f() -> u32 { ${#n} + $RANDOM }" > "$T/src/$n.rs"; done
echo "pub fn f() -> u32 { 1 }" > "$T/src/k1.rs"
# d: compiled only by a pull request, which writes it to the machine's folder (w8290)
echo "pub fn f() -> u32 { 4 + $RANDOM }" > "$T/src/d.rs"
for i in 2 3 4 5 6; do echo "pub fn f() -> u32 { k$((i - 1))::f() + 1 }" > "$T/src/k$i.rs"; done

# jenv N EVENT REF [BREAKER_SECS]: the runner's environment for job N (a push to main gets what it needs to upload).
# In a subshell.
jenv() {
  export RUNNER_TEMP=$T/rt-$1 TMPDIR=$T/rt-$1 GITHUB_ENV=$T/genv-$1 GITHUB_WORKSPACE=$T/ws GITHUB_EVENT_NAME=$2 GITHUB_REF=$3 \
         GITHUB_REPOSITORY=Final-Factory/test RUNNER_OS=Test RUNNER_NAME=real-test FF_SCCACHE=$sccache FF_SCCACHE_PORT=$sport \
         SERVER=$srv FF_COMPILE_CACHE_DIR=$T/mach LOCAL_GB=1 \
         ACTIONS_ID_TOKEN_REQUEST_URL="$srv/oidc?api=1" ACTIONS_ID_TOKEN_REQUEST_TOKEN=reqtok.A-1 RUST_CACHE_BREAKER_SECS=${4:-5}
  # One workspace for every job, as a runner has, but a fresh output folder.
  rm -rf "$GITHUB_WORKSPACE/o"; mkdir -p "$RUNNER_TEMP" "$GITHUB_WORKSPACE/o"; : > "$GITHUB_ENV"
  cd "$GITHUB_WORKSPACE" || exit 1
}
jstart() {
  local l
  VERB=start "$here/rust-cache.sh"
  while IFS= read -r l; do [ -z "$l" ] || export "${l%%=*}=${l#*=}"; done < "$GITHUB_ENV"
}
jstop() { VERB=stop "$here/rust-cache.sh"; }
# rc NAME [DEP]: one crate, through the wrapper the action set (none when it set none)
rc() {
  local args=(--edition=2021 --crate-type lib --crate-name "$1" -C "metadata=$1" "--emit=link,dep-info" --out-dir o)
  [ -z "${2:-}" ] || args+=(-L o --extern "$2=o/lib$2.rlib")
  ${RUSTC_WRAPPER:-} rustc "${args[@]}" "$T/src/$1.rs" || echo "BUILD FAILED $1"
}
chain() { rc k1; rc k2 k1; rc k3 k2; rc k4 k3; rc k5 k4; rc k6 k5; }
# stat NAME: what the job's server counted so far, "hits misses"
jstat() {
  local out; out=$("$sccache" --show-stats 2>&1)
  echo "STATS $(printf '%s\n' "$out" | awk '/^Cache hits +[0-9]+$/ { h = $3 } /^Cache misses +[0-9]+$/ { m = $3 } END { print h + 0, m + 0 }')"
}
# req N: the request log from line N on
req() { tail -n +"$1" "$T/req.log"; }
mark() { echo $(($(wc -l < "$T/req.log") + 1)); }
files() { find "$1" -type f ! -name CACHEDIR.TAG | wc -l | tr -d ' '; }

echo "a push to main: builds three crates, uploads at stop"
m1=$(mark)
( jenv 1 push refs/heads/main; jstart; rc a; rc b; rc c; jstat; jstop ) > "$T/leg1.out" 2>&1
check "sccache is on, with the shared cache, on the machine's folder read-write (w8507)" "$(grep -c "^rust-cache: sccache is on: local $T/mach (READ_WRITE).*, shared .* (READ_ONLY); this job uploads what it wrote or used since its start, at stop" "$T/leg1.out")" 1
check "three misses, no hit" "$(sed -n 's/^STATS //p' "$T/leg1.out")" "0 3"
check "the upload put the three entries the job wrote (those newer than its marker), and stop held the machine's folder to its cap" "$(grep '^rust-cache: upload' "$T/leg1.out" | sed 's/, [0-9]* s$//') | $(grep -c "^rust-cache: the machine's cache folder .* held to" "$T/leg1.out")" \
  "rust-cache: upload to the shared cache: uploaded 3, skipped 0 (0 already there, 0 over 256 MiB), failed 0 | 1"
check "the store has three entries" "$(files "$T/store")" 3
check "every PUT was made with a bearer token (by the upload, never by sccache)" "$(req "$m1" | grep -c '^PUT ') $(req "$m1" | grep '^PUT ' | grep -vc 'auth=1 ua=curl')" "3 0"
# curl reads it at start and in the breaker's checks; sccache itself never may.
check "no request of sccache's after a miss for its own check (.sccache_check): only curl's (start probe, breaker)" "$([ "$(req "$m1" | grep '\.sccache_check' | grep -c 'ua=curl')" -ge 1 ] && echo y) $(req "$m1" | grep '\.sccache_check' | grep -vc 'ua=curl')" "y 0"
check "sccache read the shared cache for each miss (GETs of entries), and never wrote" "$(req "$m1" | grep '^GET /cache/.*/[0-9a-f]\{64\}' | grep -vc 'ua=curl') $(req "$m1" | grep '^PUT ' | grep -vc 'ua=curl')" "3 0"
check "the machine's folder holds the three entries" "$(files "$T/mach")" 3

echo "a pull request: the machine's folder is warm"
m2=$(mark); before=$(files "$T/mach")
( jenv 2 pull_request refs/pull/7/merge; jstart; rc a; rc b; rc c; rc d; jstat; "$sccache" --show-stats --stats-format=json | tr -d '\n' | sed -n 's/.*"max_cache_size":\([0-9]*\).*/MAX \1/p'; echo; jstop ) > "$T/leg2.out" 2>&1
check "three hits, and d its one miss" "$(sed -n 's/^STATS //p' "$T/leg2.out")" "3 1"
check "the shared cache is asked only for d, which the folder lacks, and nothing is written there" "$(req "$m2" | grep -c '^GET /cache/.*/[0-9a-f]\{64\}') $(req "$m2" | grep -c '^PUT ')" "1 0"
check "sccache never evicts in the machine's folder (review w8290 D1/D2): its limit is 1000000G" "$(sed -n 's/^MAX //p' "$T/leg2.out")" 1073741824000000
check "stop held the folder to local-gb with its own trim" "$(grep -c "^rust-cache: the machine's cache folder .* held to 1 GB: evicted 0" "$T/leg2.out")" 1
check "the pull request wrote its miss to the machine's folder (w8290), and no token was used" "$(files "$T/mach") $(grep -c 'token' "$T/req.log")" "$((before + 1)) 1"
check "its stop: nothing uploaded, no request but d's GET" "$(grep -c '^rust-cache: upload' "$T/leg2.out") $(req "$m2" | grep -c -v '^GET /v1/health\|\.sccache_check')" "0 1"

echo "a pull request: the machine's folder is empty, the shared cache has the entries"
rm -rf "$T/mach"; mkdir -p "$T/mach"; m3=$(mark)
( jenv 3 pull_request refs/pull/8/merge; jstart; rc a; rc b; rc c; jstat; jstop ) > "$T/leg3.out" 2>&1
check "three hits, from the server, no miss" "$(sed -n 's/^STATS //p' "$T/leg3.out") $(req "$m3" | grep '^GET /cache/.*/[0-9a-f]\{64\}' | grep -vc 'ua=curl')" "3 0 3"
check "no write of any kind" "$(req "$m3" | grep -c '^PUT \|^POST \|^MKCOL \|^PROPFIND ')" 0

echo "a push to main whose server stops answering after the start: the breaker"
rm -rf "$T/mach"; mkdir -p "$T/mach"; m4=$(mark); rm -f "$T/stall"
SECONDS=0
( jenv 4 push refs/heads/main 1; jstart; touch "$T/stall"; s=$SECONDS; chain; echo "CHAIN $((SECONDS - s))"; jstop; echo "STOP $((SECONDS - s))" ) > "$T/leg4.out" 2>&1
rm -f "$T/stall"
chain4=$(sed -n 's/^CHAIN //p' "$T/leg4.out")
echo "  (six crates: $chain4 s)"
check "all six built" "$(grep -c 'BUILD FAILED' "$T/leg4.out")" 0
# Without the breaker the same six crates take 18 s: 3 s of read timeout each. With its interval of 1 s here it trips within
# about 6 s, and what is left builds locally.
within "the chain finishes in good time though the server holds every request" "$chain4" 13
check "stop says the breaker tripped, and uploads nothing" "$(grep -c 'the breaker tripped' "$T/leg4.out") $(grep -c '^rust-cache: upload' "$T/leg4.out") $(req "$m4" | grep -c '^PUT \|^POST /v1/token')" "1 0 0"
check "  the trim of the machine's folder still runs, and it holds the six entries the job wrote there" "$(grep -c "^rust-cache: the machine's cache folder .* held to" "$T/leg4.out") $(files "$T/mach")" "1 6"
echo "  (job: $(sed -n 's/^STOP //p' "$T/leg4.out") s)"

echo "a push to main whose server stops answering just before stop"
m5=$(mark)
( jenv 5 push refs/heads/main 600; jstart; rc a; touch "$T/stall"; s=$SECONDS; jstop; echo "STOP $((SECONDS - s))" ) > "$T/leg5.out" 2>&1
rm -f "$T/stall"
stop5=$(sed -n 's/^STOP //p' "$T/leg5.out")
check "stop probes the server, finds it stuck, uploads nothing and says so" "$(grep -c 'nothing uploaded: the shared cache server .* does not answer' "$T/leg5.out") $(req "$m5" | grep -c '^PUT ')" "1 0"
within "  and takes seconds, not minutes" "$stop5" 20

[ "$fail" -eq 0 ] || { echo "what rust-cache said:"; grep -h "rust-cache" "$T"/leg*.out | sort -u | head -40; for e in "$T"/*/sccache-error.log; do [ -s "$e" ] && { echo "$e:"; tail -n 20 "$e"; }; done; }
printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
