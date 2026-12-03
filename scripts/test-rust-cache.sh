#!/usr/bin/env bash
# test-rust-cache.sh -- rust-cache.sh against a fake sccache and a fake curl. Offline.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
pass=0 fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "  ok   $1"; else fail=$((fail + 1)); echo "  FAIL $1: got [$2], want [$3]"; fi; }

mkdir -p "$tmp/bin" "$tmp/binc"
# The fake sccache logs its arguments and keeps one bit of state, whether a server is up (scc.up). --start-server
# records the environment it was started with and the config file SCCACHE_CONF names (its text, and whether it is
# mode 600), and fails when SCC_START_FAIL=1 (the server did not come up). SCC_HANG=<option> makes that call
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
    if [ -n "${SCCACHE_CONF:-}" ]; then
      cat "$SCCACHE_CONF" > "$TMPD/scc.conf"
      find "$SCCACHE_CONF" -perm 600 | wc -l | tr -d ' ' > "$TMPD/scc.confperm"
    fi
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
# The fake curl logs its arguments, and its stdin when told to read a config from it; the answer comes from
# the URL: health (HEALTH=1 up), the OIDC request (OIDC=1 granted), the token exchange (TOKEN=ok granted).
cat > "$tmp/bin/curl" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$TMPD/curl.log"
for a in "$@"; do last=$a; done
case " $* " in *" -K - "*) cat >> "$TMPD/curl.stdin" ;; esac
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
  : > "$tmp/genv"; : > "$tmp/log"; rm -rf "$tmp/scc.log" "$tmp/scc.env" "$tmp/scc.up" "$tmp/scc.conf" "$tmp/scc.confperm" "$tmp/curl.log" "$tmp/curl.stdin" "$tmp/rt"; mkdir -p "$tmp/rt"
  (
    # Whatever the machine running the tests already has set must not reach the script.
    for v in VERB SERVER LOCAL_DIR LOCAL_GB BASEDIRS CARGO_HOME FFGHR_GIT_MIRROR SCCACHE_SERVER_PORT \
             ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN FF_COMPILE_CACHE_URL FF_COMPILE_CACHE_DIR \
             FF_COMPILE_CACHE_GB FF_SCCACHE FF_RUST_CACHE_ON RUST_CACHE_START_SECS RUST_CACHE_CALL_SECS HEALTH OIDC TOKEN \
             SCC_START_FAIL SCC_STATS_FAIL SCC_DIES SCC_HANG; do unset "$v"; done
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

echo "push to main, token granted"
check "exits 0" "$(run "${PUSH[@]}" SERVER=$S/ HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" "${OIDCENV[@]}")" 0
check "both levels" "$(genv SCCACHE_MULTILEVEL_CHAIN)" disk,webdav
check "remote write errors ignored, as both levels are on" "$(genv SCCACHE_MULTILEVEL_WRITE_ERROR_POLICY)" ignore
check "local read-write" "$(genv SCCACHE_LOCAL_RW_MODE)" READ_WRITE
conf=$(senv SCCACHE_CONF)
check "the server is started with a config file under the runner's temp folder" "$(printf '%s' "$conf" | sed 's/[0-9][0-9]*\.toml$/N.toml/')" "$tmp/rt/sccache-conf-N.toml"
check "the file holds the endpoint, key prefix, token and no directory creation" "$(cat "$tmp/scc.conf")" "[cache.webdav]
endpoint = \"$S/cache\"
key_prefix = \"Final-Factory_ffu\"
token = \"wtok-SECRET_123\"
disable_create_dir = true"
check "it is mode 600" "$(cat "$tmp/scc.confperm")" 1
check "it is gone once the start has returned" "$(exists "$conf")" no
check "the token is not in the server's environment, where a child compile could read it" "$(grep -c 'wtok-SECRET_123\|WEBDAV_TOKEN' "$tmp/scc.env")" 0
check "no SCCACHE_WEBDAV_* variable is set for that server (they would replace the file's section)" "$(grep -c '^SCCACHE_WEBDAV' "$tmp/scc.env")" 0
check "the file's path is not left in GITHUB_ENV" "$(count SCCACHE_CONF "$tmp/genv")" 0
check "the read timeout is exported to the later steps and the server" "$(genv SCCACHE_CACHE_READ_TIMEOUT_SECS) $(senv SCCACHE_CACHE_READ_TIMEOUT_SECS)" "5 5"
check "the later steps' settings are the same remote, read-only" "$(genv SCCACHE_WEBDAV_ENDPOINT) $(genv SCCACHE_WEBDAV_RW_MODE)" "$S/cache READ_ONLY"
check "a start that worked sets FF_RUST_CACHE_ON" "$(genv FF_RUST_CACHE_ON)" 1
check "the later steps are told READ_ONLY (a server restarted on its own runs read-only)" "$(genv SCCACHE_WEBDAV_RW_MODE)" READ_ONLY
check "endpoint is the server's /cache, no trailing slash (the input's is dropped too)" "$(genv SCCACHE_WEBDAV_ENDPOINT)" "$S/cache"
check "keys prefixed by owner_repo" "$(genv SCCACHE_WEBDAV_KEY_PREFIX)" Final-Factory_ffu
check "no directory creation" "$(genv SCCACHE_WEBDAV_DISABLE_CREATE_DIR)" true
check "the token is not in GITHUB_ENV, where a later step's build.rs could read it" "$(grep -c 'wtok-SECRET_123\|WEBDAV_TOKEN' "$tmp/genv")" 0
check "the token is masked" "$(count '^::add-mask::wtok-SECRET_123$' "$tmp/log")" 1
check "the OIDC token is masked too" "$(count '^::add-mask::hdr.payload.sig$' "$tmp/log")" 1
check "each mask comes before any other mention" "$(grep -n 'wtok-SECRET_123\|hdr.payload.sig' "$tmp/log" | cut -d: -f1 | tr '\n' ' ')" "$(grep -n 'add-mask' "$tmp/log" | cut -d: -f1 | tr '\n' ' ')"
check "no secret printed other than in the mask lines" "$(grep -v '^::add-mask::' "$tmp/log" | grep -c 'wtok-SECRET_123\|hdr.payload.sig\|reqtok.A-1')" 0
check "no secret on a command line" "$(grep -c 'wtok-SECRET_123\|hdr.payload.sig\|reqtok.A-1' "$tmp/curl.log")" 0
check "the request token went by curl's config on stdin" "$(grep -c '^header = "Authorization: Bearer reqtok.A-1"$' "$tmp/curl.stdin")" 1
check "the OIDC token was asked for the audience" "$(grep -c 'idtoken?api-version=2.0&audience=ffcompilecache$' "$tmp/curl.log")" 1
check "and posted to /v1/token" "$(grep -c "^-fs --max-time 5 -K - $S/v1/token\$" "$tmp/curl.log")" 1
check "the OIDC token is the body" "$(grep -c '^data-binary = "hdr.payload.sig"$' "$tmp/curl.stdin")" 1

echo "push to main, token refused"
check "exits 0" "$(run "${PUSH[@]}" SERVER=$S HEALTH=1 FF_COMPILE_CACHE_DIR="$tmp/c" "${OIDCENV[@]}" TOKEN=no)" 0
check "remote read-only" "$(senv SCCACHE_WEBDAV_RW_MODE)" READ_ONLY
check "no config file" "$(exists "$tmp/scc.conf")" no
check "no token exported" "$(count WEBDAV_TOKEN "$tmp/genv")" 0
check "the read timeout is set for a read-only job too" "$(senv SCCACHE_CACHE_READ_TIMEOUT_SECS)" 5
check "says so" "$(count 'did not grant a write token' "$tmp/log")" 1
check "the local disk is still read-write" "$(genv SCCACHE_LOCAL_RW_MODE)" READ_WRITE
check "the OIDC request failing: read-only as well" "$(run "${PUSH[@]}" SERVER=$S HEALTH=1 "${OIDCENV[@]}" OIDC=0 >/dev/null; senv SCCACHE_WEBDAV_RW_MODE)" READ_ONLY
check "a token with a line break in it is refused" "$(run "${PUSH[@]}" SERVER=$S HEALTH=1 "${OIDCENV[@]}" TOKEN=evil >/dev/null; count WEBDAV_TOKEN "$tmp/genv")" 0
check "remote only: no multi-level settings" "$(count MULTILEVEL "$tmp/genv")" 0
check "remote only: no local settings" "$(count SCCACHE_DIR "$tmp/genv")" 0

echo "push to main, the job has no id-token permission"
run "${PUSH[@]}" SERVER=$S HEALTH=1 >/dev/null
check "read-only" "$(senv SCCACHE_WEBDAV_RW_MODE)" READ_ONLY
check "the log names the permission" "$(count 'id-token: write' "$tmp/log")" 1
check "no token request" "$(count . "$tmp/curl.log")" 1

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
check "main is the one ref that writes, whatever the repository's default branch" "$(exists "$tmp/scc.conf")" yes
run "${PUSH[@]}" SERVER=$S HEALTH=1 "${OIDCENV[@]}" RUNNER_TEMP="$tmp/nodir" >/dev/null
check "a temp folder that cannot be written: read-only, said so, no token anywhere" "$(count 'config file could not be written' "$tmp/log") $(senv SCCACHE_WEBDAV_RW_MODE) $(exists "$tmp/scc.conf") $(grep -c 'wtok-SECRET_123' "$tmp/genv" "$tmp/scc.env" | tr '\n' ' ')" "1 READ_ONLY no $tmp/genv:0 $tmp/scc.env:0 "
run "${PUSH[@]}" SERVER=$S HEALTH=1 "${OIDCENV[@]}" >/dev/null
check "  the same job with a temp folder: it writes" "$(exists "$tmp/scc.conf")" yes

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
