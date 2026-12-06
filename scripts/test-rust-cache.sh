#!/usr/bin/env bash
# test-rust-cache.sh -- rust-cache.sh against a fake sccache and a fake curl. Offline.
set -uo pipefail
# Git Bash's `ln -s` copies by default, which plants no link and tests nothing (ci-actions#8's first Windows run): make it a
# real Windows link, or fail, so the link tests below test the guards there too (GitHub's Windows runners may make them).
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) export MSYS="${MSYS:+$MSYS }winsymlinks:nativestrict" ;; esac
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); tmp=$(cd -P "$tmp" && pwd -P); lpid=; trap '[ -z "$lpid" ] || kill "$lpid" 2>/dev/null; killbrk; rm -rf "$tmp"' EXIT
pass=0 fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "  ok   $1"; else fail=$((fail + 1)); echo "  FAIL $1: got [$2], want [$3]"; fi; }
# the link tests need a real link: say so once, as a check, where `ln -s` makes none
mkdir -p "$tmp/lnk-t"; ln -s "$tmp/lnk-t" "$tmp/lnk-l" 2>/dev/null; if [ -L "$tmp/lnk-l" ]; then lnk=yes; else lnk=no; fi; rm -f "$tmp/lnk-l"; rmdir "$tmp/lnk-t"
check "ln -s makes a real link here (the link tests rest on it)" "$lnk" yes

mkdir -p "$tmp/bin" "$tmp/binc"
# The fake sccache logs its arguments and keeps one bit of state, whether a server is up (scc.up). --start-server
# records the environment it was started with (scc.env, first of all) and whether the upload marker was already made
# (scc.marker-at-start), and fails when SCC_START_FAIL=1 (the server did not come up).
# SCC_HANG=<option> makes that call never return, as one against a port held by something that does not answer would.
# --show-stats prints stats, but as the real 0.20.1 does exits 0 with zero counts when no server is up. With
# --stats-format=json it prints what the real one does of the server's identity: its cache_location and basedirs, from the
# environment of the last start (SCC_WHO=ours, the default), or another job's (foreign); none: it does not answer.
cat > "$tmp/bin/sccache" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$TMPD/scc.log"
[ "$1" = --start-server ] && env | grep -E '^(SCCACHE_|RUSTC_WRAPPER|CARGO_HOME=)' | sort > "$TMPD/scc.env"
[ "$1" = --start-server ] && [ -f "$TMPD/rt/sccache-upload-since" ] && : > "$TMPD/scc.marker-at-start"
if [ "${SCC_HANG:-}" = "$1" ]; then
  # What MSYS keeps for a native process: its Windows pid, in /proc/PID/winpid (RUST_CACHE_PROC stands in for /proc).
  # SCC_NO_WINPID=1: it kept none.
  [ -n "${RUST_CACHE_PROC:-}" ] && [ "${SCC_NO_WINPID:-0}" != 1 ] && { mkdir -p "$RUST_CACHE_PROC/$$"; echo 4242 > "$RUST_CACHE_PROC/$$/winpid"; }
  exec sleep 30
fi
case "$1" in
  --start-server)
    [ "${SCC_START_FAIL:-0}" = 1 ] && { echo "sccache: error: Server startup failed" >&2; exit 1; }
    [ "${SCC_DIES:-0}" = 1 ] || : > "$TMPD/scc.up" ;;
  --stop-server) rm -f "$TMPD/scc.up" ;;
  --show-stats)
    [ "${SCC_STATS_FAIL:-0}" = 1 ] && exit 1
    case " $* " in
      *" --stats-format=json "*)
        case "${SCC_WHO:-ours}" in
          none) exit 1 ;;
          foreign) loc='Local disk: \"/other\"'; bd='"/other/"' ;;
          *)
            [ -e "$TMPD/scc.env" ] || exit 1
            dir=$(sed -n 's/^SCCACHE_DIR=//p' "$TMPD/scc.env")
            if grep -q '^SCCACHE_MULTILEVEL_CHAIN=' "$TMPD/scc.env"; then loc='Multi-level (2 levels)'
            elif [ -n "$dir" ]; then loc="Local disk: \\\"$dir\\\""
            else loc='Webdav, endpoint: http://x/cache'; fi
            bd=; rest=$(sed -n 's/^SCCACHE_BASEDIRS=//p' "$TMPD/scc.env")
            while [ -n "$rest" ]; do
              p=${rest%%:*}; if [ "$p" = "$rest" ]; then rest=; else rest=${rest#*:}; fi
              bd=${bd:+$bd,}\"$p/\"
            done ;;
        esac
        printf '{"stats":{"compile_requests":0},"cache_location":"%s","basedirs":[%s],"max_cache_size":1}\n' "$loc" "$bd" ;;
      *)
        if [ -e "$TMPD/scc.up" ]; then
          printf 'Compile requests   12\nCache hits   9\nCache misses   3\nCache write errors   0\nCache location   fake\n'
        else
          printf 'Compile requests   0\nCache hits   0\nCache misses   0\nCache write errors   0\nCache location   \n'
        fi ;;
    esac ;;
esac
exit 0
FAKE
mkdir -p "$tmp/bincyg" "$tmp/binw" "$tmp/binl" "$tmp/noproc"
printf '#!/usr/bin/env bash\necho MINGW64_NT-10.0\n' > "$tmp/binw/uname"; chmod +x "$tmp/binw/uname"
printf '#!/usr/bin/env bash\necho Linux\n' > "$tmp/binl/uname"; chmod +x "$tmp/binl/uname"
# shellcheck disable=SC2016  # the fake scripts expand their own variables
printf '#!/usr/bin/env bash\necho "$*" >> "$TMPD/taskkill.log"\n' > "$tmp/bin/taskkill"; chmod +x "$tmp/bin/taskkill"
# shellcheck disable=SC2016  # the fake script expands $2 itself
printf '#!/usr/bin/env bash\necho "W:$2"\n' > "$tmp/bincyg/cygpath"; chmod +x "$tmp/bincyg/cygpath"
# The fake curl logs its arguments, and its stdin when told to read a config from it; the answer comes from
# the URL: health (HEALTH=1 up), the storage check (-w prints the HTTP status: CHECK=200 by default, 404, 503,
# or stall for a curl that times out), the OIDC request (OIDC=1 granted), the token exchange (TOKEN=ok granted).
# The health probe fails while health.down exists, and for as many probes as health.fails counts down; HEALTH_SLOW=1 makes it
# take 2 s. The HEADs come in one call with the URLs in the config on stdin (-I, -w): each gets a line "200 url" when it
# contains HEAD_HAS, else "404 url"; HEAD_EXIT=7 or 28 makes the call end with that status and no output. A PUT (-T file)
# is logged in put.log as "url bytes" and fails (with status PUT_RC, 22 unless set) when PUT_FAIL is "all" or a part of the
# URL; PUT_SLOW=1 makes it take 4 s.
cat > "$tmp/bin/curl" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$TMPD/curl.log"
for a in "$@"; do last=$a; done
in=
case " $* " in *" -K - "*) in=$(cat); printf '%s\n' "$in" >> "$TMPD/curl.stdin" ;; esac
case " $* " in
  *" -I "*)
    case "${HEAD_EXIT:-0}" in 0) ;; *) exit "$HEAD_EXIT" ;; esac
    printf '%s\n' "$in" | sed -n 's/^url = "\(.*\)"$/\1/p' | while IFS= read -r u; do
      case "$u" in *"${HEAD_HAS:-@@none@@}"*) echo "200 $u" ;; *) echo "404 $u" ;; esac
    done
    exit 0 ;;
  *" -T "*)
    prev= file=
    for a in "$@"; do [ "$prev" = -T ] && file=$a; prev=$a; done
    [ "${PUT_SLOW:-0}" = 1 ] && exec sleep 4
    echo "$last $(wc -c < "$file" | tr -d ' ')" >> "$TMPD/put.log"
    case "${PUT_FAIL:-}" in '') exit 0 ;; all) exit "${PUT_RC:-22}" ;; *) case "$last" in *"$PUT_FAIL"*) exit "${PUT_RC:-22}" ;; esac; exit 0 ;; esac ;;
esac
case " $* " in
  *" -w "*)
    case "${CHECK:-200}" in stall) echo 000; exit 28 ;; *) echo "${CHECK:-200}"; exit 0 ;; esac ;;
esac
case "$last" in
  */v1/health)
    [ -e "$TMPD/health.down" ] && exit 28
    if [ -s "$TMPD/health.fails" ]; then
      n=$(cat "$TMPD/health.fails"); [ "$n" -gt 1 ] && echo $((n - 1)) > "$TMPD/health.fails" || rm -f "$TMPD/health.fails"; exit 28
    fi
    [ "${HEALTH_SLOW:-0}" = 1 ] && sleep 2
    [ "${HEALTH:-0}" = 1 ] && { echo ok; exit 0; }; exit 7 ;;
  *'&audience=ffcompilecache') [ "${OIDC:-0}" = 1 ] && { echo '{"count":1,"value":"hdr.payload.sig"}'; exit 0; }; exit 22 ;;
  */v1/token)
    case "${TOKEN:-}" in
      ok) echo '{"token": "wtok-SECRET_123", "expires_in": 10800}'; exit 0 ;;
      evil) printf '{"token": "x\\ny"}\n'; exit 0 ;;
    esac
    exit 22 ;;
esac
exit 1
FAKE
cp "$tmp/bin/curl" "$tmp/binc/curl"
chmod +x "$tmp/bin/sccache" "$tmp/bin/curl" "$tmp/binc/curl"

# w8297: on Linux and macOS the server on the machine's folder, and the stop step's trim, run in a write fence. On
# Linux it is FF Factory's ff-landlock.py, run by python3 -I: this stand-in logs its arguments (fence.log) and runs the
# command after `--` as it is (test-rust-cache-planted.sh runs the real one). macOS: the real sandbox-exec. On such a host a
# job on the machine's folder names a folder of its own in its settings (mjob) with its own cap (mcap), while the server
# is started on the machine's folder (senv). Windows: no fence.
cat > "$tmp/fakefence.py" <<'FAKE'
import os, sys
a = sys.argv[1:]
i = a.index('--')
rw = [a[j + 1] for j in range(i) if a[j] in ('--rw', '--rw-nofollow')]
for x in a[i + 1:]:
    if '.ff-rust-cache-fence-probe-' in x and not any(x.startswith(r + '/') for r in rw):
        os.makedirs(x, exist_ok=True)
with open(os.path.join(os.environ['TMPD'], 'fence.log'), 'a') as f:
    f.write(' '.join(a[:i]) + chr(10))
os.execvp(a[i + 1], a[i + 1:])
FAKE
fenced=0; case "$(uname -s)" in Linux|Darwin) fenced=1 ;; esac
[ -z "${RUST_CACHE_TEST_FENCED:-}" ] || fenced=$RUST_CACHE_TEST_FENCED
mjob() { if [ "$fenced" = 1 ]; then echo "$tmp/rt/sccache-own-cache"; else echo "$1"; fi; }
mcap() { if [ "$fenced" = 1 ]; then echo "${1}G"; else echo 1000000G; fi; }
fsum=; [ "$fenced" = 1 ] && fsum=", its server in a write fence (w8297)"

run() {   # env assignments... ; prints the script's exit status
  : > "$tmp/log"; rm -rf "$tmp/scc.log" "$tmp/curl.log" "$tmp/curl.stdin" "$tmp/put.log" "$tmp/taskkill.log"
  if [ -z "${keep:-}" ]; then   # keep=1: a later step of the same job: its GITHUB_ENV, temp folder and server stay
    killbrk
    : > "$tmp/genv"; rm -rf "$tmp/scc.env" "$tmp/scc.up" "$tmp/scc.marker-at-start" "$tmp/rt" "$tmp/health.down" "$tmp/health.fails"; mkdir -p "$tmp/rt"
  fi
  (
    # Whatever the machine running the tests already has set must not reach the script.
    for v in VERB SERVER LOCAL_DIR LOCAL_GB BASEDIRS CARGO_HOME FFGHR_GIT_MIRROR SCCACHE_SERVER_PORT \
             ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN FF_COMPILE_CACHE_URL FF_COMPILE_CACHE_DIR \
             FF_COMPILE_CACHE_GB FF_SCCACHE FF_SCCACHE_PORT FF_RUST_CACHE_ON FF_RUST_CACHE_UPLOAD FF_RUST_CACHE_SERVER \
             FF_RUST_CACHE_UPLOAD_DIR FF_RUST_CACHE_UPLOAD_SINCE FF_RUST_CACHE_TRIM UPLOAD_SECONDS RUST_CACHE_START_SECS RUST_CACHE_CALL_SECS RUST_CACHE_COPY_SECS \
             FF_RUST_CACHE_GB FF_RUST_CACHE_SCC RUST_CACHE_BREAKER_SECS RUST_CACHE_PROC RUST_CACHE_CYGPATH RUST_CACHE_TEST_UNAME HEALTH HEALTH_SLOW CHECK OIDC TOKEN HEAD_HAS HEAD_EXIT PUT_FAIL \
             PUT_RC PUT_SLOW SCC_START_FAIL SCC_STATS_FAIL SCC_DIES SCC_HANG SCC_NO_WINPID SCC_WHO; do unset "$v"; done
    env PATH="$tmp/bin:/usr/bin:/bin" TMPD="$tmp" GITHUB_ENV="$tmp/genv" FF_COMPILE_CACHE_FENCE="$tmp/fakefence.py" \
        GITHUB_REPOSITORY=Final-Factory/ffu GITHUB_WORKSPACE=/w/ffu RUNNER_TEMP="$tmp/rt" TMPDIR="$tmp/rt" RUNNER_NAME=r1 \
        HOME=/home/t RUNNER_OS=Linux GITHUB_EVENT_NAME=pull_request GITHUB_REF=refs/pull/7/merge RUST_CACHE_BREAKER_SECS=600 \
        VERB=start "$@" "$here/rust-cache.sh" > "$tmp/log" 2>&1
  )
  echo $?
}
# killbrk: the job's breaker (see rust-cache.sh), if one runs.
killbrk() { local p=; [ -s "$tmp/rt/sccache-breaker.pid" ] && read -r p < "$tmp/rt/sccache-breaker.pid"; [ -z "$p" ] || kill "$p" 2>/dev/null; return 0; }
senv() { sed -n "s/^$1=//p" "$tmp/scc.env" | tail -n 1; }   # what the sccache server was started with
genv() { sed -n "s/^$1=//p" "$tmp/genv" | tail -n 1; }   # the last value written to GITHUB_ENV
exists() { [ -e "$1" ] && echo yes || echo no; }
count() { [ -f "$2" ] || { echo 0; return; }; grep -c -- "$1" "$2" || true; }

# stoprun [ENV...]: the stop step of the job whose start step ran last: its GITHUB_ENV replayed, same files.
stoprun() {
  local envs=() l
  while IFS= read -r l; do [ -n "$l" ] && envs+=("$l"); done < "$tmp/genv"
  keep=1; run VERB=stop ${envs[@]+"${envs[@]}"} "$@"; keep=
}
# entry KEY [DIR]: a cache entry where sccache puts it (<k0>/<k1>/<key>), by default in the folder a write job
# starts for itself.
key() { printf '%s%0*d' "$1" $((64 - ${#1})) "$2"; }
PRIV=$tmp/rt/sccache-job-cache
entry() { local d=${2:-$PRIV}; mkdir -p "$d/${1:0:1}/${1:1:1}"; printf 'zip-of-%s' "$1" > "$d/${1:0:1}/${1:1:1}/$1"; }

S=http://192.168.51.250:8791
PUSH=(GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/main)
OIDCENV=(HEALTH=1 OIDC=1 TOKEN=ok ACTIONS_ID_TOKEN_REQUEST_URL="https://pipelines.example/idtoken?api-version=2.0" ACTIONS_ID_TOKEN_REQUEST_TOKEN=reqtok.A-1)

echo "caller mistakes"
check "an unknown verb fails" "$(run VERB=keep)" 2
check "no verb fails" "$(run VERB=)" 2

echo "route local: an FFBox runner, by its mirror variable or a localhost address"
check "exits 0" "$(run FFGHR_GIT_MIRROR=git://m/x.git FF_COMPILE_CACHE_DIR="$tmp/c" HEALTH=1)" 0
check "says it uses the host's folder cache" "$(count "host's folder cache" "$tmp/log")" 1
check "and that the workspace entry holds the warm target" "$(count 'warm target directory' "$tmp/log")" 1
check "touches nothing: no env, no sccache, no curl" "$(cat "$tmp/genv" "$tmp/scc.log" "$tmp/curl.log" 2>/dev/null | wc -l | tr -d ' ')" 0
check "the local folder is not made" "$(exists "$tmp/c")" no
for a in http://127.0.0.1:8791 http://localhost:8791 'http://[::1]:8791' https://localhost; do
  check "$a (the input): exits 0" "$(run SERVER="$a" FF_COMPILE_CACHE_DIR="$tmp/c" HEALTH=1 "${OIDCENV[@]}" "${PUSH[@]}")" 0
  check "  nothing touched" "$(cat "$tmp/genv" "$tmp/scc.log" "$tmp/curl.log" 2>/dev/null | wc -l | tr -d ' ')" 0
  check "  says so" "$(count "host's folder cache" "$tmp/log")" 1
done
run FF_COMPILE_CACHE_URL=http://127.0.0.1:8791 FF_COMPILE_CACHE_DIR="$tmp/c" HEALTH=1 >/dev/null
check "a localhost FF_COMPILE_CACHE_URL (no input): the same, no probe" "$(exists "$tmp/curl.log") $(exists "$tmp/scc.log")" "no no"
run SERVER=$S FFGHR_GIT_MIRROR=git://m/x.git FF_COMPILE_CACHE_DIR="$tmp/c" HEALTH=1 >/dev/null
check "a network address on a mirror runner: the address picks the route (lan), it is probed" "$(head -n 1 "$tmp/curl.log")" "-fs --connect-timeout 1 --max-time 2 $S/v1/health"
run SERVER=http://127.0.0.1.evil.com FF_COMPILE_CACHE_DIR="$tmp/c" HEALTH=1 >/dev/null
check "a look-alike (127.0.0.1.evil.com) is a network address: probed, not local" "$(head -n 1 "$tmp/curl.log")" "-fs --connect-timeout 1 --max-time 2 http://127.0.0.1.evil.com/v1/health"
run 'SERVER=http://127.0.0.1@evil' FF_COMPILE_CACHE_DIR="$tmp/c" HEALTH=1 >/dev/null
check "http://127.0.0.1@evil is refused: no probe, local disk only" "$(exists "$tmp/curl.log") $(genv SCCACHE_DIR)" "no $(mjob "$tmp/c")"

echo "no sccache"
check "exits 0" "$(run PATH="$tmp/binc:/usr/bin:/bin" FF_COMPILE_CACHE_DIR="$tmp/c")" 0
check "says so" "$(count 'no sccache' "$tmp/log")" 1
check "exports nothing" "$(wc -l < "$tmp/genv" | tr -d ' ')" 0
check "FF_SCCACHE not executable: warns, falls back to PATH" "$(run FF_SCCACHE="$tmp/nope" FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null; count '^::warning::.*not executable' "$tmp/log")" 1
cp "$tmp/bin/sccache" "$tmp/mine"
check "FF_SCCACHE is the one used" "$(run PATH="$tmp/binc:/usr/bin:/bin" FF_SCCACHE="$tmp/mine" FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null; genv RUSTC_WRAPPER)" "$tmp/mine"

echo "no server and no local folder"
check "exits 0" "$(run)" 0
check "does nothing" "$(wc -l < "$tmp/genv" | tr -d ' ')" 0
check "never ran curl or sccache" "$(exists "$tmp/curl.log") $(exists "$tmp/scc.log")" "no no"
check "an unreachable server and no local folder: nothing either" "$(run SERVER=$S >/dev/null; wc -l < "$tmp/genv" | tr -d ' ')" 0

echo "server unreachable, a pull request"
check "exits 0" "$(run SERVER=$S FF_COMPILE_CACHE_DIR="$tmp/c")" 0
check "says it carries on" "$(count 'not reachable' "$tmp/log")" 1
check "one curl, the probe, 1 s to connect, 2 s in all, no retry" "$(cat "$tmp/curl.log")" \
  "-fs --connect-timeout 1 --max-time 2 $S/v1/health"
check "local only: no multi-level settings (a one-entry chain is the plain setting)" "$(count MULTILEVEL "$tmp/genv")" 0
check "the local folder exists" "$([ -d "$tmp/c" ] && echo yes)" yes
check "the summary: no shared cache" "$(grep '^rust-cache: sccache is on' "$tmp/log")" "rust-cache: sccache is on: local $tmp/c (READ_WRITE)$fsum, shared none"
check "a pull request writes the machine's folder (w8290)" "$(genv SCCACHE_LOCAL_RW_MODE)" READ_WRITE
check "no remote settings" "$(count WEBDAV "$tmp/genv")" 0
check "the server is started and its wrapper set" "$(genv RUSTC_WRAPPER)" "$tmp/bin/sccache"
check "the server was started with the settings" "$(grep -c '^SCCACHE_DIR=' "$tmp/scc.env")" 1
check "the machine's folder is written, its server never evicts, and stop holds it to the machine's cap (w8290, review D1/D2)" "$(genv SCCACHE_CACHE_SIZE) $(senv SCCACHE_CACHE_SIZE) $(genv FF_RUST_CACHE_TRIM) $(genv FF_RUST_CACHE_GB)" "$(mcap 10) 1000000G $tmp/c 10"
if [ "$fenced" = 1 ]; then
  # review w8297 round 5 S3: the server's fence grants the job's own folders; one that is /, the home folder or holds the
  # machine's folder would grant far more, so such a job does not use the machine's folder
  mkdir -p "$tmp/h"
  for w in "TMPDIR=/" "TMPDIR=$tmp" "HOME=$tmp/h TMPDIR=$tmp/h"; do
    killbrk; mkdir -p "$tmp/c"
    # shellcheck disable=SC2086  # $w is the assignments, split on purpose
    run FF_COMPILE_CACHE_DIR="$tmp/c" $w >/dev/null
    check "a job with $w does not use the machine's folder" "$(grep -c "is / or the home folder or holds it" "$tmp/log") $([ "$(senv SCCACHE_DIR)" = "$tmp/c" ] && echo machine || echo not-machine)" "1 not-machine"
  done
  killbrk
fi

HEALTHLINE="-fs --connect-timeout 1 --max-time 2 $S/v1/health"
CHECKLINE="-s -o /dev/null -w %{http_code} --connect-timeout 1 --max-time 3 $S/cache/Final-Factory_ffu/.sccache_check"

echo "server unreachable, a push to main (a machine off the cache's network)"
run "${PUSH[@]}" SERVER=$S FF_COMPILE_CACHE_DIR="$tmp/c" FF_COMPILE_CACHE_GB=25 "${OIDCENV[@]}" HEALTH=0 >/dev/null
check "a write job uses the machine's folder like any other job (w8507), read-write" "$(genv SCCACHE_DIR) $(genv SCCACHE_LOCAL_RW_MODE) $(senv SCCACHE_DIR)" "$(mjob "$tmp/c") READ_WRITE $tmp/c"
check "  its server never evicts there; stop trims it to FF_COMPILE_CACHE_GB" "$(genv SCCACHE_CACHE_SIZE) $(senv SCCACHE_CACHE_SIZE) $(genv FF_RUST_CACHE_TRIM) $(genv FF_RUST_CACHE_GB)" "$(mcap 25) 1000000G $tmp/c 25"
check "  nothing to upload to, so no marker and no upload settings" "$(count 'FF_RUST_CACHE_UPLOAD' "$tmp/genv") $(exists "$tmp/rt/sccache-upload-since")" "0 no"
check "no token asked for: only the probe ran" "$(count . "$tmp/curl.log")" 1
run "${PUSH[@]}" FF_COMPILE_CACHE_DIR="$tmp/c" FF_COMPILE_CACHE_GB=25 LOCAL_GB=3 >/dev/null
check "local-gb input beats FF_COMPILE_CACHE_GB: the machine's cap" "$(genv SCCACHE_CACHE_SIZE) $(genv FF_RUST_CACHE_GB)" "$(mcap 3) 3"
check "no server at all: the machine's folder, trimmed at stop" "$(genv SCCACHE_DIR) $(genv FF_RUST_CACHE_TRIM)" "$(mjob "$tmp/c") $tmp/c"
run FF_COMPILE_CACHE_DIR="$tmp/c" LOCAL_GB=lots >/dev/null
check "a bad local-gb: warned; a pull request's limit is then 10 GB" "$(genv FF_RUST_CACHE_GB) $(count '^::warning::' "$tmp/log")" "10 1"
for bad in lots 0 00 -3 1.5 1000000; do
  run "${PUSH[@]}" FF_COMPILE_CACHE_DIR="$tmp/c" LOCAL_GB="$bad" FF_COMPILE_CACHE_GB="$bad" >/dev/null
  check "local-gb '$bad' (a write job): 10 GB, warned" "$(genv SCCACHE_CACHE_SIZE) $(genv FF_RUST_CACHE_GB) $(count '^::warning::' "$tmp/log")" "$(mcap 10) 10 1"
done
run "${PUSH[@]}" FF_COMPILE_CACHE_DIR="$tmp/c" LOCAL_GB=007 >/dev/null
check "local-gb 007: 7 GB, not warned" "$(genv SCCACHE_CACHE_SIZE) $(genv FF_RUST_CACHE_GB) $(count '^::warning::' "$tmp/log")" "$(mcap 7) 7 0"
run "${PUSH[@]}" SERVER=$S >/dev/null
check "a write job with no machine folder and no server: nothing to cache, nothing exported" "$(wc -l < "$tmp/genv" | tr -d ' ')" 0

echo "push to main: start, a server that is reachable"
rm -rf "$tmp/c"; mkdir -p "$tmp/c"; entry "$(key ee0 1)" "$tmp/c"
touch -t 202001010000 "$tmp/c/e/e/$(key ee0 1)"
keep=1; : > "$tmp/rt/sccache-upload-since"; touch -t 202001010000 "$tmp/rt/sccache-upload-since"; : > "$tmp/genv"
check "exits 0" "$(run "${PUSH[@]}" SERVER=$S/ HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" "${OIDCENV[@]}")" 0
keep=
check "the upload marker is made at start, before the server starts: an earlier job's marker is replaced, and it is there when the server starts (w8507)" "$(find "$tmp/rt/sccache-upload-since" -newer "$tmp/c/e/e/$(key ee0 1)" | wc -l | tr -d ' ') $(exists "$tmp/scc.marker-at-start") $(exists "$PRIV")" "1 yes no"
check "both levels" "$(genv SCCACHE_MULTILEVEL_CHAIN)" disk,webdav
check "remote write errors ignored, as both levels are on" "$(genv SCCACHE_MULTILEVEL_WRITE_ERROR_POLICY)" ignore
check "the disk level is the machine's folder, read-write, like any other job's (w8507)" "$(genv SCCACHE_DIR) $(genv SCCACHE_LOCAL_RW_MODE) $(senv SCCACHE_DIR)" "$(mjob "$tmp/c") READ_WRITE $tmp/c"
check "sccache is never given the shared cache to write: read-only for the later steps" "$(genv SCCACHE_WEBDAV_RW_MODE)" READ_ONLY
check "  and for the server" "$(senv SCCACHE_WEBDAV_RW_MODE)" READ_ONLY
check "endpoint is the server's /cache, no trailing slash (the input's is dropped too)" "$(genv SCCACHE_WEBDAV_ENDPOINT)" "$S/cache"
check "keys prefixed by owner_repo" "$(genv SCCACHE_WEBDAV_KEY_PREFIX)" Final-Factory_ffu
check "no directory creation" "$(genv SCCACHE_WEBDAV_DISABLE_CREATE_DIR)" true
check "the read timeout is exported to the later steps and the server" "$(genv SCCACHE_CACHE_READ_TIMEOUT_SECS) $(senv SCCACHE_CACHE_READ_TIMEOUT_SECS)" "3 3"
check "sccache's own re-check of the WebDAV level (after every miss, no timeout) is off, for the server and the later steps" "$(genv SCCACHE_SKIP_CACHE_CHECK) $(senv SCCACHE_SKIP_CACHE_CHECK)" "true true"
check "the server idles out after 30 minutes, so one left by a killed job goes away by itself" "$(genv SCCACHE_IDLE_TIMEOUT) $(senv SCCACHE_IDLE_TIMEOUT)" "1800 1800"
check "no token, no config file anywhere: not in GITHUB_ENV, not in the server's environment" \
  "$(count 'wtok\|TOKEN\|SCCACHE_CONF' "$tmp/genv") $(count 'wtok\|TOKEN\|SCCACHE_CONF' "$tmp/scc.env")" "0 0"
# bash's SECONDS counts whole seconds, so a fast probe that crosses a tick leaves 2 s, not 3 (w8297 CI on macOS)
check "start asks the server for no write: the health probe (1 s to connect, 2 s in all), then the storage check (1 s, and what is left of 3 s in all)" "$(sed '2s/--max-time 2 /--max-time 3 /' "$tmp/curl.log")" "$HEALTHLINE
$CHECKLINE"
check "the job is told to upload at stop, to this server, from the machine's folder, what is newer than the marker" "$(genv FF_RUST_CACHE_UPLOAD) $(genv FF_RUST_CACHE_SERVER) $(genv FF_RUST_CACHE_UPLOAD_DIR) $(genv FF_RUST_CACHE_UPLOAD_SINCE)" "1 $S $tmp/c $tmp/rt/sccache-upload-since"
check "  its server never evicts there; stop trims the folder to the machine's cap" "$(genv SCCACHE_CACHE_SIZE) $(senv SCCACHE_CACHE_SIZE) $(genv FF_RUST_CACHE_TRIM)" "$(mcap 10) 1000000G $tmp/c"
check "  the settings are written with the upload flag last (stop never uploads the whole folder for want of the two before it)" "$(grep '^FF_RUST_CACHE_UPLOAD' "$tmp/genv" | tail -n 1)" "FF_RUST_CACHE_UPLOAD=1"
check "no marker any more" "$(count MARKER "$tmp/genv") $(exists "$tmp/rt/sccache-start-marker")" "0 no"
check "the summary says so" "$(grep '^rust-cache: sccache is on' "$tmp/log")" "rust-cache: sccache is on: local $tmp/c (READ_WRITE)$fsum, shared $S (READ_ONLY); this job uploads what it wrote or used since its start, at stop"
check "FF_RUST_CACHE_ON is set (this job started the server)" "$(genv FF_RUST_CACHE_ON)" 1
check "the server was started, not stopped first (whatever is there is not this job's)" "$(tr '\n' ' ' < "$tmp/scc.log" | sed 's/ $//')" "--start-server"

echo "the storage check at start"
for c in 200 404; do
  run SERVER=$S HEALTH=1 CHECK=$c >/dev/null
  check "HTTP $c: the shared cache is used" "$(genv SCCACHE_WEBDAV_ENDPOINT)" "$S/cache"
done
for c in 503 403 000 stall; do
  run SERVER=$S HEALTH=1 CHECK=$c FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null
  check "$c: carried on without it, said so, local only" "$(count WEBDAV "$tmp/genv") $(count 'does not answer a read' "$tmp/log") $(count MULTILEVEL "$tmp/genv") $(genv SCCACHE_DIR)" "0 1 0 $(mjob "$tmp/c")"
done
check "no local folder either: nothing at all" "$(run SERVER=$S HEALTH=1 CHECK=stall >/dev/null; wc -l < "$tmp/genv" | tr -d ' ') $(exists "$tmp/scc.log")" "0 no"
run SERVER=$S HEALTH=1 HEALTH_SLOW=1 >/dev/null
check "the two probes share 3 s: after a health probe that took 2 s, the storage check has 1 s" "$(tail -n 1 "$tmp/curl.log")" "-s -o /dev/null -w %{http_code} --connect-timeout 1 --max-time 1 $S/cache/Final-Factory_ffu/.sccache_check"
run SERVER=$S HEALTH=0 CHECK=503 >/dev/null
check "a server that is down: only the health probe runs" "$(count . "$tmp/curl.log")" 1

echo "push to main: start, no cache folder on the machine"
run "${PUSH[@]}" SERVER=$S HEALTH=1 "${OIDCENV[@]}" LOCAL_GB=3 >/dev/null
check "the folder of its own under the runner's temp folder, read-write" "$(genv SCCACHE_DIR) $(genv SCCACHE_LOCAL_RW_MODE) $([ -d "$PRIV" ] && echo made)" "$PRIV READ_WRITE made"
check "  capped by local-gb" "$(genv SCCACHE_CACHE_SIZE)" 3G
check "  uploaded from whole: no machine folder, so no marker, no trim" "$(genv FF_RUST_CACHE_UPLOAD) $(count 'UPLOAD_DIR\|UPLOAD_SINCE\|TRIM' "$tmp/genv") $(exists "$tmp/rt/sccache-upload-since")" "1 0 no"
run SERVER=$S HEALTH=1 "${OIDCENV[@]}" >/dev/null
check "a pull request needs no local folder: remote only" "$(count SCCACHE_DIR "$tmp/genv") $(genv SCCACHE_WEBDAV_RW_MODE)" "0 READ_ONLY"
check "  and uploads nothing" "$(count FF_RUST_CACHE_UPLOAD "$tmp/genv") $(exists "$PRIV")" "0 no"
: > "$tmp/nodir"
run "${PUSH[@]}" SERVER=$S HEALTH=1 "${OIDCENV[@]}" FF_COMPILE_CACHE_DIR="$tmp/nodir/x" >/dev/null
check "a machine folder that cannot be made: warned, ignored; the job's own folder is used and uploaded from whole, nothing trimmed" "$(count '^::warning::.*cannot create' "$tmp/log") $(genv SCCACHE_DIR) $(genv FF_RUST_CACHE_UPLOAD) $(count 'UPLOAD_DIR\|UPLOAD_SINCE\|TRIM' "$tmp/genv")" "1 $PRIV 1 0"
run "${PUSH[@]}" SERVER=$S HEALTH=1 "${OIDCENV[@]}" RUNNER_TEMP="$tmp/nodir/t" >/dev/null
check "a job's own folder that cannot be made: warned, no local cache, nothing uploaded; the shared cache is still read" "$(count '^::warning::.*job.s own cache folder' "$tmp/log") $(count SCCACHE_DIR "$tmp/genv") $(count FF_RUST_CACHE_UPLOAD "$tmp/genv") $(genv SCCACHE_WEBDAV_RW_MODE)" "1 0 0 READ_ONLY"
rm -f "$tmp/nodir"

echo "push to main: start, the job has no id-token permission"
run "${PUSH[@]}" SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null
check "read-only for the shared cache" "$(senv SCCACHE_WEBDAV_RW_MODE)" READ_ONLY
check "the log names the permission" "$(count 'id-token: write' "$tmp/log")" 1
check "nothing to upload, no marker; the machine's folder is used all the same, and trimmed" "$(count FF_RUST_CACHE_UPLOAD "$tmp/genv") $(exists "$tmp/rt/sccache-upload-since") $(genv SCCACHE_DIR) $(genv FF_RUST_CACHE_TRIM)" "0 no $(mjob "$tmp/c") $tmp/c"
check "no token request" "$(count . "$tmp/curl.log")" 2
run "${PUSH[@]}" SERVER=$S HEALTH=1 >/dev/null
check "no machine folder either: no local cache at all" "$(count SCCACHE_DIR "$tmp/genv") $(count FF_RUST_CACHE_UPLOAD "$tmp/genv")" "0 0"

echo "push to main: stop uploads what this job wrote or used in the machine's folder (w8507)"
rm -rf "$tmp/c"; mkdir -p "$tmp/c"
K1=$(key abc 1); K2=$(key d0e 2); K3=$(key 9f8 3); KOLD=$(key aab 4); KJUNK=$(key ee0 9); KUSED=$(key c1d 5)
# what other jobs left in the machine's folder before this job started: three entries from long ago
entry "$KOLD" "$tmp/c"; entry "$KJUNK" "$tmp/c"; entry "$KUSED" "$tmp/c"
for k in "$KOLD" "$KJUNK" "$KUSED"; do touch -t 202001010000 "$tmp/c/${k:0:1}/${k:1:1}/$k"; done
run "${PUSH[@]}" SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" "${OIDCENV[@]}" >/dev/null
# The start step made its marker a moment ago; its time is put in a fixed past, after those files and before what follows, so
# that no file system's timestamp resolution decides these checks.
touch -t 202101010000 "$tmp/rt/sccache-upload-since"
touch -t 202201010000 "$tmp/c/${KUSED:0:1}/${KUSED:1:1}/$KUSED"   # a hit: sccache sets the entry's mtime to now when it reads it
entry "$K1" "$tmp/c"; entry "$K2" "$tmp/c"; entry "$K3" "$tmp/c"   # written by this job
: > "$tmp/c/CACHEDIR.TAG"
mkdir -p "$tmp/c/a/b"; echo x > "$tmp/c/a/b/short"; echo x > "$tmp/c/a/b/$(key zzz 9)"; mkdir -p "$tmp/c/q/r"; cp "$tmp/c/${K1:0:1}/${K1:1:1}/$K1" "$tmp/c/q/r/$K1"
check "exits 0" "$(stoprun "${OIDCENV[@]}")" 0
check "the stats are printed, the server stopped" "$(grep -c -E 'Cache hits|Cache misses|errors' "$tmp/log") $(count '^--stop-server' "$tmp/scc.log")" "3 1"
check "and how many entries the machine's folder gained, counting only sccache's layout (w8290)" "$(count "holds 6 entries, 3 more than when this job started" "$tmp/log") $(find "$tmp/rt" -name sccache-entries.start 2>/dev/null | wc -l | tr -d ' ')" "1 0"
check "four entries uploaded, each under <prefix>/<k0>/<k1>/<k2>/<key>: the three it wrote and the one it used" "$(sort "$tmp/put.log" | sed "s|$S/cache/Final-Factory_ffu/||" | cut -d' ' -f1 | tr '\n' ' ')" \
  "9/f/8/$K3 a/b/c/$K1 c/1/d/$KUSED d/0/e/$K2 "
check "each with its own bytes" "$(cut -d' ' -f2 "$tmp/put.log" | sort -u | tr '\n' ' ')" "$((7 + 64)) "
check "not what other jobs left there before the start (an old entry, a planted one), nor CACHEDIR.TAG, a short name, a non-hex name, or one in the wrong folder" "$(count . "$tmp/put.log") $(grep -c "$KJUNK\|$KOLD" "$tmp/put.log")" "4 0"
check "  and those are still in the machine's folder" "$(exists "$tmp/c/${KOLD:0:1}/${KOLD:1:1}/$KOLD") $(exists "$tmp/c/${KJUNK:0:1}/${KJUNK:1:1}/$KJUNK")" "yes yes"
check "  each file is read from the machine's folder (its physical path), and the argument list of each PUT: 2 s to connect, 30 s in all, config on stdin, the file given by -T" "$(grep -c -- " -T [^ ]*/c/././[0-9a-f]\{64\} " "$tmp/curl.log") $(grep -- ' -T ' "$tmp/curl.log" | sed "s|-T [^ ]*/[0-9a-f]\{64\} $S/cache/Final-Factory_ffu/./././[0-9a-f]\{64\}\$|-T <file> <url>|" | sort -u)" \
  "4 -fs --connect-timeout 2 --max-time 30 -K - -T <file> <url>"
check "the OIDC exchange ran in stop: identity token for the audience, posted to /v1/token" "$(grep -c 'audience=ffcompilecache$' "$tmp/curl.log") $(grep -c "^-fs --max-time 5 -K - $S/v1/token\$" "$tmp/curl.log")" "1 1"
check "the token is masked, and the OIDC token too" "$(count '^::add-mask::wtok-SECRET_123$' "$tmp/log") $(count '^::add-mask::hdr.payload.sig$' "$tmp/log")" "1 1"
check "each mask comes before any other mention" "$(grep -n 'wtok-SECRET_123\|hdr.payload.sig' "$tmp/log" | cut -d: -f1 | tr '\n' ' ')" "$(grep -n 'add-mask' "$tmp/log" | cut -d: -f1 | tr '\n' ' ')"
check "no secret printed other than in the mask lines" "$(grep -v '^::add-mask::' "$tmp/log" | grep -c 'wtok-SECRET_123\|hdr.payload.sig\|reqtok.A-1')" 0
check "no secret on a command line" "$(grep -c 'wtok-SECRET_123\|hdr.payload.sig\|reqtok.A-1' "$tmp/curl.log")" 0
check "the request token, the OIDC token and the write token went by curl's config on stdin" \
  "$(grep -c '^header = "Authorization: Bearer reqtok.A-1"$' "$tmp/curl.stdin") $(grep -c '^data-binary = "hdr.payload.sig"$' "$tmp/curl.stdin") $(grep -c '^header = "Authorization: Bearer wtok-SECRET_123"$' "$tmp/curl.stdin")" "1 1 4"
check "the summary" "$(grep '^rust-cache: upload to the shared cache' "$tmp/log" | sed 's/, [0-9]* s$/, N s/')" "rust-cache: upload to the shared cache: uploaded 4, skipped 0 (0 already there, 0 over 256 MiB), failed 0, N s"
check "the server was asked about the entries first, in one curl (HEAD, no token, the URLs in its config): sccache copies what it reads from the server into its folder" \
  "$(grep -c -- '^-s -I --fail-early --connect-timeout 2 --max-time 10 -w %{http_code} %{url_effective}\\n -K -$' "$tmp/curl.log") $(grep -c -- ' -I ' "$tmp/curl.log") $(grep -c '^url = "' "$tmp/curl.stdin")" "1 1 4"
check "the health probe comes before anything else (1 s to connect, 2 s in all)" "$(head -n 1 "$tmp/curl.log")" "-fs --connect-timeout 1 --max-time 2 $S/v1/health"
check "nothing is copied (the job wrote the machine's folder itself), and the folder is still held to its cap" "$(count 'copy to' "$tmp/log") $(find "$tmp/c" -name '.sccachetmp*' | wc -l | tr -d ' ') $(grep '^rust-cache: the machine' "$tmp/log" | sed 's/, [0-9]* s$/, N s/')" \
  "0 0 rust-cache: the machine's cache folder $tmp/c held to 10 GB: evicted 0, N s"

echo "push to main: stop, the server already has some"
stoprun "${OIDCENV[@]}" HEAD_HAS="/$K2" >/dev/null
check "that one is skipped, the others uploaded" "$(grep '^rust-cache: upload' "$tmp/log" | sed 's/, [0-9]* s$//')" "rust-cache: upload to the shared cache: uploaded 3, skipped 1 (1 already there, 0 over 256 MiB), failed 0"
KBIG=$(key bb0 5); entry "$KBIG" "$tmp/c"; dd if=/dev/null of="$tmp/c/b/b/$KBIG" bs=1 count=0 seek=268435457 2>/dev/null
stoprun "${OIDCENV[@]}" >/dev/null
check "a file over 256 MiB is skipped, not uploaded" "$(grep '^rust-cache: upload' "$tmp/log" | sed 's/, [0-9]* s$//') $(grep -c "$KBIG" "$tmp/put.log")" "rust-cache: upload to the shared cache: uploaded 4, skipped 1 (0 already there, 1 over 256 MiB), failed 0 0"
rm -f "$tmp/c/b/b/$KBIG"

echo "push to main: stop, failures"
stoprun "${OIDCENV[@]}" PUT_FAIL=all >/dev/null
check "three failures in a row: it stops trying" "$(count . "$tmp/put.log") $(grep '^rust-cache: upload' "$tmp/log" | sed 's/, [0-9]* s$//' | head -1)" "3 rust-cache: upload to the shared cache: uploaded 0, skipped 0 (0 already there, 0 over 256 MiB), failed 3"
check "  and says so" "$(count 'gave up after 3 failures' "$tmp/log")" 1
check "  exit 0" "$(stoprun "${OIDCENV[@]}" PUT_FAIL=all)" 0
check "  the trim of the machine's folder still runs" "$(count '^rust-cache: the machine' "$tmp/log")" 1
entry "$(key ab9 6)" "$tmp/c"; entry "$(key ac9 7)" "$tmp/c"
stoprun "${OIDCENV[@]}" PUT_FAIL="/$K2" >/dev/null
check "one failing file does not stop the rest" "$(grep '^rust-cache: upload' "$tmp/log" | sed 's/, [0-9]* s$//')" "rust-cache: upload to the shared cache: uploaded 5, skipped 0 (0 already there, 0 over 256 MiB), failed 1"
check "  no give-up" "$(count 'gave up' "$tmp/log")" 0
check "the token refused: nothing uploaded, said so, exit 0" "$(stoprun "${OIDCENV[@]}" TOKEN=no) $(exists "$tmp/put.log") $(count 'did not grant a write token' "$tmp/log")" "0 no 1"
check "the OIDC request failing: the same" "$(stoprun "${OIDCENV[@]}" OIDC=0) $(exists "$tmp/put.log")" "0 no"
check "a step without the id-token permission: nothing uploaded, names it" "$(stoprun HEALTH=1 OIDC=1 TOKEN=ok) $(exists "$tmp/put.log") $(count 'id-token: write' "$tmp/log")" "0 no 1"
check "a token with a line break in it is refused" "$(stoprun "${OIDCENV[@]}" TOKEN=evil >/dev/null; exists "$tmp/put.log")" no
check "the server not answering its health probe: nothing uploaded, said so, no token asked for (only that probe ran), exit 0, the trim still runs" \
  "$(stoprun "${OIDCENV[@]}" HEALTH=0) $(count . "$tmp/curl.log") $(count 'nothing uploaded.*does not answer' "$tmp/log") $(exists "$tmp/put.log") $(count '^rust-cache: the machine' "$tmp/log")" "0 1 1 no 1"
for rc in 7 28; do
  stoprun "${OIDCENV[@]}" HEAD_EXIT=$rc >/dev/null
  check "the HEADs ending with curl status $rc (cannot connect, timed out): no PUT tried, said so, one HEAD call" "$(exists "$tmp/put.log") $(count 'stopped answering' "$tmp/log") $(grep -c -- ' -I ' "$tmp/curl.log")" "no 1 1"
  stoprun "${OIDCENV[@]}" PUT_FAIL=all PUT_RC=$rc >/dev/null
  check "a PUT ending with $rc ends the upload there: one try, not three; said so" "$(count . "$tmp/put.log") $(count 'stopped answering' "$tmp/log") $(count 'gave up' "$tmp/log")" "1 1 0"
done
check "a time limit on the whole upload (upload-seconds): exits 0, says so, the stats still printed" \
  "$(stoprun "${OIDCENV[@]}" UPLOAD_SECONDS=1 PUT_SLOW=1) $(count 'time limit of 1 s' "$tmp/log") $(grep -c 'Cache hits' "$tmp/log")" "0 1 1"
check "a bad upload-seconds: 120, warned" "$(stoprun "${OIDCENV[@]}" UPLOAD_SECONDS=soon >/dev/null; count '^::warning::.*upload-seconds' "$tmp/log")" 1
if [ "$lnk" = yes ]; then
  # find follows no link, and the folder is read by its physical path: a link in an entry's place, or for the folder itself, uploads nothing
  KL=$(key f1f 8); : > "$tmp/outside"; mkdir -p "$tmp/c/${KL:0:1}/${KL:1:1}"; ln -s "$tmp/outside" "$tmp/c/${KL:0:1}/${KL:1:1}/$KL"
  stoprun "${OIDCENV[@]}" >/dev/null
  check "an entry that is a link is not uploaded" "$(grep -c "$KL" "$tmp/put.log") $(grep '^rust-cache: upload' "$tmp/log" | sed 's/, [0-9]* s$//')" "0 rust-cache: upload to the shared cache: uploaded 6, skipped 0 (0 already there, 0 over 256 MiB), failed 0"
  rm -f "$tmp/c/${KL:0:1}/${KL:1:1}/$KL" "$tmp/outside"
  ln -s "$tmp/c" "$tmp/clink"
  check "the machine's folder swapped for a link: nothing uploaded through it, said so, exit 0" "$(stoprun "${OIDCENV[@]}" FF_RUST_CACHE_UPLOAD_DIR="$tmp/clink") $(count 'nothing uploaded' "$tmp/log") $(exists "$tmp/put.log")" "0 1 no"
  rm -f "$tmp/clink"
fi
check "the marker gone: nothing uploaded (never the whole folder), said so, exit 0" "$(rm -f "$tmp/rt/sccache-upload-since"; stoprun "${OIDCENV[@]}") $(count 'nothing uploaded' "$tmp/log") $(exists "$tmp/put.log")" "0 1 no"
: > "$tmp/rt/sccache-upload-since"
check "the machine's folder gone: nothing uploaded, said so, exit 0" "$(rm -rf "$tmp/c"; stoprun "${OIDCENV[@]}") $(count 'nothing uploaded' "$tmp/log") $(exists "$tmp/put.log")" "0 1 no"
entry "$K1" "$tmp/c"
check "the marker setting empty: nothing uploaded from the folder" "$(rm -f "$tmp/put.log"; stoprun "${OIDCENV[@]}" FF_RUST_CACHE_UPLOAD_SINCE= SCCACHE_DIR="$tmp/c") $(exists "$tmp/put.log")" "0 no"
check "no folder setting on a job that used the machine's folder: never a fall back to SCCACHE_DIR (the whole folder)" "$(rm -f "$tmp/put.log"; stoprun "${OIDCENV[@]}" FF_RUST_CACHE_UPLOAD_DIR= SCCACHE_DIR="$tmp/c") $(count 'nothing uploaded: this job used' "$tmp/log") $(exists "$tmp/put.log")" "0 1 no"

echo "push to main: stop, no machine folder: everything in the job's own folder is uploaded"
run "${PUSH[@]}" SERVER=$S HEALTH=1 "${OIDCENV[@]}" >/dev/null
entry "$K1"; entry "$K2"; entry "$KOLD"
touch -t 202001010000 "$PRIV/${KOLD:0:1}/${KOLD:1:1}/$KOLD"
check "no marker, no machine folder in the settings" "$(count 'UPLOAD_DIR\|UPLOAD_SINCE\|TRIM' "$tmp/genv") $(exists "$tmp/rt/sccache-upload-since")" "0 no"
check "stop: exits 0, and uploads all three, old or not" "$(stoprun "${OIDCENV[@]}") $(count . "$tmp/put.log") $(grep '^rust-cache: upload' "$tmp/log" | sed 's/, [0-9]* s$//')" "0 3 rust-cache: upload to the shared cache: uploaded 3, skipped 0 (0 already there, 0 over 256 MiB), failed 0"
check "  no trim, nothing copied" "$(count '^rust-cache: the machine' "$tmp/log") $(count 'copy to' "$tmp/log")" "0 0"
check "the job's own folder gone: nothing uploaded, exit 0" "$(rm -rf "$PRIV"; stoprun "${OIDCENV[@]}") $(count 'nothing uploaded' "$tmp/log")" "0 1"

echo "push to main: stop, no server, the machine's folder is held to local-gb"
rm -rf "$tmp/c"; mkdir -p "$tmp/c"
run "${PUSH[@]}" FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null
entry "$K1" "$tmp/c"
check "a write job with no server: stop never calls curl, holds the folder to its cap, exit 0" "$(stoprun) $(exists "$tmp/curl.log") $(grep '^rust-cache: the machine' "$tmp/log" | sed 's/, [0-9]* s$/, N s/')" "0 no rust-cache: the machine's cache folder $tmp/c held to 10 GB: evicted 0, N s"
check "  the start step hands its sccache to stop" "$(genv FF_RUST_CACHE_SCC)" "$tmp/bin/sccache"
check "  a stop step that would find no sccache of its own (w7864, run 47312614026) runs the start's, and trims" \
  "$(stoprun PATH="$tmp/binc:/usr/bin:/bin" >/dev/null; grep '^rust-cache: the machine' "$tmp/log" | sed 's/, [0-9]* s$/, N s/')" "rust-cache: the machine's cache folder $tmp/c held to 10 GB: evicted 0, N s"
check "  with none at all, it warns and exits 0" \
  "$(stoprun PATH="$tmp/binc:/usr/bin:/bin" FF_RUST_CACHE_SCC=) $(count '^::warning::.*finds none' "$tmp/log")" "0 1"
mkdir -p "$tmp/c/${K1:0:1}/${K1:1:1}"; touch -t 202001010000 "$tmp/c/${K1:0:1}/${K1:1:1}/.sccachetmp-old-1"; touch "$tmp/c/${K1:0:1}/${K1:1:1}/.sccachetmp-new-2"
stoprun >/dev/null
check "the trim removes temp files over an hour old (a killed writer's), not a fresh one" "$(exists "$tmp/c/${K1:0:1}/${K1:1:1}/.sccachetmp-old-1") $(exists "$tmp/c/${K1:0:1}/${K1:1:1}/.sccachetmp-new-2")" "no yes"

echo "push to main: stop holds the machine's folder to local-gb, oldest files first"
rm -rf "$tmp/c"; mkdir -p "$tmp/c"
run "${PUSH[@]}" FF_COMPILE_CACHE_DIR="$tmp/c" LOCAL_GB=1 >/dev/null
KA=$(key a1a 1); KB=$(key b2b 2); KC=$(key c3c 3)
for k in "$KA" "$KB" "$KC"; do entry "$k" "$tmp/c"; dd if=/dev/null of="$tmp/c/${k:0:1}/${k:1:1}/$k" bs=1 count=0 seek=419430400 2>/dev/null; done
touch -t 202001010000 "$tmp/c/${KA:0:1}/${KA:1:1}/$KA"; touch -t 202101010000 "$tmp/c/${KB:0:1}/${KB:1:1}/$KB"; touch -t 202201010000 "$tmp/c/${KC:0:1}/${KC:1:1}/$KC"
: > "$tmp/c/CACHEDIR.TAG"; entry "$K1" "$tmp/c"
check "exits 0" "$(stoprun)" 0
check "400 MiB three times is over 1 GiB: the oldest goes, the others stay, and so does the entry just written" "$(exists "$tmp/c/${KA:0:1}/${KA:1:1}/$KA") $(exists "$tmp/c/${KB:0:1}/${KB:1:1}/$KB") $(exists "$tmp/c/${KC:0:1}/${KC:1:1}/$KC") $(exists "$tmp/c/${K1:0:1}/${K1:1:1}/$K1")" "no yes yes yes"
check "  it says how many: one of the three" "$(grep '^rust-cache: the machine' "$tmp/log" | sed 's/, [0-9]* s$/, N s/')" "rust-cache: the machine's cache folder $tmp/c held to 1 GB: evicted 1, N s"
check "  files that are not entries are left" "$(exists "$tmp/c/CACHEDIR.TAG")" yes
check "  under the limit: nothing more goes" "$(stoprun >/dev/null; grep -c 'evicted 0' "$tmp/log")" 1


echo "a job that did not write never uploads or asks for a token; it uses the machine's folder like any other"
run SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" "${OIDCENV[@]}" >/dev/null
check "a pull request reads and writes the machine's folder (w8290)" "$(genv SCCACHE_DIR) $(genv SCCACHE_LOCAL_RW_MODE) $(count UPLOAD "$tmp/genv")" "$(mjob "$tmp/c") READ_WRITE 0"
check "  its server never evicts there; stop trims it to the machine's cap" "$(genv SCCACHE_CACHE_SIZE) $(senv SCCACHE_CACHE_SIZE) $(genv FF_RUST_CACHE_TRIM) $(genv FF_RUST_CACHE_GB)" "$(mcap 10) 1000000G $tmp/c 10"
entry "$(key ad9 8)" "$tmp/c"
check "a pull request's stop: exits 0" "$(stoprun "${OIDCENV[@]}")" 0
check "  no OIDC, no HEAD, no PUT: curl never ran" "$(exists "$tmp/curl.log")" "no"
check "  the folder held to 10 GB, nothing over it" "$(grep '^rust-cache: the machine' "$tmp/log" | sed 's/, [0-9]* s$/, N s/')" "rust-cache: the machine's cache folder $tmp/c held to 10 GB: evicted 0, N s"

echo "a pull request: stop holds the machine's folder to local-gb and deletes nothing through a link (review w8290 D1/D2)"
rm -rf "$tmp/c" "$tmp/victim"; mkdir -p "$tmp/c" "$tmp/victim"
run SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" LOCAL_GB=1 >/dev/null
KA=$(key a1a 1); KB=$(key b2b 2); KC=$(key c3c 3); KV=$(key d4d 4)
for k in "$KA" "$KB" "$KC"; do entry "$k" "$tmp/c"; dd if=/dev/null of="$tmp/c/${k:0:1}/${k:1:1}/$k" bs=1 count=0 seek=419430400 2>/dev/null; done
touch -t 202001010000 "$tmp/c/${KA:0:1}/${KA:1:1}/$KA"; touch -t 202101010000 "$tmp/c/${KB:0:1}/${KB:1:1}/$KB"; touch -t 202201010000 "$tmp/c/${KC:0:1}/${KC:1:1}/$KC"
# a worker's link inside the folder, to a folder that looks like entries, older than any of them
mkdir -p "$tmp/victim/${KV:1:1}"; dd if=/dev/null of="$tmp/victim/${KV:1:1}/$KV" bs=1 count=0 seek=419430400 2>/dev/null
touch -t 201901010000 "$tmp/victim/${KV:1:1}/$KV"; ln -s "$tmp/victim" "$tmp/c/${KV:0:1}"
check "exits 0" "$(stoprun)" 0
check "the oldest entry in the folder goes, the others stay, and the file behind the link is not touched" "$(exists "$tmp/c/${KA:0:1}/${KA:1:1}/$KA") $(exists "$tmp/c/${KB:0:1}/${KB:1:1}/$KB") $(exists "$tmp/c/${KC:0:1}/${KC:1:1}/$KC") $(exists "$tmp/victim/${KV:1:1}/$KV")" "no yes yes yes"
check "  it says how many" "$(grep '^rust-cache: the machine' "$tmp/log" | sed 's/, [0-9]* s$/, N s/')" "rust-cache: the machine's cache folder $tmp/c held to 1 GB: evicted 1, N s"
rm -rf "$tmp/c" "$tmp/c2"; mkdir -p "$tmp/c2"; ln -s "$tmp/c2" "$tmp/c"
run SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null
check "a machine folder that is itself a link is not used, with a warning" "$(count "$tmp/c" "$tmp/genv") $(count 'is a link; not using it' "$tmp/log")" "0 1"
rm -rf "$tmp/c" "$tmp/victim"; mkdir -p "$tmp/c" "$tmp/victim"
run SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" LOCAL_GB=1 >/dev/null
for k in "$KA" "$KB" "$KC"; do entry "$k" "$tmp/c"; dd if=/dev/null of="$tmp/c/${k:0:1}/${k:1:1}/$k" bs=1 count=0 seek=419430400 2>/dev/null; done
touch -t 202001010000 "$tmp/c/${KA:0:1}/${KA:1:1}/$KA"; touch -t 202101010000 "$tmp/c/${KB:0:1}/${KB:1:1}/$KB"; touch -t 202201010000 "$tmp/c/${KC:0:1}/${KC:1:1}/$KC"
# a file outside, and a worker's file in the folder whose name, after a newline, reads as an old entry line naming it
dd if=/dev/null of="$tmp/victim/$KV" bs=1 count=0 seek=419430400 2>/dev/null
nl="$tmp/c/${KB:0:1}/${KB:1:1}/z
1 419430400 $tmp/victim/$KV"
: > "$nl"; touch -t 201901010000 "$nl"
check "a name with a newline in it names no file to delete (review w8290 D2): exits 0" "$(stoprun)" 0
check "  the oldest entry goes, the file outside stays" "$(exists "$tmp/c/${KA:0:1}/${KA:1:1}/$KA") $(exists "$tmp/c/${KB:0:1}/${KB:1:1}/$KB") $(exists "$tmp/victim/$KV")" "no yes yes"
rm -rf "$tmp/c" "$tmp/c2" "$tmp/victim"; mkdir -p "$tmp/c2"; ln -s "$tmp/c2" "$tmp/c"
run SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c/" >/dev/null
check "  a trailing slash does not hide the link (review w8290 D4)" "$(count "$tmp/c" "$tmp/genv") $(count 'is a link; not using it' "$tmp/log")" "0 1"
# abspath (review w8290): a Windows path from Git Bash (RUNNER_TEMP, SCCACHE_DIR) is absolute; a relative one gets PWD
eval "$(sed -n '/^abspath() {/,/^}/p' "$here/rust-cache.sh")"
apath=; w=; for p in 'V:/ffw/_work/_temp/x.count' 'V:\ffw\_work\_temp\x.count' '/tmp/x' 'rel/x'; do abspath "$p"; w="${w}[${apath}]"; done
check "abspath: V:/ and V:\\ paths and /paths stay as they are, a relative one is put under PWD" "$w" "[V:/ffw/_work/_temp/x.count][V:\\ffw\\_work\\_temp\\x.count][/tmp/x][$PWD/rel/x]"
rm -f "$tmp/c"; rm -rf "$tmp/c2" "$tmp/victim"; mkdir -p "$tmp/c"
run GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/feature SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" "${OIDCENV[@]}" >/dev/null
check "a push to another branch writes the machine's folder too" "$(genv SCCACHE_DIR) $(genv SCCACHE_LOCAL_RW_MODE)" "$(mjob "$tmp/c") READ_WRITE"
stoprun "${OIDCENV[@]}" >/dev/null
check "  its stop: curl never ran" "$(exists "$tmp/curl.log")" no

echo "never a token unless it is a push to main"
run SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" "${OIDCENV[@]}" >/dev/null
check "pull request: only the two probes" "$(count . "$tmp/curl.log") $(count 'v1/token' "$tmp/curl.log")" "2 0"
check "pull request: remote read-only" "$(senv SCCACHE_WEBDAV_RW_MODE)" READ_ONLY
check "pull request: local read-write (w8290)" "$(genv SCCACHE_LOCAL_RW_MODE)" READ_WRITE
run GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/feature SERVER=$S HEALTH=1 "${OIDCENV[@]}" >/dev/null
check "push to another branch: only the probes" "$(count . "$tmp/curl.log")" 2
run GITHUB_EVENT_NAME=schedule GITHUB_REF=refs/heads/main SERVER=$S HEALTH=1 "${OIDCENV[@]}" >/dev/null
check "a schedule on main: only the probes" "$(count . "$tmp/curl.log")" 2
run GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/master SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" "${OIDCENV[@]}" >/dev/null
check "a push to master (a repository whose default branch it is): no token asked for" "$(count . "$tmp/curl.log")" 2
check "  the remote is read-only" "$(grep -c '^SCCACHE_WEBDAV_RW_MODE=READ_ONLY$' "$tmp/scc.env")" 1
check "  while the local disk, the machine's folder, is written (w8290)" "$(genv SCCACHE_LOCAL_RW_MODE) $(genv SCCACHE_DIR)" "READ_WRITE $(mjob "$tmp/c")"
run GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/main DEFAULT_BRANCH=develop SERVER=$S HEALTH=1 "${OIDCENV[@]}" >/dev/null
check "main is the one ref that writes, whatever the repository's default branch" "$(genv FF_RUST_CACHE_UPLOAD)" 1

echo "the server input and the runner's address"
run SERVER=http://in:1 FF_COMPILE_CACHE_URL=http://env:2 HEALTH=1 >/dev/null
check "the input beats FF_COMPILE_CACHE_URL" "$(genv SCCACHE_WEBDAV_ENDPOINT)" http://in:1/cache
check "and is the one probed" "$(head -n 1 "$tmp/curl.log")" "-fs --connect-timeout 1 --max-time 2 http://in:1/v1/health"
run FF_COMPILE_CACHE_URL=http://env:2 HEALTH=1 >/dev/null
check "no input: FF_COMPILE_CACHE_URL" "$(genv SCCACHE_WEBDAV_ENDPOINT)" http://env:2/cache
run SERVER= FF_COMPILE_CACHE_URL=http://env:2 HEALTH=1 >/dev/null
check "a set but empty input: FF_COMPILE_CACHE_URL" "$(genv SCCACHE_WEBDAV_ENDPOINT)" http://env:2/cache
run SERVER='ftp://x; touch pwned' HEALTH=1 >/dev/null
check "not an http address: warned, nothing probed" "$(count '^::warning::.*not an http' "$tmp/log") $(count . "$tmp/curl.log")" "1 0"

echo "base directories"
run FF_COMPILE_CACHE_DIR="$tmp/c" CARGO_HOME=/h/.cargo BASEDIRS=$'/x/a\n\n/x/b\r' >/dev/null
check "':' on Linux and macOS" "$(genv SCCACHE_BASEDIRS)" "/w/ffu:/h/.cargo:$tmp/rt:/x/a:/x/b"
run FF_COMPILE_CACHE_DIR="$tmp/c" RUNNER_OS=Windows RUST_CACHE_TEST_UNAME=MINGW64_NT GITHUB_WORKSPACE='D:\a\ffu\ffu' CARGO_HOME='C:\Users\r\.cargo' RUNNER_TEMP='D:\a\_temp' BASEDIRS='E:\x' >/dev/null
check "';' on Windows" "$(genv SCCACHE_BASEDIRS)" 'D:\a\ffu\ffu;C:\Users\r\.cargo;D:\a\_temp;E:\x'
run FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null
check "no CARGO_HOME: its default, \$HOME/.cargo, is in" "$(genv SCCACHE_BASEDIRS)" "/w/ffu:/home/t/.cargo:$tmp/rt"

echo "CARGO_HOME (sccache hashes CARGO_* into its keys: both sides of a shared cache need the same value)"
run FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null
check "unset: exported as \$HOME/.cargo to the later steps and the server" "$(genv CARGO_HOME) $(senv CARGO_HOME)" "/home/t/.cargo /home/t/.cargo"
run FF_COMPILE_CACHE_DIR="$tmp/c" CARGO_HOME=/h/.cargo >/dev/null
check "set: exported as it is" "$(genv CARGO_HOME) $(senv CARGO_HOME)" "/h/.cargo /h/.cargo"
run PATH="$tmp/bin:$tmp/bincyg:/usr/bin:/bin" RUNNER_OS=Windows FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null
check "Windows, unset: the native form, and in the base directories" "$(genv CARGO_HOME) $(genv SCCACHE_BASEDIRS)" "W:/home/t/.cargo /w/ffu;W:/home/t/.cargo;$tmp/rt"
run VERB=start >/dev/null
check "cache off: CARGO_HOME is not touched" "$(count '^CARGO_HOME=' "$tmp/genv")" 0

echo "the sccache server's port"
run FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null; p1=$(genv SCCACHE_SERVER_PORT)
run FF_COMPILE_CACHE_DIR="$tmp/c" RUNNER_NAME=another-runner >/dev/null; p2=$(genv SCCACHE_SERVER_PORT)
check "in 4300..4799" "$([ "$p1" -ge 4300 ] && [ "$p1" -le 4799 ] && [ "$p2" -ge 4300 ] && [ "$p2" -le 4799 ] && echo yes)" yes
run FF_COMPILE_CACHE_DIR="$tmp/c" RUNNER_NAME=r1 >/dev/null
check "set by the runner's name: the same name, the same port" "$(genv SCCACHE_SERVER_PORT)" "$p1"
check "idles out after 30 minutes" "$(genv SCCACHE_IDLE_TIMEOUT)" 1800
check "a server that dies mid-build does not fail it: the client compiles locally (w8290)" "$(genv SCCACHE_IGNORE_SERVER_IO_ERROR)" 1
check "error log under the runner's temp folder" "$(genv SCCACHE_ERROR_LOG)" "$tmp/rt/sccache-error.log"
check "the server is started, and no server is stopped first: whatever answers on the port is not this job's" "$(tr '\n' ' ' < "$tmp/scc.log" | sed 's/ $//')" "--start-server"

echo "the port the installer chose (FF_SCCACHE_PORT)"
run FF_COMPILE_CACHE_DIR="$tmp/c" FF_SCCACHE_PORT=4719 >/dev/null
check "used when set" "$(genv SCCACHE_SERVER_PORT) $(senv SCCACHE_SERVER_PORT)" "4719 4719"
run FF_COMPILE_CACHE_DIR="$tmp/c" FF_SCCACHE_PORT=20000 RUNNER_NAME=r1 >/dev/null
check "  whatever the runner's name, and outside the hash's range" "$(genv SCCACHE_SERVER_PORT)" 20000
for bad in 0 70000 abc "4 7" ""; do
  run FF_COMPILE_CACHE_DIR="$tmp/c" FF_SCCACHE_PORT="$bad" RUNNER_NAME=r1 >/dev/null
  check "'$bad' is not a port: the hash is used$([ -n "$bad" ] && echo ', warned')" "$(genv SCCACHE_SERVER_PORT) $(count '^::warning::.*FF_SCCACHE_PORT' "$tmp/log")" "$p1 $([ -n "$bad" ] && echo 1 || echo 0)"
done

echo "Windows: native paths in GITHUB_ENV when cygpath exists"
run PATH="$tmp/bin:$tmp/bincyg:/usr/bin:/bin" RUNNER_OS=Windows "${PUSH[@]}" SERVER=$S HEALTH=1 "${OIDCENV[@]}" FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null
check "the machine's folder, the error log and the wrapper" "$(genv SCCACHE_DIR) $(genv SCCACHE_ERROR_LOG) $(genv RUSTC_WRAPPER)" "W:$(mjob "$tmp/c") W:$tmp/rt/sccache-error.log W:$tmp/bin/sccache"
check "the machine's folder and the marker the stop step uploads from and by" "$(genv FF_RUST_CACHE_UPLOAD_DIR) $(genv FF_RUST_CACHE_UPLOAD_SINCE) $(genv FF_RUST_CACHE_TRIM)" "W:$tmp/c W:$tmp/rt/sccache-upload-since W:$tmp/c"
run PATH="$tmp/bin:$tmp/bincyg:/usr/bin:/bin" RUNNER_OS=Windows "${PUSH[@]}" SERVER=$S HEALTH=1 "${OIDCENV[@]}" >/dev/null
check "the job-local folder, when there is no machine folder" "$(genv SCCACHE_DIR)" "W:$PRIV"
run PATH="$tmp/bin:$tmp/bincyg:/usr/bin:/bin" RUNNER_OS=Windows FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null
check "the machine's folder a pull request reads" "$(genv SCCACHE_DIR)" "W:$(mjob "$tmp/c")"
run PATH="$tmp/bin:$tmp/bincyg:/usr/bin:/bin" RUNNER_OS=Linux FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null
check "not on Linux, even when cygpath is there" "$(genv SCCACHE_DIR)" "$(mjob "$tmp/c")"
# Git Bash has a real cygpath in /usr/bin, which PATH cannot leave out: name one that is not there.
run RUNNER_OS=Windows RUST_CACHE_CYGPATH=no-such-cygpath FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null
check "no cygpath: left as it is" "$(genv SCCACHE_DIR)" "$(mjob "$tmp/c")"

echo "a port that something else holds"
# A Python that runs: on Windows python3 can be the Microsoft Store's stub, which is found but runs nothing.
py=
for c in python3 python; do "$c" -I -c pass >/dev/null 2>&1 && { py=$c; break; }; done
if [ -n "$py" ]; then
  "$py" -I -c 'import socket, time
s = socket.socket(); s.bind(("127.0.0.1", 0)); s.listen(5)
print(s.getsockname()[1], flush=True); time.sleep(120)' > "$tmp/lport" &
  lpid=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$tmp/lport" ] && break; sleep 0.3; done
  lp=$(head -n 1 "$tmp/lport" | tr -d '\r')
  check "exits 0" "$(run FF_COMPILE_CACHE_DIR="$tmp/c" FF_SCCACHE_PORT="$lp")" 0
  check "the cache is off for this job: RUSTC_WRAPPER is cleared, and no FF_RUST_CACHE_ON" "$(tail -n 1 "$tmp/genv") $(count FF_RUST_CACHE_ON "$tmp/genv")" "RUSTC_WRAPPER= 0"
  check "one line says so" "$(count 'already in use by a server this job did not start' "$tmp/log")" 1
  check "sccache is never run: that server is not stopped, nor started over" "$(exists "$tmp/scc.log")" no
  check "a write job too: no sccache call, no upload recorded" "$(run "${PUSH[@]}" SERVER=$S HEALTH=1 "${OIDCENV[@]}" FF_COMPILE_CACHE_DIR="$tmp/c" FF_SCCACHE_PORT="$lp" >/dev/null; exists "$tmp/scc.log") $(count FF_RUST_CACHE "$tmp/genv") $(tail -n 1 "$tmp/genv")" "no 0 RUSTC_WRAPPER="
  check "its stop does nothing: it did not start that server" "$(stoprun >/dev/null; exists "$tmp/scc.log") $(exists "$tmp/curl.log")" "no no"
  kill "$lpid" 2>/dev/null; wait "$lpid" 2>/dev/null; lpid=
  check "the same port, free now: the server is started" "$(run FF_COMPILE_CACHE_DIR="$tmp/c" FF_SCCACHE_PORT="$lp" >/dev/null; genv FF_RUST_CACHE_ON)" 1
else
  # In CI each runner has one: a skip there would hide the checks.
  if [ "${GITHUB_ACTIONS:-}" = true ]; then check "a Python that runs, on a CI runner" no yes
  else echo "  skip a port that something else holds: no python"; fi
fi

echo "an sccache server that will not start"
check "exits 0" "$(run FF_COMPILE_CACHE_DIR="$tmp/c" SCC_START_FAIL=1)" 0
check "RUSTC_WRAPPER is cleared for the later steps" "$(tail -n 1 "$tmp/genv")" "RUSTC_WRAPPER="
check "says so" "$(count 'did not start' "$tmp/log")" 1
JSONQ="--show-stats --stats-format=json"
check "a failed start asks the server on the port who it is, and stops it when it is this job's (its folder, or its base directories)" "$(tr '\n' ' ' < "$tmp/scc.log" | sed 's/ $//')" "--start-server $JSONQ --stop-server"
run SERVER=$S HEALTH=1 SCC_START_FAIL=1 >/dev/null
check "  a job with no local folder: by its base directories" "$(tr '\n' ' ' < "$tmp/scc.log" | sed 's/ $//')" "--start-server $JSONQ --stop-server"
run FF_COMPILE_CACHE_DIR="$tmp/c" SCC_START_FAIL=1 SCC_WHO=foreign >/dev/null
check "  another job's server (another folder, other base directories): left alone, said so; the start still fails the same way" "$(tr '\n' ' ' < "$tmp/scc.log" | sed 's/ $//') $(count 'not shown to be this job' "$tmp/log") $(tail -n 1 "$tmp/genv")" "--start-server $JSONQ 1 RUSTC_WRAPPER="
run FF_COMPILE_CACHE_DIR="$tmp/c" SCC_START_FAIL=1 SCC_WHO=none >/dev/null
check "  a server that does not answer: left alone" "$(tr '\n' ' ' < "$tmp/scc.log" | sed 's/ $//') $(count 'not shown to be this job' "$tmp/log")" "--start-server $JSONQ 1"
check "no FF_RUST_CACHE_ON" "$(count FF_RUST_CACHE_ON "$tmp/genv")" 0
run "${PUSH[@]}" SERVER=$S HEALTH=1 "${OIDCENV[@]}" FF_COMPILE_CACHE_DIR="$tmp/c" SCC_START_FAIL=1 >/dev/null
check "a write job: the wrapper is cleared, nothing is recorded for the stop to upload or trim" "$(tail -n 1 "$tmp/genv") $(count 'FF_RUST_CACHE_\(UPLOAD\|SERVER\|TRIM\|ON\)' "$tmp/genv") $(grep -c 'wtok' "$tmp/genv")" "RUSTC_WRAPPER= 0 0"
check "only the start's exit status decides: a server that is not up but whose start succeeded keeps the wrapper (--show-stats would read zeros either way)" "$(run FF_COMPILE_CACHE_DIR="$tmp/c" SCC_DIES=1 >/dev/null; genv RUSTC_WRAPPER)" "$tmp/bin/sccache"
check "the stats are never asked for at start" "$(run FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null; count '--show-stats' "$tmp/scc.log")" 0

echo "an sccache that hangs"
check "a start that hangs: exits 0 after its time limit" "$(run FF_COMPILE_CACHE_DIR="$tmp/c" RUST_CACHE_START_SECS=1 RUST_CACHE_CALL_SECS=1 SCC_HANG=--start-server)" 0
check "  counts as a failure: the wrapper is cleared" "$(tail -n 1 "$tmp/genv")" "RUSTC_WRAPPER="
check "  says so" "$(count 'did not start' "$tmp/log")" 1
check "  and it is stopped after it, as the server there is this job's" "$(tr '\n' ' ' < "$tmp/scc.log" | sed 's/ $//')" "--start-server $JSONQ --stop-server"
check "  never FF_RUST_CACHE_ON" "$(count FF_RUST_CACHE_ON "$tmp/genv")" 0
check "a stop-server that hangs after a failed start does not stop the start's verdict" "$(run FF_COMPILE_CACHE_DIR="$tmp/c" RUST_CACHE_START_SECS=1 RUST_CACHE_CALL_SECS=1 SCC_HANG=--stop-server)" 0
check "a command that ends well inside its limit is not held up" "$(run FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null; genv FF_RUST_CACHE_ON)" 1

echo "a hung sccache on Windows: the native process is ended too"
run PATH="$tmp/binw:$tmp/bin:/usr/bin:/bin" RUST_CACHE_PROC="$tmp/proc" FF_COMPILE_CACHE_DIR="$tmp/c" RUST_CACHE_START_SECS=1 RUST_CACHE_CALL_SECS=1 SCC_HANG=--start-server >/dev/null
check "taskkill //F //T on the Windows pid MSYS keeps in /proc/PID/winpid" "$(cat "$tmp/taskkill.log" 2>/dev/null | head -n 1)" "//F //T //PID 4242"
check "  the job carries on without a cache" "$(tail -n 1 "$tmp/genv")" "RUSTC_WRAPPER="
# A /proc of our own where MSYS kept no winpid: on a real Windows host /proc has the real one.
run PATH="$tmp/binw:$tmp/bin:/usr/bin:/bin" RUST_CACHE_PROC="$tmp/noproc" SCC_NO_WINPID=1 FF_COMPILE_CACHE_DIR="$tmp/c" RUST_CACHE_START_SECS=1 RUST_CACHE_CALL_SECS=1 SCC_HANG=--start-server >/dev/null
check "no winpid file: no taskkill, nothing fails" "$(exists "$tmp/taskkill.log") $(tail -n 1 "$tmp/genv")" "no RUSTC_WRAPPER="
# Where the real uname says MINGW (Git Bash), one that says Linux; elsewhere the real one.
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) wl=$tmp/binl: ;; *) wl= ;; esac
run PATH="$wl$tmp/bin:/usr/bin:/bin" RUST_CACHE_PROC="$tmp/proc" FF_COMPILE_CACHE_DIR="$tmp/c" RUST_CACHE_START_SECS=1 RUST_CACHE_CALL_SECS=1 SCC_HANG=--start-server >/dev/null
check "not on a Windows host: taskkill is never called" "$(exists "$tmp/taskkill.log")" no
rm -rf "$tmp/proc"

# On a Windows host, the real thing: Git Bash's own cygpath and the winpid its /proc keeps (taskkill is still the fake).
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    echo "this Windows host's own cygpath and /proc"
    run RUNNER_OS=Windows FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null
    check "SCCACHE_DIR is what the real cygpath -m makes of it" "$(genv SCCACHE_DIR)" "$(cygpath -m "$tmp/c")"
    run FF_COMPILE_CACHE_DIR="$tmp/c" RUST_CACHE_START_SECS=1 RUST_CACHE_CALL_SECS=1 SCC_HANG=--start-server >/dev/null
    check "a hung sccache: taskkill on the winpid the real /proc kept" "$(head -n 1 "$tmp/taskkill.log" 2>/dev/null | sed 's/[0-9][0-9]*$/N/')" "//F //T //PID N" ;;
esac

echo "the breaker: a shared cache server that stops answering during the job"
brkpid() { cat "$tmp/rt/sccache-breaker.pid" 2>/dev/null; }
# until FILE exists (up to 10 s), or until it is gone
until_there() { local _; for _ in $(seq 1 40); do [ -e "$1" ] && return 0; sleep 0.25; done; return 1; }
until_gone() { local _; for _ in $(seq 1 40); do [ -e "$1" ] || return 0; sleep 0.25; done; return 1; }
dead() { local _; for _ in $(seq 1 20); do kill -0 "$1" 2>/dev/null || { echo yes; return; }; sleep 0.2; done; echo no; }
BRKGONE="WEBDAV\|MULTILEVEL\|READ_TIMEOUT\|SKIP_CACHE_CHECK"
run SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null
bp=$(brkpid)
check "a shared cache in use: a watchdog runs under the job, its pid in the runner's temp folder" "$(kill -0 "$bp" 2>/dev/null && echo yes)" yes
check "  it is not in the way of the step: the start's output has nothing of it" "$(count -i 'breaker\|watchdog' "$tmp/log")" 0
stoprun >/dev/null
check "  stop ends it, and removes the pid file" "$(dead "$bp") $(exists "$tmp/rt/sccache-breaker.pid")" "yes no"
check "  a job that was never tripped: no word of it at stop" "$(count 'breaker' "$tmp/log")" 0
run FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null
check "no shared cache: no watchdog" "$(exists "$tmp/rt/sccache-breaker.pid")" no
run SERVER=$S FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null
check "a server that was not reachable at start: no watchdog" "$(exists "$tmp/rt/sccache-breaker.pid")" no
run SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" SCC_START_FAIL=1 >/dev/null
check "a server that did not start: no watchdog" "$(exists "$tmp/rt/sccache-breaker.pid")" no

run SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" RUST_CACHE_BREAKER_SECS=1 >/dev/null
bp=$(brkpid)
echo 1 > "$tmp/health.fails"; sleep 2.5; echo 1 > "$tmp/health.fails"; sleep 2.5
check "one failed probe, then an answer, then one failed probe: not two in a row, no trip" "$(exists "$tmp/rt/sccache-breaker.tripped") $(kill -0 "$bp" 2>/dev/null && echo alive) $(tr '\n' ' ' < "$tmp/scc.log" | sed 's/ $//')" "no alive --start-server"
cp "$tmp/scc.env" "$tmp/scc.env.first"
touch "$tmp/health.down"
until_there "$tmp/rt/sccache-breaker.tripped"; until_gone "$tmp/rt/sccache-breaker.pid"
check "two failed probes in a row: the marker is written" "$(exists "$tmp/rt/sccache-breaker.tripped")" yes
check "  the server is asked who it is, stopped, started again, asked again that it came up local" "$(tr '\n' ' ' < "$tmp/scc.log" | sed 's/ $//')" "--start-server $JSONQ --stop-server --start-server $JSONQ"
check "  the new server has no WebDAV, multi-level, read-timeout or skip-check setting" "$(grep -c "$BRKGONE" "$tmp/scc.env")" 0
check "  and the rest is the first's: the same port, folder, limit, mode, base directories, idle timeout" "$(grep -v "$BRKGONE" "$tmp/scc.env.first" | cmp -s - "$tmp/scc.env" && echo same)" same
check "  the watchdog has ended" "$(dead "$bp") $(exists "$tmp/rt/sccache-breaker.pid")" "yes no"
check "  stop reports it, says nothing is uploaded, stops the server, prints the stats, exits 0" "$(stoprun "${OIDCENV[@]}") $(count 'the breaker tripped' "$tmp/log") $(count '^--stop-server' "$tmp/scc.log") $(grep -c -E 'Cache hits|Cache misses|errors' "$tmp/log") $(exists "$tmp/curl.log")" "0 1 1 3 no"

run "${PUSH[@]}" SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" "${OIDCENV[@]}" RUST_CACHE_BREAKER_SECS=1 >/dev/null
entry "$K1"; touch "$tmp/health.down"
until_there "$tmp/rt/sccache-breaker.tripped"; until_gone "$tmp/rt/sccache-breaker.pid"
check "a write job: the restarted server keeps the machine's folder, read-write" "$(senv SCCACHE_DIR) $(senv SCCACHE_LOCAL_RW_MODE) $(grep -c "$BRKGONE" "$tmp/scc.env")" "$tmp/c READ_WRITE 0"
check "  its stop: reports it, no upload (no health probe, no token, no PUT), the trim of the machine's folder still runs" \
  "$(rm -f "$tmp/put.log"; stoprun "${OIDCENV[@]}") $(count 'the breaker tripped' "$tmp/log") $(exists "$tmp/curl.log") $(exists "$tmp/put.log") $(count 'upload to the shared' "$tmp/log") $(count '^rust-cache: the machine' "$tmp/log")" "0 1 no no 0 1"

run SERVER=$S HEALTH=1 RUST_CACHE_BREAKER_SECS=1 >/dev/null
touch "$tmp/health.down"
until_there "$tmp/rt/sccache-breaker.tripped"; until_gone "$tmp/rt/sccache-breaker.pid"
check "a job with no local folder (a pull request, no machine folder): the restarted server gets a small one of its own, not sccache's default" \
  "$(senv SCCACHE_DIR) $(senv SCCACHE_CACHE_SIZE) $(senv SCCACHE_LOCAL_RW_MODE) $(grep -c "$BRKGONE" "$tmp/scc.env")" "$tmp/rt/sccache-fallback-cache 2G READ_WRITE 0"

run SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" RUST_CACHE_BREAKER_SECS=1 SCC_WHO=foreign >/dev/null
touch "$tmp/health.down"
until_there "$tmp/rt/sccache-breaker.tripped"; until_gone "$tmp/rt/sccache-breaker.pid"
check "a server on the port that is not this job's: the breaker leaves it alone (asked, not stopped or restarted)" "$(tr '\n' ' ' < "$tmp/scc.log" | sed 's/ $//')" "--start-server $JSONQ"
stoprun >/dev/null
check "  stop still reports the shared cache as gone" "$(count 'the breaker tripped' "$tmp/log")" 1

echo "stop"
check "exits 0" "$(run VERB=stop FF_RUST_CACHE_ON=1)" 0
check "prints hits, misses and errors" "$(grep -c -E 'Cache hits|Cache misses|errors' "$tmp/log")" 3
check "and stops the server" "$(grep -c -- '--stop-server' "$tmp/scc.log")" 1
check "and the rest of the stats, the compile requests too (w8290: a server that saw nothing says so)" "$(count 'Compile requests' "$tmp/log")" 1
check "stats failing: still exits 0" "$(run VERB=stop FF_RUST_CACHE_ON=1 SCC_STATS_FAIL=1)" 0
check "nothing started: nothing to stop, exits 0" "$(run VERB=stop)" 0
check "and sccache is not run" "$(exists "$tmp/scc.log")" no
check "a start that failed left a port but no FF_RUST_CACHE_ON: no stats, no sccache" "$(run VERB=stop SCCACHE_SERVER_PORT=4400 >/dev/null; exists "$tmp/scc.log")" no
check "no sccache at all: exits 0" "$(run VERB=stop FF_RUST_CACHE_ON=1 PATH="$tmp/binc:/usr/bin:/bin")" 0
check "stats that hang: exits 0, and the server is still stopped" "$(run VERB=stop FF_RUST_CACHE_ON=1 RUST_CACHE_CALL_SECS=1 SCC_HANG=--show-stats) $(count '--stop-server' "$tmp/scc.log")" "0 1"
check "a stop that hangs: exits 0" "$(run VERB=stop FF_RUST_CACHE_ON=1 RUST_CACHE_CALL_SECS=1 SCC_HANG=--stop-server)" 0

echo "the machine's config file (<dirname RUNNER_TEMP>/.ff-compile-cache.env)"
MCF=$tmp/.ff-compile-cache.env
mcf() { printf '%s\n' "$@" > "$MCF"; }
nomcf() { rm -f "$MCF"; }
# a cygpath -u as Git Bash's: V:\ffw\... becomes a path of the machine's, here under $TMPD/win
mkdir -p "$tmp/bincygu"
# shellcheck disable=SC2016  # the fake script expands its own variables
printf '#!/usr/bin/env bash\n[ "$1" = -u ] || exit 1\np=${2#?:}\necho "$TMPD/win${p//\\\\//}"\n' > "$tmp/bincygu/cygpath"; chmod +x "$tmp/bincygu/cygpath"
mcf "FF_COMPILE_CACHE_URL=$S" "FF_COMPILE_CACHE_DIR=$tmp/c" "FF_COMPILE_CACHE_GB=3" "FF_SCCACHE=$tmp/mine" "FF_SCCACHE_PORT=4411"
check "the file is read: exits 0" "$(run PATH="$tmp/binc:/usr/bin:/bin" HEALTH=1)" 0
check "  its sccache (no FF_SCCACHE in the env, none on PATH) and its folder" "$(genv RUSTC_WRAPPER) $(genv SCCACHE_DIR)" "$tmp/mine $(mjob "$tmp/c")"
check "  its port" "$(genv SCCACHE_SERVER_PORT)" 4411
check "  its address is probed" "$(head -n 1 "$tmp/curl.log")" "-fs --connect-timeout 1 --max-time 2 $S/v1/health"
check "  the job log says what it took" "$(count 'machine compile-cache config from .*: FF_COMPILE_CACHE_URL FF_COMPILE_CACHE_DIR FF_COMPILE_CACHE_GB FF_SCCACHE FF_SCCACHE_PORT$' "$tmp/log")" 1
check "  the stop step reads it too: its sccache (the file's, none on PATH) is the one that stops the server" "$(stoprun PATH="$tmp/binc:/usr/bin:/bin" >/dev/null; count '--stop-server' "$tmp/scc.log")" 1
run PATH="$tmp/binc:/usr/bin:/bin" HEALTH=1 >/dev/null
check "the file removed mid-job (w8197): stop still stops the server, with the program start ran" "$(nomcf; stoprun PATH="$tmp/binc:/usr/bin:/bin") $(count '--stop-server' "$tmp/scc.log") $(count 'nothing to stop' "$tmp/log") $(exists "$tmp/scc.up")" "0 1 0 no"
# shellcheck disable=SC2016  # the fake script expands its own variables
printf '#!/usr/bin/env bash\necho "$*" >> "$TMPD/other-scc.log"\n' > "$tmp/other-scc"; chmod +x "$tmp/other-scc"
check "  the start's program wins over a config file that names another one at stop" "$(rm -f "$tmp/other-scc.log"; mcf "FF_SCCACHE=$tmp/other-scc"; stoprun PATH="$tmp/binc:/usr/bin:/bin" >/dev/null; count '--stop-server' "$tmp/scc.log"; exists "$tmp/other-scc.log"; nomcf)" "1
no"
check "  start ignores an FF_RUST_CACHE_SCC it is handed: the program is the file's or PATH's" "$(run FF_RUST_CACHE_SCC="$tmp/other-scc" FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null; genv RUSTC_WRAPPER)" "$tmp/bin/sccache"
mcf "FF_COMPILE_CACHE_URL=$S" "FF_COMPILE_CACHE_DIR=$tmp/c" "FF_COMPILE_CACHE_GB=3" "FF_SCCACHE=$tmp/mine" "FF_SCCACHE_PORT=4411"
run PATH="$tmp/binc:/usr/bin:/bin" "${PUSH[@]}" HEALTH=1 >/dev/null
check "  its cap (a write job on the machine's folder: the trim's)" "$(genv SCCACHE_CACHE_SIZE) $(genv FF_RUST_CACHE_GB)" "$(mcap 3) 3"
run PATH="$tmp/binc:/usr/bin:/bin" FF_COMPILE_CACHE_DIR="$tmp/other" FF_SCCACHE_PORT=4499 HEALTH=1 >/dev/null
check "the environment wins over the file: its folder and port; the rest still from the file" "$(genv SCCACHE_DIR) $(genv SCCACHE_SERVER_PORT) $(genv RUSTC_WRAPPER)" "$(mjob "$tmp/other") 4499 $tmp/mine"
run PATH="$tmp/binc:/usr/bin:/bin" FF_COMPILE_CACHE_GB=8 "${PUSH[@]}" HEALTH=1 >/dev/null
check "  and its cap" "$(genv SCCACHE_CACHE_SIZE) $(genv FF_RUST_CACHE_GB)" "$(mcap 8) 8"
run PATH="$tmp/binc:/usr/bin:/bin" SERVER=http://192.168.51.251:8791 LOCAL_DIR="$tmp/inputdir" LOCAL_GB=9 "${PUSH[@]}" HEALTH=1 >/dev/null
check "an action input wins over the file: server, folder, cap" "$(head -n 1 "$tmp/curl.log" | sed 's/.* //') $(genv SCCACHE_DIR) $(genv FF_RUST_CACHE_GB)" "http://192.168.51.251:8791/v1/health $(mjob "$tmp/inputdir") 9"

rm -f "$tmp/pwned1" "$tmp/pwned2" "$tmp/pwned3" "$tmp/pwned4"
mcf "FF_COMPILE_CACHE_DIR=$tmp/c" "FF_SCCACHE=$tmp/mine" "EVIL=\$(touch $tmp/pwned1)" "SCCACHE_DIR=/evil" "RUSTC_WRAPPER=/evil" "PATH=/nonexistent" \
    "FF_COMPILE_CACHE_GB=\$(touch $tmp/pwned2)" "FF_SCCACHE_PORT=\`touch $tmp/pwned3\`" "touch $tmp/pwned4" "FF_COMPILE_URL=http://evil" "# FF_COMPILE_CACHE_URL=http://evil" "export FF_COMPILE_CACHE_URL=http://evil" "FF_COMPILE_CACHE_URL="
check "unknown keys and \$(...) values are data, never run: exits 0" "$(run PATH="$tmp/binc:/usr/bin:/bin" HEALTH=1)" 0
check "  nothing was executed" "$(exists "$tmp/pwned1")$(exists "$tmp/pwned2")$(exists "$tmp/pwned3")$(exists "$tmp/pwned4")" nononono
check "  unknown names are not set (SCCACHE_DIR and RUSTC_WRAPPER are the job's own, PATH still finds nothing else)" "$(genv SCCACHE_DIR) $(genv RUSTC_WRAPPER)" "$(mjob "$tmp/c") $tmp/mine"
check "  the literal \$(...) in a known name is only a bad value: the cap falls back to 10 and the port to the runner's name, each warned" "$(count '^::warning::.*local-gb' "$tmp/log") $(count '^::warning::.*FF_SCCACHE_PORT' "$tmp/log")" "1 1"
check "  no address came of the lines for FF_COMPILE_URL, the comment, export or an empty value" "$(exists "$tmp/curl.log")" no
check "  only the two good names were taken" "$(count 'machine compile-cache config from .*: FF_COMPILE_CACHE_DIR FF_SCCACHE FF_COMPILE_CACHE_GB FF_SCCACHE_PORT$' "$tmp/log")" 1

mcf "FF_COMPILE_CACHE_DIR=$tmp/c" "FF_SCCACHE=$tmp/mine" "FF_SCCACHE_PORT=4412"
sed -i.bak 's/$/\r/' "$MCF"; rm -f "$MCF.bak"
check "a file with Windows line ends (CRLF) is read the same" "$(run PATH="$tmp/binc:/usr/bin:/bin" >/dev/null; genv RUSTC_WRAPPER) $(genv SCCACHE_DIR) $(genv SCCACHE_SERVER_PORT)" "$tmp/mine $(mjob "$tmp/c") 4412"
printf 'FF_COMPILE_CACHE_DIR=%s\nFF_SCCACHE=%s' "$tmp/c" "$tmp/mine" > "$MCF"
check "  and one with no final newline" "$(run PATH="$tmp/binc:/usr/bin:/bin" >/dev/null; genv RUSTC_WRAPPER) $(genv SCCACHE_DIR)" "$tmp/mine $(mjob "$tmp/c")"

mcf "FF_COMPILE_CACHE_URL=$S" "FF_COMPILE_CACHE_DIR=$tmp/c" "FF_SCCACHE=$tmp/mine" "FF_SCCACHE_PORT=4414"
run PATH="$tmp/binc:/usr/bin:/bin" FF_COMPILE_CACHE_URL= HEALTH=1 >/dev/null
check "an explicit EMPTY address (the opt-out) beats the file: no probe, no address; the rest still from the file" "$(exists "$tmp/curl.log") $(genv SCCACHE_DIR) $(genv SCCACHE_SERVER_PORT)" "no $(mjob "$tmp/c") 4414"
check "  and the job log does not name it" "$(count 'machine compile-cache config from .*FF_COMPILE_CACHE_URL' "$tmp/log")" 0
run PATH="$tmp/binc:/usr/bin:/bin" FF_COMPILE_CACHE_DIR= FF_SCCACHE_PORT= HEALTH=1 >/dev/null
check "an explicit empty folder and port beat the file too: no local folder taken from it" "$(genv SCCACHE_DIR | sed 's/.*job-cache$/job/;s/.*\/c$/FILE/') $(count 'machine compile-cache config from .*FF_COMPILE_CACHE_DIR' "$tmp/log") $(count 'machine compile-cache config from .*FF_SCCACHE_PORT' "$tmp/log")" " 0 0"

printf 'FF_COMPILE_CACHE_DIR=%s\tx\nFF_SCCACHE_PORT=44\0351\nFF_SCCACHE=%s\nFF_COMPILE_CACHE_GB=1\r2\n' "$tmp/c" "$tmp/mine" > "$MCF"
run PATH="$tmp/binc:/usr/bin:/bin" >/dev/null
check "a value with a control character (a tab, an escape, a CR inside) is skipped whole; the clean line is still taken, and no folder came of it" "$(count 'machine compile-cache config from .*: FF_SCCACHE$' "$tmp/log") $(genv SCCACHE_DIR)" "1 "

mcf "FF_COMPILE_CACHE_DIR=$tmp/first" "FF_COMPILE_CACHE_DIR=$tmp/second" "FF_SCCACHE=$tmp/mine"
check "a name on two lines: the first wins" "$(run PATH="$tmp/binc:/usr/bin:/bin" >/dev/null; genv SCCACHE_DIR)" "$(mjob "$tmp/first")"
mcf "FF_COMPILE_CACHE_DIR=" "FF_COMPILE_CACHE_DIR=$tmp/second" "FF_SCCACHE=$tmp/mine"
check "  the first one WITH a value (an empty line takes nothing)" "$(run PATH="$tmp/binc:/usr/bin:/bin" >/dev/null; genv SCCACHE_DIR)" "$(mjob "$tmp/second")"
mcf "FF_COMPILE_CACHE_DIR=\"$tmp/q\"" "FF_SCCACHE=$tmp/mine"
check "quotes are not stripped: the value is taken literally, quote characters included" "$(run PATH="$tmp/binc:/usr/bin:/bin" >/dev/null; genv SCCACHE_DIR)" "$([ "$fenced" = 1 ] || echo "\"$tmp/q\"")"
mcf "FF_COMPILE_CACHE_DIR = $tmp/c" "  FF_SCCACHE=$tmp/mine"
check "spaces around the = or before the name: no such name, nothing taken" "$(run PATH="$tmp/binc:/usr/bin:/bin" >/dev/null; count 'machine compile-cache' "$tmp/log")" 0

# GITHUB_ENV is written line by line: a value from the environment with a control character must not reach it either.
mcf "FF_SCCACHE=$tmp/mine"
run PATH="$tmp/binc:/usr/bin:/bin" "${PUSH[@]}" FF_COMPILE_CACHE_DIR="$tmp/c"$'\r'"FF_X=1" HEALTH=1 >/dev/null
check "a folder with a CR from the environment: nothing carrying it in GITHUB_ENV" "$(grep -c "$(printf '\r')" "$tmp/genv" || true)" 0
run PATH="$tmp/binc:/usr/bin:/bin" "${PUSH[@]}" SERVER="http://192.168.51.250:8791"$'\t'"x" HEALTH=1 >/dev/null
check "an address with a tab: not written to GITHUB_ENV as the upload server" "$(genv FF_RUST_CACHE_SERVER)|$(grep -c "$(printf '\t')" "$tmp/genv" || true)" "|0"

nomcf
check "no file: silent, nothing set (no sccache here, as before)" "$(run PATH="$tmp/binc:/usr/bin:/bin") $(count 'machine compile-cache' "$tmp/log") $(count '^::' "$tmp/log") $(wc -l < "$tmp/genv" | tr -d ' ')" "0 0 0 0"
mkdir "$MCF"
check "a folder where the file should be: silent, nothing set" "$(run PATH="$tmp/binc:/usr/bin:/bin") $(count 'machine compile-cache' "$tmp/log") $(count '^::' "$tmp/log")" "0 0 0"
rmdir "$MCF"
mcf "FF_SCCACHE=$tmp/mine" "FF_COMPILE_CACHE_DIR=$tmp/c"; chmod 000 "$MCF"
if [ -r "$MCF" ]; then echo "  skip (the file is still readable: running as root): an unreadable file"
else check "an unreadable file: silent, nothing set" "$(run PATH="$tmp/binc:/usr/bin:/bin") $(count 'machine compile-cache' "$tmp/log") $(count '^::' "$tmp/log")" "0 0 0"; fi
chmod 644 "$MCF"
check "RUNNER_TEMP unset: no file looked for, the temp folder as before" "$(run PATH="$tmp/binc:/usr/bin:/bin" RUNNER_TEMP= >/dev/null; count 'machine compile-cache' "$tmp/log")" 0
check "a trailing slash on RUNNER_TEMP: the same folder" "$(run PATH="$tmp/binc:/usr/bin:/bin" RUNNER_TEMP="$tmp/rt/" >/dev/null; genv RUSTC_WRAPPER)" "$tmp/mine"
nomcf

printf '%s\n' "the machine's config file: a Windows RUNNER_TEMP (V:\\ffw\\...\\_work\\_temp on Git Bash)"
mkdir -p "$tmp/win/ffw/_work"
printf 'FF_COMPILE_CACHE_DIR=%s\nFF_SCCACHE=%s\nFF_SCCACHE_PORT=4413\n' "$tmp/c" "$tmp/mine" > "$tmp/win/ffw/_work/.ff-compile-cache.env"
check "with cygpath: converted with -u, the file next to _temp is read" "$(run RUST_CACHE_TEST_UNAME=MINGW64_NT PATH="$tmp/bincygu:$tmp/binc:/usr/bin:/bin" RUNNER_TEMP='V:\ffw\_work\_temp' >/dev/null; genv RUSTC_WRAPPER) $(genv SCCACHE_DIR) $(genv SCCACHE_SERVER_PORT)" "$tmp/mine $tmp/c 4413"
check "  a trailing backslash too" "$(run RUST_CACHE_TEST_UNAME=MINGW64_NT PATH="$tmp/bincygu:$tmp/binc:/usr/bin:/bin" RUNNER_TEMP="V:\\ffw\\_work\\_temp\\" >/dev/null; genv RUSTC_WRAPPER)" "$tmp/mine"
check "without cygpath: the backslashes become slashes and the same folder is read" "$(run RUST_CACHE_TEST_UNAME=MINGW64_NT PATH="$tmp/binc:/usr/bin:/bin" RUST_CACHE_CYGPATH=no-such-cygpath RUNNER_TEMP="$tmp/win\\ffw\\_work\\_temp" >/dev/null; genv RUSTC_WRAPPER) $(genv SCCACHE_SERVER_PORT)" "$tmp/mine 4413"
check "a forward-slash Windows path (V:/ffw/_work/_temp) with cygpath: converted, read" "$(run RUST_CACHE_TEST_UNAME=MINGW64_NT PATH="$tmp/bincygu:$tmp/binc:/usr/bin:/bin" RUNNER_TEMP='V:/ffw/_work/_temp' >/dev/null; genv RUSTC_WRAPPER)" "$tmp/mine"
# w8286: Git Bash's usertemp mount puts /tmp on TEMP, and the job sets TEMP=RUNNER_TEMP, so cygpath -u of the temp folder is /tmp
mkdir -p "$tmp/bincygt"
# shellcheck disable=SC2016  # the fake script expands its own variables
printf '#!/usr/bin/env bash\n[ "$1" = -u ] || exit 1\ncase "$2" in *_temp|*_temp[/\\\\]) echo /tmp; exit 0 ;; esac\np=${2#?:}\necho "$TMPD/win${p//\\\\//}"\n' > "$tmp/bincygt/cygpath"; chmod +x "$tmp/bincygt/cygpath"
check "cygpath -u answers /tmp for the temp folder (usertemp): the work folder is still found" "$(run RUST_CACHE_TEST_UNAME=MINGW64_NT PATH="$tmp/bincygt:$tmp/binc:/usr/bin:/bin" RUNNER_TEMP='V:\ffw\_work\_temp' >/dev/null; genv RUSTC_WRAPPER) $(genv SCCACHE_SERVER_PORT)" "$tmp/mine 4413"
check "cygpath that fails: the path as it is, no file, silent" "$(printf '#!/usr/bin/env bash\nexit 1\n' > "$tmp/bincygu/cygpath.bad"; mkdir -p "$tmp/bincygf"; cp "$tmp/bincygu/cygpath.bad" "$tmp/bincygf/cygpath"; chmod +x "$tmp/bincygf/cygpath"; run PATH="$tmp/bincygf:$tmp/binc:/usr/bin:/bin" RUNNER_TEMP='V:\ffw\_work\_temp') $(count 'machine compile-cache' "$tmp/log")" "0 0"
rm -rf "$tmp/win"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
