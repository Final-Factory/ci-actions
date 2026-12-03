#!/usr/bin/env bash
# test-rust-cache.sh -- rust-cache.sh against a fake sccache and a fake curl. Offline.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); lpid=; trap '[ -z "$lpid" ] || kill "$lpid" 2>/dev/null; rm -rf "$tmp"' EXIT
pass=0 fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "  ok   $1"; else fail=$((fail + 1)); echo "  FAIL $1: got [$2], want [$3]"; fi; }

mkdir -p "$tmp/bin" "$tmp/binc"
# The fake sccache logs its arguments and keeps one bit of state, whether a server is up (scc.up). --start-server
# records the environment it was started with, and fails when SCC_START_FAIL=1 (the server did not come up). SCC_HANG=<option> makes that call
# never return, as one against a port held by something that does not answer would.
# --show-stats prints stats, but as the real 0.20.1 does exits 0 with zero counts when no server is up.
cat > "$tmp/bin/sccache" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$TMPD/scc.log"
if [ "${SCC_HANG:-}" = "$1" ]; then
  # What MSYS keeps for a native process: its Windows pid, in /proc/PID/winpid (RUST_CACHE_PROC stands in for /proc).
  [ -n "${RUST_CACHE_PROC:-}" ] && { mkdir -p "$RUST_CACHE_PROC/$$"; echo 4242 > "$RUST_CACHE_PROC/$$/winpid"; }
  exec sleep 30
fi
case "$1" in
  --start-server)
    [ "${SCC_START_FAIL:-0}" = 1 ] && { echo "sccache: error: Server startup failed" >&2; exit 1; }
    env | grep -E '^(SCCACHE_|RUSTC_WRAPPER)' | sort > "$TMPD/scc.env"
    [ "${SCC_DIES:-0}" = 1 ] || : > "$TMPD/scc.up" ;;
  --stop-server) rm -f "$TMPD/scc.up" ;;
  --show-stats)
    [ "${SCC_STATS_FAIL:-0}" = 1 ] && exit 1
    if [ -e "$TMPD/scc.up" ]; then
      printf 'Compile requests   12\nCache hits   9\nCache misses   3\nCache write errors   0\nCache location   fake\n'
    else
      printf 'Compile requests   0\nCache hits   0\nCache misses   0\nCache write errors   0\nCache location   \n'
    fi ;;
esac
exit 0
FAKE
mkdir -p "$tmp/bincyg" "$tmp/binw" "$tmp/bincp"
printf '#!/usr/bin/env bash\necho MINGW64_NT-10.0\n' > "$tmp/binw/uname"; chmod +x "$tmp/binw/uname"
# shellcheck disable=SC2016  # the fake scripts expand their own variables
printf '#!/usr/bin/env bash\necho "$*" >> "$TMPD/taskkill.log"\n' > "$tmp/bin/taskkill"; chmod +x "$tmp/bin/taskkill"
printf '#!/usr/bin/env bash\nexec sleep 4\n' > "$tmp/bincp/cp"; chmod +x "$tmp/bincp/cp"
# shellcheck disable=SC2016  # the fake script expands $2 itself
printf '#!/usr/bin/env bash\necho "W:$2"\n' > "$tmp/bincyg/cygpath"; chmod +x "$tmp/bincyg/cygpath"
# The fake curl logs its arguments, and its stdin when told to read a config from it; the answer comes from
# the URL: health (HEALTH=1 up), the storage check (-w prints the HTTP status: CHECK=200 by default, 404, 503,
# or stall for a curl that times out), the OIDC request (OIDC=1 granted), the token exchange (TOKEN=ok granted).
# A HEAD (-fsI) succeeds for URLs containing HEAD_HAS. A PUT (-T file) is logged in put.log as "url bytes" and
# fails when PUT_FAIL is "all" or a part of the URL; PUT_SLOW=1 makes it take 4 s.
cat > "$tmp/bin/curl" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$TMPD/curl.log"
for a in "$@"; do last=$a; done
case " $* " in *" -K - "*) cat >> "$TMPD/curl.stdin" ;; esac
case " $* " in
  *" -fsI "*) case "$last" in *"${HEAD_HAS:-@@none@@}"*) exit 0 ;; esac; exit 22 ;;
  *" -T "*)
    prev= file=
    for a in "$@"; do [ "$prev" = -T ] && file=$a; prev=$a; done
    [ "${PUT_SLOW:-0}" = 1 ] && exec sleep 4
    echo "$last $(wc -c < "$file" | tr -d ' ')" >> "$TMPD/put.log"
    case "${PUT_FAIL:-}" in '') exit 0 ;; all) exit 22 ;; *) case "$last" in *"$PUT_FAIL"*) exit 22 ;; esac; exit 0 ;; esac ;;
esac
case " $* " in
  *" -w "*)
    case "${CHECK:-200}" in stall) echo 000; exit 28 ;; *) echo "${CHECK:-200}"; exit 0 ;; esac ;;
esac
case "$last" in
  */v1/health) [ "${HEALTH:-0}" = 1 ] && { echo ok; exit 0; }; exit 7 ;;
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

run() {   # env assignments... ; prints the script's exit status
  : > "$tmp/log"; rm -rf "$tmp/scc.log" "$tmp/curl.log" "$tmp/curl.stdin" "$tmp/put.log" "$tmp/taskkill.log"
  if [ -z "${keep:-}" ]; then   # keep=1: a later step of the same job: its GITHUB_ENV, temp folder and server stay
    : > "$tmp/genv"; rm -rf "$tmp/scc.env" "$tmp/scc.up" "$tmp/rt"; mkdir -p "$tmp/rt"
  fi
  (
    # Whatever the machine running the tests already has set must not reach the script.
    for v in VERB SERVER LOCAL_DIR LOCAL_GB BASEDIRS CARGO_HOME FFGHR_GIT_MIRROR SCCACHE_SERVER_PORT \
             ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN FF_COMPILE_CACHE_URL FF_COMPILE_CACHE_DIR \
             FF_COMPILE_CACHE_GB FF_SCCACHE FF_SCCACHE_PORT FF_RUST_CACHE_ON FF_RUST_CACHE_UPLOAD FF_RUST_CACHE_SERVER \
             FF_RUST_CACHE_COPY_TO UPLOAD_SECONDS RUST_CACHE_START_SECS RUST_CACHE_CALL_SECS RUST_CACHE_COPY_SECS \
             RUST_CACHE_PROC HEALTH CHECK OIDC TOKEN HEAD_HAS PUT_FAIL PUT_SLOW SCC_START_FAIL SCC_STATS_FAIL SCC_DIES SCC_HANG; do unset "$v"; done
    env PATH="$tmp/bin:/usr/bin:/bin" TMPD="$tmp" GITHUB_ENV="$tmp/genv" \
        GITHUB_REPOSITORY=Final-Factory/ffu GITHUB_WORKSPACE=/w/ffu RUNNER_TEMP="$tmp/rt" RUNNER_NAME=r1 \
        RUNNER_OS=Linux GITHUB_EVENT_NAME=pull_request GITHUB_REF=refs/pull/7/merge \
        VERB=start "$@" "$here/rust-cache.sh" > "$tmp/log" 2>&1
  )
  echo $?
}
senv() { sed -n "s/^$1=//p" "$tmp/scc.env" | tail -n 1; }   # what the sccache server was started with
genv() { sed -n "s/^$1=//p" "$tmp/genv" | tail -n 1; }   # the last value written to GITHUB_ENV
exists() { [ -e "$1" ] && echo yes || echo no; }
count() { [ -f "$2" ] || { echo 0; return; }; grep -c -- "$1" "$2" || true; }

# stoprun [ENV...]: the stop step of the job whose start step ran last: its GITHUB_ENV replayed, same files.
stoprun() {
  local envs=() l
  while IFS= read -r l; do [ -n "$l" ] && envs+=("$l"); done < "$tmp/genv"
  keep=1; run VERB=stop "${envs[@]}" "$@"; keep=
}
# entry KEY [DIR]: a cache entry where sccache puts it (<k0>/<k1>/<key>), by default in the folder a write job
# starts for itself.
key() { printf '%s%0*d' "$1" $((64 - ${#1})) "$2"; }
PRIV=$tmp/rt/sccache-job-cache
entry() { local d=${2:-$PRIV}; mkdir -p "$d/${1:0:1}/${1:1:1}"; printf 'zip-of-%s' "$1" > "$d/${1:0:1}/${1:1:1}/$1"; }

S=http://192.168.51.250:8791
PUSH=(GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/main)
OIDCENV=(OIDC=1 TOKEN=ok ACTIONS_ID_TOKEN_REQUEST_URL="https://pipelines.example/idtoken?api-version=2.0" ACTIONS_ID_TOKEN_REQUEST_TOKEN=reqtok.A-1)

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
check "http://127.0.0.1@evil is refused: no probe, local disk only" "$(exists "$tmp/curl.log") $(genv SCCACHE_DIR)" "no $tmp/c"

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
check "the summary: no shared cache" "$(grep '^rust-cache: sccache is on' "$tmp/log")" "rust-cache: sccache is on: local $tmp/c (READ_ONLY), shared none"
check "read-only on a pull request" "$(genv SCCACHE_LOCAL_RW_MODE)" READ_ONLY
check "no remote settings" "$(count WEBDAV "$tmp/genv")" 0
check "the server is started and its wrapper set" "$(genv RUSTC_WRAPPER)" "$tmp/bin/sccache"
check "the server was started with the settings" "$(grep -c '^SCCACHE_DIR=' "$tmp/scc.env")" 1
check "limit defaults to 10G" "$(genv SCCACHE_CACHE_SIZE)" 10G

HEALTHLINE="-fs --connect-timeout 1 --max-time 2 $S/v1/health"
CHECKLINE="-s -o /dev/null -w %{http_code} --connect-timeout 1 --max-time 2 $S/cache/Final-Factory_ffu/.sccache_check"

echo "server unreachable, a push to main (a machine off the cache's network)"
run "${PUSH[@]}" SERVER=$S FF_COMPILE_CACHE_DIR="$tmp/c" FF_COMPILE_CACHE_GB=25 "${OIDCENV[@]}" >/dev/null
check "a write job reads a folder of its own, not the machine's, read-write" "$(genv SCCACHE_DIR) $(genv SCCACHE_LOCAL_RW_MODE)" "$PRIV READ_WRITE"
check "  it is the machine's folder that gets the entries afterwards" "$(genv FF_RUST_CACHE_COPY_TO)" "$tmp/c"
check "  nothing to upload to" "$(count FF_RUST_CACHE_UPLOAD "$tmp/genv")" 0
check "limit from FF_COMPILE_CACHE_GB" "$(genv SCCACHE_CACHE_SIZE)" 25G
check "no token asked for: only the probe ran" "$(count . "$tmp/curl.log")" 1
check "the machine's folder is not in the server's environment at all" "$(grep -c "$tmp/c" "$tmp/scc.env")" 0
run "${PUSH[@]}" FF_COMPILE_CACHE_DIR="$tmp/c" FF_COMPILE_CACHE_GB=25 LOCAL_GB=3 >/dev/null
check "local-gb input beats FF_COMPILE_CACHE_GB" "$(genv SCCACHE_CACHE_SIZE)" 3G
check "no server at all: the same folder of its own, copied to the machine's at stop" "$(genv SCCACHE_DIR) $(genv FF_RUST_CACHE_COPY_TO)" "$PRIV $tmp/c"
run FF_COMPILE_CACHE_DIR="$tmp/c" LOCAL_GB=lots >/dev/null
check "a bad local-gb: 10G, warned" "$(genv SCCACHE_CACHE_SIZE) $(count '^::warning::' "$tmp/log")" "10G 1"
run "${PUSH[@]}" SERVER=$S >/dev/null
check "a write job with no machine folder and no server: nothing to cache, nothing exported" "$(wc -l < "$tmp/genv" | tr -d ' ')" 0

echo "push to main: start, a server that is reachable"
rm -rf "$tmp/c"; mkdir -p "$tmp/c"; entry "$(key ee0 1)" "$tmp/c"
keep=1; mkdir -p "$PRIV/a/b"; : > "$PRIV/a/b/stale"; : > "$tmp/genv"
check "exits 0" "$(run "${PUSH[@]}" SERVER=$S/ HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" "${OIDCENV[@]}")" 0
keep=
check "the folder of its own is made fresh: an earlier job's leftovers are gone" "$(exists "$PRIV/a/b/stale") $([ -d "$PRIV" ] && echo dir)" "no dir"
check "both levels" "$(genv SCCACHE_MULTILEVEL_CHAIN)" disk,webdav
check "remote write errors ignored, as both levels are on" "$(genv SCCACHE_MULTILEVEL_WRITE_ERROR_POLICY)" ignore
check "the disk level is that folder, read-write; the machine's folder is not read" "$(genv SCCACHE_DIR) $(genv SCCACHE_LOCAL_RW_MODE) $(senv SCCACHE_DIR)" "$PRIV READ_WRITE $PRIV"
check "sccache is never given the shared cache to write: read-only for the later steps" "$(genv SCCACHE_WEBDAV_RW_MODE)" READ_ONLY
check "  and for the server" "$(senv SCCACHE_WEBDAV_RW_MODE)" READ_ONLY
check "endpoint is the server's /cache, no trailing slash (the input's is dropped too)" "$(genv SCCACHE_WEBDAV_ENDPOINT)" "$S/cache"
check "keys prefixed by owner_repo" "$(genv SCCACHE_WEBDAV_KEY_PREFIX)" Final-Factory_ffu
check "no directory creation" "$(genv SCCACHE_WEBDAV_DISABLE_CREATE_DIR)" true
check "the read timeout is exported to the later steps and the server" "$(genv SCCACHE_CACHE_READ_TIMEOUT_SECS) $(senv SCCACHE_CACHE_READ_TIMEOUT_SECS)" "5 5"
check "sccache's own re-check of the WebDAV level (after every miss, no timeout) is off, for the server and the later steps" "$(genv SCCACHE_SKIP_CACHE_CHECK) $(senv SCCACHE_SKIP_CACHE_CHECK)" "true true"
check "the server idles out after 30 minutes, so one left by a killed job goes away by itself" "$(genv SCCACHE_IDLE_TIMEOUT) $(senv SCCACHE_IDLE_TIMEOUT)" "1800 1800"
check "no token, no config file anywhere: not in GITHUB_ENV, not in the server's environment" \
  "$(count 'wtok\|TOKEN\|SCCACHE_CONF' "$tmp/genv") $(count 'wtok\|TOKEN\|SCCACHE_CONF' "$tmp/scc.env")" "0 0"
check "start asks the server for no write: the health probe, then the storage check, 1 s to connect and 2 s in all each" "$(cat "$tmp/curl.log")" "$HEALTHLINE
$CHECKLINE"
check "the job is told to upload at stop, to this server, and to copy to the machine's folder" "$(genv FF_RUST_CACHE_UPLOAD) $(genv FF_RUST_CACHE_SERVER) $(genv FF_RUST_CACHE_COPY_TO)" "1 $S $tmp/c"
check "no marker any more" "$(count MARKER "$tmp/genv") $(exists "$tmp/rt/sccache-start-marker")" "0 no"
check "the summary says so" "$(grep '^rust-cache: sccache is on' "$tmp/log")" "rust-cache: sccache is on: local $PRIV (READ_WRITE), the job's own, shared $S (READ_ONLY); this job uploads its entries at stop"
check "FF_RUST_CACHE_ON is set (this job started the server)" "$(genv FF_RUST_CACHE_ON)" 1
check "the server was started, not stopped first (whatever is there is not this job's)" "$(tr '\n' ' ' < "$tmp/scc.log" | sed 's/ $//')" "--start-server"

echo "the storage check at start"
for c in 200 404; do
  run SERVER=$S HEALTH=1 CHECK=$c >/dev/null
  check "HTTP $c: the shared cache is used" "$(genv SCCACHE_WEBDAV_ENDPOINT)" "$S/cache"
done
for c in 503 403 000 stall; do
  run SERVER=$S HEALTH=1 CHECK=$c FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null
  check "$c: carried on without it, said so, local only" "$(count WEBDAV "$tmp/genv") $(count 'does not answer a read' "$tmp/log") $(count MULTILEVEL "$tmp/genv") $(genv SCCACHE_DIR)" "0 1 0 $tmp/c"
done
check "no local folder either: nothing at all" "$(run SERVER=$S HEALTH=1 CHECK=stall >/dev/null; wc -l < "$tmp/genv" | tr -d ' ') $(exists "$tmp/scc.log")" "0 no"
run SERVER=$S HEALTH=0 CHECK=503 >/dev/null
check "a server that is down: only the health probe runs" "$(count . "$tmp/curl.log")" 1

echo "push to main: start, no cache folder on the machine"
run "${PUSH[@]}" SERVER=$S HEALTH=1 "${OIDCENV[@]}" LOCAL_GB=3 >/dev/null
check "the folder of its own under the runner's temp folder, read-write" "$(genv SCCACHE_DIR) $(genv SCCACHE_LOCAL_RW_MODE) $([ -d "$PRIV" ] && echo made)" "$PRIV READ_WRITE made"
check "  capped by local-gb" "$(genv SCCACHE_CACHE_SIZE)" 3G
check "  uploaded from, and nothing to copy to" "$(genv FF_RUST_CACHE_UPLOAD) $(count COPY_TO "$tmp/genv")" "1 0"
run SERVER=$S HEALTH=1 "${OIDCENV[@]}" >/dev/null
check "a pull request needs no local folder: remote only" "$(count SCCACHE_DIR "$tmp/genv") $(genv SCCACHE_WEBDAV_RW_MODE)" "0 READ_ONLY"
check "  and uploads nothing" "$(count FF_RUST_CACHE_UPLOAD "$tmp/genv") $(exists "$PRIV")" "0 no"
: > "$tmp/nodir"
run "${PUSH[@]}" SERVER=$S HEALTH=1 "${OIDCENV[@]}" FF_COMPILE_CACHE_DIR="$tmp/nodir/x" >/dev/null
check "a machine folder that cannot be made: warned, ignored; the job's own folder is used and uploaded from, nothing to copy to" "$(count '^::warning::.*cannot create' "$tmp/log") $(genv SCCACHE_DIR) $(genv FF_RUST_CACHE_UPLOAD) $(count COPY_TO "$tmp/genv")" "1 $PRIV 1 0"
run "${PUSH[@]}" SERVER=$S HEALTH=1 "${OIDCENV[@]}" RUNNER_TEMP="$tmp/nodir/t" >/dev/null
check "a job's own folder that cannot be made: warned, no local cache, nothing uploaded; the shared cache is still read" "$(count '^::warning::.*job.s own cache folder' "$tmp/log") $(count SCCACHE_DIR "$tmp/genv") $(count FF_RUST_CACHE_UPLOAD "$tmp/genv") $(genv SCCACHE_WEBDAV_RW_MODE)" "1 0 0 READ_ONLY"
rm -f "$tmp/nodir"

echo "push to main: start, the job has no id-token permission"
run "${PUSH[@]}" SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null
check "read-only for the shared cache" "$(senv SCCACHE_WEBDAV_RW_MODE)" READ_ONLY
check "the log names the permission" "$(count 'id-token: write' "$tmp/log")" 1
check "nothing to upload; the folder of its own still feeds the machine's" "$(count FF_RUST_CACHE_UPLOAD "$tmp/genv") $(genv SCCACHE_DIR) $(genv FF_RUST_CACHE_COPY_TO)" "0 $PRIV $tmp/c"
check "no token request" "$(count . "$tmp/curl.log")" 2
run "${PUSH[@]}" SERVER=$S HEALTH=1 >/dev/null
check "no machine folder either: no local cache at all" "$(count SCCACHE_DIR "$tmp/genv") $(count FF_RUST_CACHE_UPLOAD "$tmp/genv")" "0 0"

echo "push to main: stop uploads what this job's own sccache wrote"
rm -rf "$tmp/c"; mkdir -p "$tmp/c"
K1=$(key abc 1); K2=$(key d0e 2); K3=$(key 9f8 3); KOLD=$(key aab 4); KJUNK=$(key ee0 9)
entry "$KOLD" "$tmp/c"
run "${PUSH[@]}" SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" "${OIDCENV[@]}" >/dev/null
entry "$K1"; entry "$K2"; entry "$K3"
entry "$KJUNK" "$tmp/c"                        # planted in the machine's folder while the job ran, as a pull request's job could
entry "$K2" "$tmp/c"; printf 'OLD' > "$tmp/c/${K2:0:1}/${K2:1:1}/$K2"   # the machine's folder has this one already
: > "$PRIV/CACHEDIR.TAG"
mkdir -p "$PRIV/a/b"; echo x > "$PRIV/a/b/short"; echo x > "$PRIV/a/b/$(key zzz 9)"; mkdir -p "$PRIV/q/r"; cp "$PRIV/${K1:0:1}/${K1:1:1}/$K1" "$PRIV/q/r/$K1"
check "exits 0" "$(stoprun "${OIDCENV[@]}")" 0
check "the stats are printed, the server stopped" "$(grep -c -E 'Cache hits|Cache misses|errors' "$tmp/log") $(count '^--stop-server' "$tmp/scc.log")" "3 1"
check "three entries uploaded, each under <prefix>/<k0>/<k1>/<k2>/<key>" "$(sort "$tmp/put.log" | sed "s|$S/cache/Final-Factory_ffu/||" | cut -d' ' -f1 | tr '\n' ' ')" \
  "9/f/8/$K3 a/b/c/$K1 d/0/e/$K2 "
check "each with its own bytes" "$(cut -d' ' -f2 "$tmp/put.log" | sort -u | tr '\n' ' ')" "$((7 + 64)) "
check "not what is in the machine's folder (an old entry, a planted one), nor CACHEDIR.TAG, a short name, a non-hex name, or one in the wrong folder" "$(count . "$tmp/put.log") $(grep -c "$KJUNK\|$KOLD" "$tmp/put.log")" "3 0"
check "  the machine's folder is never listed or read by the upload" "$(grep -c "$tmp/c" "$tmp/curl.log")" 0
check "  the argument list of each PUT: 2 s to connect, 30 s in all, config on stdin, the file given by -T" "$(grep -- ' -T ' "$tmp/curl.log" | sed "s|$PRIV/./.|<dir>|; s|/[0-9a-f]\{64\} $S/cache/Final-Factory_ffu/./././[0-9a-f]\{64\}\$| <url>|" | sort -u)" \
  "-fs --connect-timeout 2 --max-time 30 -K - -T <dir> <url>"
check "the OIDC exchange ran in stop: identity token for the audience, posted to /v1/token" "$(grep -c 'audience=ffcompilecache$' "$tmp/curl.log") $(grep -c "^-fs --max-time 5 -K - $S/v1/token\$" "$tmp/curl.log")" "1 1"
check "the token is masked, and the OIDC token too" "$(count '^::add-mask::wtok-SECRET_123$' "$tmp/log") $(count '^::add-mask::hdr.payload.sig$' "$tmp/log")" "1 1"
check "each mask comes before any other mention" "$(grep -n 'wtok-SECRET_123\|hdr.payload.sig' "$tmp/log" | cut -d: -f1 | tr '\n' ' ')" "$(grep -n 'add-mask' "$tmp/log" | cut -d: -f1 | tr '\n' ' ')"
check "no secret printed other than in the mask lines" "$(grep -v '^::add-mask::' "$tmp/log" | grep -c 'wtok-SECRET_123\|hdr.payload.sig\|reqtok.A-1')" 0
check "no secret on a command line" "$(grep -c 'wtok-SECRET_123\|hdr.payload.sig\|reqtok.A-1' "$tmp/curl.log")" 0
check "the request token, the OIDC token and the write token went by curl's config on stdin" \
  "$(grep -c '^header = "Authorization: Bearer reqtok.A-1"$' "$tmp/curl.stdin") $(grep -c '^data-binary = "hdr.payload.sig"$' "$tmp/curl.stdin") $(grep -c '^header = "Authorization: Bearer wtok-SECRET_123"$' "$tmp/curl.stdin")" "1 1 3"
check "the summary" "$(grep '^rust-cache: upload to the shared cache' "$tmp/log" | sed 's/, [0-9]* s$/, N s/')" "rust-cache: upload to the shared cache: uploaded 3, skipped 0 (0 already there, 0 over 256 MiB), failed 0, N s"
check "the server was asked about each entry first (HEAD, no token): sccache copies what it reads from the server into its folder" "$(grep -c -- '^-fsI --connect-timeout 2 --max-time 10 ' "$tmp/curl.log")" 3
check "the folder of its own was copied into the machine's: three entries, one of them was there" "$(grep '^rust-cache: copy to' "$tmp/log" | sed 's/, [0-9]* s$/, N s/')" "rust-cache: copy to the machine's cache folder $tmp/c: copied 2, already there 1, failed 0, N s"
check "  the new ones are there, the one that was there is as it was, the planted one stays" "$(cat "$tmp/c/${K1:0:1}/${K1:1:1}/$K1") $(cat "$tmp/c/${K2:0:1}/${K2:1:1}/$K2") $(exists "$tmp/c/${KJUNK:0:1}/${KJUNK:1:1}/$KJUNK")" "zip-of-$K1 OLD yes"
check "  no temporary file left, nothing but entries added" "$(find "$tmp/c" -name '*.tmp*' | wc -l | tr -d ' ') $(find "$tmp/c" -type f | wc -l | tr -d ' ')" "0 5"
check "  CACHEDIR.TAG and the stray files were not copied" "$(exists "$tmp/c/CACHEDIR.TAG") $(exists "$tmp/c/a/b/short")" "no no"

echo "push to main: stop, the server already has some"
stoprun "${OIDCENV[@]}" HEAD_HAS="/$K2" >/dev/null
check "that one is skipped, the others uploaded" "$(grep '^rust-cache: upload' "$tmp/log" | sed 's/, [0-9]* s$//')" "rust-cache: upload to the shared cache: uploaded 2, skipped 1 (1 already there, 0 over 256 MiB), failed 0"
KBIG=$(key bb0 5); entry "$KBIG"; dd if=/dev/null of="$PRIV/b/b/$KBIG" bs=1 count=0 seek=268435457 2>/dev/null
stoprun "${OIDCENV[@]}" >/dev/null
check "a file over 256 MiB is skipped, not uploaded" "$(grep '^rust-cache: upload' "$tmp/log" | sed 's/, [0-9]* s$//') $(grep -c "$KBIG" "$tmp/put.log")" "rust-cache: upload to the shared cache: uploaded 3, skipped 1 (0 already there, 1 over 256 MiB), failed 0 0"
rm -f "$PRIV/b/b/$KBIG"

echo "push to main: stop, failures"
stoprun "${OIDCENV[@]}" PUT_FAIL=all >/dev/null
check "three failures in a row: it stops trying" "$(count . "$tmp/put.log") $(grep '^rust-cache: upload' "$tmp/log" | sed 's/, [0-9]* s$//' | head -1)" "3 rust-cache: upload to the shared cache: uploaded 0, skipped 0 (0 already there, 0 over 256 MiB), failed 3"
check "  and says so" "$(count 'gave up after 3 failures' "$tmp/log")" 1
check "  exit 0" "$(stoprun "${OIDCENV[@]}" PUT_FAIL=all)" 0
check "  the copy to the machine's folder still runs" "$(count '^rust-cache: copy to' "$tmp/log")" 1
entry "$(key ab9 6)"; entry "$(key ac9 7)"
stoprun "${OIDCENV[@]}" PUT_FAIL="/$K2" >/dev/null
check "one failing file does not stop the rest" "$(grep '^rust-cache: upload' "$tmp/log" | sed 's/, [0-9]* s$//')" "rust-cache: upload to the shared cache: uploaded 4, skipped 0 (0 already there, 0 over 256 MiB), failed 1"
check "  no give-up" "$(count 'gave up' "$tmp/log")" 0
check "the token refused: nothing uploaded, said so, exit 0" "$(stoprun "${OIDCENV[@]}" TOKEN=no) $(exists "$tmp/put.log") $(count 'did not grant a write token' "$tmp/log")" "0 no 1"
check "the OIDC request failing: the same" "$(stoprun "${OIDCENV[@]}" OIDC=0) $(exists "$tmp/put.log")" "0 no"
check "a step without the id-token permission: nothing uploaded, names it" "$(stoprun OIDC=1 TOKEN=ok) $(exists "$tmp/put.log") $(count 'id-token: write' "$tmp/log")" "0 no 1"
check "a token with a line break in it is refused" "$(stoprun "${OIDCENV[@]}" TOKEN=evil >/dev/null; exists "$tmp/put.log")" no
check "a time limit on the whole upload (upload-seconds): exits 0, says so, the stats still printed" \
  "$(stoprun "${OIDCENV[@]}" UPLOAD_SECONDS=1 PUT_SLOW=1) $(count 'time limit of 1 s' "$tmp/log") $(grep -c 'Cache hits' "$tmp/log")" "0 1 1"
check "a bad upload-seconds: 300, warned" "$(stoprun "${OIDCENV[@]}" UPLOAD_SECONDS=soon >/dev/null; count '^::warning::.*upload-seconds' "$tmp/log")" 1
check "the job's own folder gone: nothing uploaded, nothing copied, exit 0" "$(rm -rf "$PRIV"; stoprun "${OIDCENV[@]}") $(count 'nothing uploaded' "$tmp/log") $(count 'nothing copied' "$tmp/log")" "0 1 1"

echo "push to main: stop, the copy to the machine's folder"
rm -rf "$tmp/c"; mkdir -p "$tmp/c"
run "${PUSH[@]}" FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null
entry "$K1"; entry "$K2"; entry "$K3"
check "a write job with no server: stop copies and never calls curl; exit 0" "$(stoprun) $(exists "$tmp/curl.log") $(grep '^rust-cache: copy to' "$tmp/log" | sed 's/, [0-9]* s$/, N s/')" "0 no rust-cache: copy to the machine's cache folder $tmp/c: copied 3, already there 0, failed 0, N s"
check "  all three are in the machine's folder, byte for byte" "$(cat "$tmp/c/${K3:0:1}/${K3:1:1}/$K3")" "zip-of-$K3"
check "  a second stop adds nothing" "$(stoprun >/dev/null; grep '^rust-cache: copy to' "$tmp/log" | sed 's/, [0-9]* s$/, N s/')" "rust-cache: copy to the machine's cache folder $tmp/c: copied 0, already there 3, failed 0, N s"
rm -rf "$tmp/c"; mkdir -p "$tmp/c"; : > "$tmp/c/${K1:0:1}"     # a file where a folder is needed
stoprun >/dev/null
check "an entry that cannot be copied is counted, never fails the job" "$(grep '^rust-cache: copy to' "$tmp/log" | sed 's/, [0-9]* s$/, N s/') $(find "$tmp/c" -name '*.tmp*' | wc -l | tr -d ' ')" "rust-cache: copy to the machine's cache folder $tmp/c: copied 2, already there 0, failed 1, N s 0"
rm -rf "$tmp/c"; mkdir -p "$tmp/c"
check "a copy that takes too long is stopped at its limit: exits 0, says so" "$(stoprun RUST_CACHE_COPY_SECS=1 PATH="$tmp/bincp:$tmp/bin:/usr/bin:/bin") $(count 'time limit of 1 s' "$tmp/log")" "0 1"

echo "a job that did not write never uploads, copies or reads a folder a pull request cannot write"
run SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" "${OIDCENV[@]}" >/dev/null
check "a pull request reads the machine's folder, read-only" "$(genv SCCACHE_DIR) $(genv SCCACHE_LOCAL_RW_MODE) $(count COPY_TO "$tmp/genv") $(count FF_RUST_CACHE_UPLOAD "$tmp/genv")" "$tmp/c READ_ONLY 0 0"
entry "$(key ad9 8)" "$tmp/c"
check "a pull request's stop: exits 0" "$(stoprun "${OIDCENV[@]}")" 0
check "  no OIDC, no HEAD, no PUT: curl never ran; nothing copied" "$(exists "$tmp/curl.log") $(count 'copy to' "$tmp/log")" "no 0"
run GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/feature SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" "${OIDCENV[@]}" >/dev/null
check "a push to another branch reads the machine's folder read-only too" "$(genv SCCACHE_DIR) $(genv SCCACHE_LOCAL_RW_MODE)" "$tmp/c READ_ONLY"
stoprun "${OIDCENV[@]}" >/dev/null
check "  its stop: curl never ran" "$(exists "$tmp/curl.log")" no

echo "never a token unless it is a push to main"
run SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" "${OIDCENV[@]}" >/dev/null
check "pull request: only the two probes" "$(count . "$tmp/curl.log") $(count 'v1/token' "$tmp/curl.log")" "2 0"
check "pull request: remote read-only" "$(senv SCCACHE_WEBDAV_RW_MODE)" READ_ONLY
check "pull request: local read-only" "$(genv SCCACHE_LOCAL_RW_MODE)" READ_ONLY
run GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/feature SERVER=$S HEALTH=1 "${OIDCENV[@]}" >/dev/null
check "push to another branch: only the probes" "$(count . "$tmp/curl.log")" 2
run GITHUB_EVENT_NAME=schedule GITHUB_REF=refs/heads/main SERVER=$S HEALTH=1 "${OIDCENV[@]}" >/dev/null
check "a schedule on main: only the probes" "$(count . "$tmp/curl.log")" 2
run GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/master SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" "${OIDCENV[@]}" >/dev/null
check "a push to master (a repository whose default branch it is): no token asked for" "$(count . "$tmp/curl.log")" 2
check "  the remote is read-only" "$(grep -c '^SCCACHE_WEBDAV_RW_MODE=READ_ONLY$' "$tmp/scc.env")" 1
check "  and so is the local disk, the machine's folder" "$(genv SCCACHE_LOCAL_RW_MODE) $(genv SCCACHE_DIR)" "READ_ONLY $tmp/c"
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
run FF_COMPILE_CACHE_DIR="$tmp/c" RUNNER_OS=Windows GITHUB_WORKSPACE='D:\a\ffu\ffu' CARGO_HOME='C:\Users\r\.cargo' RUNNER_TEMP='D:\a\_temp' BASEDIRS='E:\x' >/dev/null
check "';' on Windows" "$(genv SCCACHE_BASEDIRS)" 'D:\a\ffu\ffu;C:\Users\r\.cargo;D:\a\_temp;E:\x'
run FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null
check "no CARGO_HOME: skipped" "$(genv SCCACHE_BASEDIRS)" "/w/ffu:$tmp/rt"

echo "the sccache server's port"
run FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null; p1=$(genv SCCACHE_SERVER_PORT)
run FF_COMPILE_CACHE_DIR="$tmp/c" RUNNER_NAME=another-runner >/dev/null; p2=$(genv SCCACHE_SERVER_PORT)
check "in 4300..4799" "$([ "$p1" -ge 4300 ] && [ "$p1" -le 4799 ] && [ "$p2" -ge 4300 ] && [ "$p2" -le 4799 ] && echo yes)" yes
run FF_COMPILE_CACHE_DIR="$tmp/c" RUNNER_NAME=r1 >/dev/null
check "set by the runner's name: the same name, the same port" "$(genv SCCACHE_SERVER_PORT)" "$p1"
check "idles out after 30 minutes" "$(genv SCCACHE_IDLE_TIMEOUT)" 1800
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
check "the job's own cache folder, the error log and the wrapper" "$(genv SCCACHE_DIR) $(genv SCCACHE_ERROR_LOG) $(genv RUSTC_WRAPPER)" "W:$PRIV W:$tmp/rt/sccache-error.log W:$tmp/bin/sccache"
check "the machine's folder the stop step copies to" "$(genv FF_RUST_CACHE_COPY_TO)" "W:$tmp/c"
run PATH="$tmp/bin:$tmp/bincyg:/usr/bin:/bin" RUNNER_OS=Windows "${PUSH[@]}" SERVER=$S HEALTH=1 "${OIDCENV[@]}" >/dev/null
check "the job-local folder, when there is no machine folder" "$(genv SCCACHE_DIR)" "W:$PRIV"
run PATH="$tmp/bin:$tmp/bincyg:/usr/bin:/bin" RUNNER_OS=Windows FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null
check "the machine's folder a pull request reads" "$(genv SCCACHE_DIR)" "W:$tmp/c"
run PATH="$tmp/bin:$tmp/bincyg:/usr/bin:/bin" RUNNER_OS=Linux FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null
check "not on Linux, even when cygpath is there" "$(genv SCCACHE_DIR)" "$tmp/c"
run RUNNER_OS=Windows FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null
check "no cygpath: left as it is" "$(genv SCCACHE_DIR)" "$tmp/c"

echo "a port that something else holds"
if command -v python3 >/dev/null 2>&1; then
  python3 -I -c 'import socket, time
s = socket.socket(); s.bind(("127.0.0.1", 0)); s.listen(5)
print(s.getsockname()[1], flush=True); time.sleep(120)' > "$tmp/lport" &
  lpid=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$tmp/lport" ] && break; sleep 0.3; done
  lp=$(head -n 1 "$tmp/lport")
  check "exits 0" "$(run FF_COMPILE_CACHE_DIR="$tmp/c" FF_SCCACHE_PORT="$lp")" 0
  check "the cache is off for this job: RUSTC_WRAPPER is cleared, and no FF_RUST_CACHE_ON" "$(tail -n 1 "$tmp/genv") $(count FF_RUST_CACHE_ON "$tmp/genv")" "RUSTC_WRAPPER= 0"
  check "one line says so" "$(count 'already in use by a server this job did not start' "$tmp/log")" 1
  check "sccache is never run: that server is not stopped, nor started over" "$(exists "$tmp/scc.log")" no
  check "a write job too: no sccache call, no upload, no copy recorded" "$(run "${PUSH[@]}" SERVER=$S HEALTH=1 "${OIDCENV[@]}" FF_COMPILE_CACHE_DIR="$tmp/c" FF_SCCACHE_PORT="$lp" >/dev/null; exists "$tmp/scc.log") $(count FF_RUST_CACHE "$tmp/genv") $(tail -n 1 "$tmp/genv")" "no 0 RUSTC_WRAPPER="
  check "its stop does nothing: it did not start that server" "$(stoprun >/dev/null; exists "$tmp/scc.log") $(exists "$tmp/curl.log")" "no no"
  kill "$lpid" 2>/dev/null; wait "$lpid" 2>/dev/null; lpid=
  check "the same port, free now: the server is started" "$(run FF_COMPILE_CACHE_DIR="$tmp/c" FF_SCCACHE_PORT="$lp" >/dev/null; genv FF_RUST_CACHE_ON)" 1
else
  echo "  skip a port that something else holds: no python3"
fi

echo "an sccache server that will not start"
check "exits 0" "$(run FF_COMPILE_CACHE_DIR="$tmp/c" SCC_START_FAIL=1)" 0
check "RUSTC_WRAPPER is cleared for the later steps" "$(tail -n 1 "$tmp/genv")" "RUSTC_WRAPPER="
check "says so" "$(count 'did not start' "$tmp/log")" 1
check "a failed start is followed by a stop (the port was free just before: a server there is this start's own)" "$(tr '\n' ' ' < "$tmp/scc.log" | sed 's/ $//')" "--start-server --stop-server"
check "no FF_RUST_CACHE_ON" "$(count FF_RUST_CACHE_ON "$tmp/genv")" 0
run "${PUSH[@]}" SERVER=$S HEALTH=1 "${OIDCENV[@]}" FF_COMPILE_CACHE_DIR="$tmp/c" SCC_START_FAIL=1 >/dev/null
check "a write job: the wrapper is cleared, nothing is recorded for the stop to upload or copy" "$(tail -n 1 "$tmp/genv") $(count 'FF_RUST_CACHE_\(UPLOAD\|SERVER\|COPY_TO\|ON\)' "$tmp/genv") $(grep -c 'wtok' "$tmp/genv")" "RUSTC_WRAPPER= 0 0"
check "only the start's exit status decides: a server that is not up but whose start succeeded keeps the wrapper (--show-stats would read zeros either way)" "$(run FF_COMPILE_CACHE_DIR="$tmp/c" SCC_DIES=1 >/dev/null; genv RUSTC_WRAPPER)" "$tmp/bin/sccache"
check "the stats are never asked for at start" "$(run FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null; count '--show-stats' "$tmp/scc.log")" 0

echo "an sccache that hangs"
check "a start that hangs: exits 0 after its time limit" "$(run FF_COMPILE_CACHE_DIR="$tmp/c" RUST_CACHE_START_SECS=1 RUST_CACHE_CALL_SECS=1 SCC_HANG=--start-server)" 0
check "  counts as a failure: the wrapper is cleared" "$(tail -n 1 "$tmp/genv")" "RUSTC_WRAPPER="
check "  says so" "$(count 'did not start' "$tmp/log")" 1
check "  and stop is asked for after it" "$(tr '\n' ' ' < "$tmp/scc.log" | sed 's/ $//')" "--start-server --stop-server"
check "  never FF_RUST_CACHE_ON" "$(count FF_RUST_CACHE_ON "$tmp/genv")" 0
check "a stop-server that hangs after a failed start does not stop the start's verdict" "$(run FF_COMPILE_CACHE_DIR="$tmp/c" RUST_CACHE_START_SECS=1 RUST_CACHE_CALL_SECS=1 SCC_HANG=--stop-server)" 0
check "a command that ends well inside its limit is not held up" "$(run FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null; genv FF_RUST_CACHE_ON)" 1

echo "a hung sccache on Windows: the native process is ended too"
run PATH="$tmp/binw:$tmp/bin:/usr/bin:/bin" RUST_CACHE_PROC="$tmp/proc" FF_COMPILE_CACHE_DIR="$tmp/c" RUST_CACHE_START_SECS=1 RUST_CACHE_CALL_SECS=1 SCC_HANG=--start-server >/dev/null
check "taskkill //F //T on the Windows pid MSYS keeps in /proc/PID/winpid" "$(cat "$tmp/taskkill.log" 2>/dev/null | head -n 1)" "//F //T //PID 4242"
check "  the job carries on without a cache" "$(tail -n 1 "$tmp/genv")" "RUSTC_WRAPPER="
run PATH="$tmp/binw:$tmp/bin:/usr/bin:/bin" FF_COMPILE_CACHE_DIR="$tmp/c" RUST_CACHE_START_SECS=1 RUST_CACHE_CALL_SECS=1 SCC_HANG=--start-server >/dev/null
check "no winpid file: no taskkill, nothing fails" "$(exists "$tmp/taskkill.log") $(tail -n 1 "$tmp/genv")" "no RUSTC_WRAPPER="
run PATH="$tmp/bin:/usr/bin:/bin" RUST_CACHE_PROC="$tmp/proc" FF_COMPILE_CACHE_DIR="$tmp/c" RUST_CACHE_START_SECS=1 RUST_CACHE_CALL_SECS=1 SCC_HANG=--start-server >/dev/null
check "not on a Windows host: taskkill is never called" "$(exists "$tmp/taskkill.log")" no
rm -rf "$tmp/proc"

echo "stop"
check "exits 0" "$(run VERB=stop FF_RUST_CACHE_ON=1)" 0
check "prints hits, misses and errors" "$(grep -c -E 'Cache hits|Cache misses|errors' "$tmp/log")" 3
check "and stops the server" "$(grep -c -- '--stop-server' "$tmp/scc.log")" 1
check "nothing else of the stats" "$(count 'Compile requests' "$tmp/log")" 0
check "stats failing: still exits 0" "$(run VERB=stop FF_RUST_CACHE_ON=1 SCC_STATS_FAIL=1)" 0
check "nothing started: nothing to stop, exits 0" "$(run VERB=stop)" 0
check "and sccache is not run" "$(exists "$tmp/scc.log")" no
check "a start that failed left a port but no FF_RUST_CACHE_ON: no stats, no sccache" "$(run VERB=stop SCCACHE_SERVER_PORT=4400 >/dev/null; exists "$tmp/scc.log")" no
check "no sccache at all: exits 0" "$(run VERB=stop FF_RUST_CACHE_ON=1 PATH="$tmp/binc:/usr/bin:/bin")" 0
check "stats that hang: exits 0, and the server is still stopped" "$(run VERB=stop FF_RUST_CACHE_ON=1 RUST_CACHE_CALL_SECS=1 SCC_HANG=--show-stats) $(count '--stop-server' "$tmp/scc.log")" "0 1"
check "a stop that hangs: exits 0" "$(run VERB=stop FF_RUST_CACHE_ON=1 RUST_CACHE_CALL_SECS=1 SCC_HANG=--stop-server)" 0

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
