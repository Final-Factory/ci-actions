#!/usr/bin/env bash
# test-rust-cache.sh -- rust-cache.sh against a fake sccache and a fake curl. Offline.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
pass=0 fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "  ok   $1"; else fail=$((fail + 1)); echo "  FAIL $1: got [$2], want [$3]"; fi; }

mkdir -p "$tmp/bin" "$tmp/binc"
# The fake sccache logs its arguments and keeps one bit of state, whether a server is up (scc.up). --start-server
# records the environment it was started with and whether the upload marker existed by then, and fails when SCC_START_FAIL=1 (the server did not come up). SCC_HANG=<option> makes that call
# never return, as one against a port held by something that does not answer would.
# --show-stats prints stats, but as the real 0.20.1 does exits 0 with zero counts when no server is up.
cat > "$tmp/bin/sccache" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$TMPD/scc.log"
[ "${SCC_HANG:-}" = "$1" ] && exec sleep 30
case "$1" in
  --start-server)
    [ "${SCC_START_FAIL:-0}" = 1 ] && { echo "sccache: error: Server startup failed" >&2; exit 1; }
    env | grep -E '^(SCCACHE_|RUSTC_WRAPPER)' | sort > "$TMPD/scc.env"
    [ -e "$RUNNER_TEMP/sccache-start-marker" ] && : > "$TMPD/scc.marker"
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
mkdir -p "$tmp/bincyg"
# shellcheck disable=SC2016  # the fake script expands $2 itself
printf '#!/usr/bin/env bash\necho "W:$2"\n' > "$tmp/bincyg/cygpath"; chmod +x "$tmp/bincyg/cygpath"
# The fake curl logs its arguments, and its stdin when told to read a config from it; the answer comes from
# the URL: health (HEALTH=1 up), the OIDC request (OIDC=1 granted), the token exchange (TOKEN=ok granted).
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
  : > "$tmp/log"; rm -rf "$tmp/scc.log" "$tmp/curl.log" "$tmp/curl.stdin" "$tmp/put.log"
  if [ -z "${keep:-}" ]; then   # keep=1: a later step of the same job: its GITHUB_ENV, temp folder and server stay
    : > "$tmp/genv"; rm -rf "$tmp/scc.env" "$tmp/scc.up" "$tmp/scc.marker" "$tmp/rt"; mkdir -p "$tmp/rt"
  fi
  (
    # Whatever the machine running the tests already has set must not reach the script.
    for v in VERB SERVER LOCAL_DIR LOCAL_GB BASEDIRS CARGO_HOME FFGHR_GIT_MIRROR SCCACHE_SERVER_PORT \
             ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN FF_COMPILE_CACHE_URL FF_COMPILE_CACHE_DIR \
             FF_COMPILE_CACHE_GB FF_SCCACHE FF_SCCACHE_PORT FF_RUST_CACHE_ON FF_RUST_CACHE_UPLOAD FF_RUST_CACHE_SERVER \
             FF_RUST_CACHE_MARKER UPLOAD_SECONDS RUST_CACHE_START_SECS RUST_CACHE_CALL_SECS HEALTH OIDC TOKEN HEAD_HAS \
             PUT_FAIL PUT_SLOW SCC_START_FAIL SCC_STATS_FAIL SCC_DIES SCC_HANG; do unset "$v"; done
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
# entry KEY...: a cache entry in the local cache folder $tmp/c, where sccache puts it (<k0>/<k1>/<key>).
key() { printf '%s%0*d' "$1" $((64 - ${#1})) "$2"; }
entry() { mkdir -p "$tmp/c/${1:0:1}/${1:1:1}"; printf 'zip-of-%s' "$1" > "$tmp/c/${1:0:1}/${1:1:1}/$1"; }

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
check "a network address on a mirror runner: the address picks the route (lan), it is probed" "$(cat "$tmp/curl.log")" "-fs --connect-timeout 1 --max-time 2 $S/v1/health"
run SERVER=http://127.0.0.1.evil.com FF_COMPILE_CACHE_DIR="$tmp/c" HEALTH=1 >/dev/null
check "a look-alike (127.0.0.1.evil.com) is a network address: probed, not local" "$(cat "$tmp/curl.log")" "-fs --connect-timeout 1 --max-time 2 http://127.0.0.1.evil.com/v1/health"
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

echo "server unreachable, a push to main"
run "${PUSH[@]}" SERVER=$S FF_COMPILE_CACHE_DIR="$tmp/c" FF_COMPILE_CACHE_GB=25 "${OIDCENV[@]}" >/dev/null
check "the local disk is read-write" "$(genv SCCACHE_LOCAL_RW_MODE)" READ_WRITE
check "limit from FF_COMPILE_CACHE_GB" "$(genv SCCACHE_CACHE_SIZE)" 25G
check "no token asked for: only the probe ran" "$(count . "$tmp/curl.log")" 1
run "${PUSH[@]}" FF_COMPILE_CACHE_DIR="$tmp/c" FF_COMPILE_CACHE_GB=25 LOCAL_GB=3 >/dev/null
check "local-gb input beats FF_COMPILE_CACHE_GB" "$(genv SCCACHE_CACHE_SIZE)" 3G
run FF_COMPILE_CACHE_DIR="$tmp/c" LOCAL_GB=lots >/dev/null
check "a bad local-gb: 10G, warned" "$(genv SCCACHE_CACHE_SIZE) $(count '^::warning::' "$tmp/log")" "10G 1"

echo "push to main: start, a server that is reachable"
rm -rf "$tmp/c"
check "exits 0" "$(run "${PUSH[@]}" SERVER=$S/ HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" "${OIDCENV[@]}")" 0
check "both levels" "$(genv SCCACHE_MULTILEVEL_CHAIN)" disk,webdav
check "remote write errors ignored, as both levels are on" "$(genv SCCACHE_MULTILEVEL_WRITE_ERROR_POLICY)" ignore
check "the local disk is read-write" "$(genv SCCACHE_LOCAL_RW_MODE)" READ_WRITE
check "sccache is never given the shared cache to write: read-only for the later steps" "$(genv SCCACHE_WEBDAV_RW_MODE)" READ_ONLY
check "  and for the server" "$(senv SCCACHE_WEBDAV_RW_MODE)" READ_ONLY
check "endpoint is the server's /cache, no trailing slash (the input's is dropped too)" "$(genv SCCACHE_WEBDAV_ENDPOINT)" "$S/cache"
check "keys prefixed by owner_repo" "$(genv SCCACHE_WEBDAV_KEY_PREFIX)" Final-Factory_ffu
check "no directory creation" "$(genv SCCACHE_WEBDAV_DISABLE_CREATE_DIR)" true
check "the read timeout is exported to the later steps and the server" "$(genv SCCACHE_CACHE_READ_TIMEOUT_SECS) $(senv SCCACHE_CACHE_READ_TIMEOUT_SECS)" "5 5"
check "no token, no config file anywhere: not asked for at start, not in GITHUB_ENV, not in the server's environment" \
  "$(count 'wtok\|TOKEN\|SCCACHE_CONF' "$tmp/genv") $(count 'wtok\|TOKEN\|SCCACHE_CONF' "$tmp/scc.env") $(count . "$tmp/curl.log")" "0 0 1"
check "start asks the server for no write: only the health probe ran" "$(cat "$tmp/curl.log")" "-fs --connect-timeout 1 --max-time 2 $S/v1/health"
check "the job is told to upload at stop, to this server" "$(genv FF_RUST_CACHE_UPLOAD) $(genv FF_RUST_CACHE_SERVER)" "1 $S"
check "the marker exists and was made before the server started" "$(exists "$(genv FF_RUST_CACHE_MARKER)") $(exists "$tmp/scc.marker")" "yes yes"
check "the marker is in the runner's temp folder" "$(genv FF_RUST_CACHE_MARKER)" "$tmp/rt/sccache-start-marker"
check "the summary says so" "$(grep '^rust-cache: sccache is on' "$tmp/log")" "rust-cache: sccache is on: local $tmp/c (READ_WRITE), shared $S (READ_ONLY); this job uploads its new entries at stop"
check "FF_RUST_CACHE_ON is set" "$(genv FF_RUST_CACHE_ON)" 1

echo "push to main: start, no cache folder on the machine"
run "${PUSH[@]}" SERVER=$S HEALTH=1 "${OIDCENV[@]}" LOCAL_GB=3 >/dev/null
check "a job-local folder under the runner's temp folder, read-write" "$(genv SCCACHE_DIR) $(genv SCCACHE_LOCAL_RW_MODE) $([ -d "$tmp/rt/sccache-job-cache" ] && echo made)" "$tmp/rt/sccache-job-cache READ_WRITE made"
check "  capped by local-gb" "$(genv SCCACHE_CACHE_SIZE)" 3G
check "  and it is uploaded from" "$(genv FF_RUST_CACHE_UPLOAD)" 1
run SERVER=$S HEALTH=1 "${OIDCENV[@]}" >/dev/null
check "a pull request needs no local folder: remote only" "$(count SCCACHE_DIR "$tmp/genv") $(genv SCCACHE_WEBDAV_RW_MODE)" "0 READ_ONLY"
check "  and uploads nothing" "$(count FF_RUST_CACHE_UPLOAD "$tmp/genv") $(exists "$tmp/rt/sccache-start-marker")" "0 no"
run "${PUSH[@]}" SERVER=$S HEALTH=1 "${OIDCENV[@]}" FF_COMPILE_CACHE_DIR="$tmp/nodir/x" RUNNER_TEMP="$tmp/rt" >/dev/null 2>&1; rm -rf "$tmp/nodir"
mkdir -p "$tmp/rt"; : > "$tmp/nodir"
run "${PUSH[@]}" SERVER=$S HEALTH=1 "${OIDCENV[@]}" FF_COMPILE_CACHE_DIR="$tmp/nodir/x" >/dev/null
check "a local folder that cannot be made: warned, remote only, nothing to upload from" "$(count '^::warning::.*cannot create' "$tmp/log") $(count SCCACHE_DIR "$tmp/genv") $(count FF_RUST_CACHE_UPLOAD "$tmp/genv")" "1 0 0"
rm -f "$tmp/nodir"

echo "push to main: start, the job has no id-token permission"
run "${PUSH[@]}" SERVER=$S HEALTH=1 >/dev/null
check "read-only" "$(senv SCCACHE_WEBDAV_RW_MODE)" READ_ONLY
check "the log names the permission" "$(count 'id-token: write' "$tmp/log")" 1
check "nothing to upload, no folder made for it" "$(count FF_RUST_CACHE_UPLOAD "$tmp/genv") $(count SCCACHE_DIR "$tmp/genv")" "0 0"
check "no token request" "$(count . "$tmp/curl.log")" 1

echo "push to main: stop uploads what is new"
rm -rf "$tmp/c"; mkdir -p "$tmp/c"
K1=$(key abc 1); K2=$(key d0e 2); K3=$(key 9f8 3); KOLD=$(key aab 4)
entry "$KOLD"; touch -t 200001010000 "$tmp/c/a/a/$KOLD"
run "${PUSH[@]}" SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" "${OIDCENV[@]}" >/dev/null
touch -t 200101010000 "$tmp/rt/sccache-start-marker"    # whatever the clock granularity: the marker is older than the new entries
entry "$K1"; entry "$K2"; entry "$K3"
: > "$tmp/c/CACHEDIR.TAG"
mkdir -p "$tmp/c/a/b"; echo x > "$tmp/c/a/b/short"; echo x > "$tmp/c/a/b/$(key zzz 9)"; mkdir -p "$tmp/c/q/r"; cp "$tmp/c/${K1:0:1}/${K1:1:1}/$K1" "$tmp/c/q/r/$K1"
check "exits 0" "$(stoprun "${OIDCENV[@]}")" 0
check "the stats are printed, the server stopped" "$(grep -c -E 'Cache hits|Cache misses|errors' "$tmp/log") $(count '^--stop-server' "$tmp/scc.log")" "3 1"
check "three entries uploaded, each under <prefix>/<k0>/<k1>/<k2>/<key>" "$(sort "$tmp/put.log" | sed "s|$S/cache/Final-Factory_ffu/||" | cut -d' ' -f1 | tr '\n' ' ')" \
  "9/f/8/$K3 a/b/c/$K1 d/0/e/$K2 "
check "each with its own bytes" "$(cut -d' ' -f2 "$tmp/put.log" | sort -u | tr '\n' ' ')" "$((7 + 64)) "
check "not the old entry, CACHEDIR.TAG, a short name, a non-hex name, or one in the wrong folder" "$(count . "$tmp/put.log")" 3
check "each PUT: 2 s to connect, 30 s in all, config on stdin, the file given by -T" "$(grep -c -- "^-fs --connect-timeout 2 --max-time 30 -K - -T $tmp/c/./././[0-9a-f]* $S/cache/" "$tmp/curl.log")" 0
check "  the argument list" "$(grep -- ' -T ' "$tmp/curl.log" | sed "s|$tmp/c/./.|<dir>|; s|/[0-9a-f]\{64\} $S/cache/Final-Factory_ffu/./././[0-9a-f]\{64\}\$| <url>|" | sort -u)" \
  "-fs --connect-timeout 2 --max-time 30 -K - -T <dir> <url>"
check "the OIDC exchange ran in stop: identity token for the audience, posted to /v1/token" "$(grep -c 'audience=ffcompilecache$' "$tmp/curl.log") $(grep -c "^-fs --max-time 5 -K - $S/v1/token\$" "$tmp/curl.log")" "1 1"
check "the token is masked, and the OIDC token too" "$(count '^::add-mask::wtok-SECRET_123$' "$tmp/log") $(count '^::add-mask::hdr.payload.sig$' "$tmp/log")" "1 1"
check "each mask comes before any other mention" "$(grep -n 'wtok-SECRET_123\|hdr.payload.sig' "$tmp/log" | cut -d: -f1 | tr '\n' ' ')" "$(grep -n 'add-mask' "$tmp/log" | cut -d: -f1 | tr '\n' ' ')"
check "no secret printed other than in the mask lines" "$(grep -v '^::add-mask::' "$tmp/log" | grep -c 'wtok-SECRET_123\|hdr.payload.sig\|reqtok.A-1')" 0
check "no secret on a command line" "$(grep -c 'wtok-SECRET_123\|hdr.payload.sig\|reqtok.A-1' "$tmp/curl.log")" 0
check "the request token, the OIDC token and the write token went by curl's config on stdin" \
  "$(grep -c '^header = "Authorization: Bearer reqtok.A-1"$' "$tmp/curl.stdin") $(grep -c '^data-binary = "hdr.payload.sig"$' "$tmp/curl.stdin") $(grep -c '^header = "Authorization: Bearer wtok-SECRET_123"$' "$tmp/curl.stdin")" "1 1 3"
check "the summary" "$(grep '^rust-cache: upload to the shared cache' "$tmp/log" | sed 's/, [0-9]* s$/, N s/')" "rust-cache: upload to the shared cache: uploaded 3, skipped 0 (0 already there, 0 over 256 MiB), failed 0, N s"
check "the server was asked about each entry first (HEAD, no token)" "$(grep -c -- '^-fsI --connect-timeout 2 --max-time 10 ' "$tmp/curl.log")" 3

echo "push to main: stop, the server already has some"
stoprun "${OIDCENV[@]}" HEAD_HAS="/$K2" >/dev/null
check "that one is skipped, the others uploaded" "$(grep '^rust-cache: upload' "$tmp/log" | sed 's/, [0-9]* s$//')" "rust-cache: upload to the shared cache: uploaded 2, skipped 1 (1 already there, 0 over 256 MiB), failed 0"
KBIG=$(key bb0 5); entry "$KBIG"; dd if=/dev/null of="$tmp/c/b/b/$KBIG" bs=1 count=0 seek=268435457 2>/dev/null
stoprun "${OIDCENV[@]}" >/dev/null
check "a file over 256 MiB is skipped, not uploaded" "$(grep '^rust-cache: upload' "$tmp/log" | sed 's/, [0-9]* s$//') $(grep -c "$KBIG" "$tmp/put.log")" "rust-cache: upload to the shared cache: uploaded 3, skipped 1 (0 already there, 1 over 256 MiB), failed 0 0"
rm -f "$tmp/c/b/b/$KBIG"

echo "push to main: stop, failures"
stoprun "${OIDCENV[@]}" PUT_FAIL=all >/dev/null
check "three failures in a row: it stops trying" "$(count . "$tmp/put.log") $(grep '^rust-cache: upload' "$tmp/log" | sed 's/, [0-9]* s$//' | head -1)" "3 rust-cache: upload to the shared cache: uploaded 0, skipped 0 (0 already there, 0 over 256 MiB), failed 3"
check "  and says so" "$(count 'gave up after 3 failures' "$tmp/log")" 1
check "  exit 0" "$(stoprun "${OIDCENV[@]}" PUT_FAIL=all)" 0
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
check "no marker or folder left by start: nothing uploaded, exit 0" "$(rm -f "$tmp/rt/sccache-start-marker"; stoprun "${OIDCENV[@]}") $(count 'nothing uploaded' "$tmp/log")" "0 1"

echo "a job that did not write never uploads"
run SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" "${OIDCENV[@]}" >/dev/null
entry "$(key ad9 8)"
check "a pull request's stop: exits 0" "$(stoprun "${OIDCENV[@]}")" 0
check "  no OIDC, no HEAD, no PUT: curl never ran" "$(exists "$tmp/curl.log")" no
run GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/feature SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" "${OIDCENV[@]}" >/dev/null
stoprun "${OIDCENV[@]}" >/dev/null
check "a push to another branch's stop: curl never ran" "$(exists "$tmp/curl.log")" no
run FF_COMPILE_CACHE_DIR="$tmp/c" "${PUSH[@]}" >/dev/null
stoprun >/dev/null
check "a write job with no server: nothing to upload to, curl never ran" "$(exists "$tmp/curl.log") $(count FF_RUST_CACHE_UPLOAD "$tmp/genv")" "no 0"

echo "never a token unless it is a push to main"
run SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" "${OIDCENV[@]}" >/dev/null
check "pull request: only the probe" "$(count . "$tmp/curl.log")" 1
check "pull request: remote read-only" "$(senv SCCACHE_WEBDAV_RW_MODE)" READ_ONLY
check "pull request: local read-only" "$(genv SCCACHE_LOCAL_RW_MODE)" READ_ONLY
run GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/feature SERVER=$S HEALTH=1 "${OIDCENV[@]}" >/dev/null
check "push to another branch: only the probe" "$(count . "$tmp/curl.log")" 1
run GITHUB_EVENT_NAME=schedule GITHUB_REF=refs/heads/main SERVER=$S HEALTH=1 "${OIDCENV[@]}" >/dev/null
check "a schedule on main: only the probe" "$(count . "$tmp/curl.log")" 1
run GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/master SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" "${OIDCENV[@]}" >/dev/null
check "a push to master (a repository whose default branch it is): no token asked for" "$(count . "$tmp/curl.log")" 1
check "  the remote is read-only" "$(grep -c '^SCCACHE_WEBDAV_RW_MODE=READ_ONLY$' "$tmp/scc.env")" 1
check "  and so is the local disk" "$(genv SCCACHE_LOCAL_RW_MODE)" READ_ONLY
run GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/main DEFAULT_BRANCH=develop SERVER=$S HEALTH=1 "${OIDCENV[@]}" >/dev/null
check "main is the one ref that writes, whatever the repository's default branch" "$(genv FF_RUST_CACHE_UPLOAD)" 1
: > "$tmp/afile"
run GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/main SERVER=$S HEALTH=1 "${OIDCENV[@]}" RUNNER_TEMP="$tmp/afile/x" >/dev/null
check "a temp folder that cannot be made: remote only, nothing to upload from" "$(count FF_RUST_CACHE_UPLOAD "$tmp/genv") $(senv SCCACHE_WEBDAV_RW_MODE)" "0 READ_ONLY"

echo "the server input and the runner's address"
run SERVER=http://in:1 FF_COMPILE_CACHE_URL=http://env:2 HEALTH=1 >/dev/null
check "the input beats FF_COMPILE_CACHE_URL" "$(genv SCCACHE_WEBDAV_ENDPOINT)" http://in:1/cache
check "and is the one probed" "$(cat "$tmp/curl.log")" "-fs --connect-timeout 1 --max-time 2 http://in:1/v1/health"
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
check "never idles out" "$(genv SCCACHE_IDLE_TIMEOUT)" 0
check "error log under the runner's temp folder" "$(genv SCCACHE_ERROR_LOG)" "$tmp/rt/sccache-error.log"
check "an earlier server is replaced, then started" "$(tr '\n' ' ' < "$tmp/scc.log" | sed 's/ $//')" "--stop-server --start-server"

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
check "the local cache, the error log and the wrapper" "$(genv SCCACHE_DIR) $(genv SCCACHE_ERROR_LOG) $(genv RUSTC_WRAPPER)" "W:$tmp/c W:$tmp/rt/sccache-error.log W:$tmp/bin/sccache"
check "the marker too (the stop step's find reads it)" "$(genv FF_RUST_CACHE_MARKER)" "W:$tmp/rt/sccache-start-marker"
run PATH="$tmp/bin:$tmp/bincyg:/usr/bin:/bin" RUNNER_OS=Windows "${PUSH[@]}" SERVER=$S HEALTH=1 "${OIDCENV[@]}" >/dev/null
check "the job-local folder" "$(genv SCCACHE_DIR)" "W:$tmp/rt/sccache-job-cache"
run PATH="$tmp/bin:$tmp/bincyg:/usr/bin:/bin" RUNNER_OS=Linux FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null
check "not on Linux, even when cygpath is there" "$(genv SCCACHE_DIR)" "$tmp/c"
run RUNNER_OS=Windows FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null
check "no cygpath: left as it is" "$(genv SCCACHE_DIR)" "$tmp/c"

echo "an sccache server that will not start"
check "exits 0" "$(run FF_COMPILE_CACHE_DIR="$tmp/c" SCC_START_FAIL=1)" 0
check "RUSTC_WRAPPER is cleared for the later steps" "$(tail -n 1 "$tmp/genv")" "RUSTC_WRAPPER="
check "says so" "$(count 'did not start' "$tmp/log")" 1
check "a failed start is followed by a stop" "$(tr '\n' ' ' < "$tmp/scc.log" | sed 's/ $//')" "--stop-server --start-server --stop-server"
check "no FF_RUST_CACHE_ON" "$(count FF_RUST_CACHE_ON "$tmp/genv")" 0
check "the token is not exported then either" "$(run "${PUSH[@]}" SERVER=$S HEALTH=1 "${OIDCENV[@]}" SCC_START_FAIL=1 >/dev/null; grep -c 'wtok-SECRET_123' "$tmp/genv")" 0
check "  and the wrapper is cleared" "$(tail -n 1 "$tmp/genv")" "RUSTC_WRAPPER="
check "  and the token's file is gone" "$(find "$tmp/rt" -name 'sccache-conf-*' | wc -l | tr -d ' ')" 0
check "only the start's exit status decides: a server that is not up but whose start succeeded keeps the wrapper (--show-stats would read zeros either way)" "$(run FF_COMPILE_CACHE_DIR="$tmp/c" SCC_DIES=1 >/dev/null; genv RUSTC_WRAPPER)" "$tmp/bin/sccache"
check "the stats are never asked for at start" "$(run FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null; count '--show-stats' "$tmp/scc.log")" 0

echo "an sccache that hangs (its port held by something that never answers)"
check "a start that hangs: exits 0 after its time limit" "$(run FF_COMPILE_CACHE_DIR="$tmp/c" RUST_CACHE_START_SECS=1 RUST_CACHE_CALL_SECS=1 SCC_HANG=--start-server)" 0
check "  counts as a failure: the wrapper is cleared" "$(tail -n 1 "$tmp/genv")" "RUSTC_WRAPPER="
check "  says so" "$(count 'did not start' "$tmp/log")" 1
check "  and stop is asked for after it" "$(tr '\n' ' ' < "$tmp/scc.log" | sed 's/ $//')" "--stop-server --start-server --stop-server"
check "  never FF_RUST_CACHE_ON" "$(count FF_RUST_CACHE_ON "$tmp/genv")" 0
check "  with a token: its file is gone and the token never exported" "$(run "${PUSH[@]}" SERVER=$S HEALTH=1 "${OIDCENV[@]}" RUST_CACHE_START_SECS=1 RUST_CACHE_CALL_SECS=1 SCC_HANG=--start-server >/dev/null; find "$tmp/rt" -name 'sccache-conf-*' | wc -l | tr -d ' ') $(grep -c 'wtok-SECRET_123' "$tmp/genv")" "0 0"
check "a stop-server that hangs does not stop the start: sccache is on" "$(run FF_COMPILE_CACHE_DIR="$tmp/c" RUST_CACHE_START_SECS=1 RUST_CACHE_CALL_SECS=1 SCC_HANG=--stop-server)" 0
check "  the wrapper is kept" "$(genv RUSTC_WRAPPER) $(genv FF_RUST_CACHE_ON)" "$tmp/bin/sccache 1"
check "a command that ends well inside its limit is not held up" "$(run FF_COMPILE_CACHE_DIR="$tmp/c" >/dev/null; genv FF_RUST_CACHE_ON)" 1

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
