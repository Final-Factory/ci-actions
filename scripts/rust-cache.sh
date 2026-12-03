#!/usr/bin/env bash
# rust-cache.sh -- the rust-cache action's one step: put sccache in front of rustc with a local disk
# cache and, when the machine can reach one, the shared compile cache server (ffbox ffcompilecache).
#
# w7864. The decisions (lothsahn): only CI builds of merged main may write, everything else only reads;
# a worker that cannot reach the server "should just fall back to doing a build as they would when the
# cache is not available"; the server's address is a parameter, "passed in via a config in the worker",
# so nothing here names one: the `server` input, else the runner's FF_COMPILE_CACHE_URL (set per
# machine by FF Factory's installer). A second cache on another network is a change to that config.
#
# The route is picked by the cache address (cache-route.sh): `local` (a localhost address, or none on an
# FFBox runner, which is given a localhost one) is the host's folder cache, `lan` a cache server across the
# network, `none` no address.
#
# sccache never writes to the network. sccache 0.20.1 waits for a cache write before it answers the
# compile, its WebDAV client has no timeout, and the multilevel `ignore` policy ignores errors, not hangs:
# a server that stalls a PUT would hang the cargo build for good. So the sccache server always runs with
# SCCACHE_WEBDAV_RW_MODE=READ_ONLY and never holds a write token. A job that may write (a push to
# refs/heads/main, the one ref the server grants writes to) fills the local disk level during the build and
# `stop` uploads what is new to the server, each PUT and the whole upload under a time limit.
#
# start:
#   - local: an FFBox job. Its workspace entry from the host's folder cache already holds the warm target
#     directory, so this says so and does nothing more: no probe, no HTTP, no sccache.
#   - sccache is FF_SCCACHE (the installer's copy), else the one on PATH; none: nothing.
#   - lan: the server is probed once with one short curl (1 s to connect, 2 s in all, no retry): an address
#     that is not on this network costs a job at most two seconds, then the job carries on with the local
#     cache alone, or with none. none: the local cache alone, or nothing.
#   - Writing is a push to refs/heads/main, and only then, whatever a repository's default branch is. The
#     local disk is READ_WRITE on such a job and READ_ONLY on any other. A write job that can reach the
#     server and has an OIDC token available (`permissions: id-token: write`) will upload at stop: it needs
#     a local folder to upload from, FF_COMPILE_CACHE_DIR, else a folder of its own under RUNNER_TEMP, and
#     start records a marker file (FF_RUST_CACHE_MARKER) just before the sccache server starts: everything
#     in the local cache newer than it is this job's.
#   - Everything is exported to the job's later steps through GITHUB_ENV, and to the sccache server started
#     here. The server's start is checked by the exit status of `sccache --start-server` itself (not by
#     --show-stats, which exits 0 with zero counts when no server is running): a server that will not start
#     (WebDAV refused, 503, stalled, its port held by something that does not answer) clears RUSTC_WRAPPER
#     for the later steps, so cargo runs rustc itself instead of calling a wrapper that fails every compile.
#     A start that succeeds sets FF_RUST_CACHE_ON=1, which `stop` looks for.
#   - Every call of sccache has a time limit (run_limited below): 15 s for --start-server (sccache gives up
#     on a server that does not come up after 10 s), 5 s for the others. A start that times out is a failure.
#     SCCACHE_CACHE_READ_TIMEOUT_SECS=5 keeps a stalled cache read from holding a compile for a minute.
#   - SCCACHE_MULTILEVEL_* is set only when both the disk and the server are on: sccache 0.20.1 takes a
#     one-entry chain, but it behaves as the plain setting, which honours the read-only modes too.
#   - The WebDAV endpoint is $server/cache with no trailing slash: sccache joins it to the key prefix with
#     a slash of its own, and a trailing one makes every request path /cache//<prefix>/...
#   - Paths written to GITHUB_ENV are native on Windows (cygpath -m, when there is one): sccache is a
#     Windows program there.
# stop: print the hits, misses and errors and stop the server. Run it with `if: always()`. On a write job
#   that started with FF_RUST_CACHE_UPLOAD=1 it then uploads, with the job's OIDC token (the
#   ACTIONS_ID_TOKEN_REQUEST_* variables exist in every step of a job with `id-token: write`), exchanged at
#   $server/v1/token for a short-lived write token, masked and kept off every command line (curl reads its
#   config from stdin). It uploads each file of the local cache newer than the marker, to the key sccache
#   itself would read it from. sccache's disk layout is <dir>/<k0>/<k1>/<key> and its WebDAV layout is
#   <prefix>/<k0>/<k1>/<k2>/<key>, k0 k1 k2 the first three characters of the 64-hex key (checked against
#   sccache 0.20.1: a file uploaded this way is a hit for a later read-only job). A file the server already
#   has (a HEAD answers 2xx; sccache copies what it reads from the server into the disk level) is skipped, as
#   is one over 256 MiB. Each PUT has 2 s to connect and 30 s in all; the upload stops after 3 failures in a
#   row, and the whole of it is bounded by UPLOAD_SECONDS (300). It never fails the job.
#
# Env (from action.yml): VERB (start|stop), SERVER (the cache address), LOCAL_DIR, LOCAL_GB, BASEDIRS (extra
# sccache base directories, one per line), UPLOAD_SECONDS. RUST_CACHE_START_SECS and RUST_CACHE_CALL_SECS
# (15 and 5) are for the tests. From the runner: GITHUB_EVENT_NAME, GITHUB_REF, GITHUB_REPOSITORY,
# GITHUB_WORKSPACE, GITHUB_ENV, CARGO_HOME, RUNNER_OS, RUNNER_NAME, RUNNER_TEMP, ACTIONS_ID_TOKEN_REQUEST_URL
# and ACTIONS_ID_TOKEN_REQUEST_TOKEN (present only when the job has `id-token: write`), FFGHR_GIT_MIRROR (an
# FFBox runner without an address is route local). From the machine: FF_COMPILE_CACHE_URL,
# FF_COMPILE_CACHE_DIR, FF_COMPILE_CACHE_GB, FF_SCCACHE, FF_SCCACHE_PORT (the installer's unique port for this
# runner's sccache server; else a hash of the runner's name). From the start step, for stop: FF_RUST_CACHE_ON,
# FF_RUST_CACHE_UPLOAD, FF_RUST_CACHE_SERVER, FF_RUST_CACHE_MARKER, and the SCCACHE_* it set.
#
# Never fails a job for a cache. Only a caller's mistake (an unknown verb) exits non-zero.
# Plain bash and POSIX tools, so it runs in Git Bash on Windows as well as on macOS and Linux.
set -uo pipefail
genv=${GITHUB_ENV:-/dev/null}

say() { echo "rust-cache: $*"; }
warn() { echo "::warning::rust-cache: $*"; }

# run_limited SECONDS COMMAND [ARGS...]: run it, kill it if it is still going after SECONDS, and return its
# status (143 or 137 after a kill). Plain bash with a watchdog subshell: no `timeout`, which macOS lacks.
# The watchdog polls once a second so that it ends by itself once the command has.
run_limited() {
  local secs=$1 pid wd rc
  shift
  "$@" &
  pid=$!
  (
    i=0
    while [ "$i" -lt "$secs" ]; do
      sleep 1
      kill -0 "$pid" 2>/dev/null || exit 0
      i=$((i + 1))
    done
    kill "$pid"
    sleep 1
    kill -9 "$pid"
  ) >/dev/null 2>&1 &
  wd=$!
  { wait "$pid"; } 2>/dev/null
  rc=$?
  { kill "$wd"; wait "$wd"; } >/dev/null 2>&1
  return $rc
}
startsecs=${RUST_CACHE_START_SECS:-15} callsecs=${RUST_CACHE_CALL_SECS:-5}

# Values that go into a curl config on stdin or into GITHUB_ENV are checked first: a line break or a
# quote would write a second setting.
safe() { case "$1" in ''|*[!A-Za-z0-9._~+/=-]*) return 1 ;; esac; }

case "${VERB:-}" in
  start|stop) ;;
  *) echo "::error::rust-cache: verb must be start or stop, not '${VERB:-}'"; exit 2 ;;
esac

# The sccache to run: the installer's, else the one on PATH.
scc=
if [ -n "${FF_SCCACHE:-}" ]; then
  if [ -x "$FF_SCCACHE" ]; then scc=$FF_SCCACHE; else warn "FF_SCCACHE ($FF_SCCACHE) is not executable"; fi
fi
[ -n "$scc" ] || scc=$(command -v sccache 2>/dev/null) || scc=

# ---- stop ----------------------------------------------------------------------------------------

# The OIDC exchange: the job's request token for an identity token (audience ffcompilecache), that for a
# short-lived write token at $1/v1/token. Both are masked the moment they are known. Sets wtoken, or leaves
# it empty and says why the job uploads nothing.
wtoken=
write_token() {
  local server=$1 resp jwt t
  if [ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || [ -z "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]; then
    say "nothing uploaded: this step has no OIDC token (grant 'permissions: id-token: write')"; return 1
  fi
  if ! safe "$ACTIONS_ID_TOKEN_REQUEST_TOKEN"; then
    say "nothing uploaded: the OIDC request token is not one this action can pass on"; return 1
  fi
  # Both tokens go through curl's config on stdin, never its arguments.
  resp=$(printf 'header = "Authorization: Bearer %s"\n' "$ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
         | curl -fs --max-time 5 -K - "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=ffcompilecache" 2>/dev/null) || resp=
  jwt=$(printf '%s' "$resp" | sed -n 's/.*"value"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
  if safe "$jwt"; then
    echo "::add-mask::$jwt"
    resp=$(printf 'header = "Content-Type: text/plain"\ndata-binary = "%s"\n' "$jwt" \
           | curl -fs --max-time 5 -K - "$server/v1/token" 2>/dev/null) || resp=
    t=$(printf '%s' "$resp" | sed -n 's/.*"token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    if safe "$t"; then
      echo "::add-mask::$t"
      wtoken=$t
    fi
  fi
  [ -n "$wtoken" ] || { say "nothing uploaded: the server did not grant a write token"; return 1; }
}

# shellcheck disable=SC2329  # run through run_limited
# upload_files ENDPOINT PREFIX DIR MARKER TOKEN COUNTFILE: PUT every cache entry under DIR newer than MARKER.
# Runs under run_limited, so it keeps its counts in COUNTFILE after each file: "uploaded present big failed
# state", state ok, or fails when it gave up after three failures in a row.
upload_files() {
  local ep=$1 prefix=$2 dir=$3 marker=$4 tok=$5 cf=$6
  local up=0 present=0 big=0 fail=0 consec=0 state=ok f key rel url size
  printf '0 0 0 0 ok\n' > "$cf"
  while IFS= read -r f; do
    key=${f##*/}
    [ "${#key}" = 64 ] || continue
    case "$key" in *[!0-9a-f]*) continue ;; esac
    rel=${f#"$dir"/}
    [ "$rel" = "${key:0:1}/${key:1:1}/$key" ] || continue
    url=$ep/$prefix/${key:0:1}/${key:1:1}/${key:2:1}/$key
    size=$(wc -c < "$f" 2>/dev/null) || continue
    size=${size// /}
    if [ "${size:-0}" -gt 268435456 ]; then
      big=$((big + 1))
    elif curl -fsI --connect-timeout 2 --max-time 10 "$url" >/dev/null 2>&1; then
      present=$((present + 1))
    elif printf 'header = "Authorization: Bearer %s"\n' "$tok" \
         | curl -fs --connect-timeout 2 --max-time 30 -K - -T "$f" "$url" >/dev/null 2>&1; then
      up=$((up + 1)); consec=0
    else
      fail=$((fail + 1)); consec=$((consec + 1))
      if [ "$consec" -ge 3 ]; then state=fails; printf '%s %s %s %s %s\n' "$up" "$present" "$big" "$fail" "$state" > "$cf"; return 0; fi
    fi
    printf '%s %s %s %s %s\n' "$up" "$present" "$big" "$fail" "$state" > "$cf"
  done < <(find "$dir" -type f -newer "$marker" 2>/dev/null)
}

# The upload at the end of a write job.
upload_main() {
  local server=${FF_RUST_CACHE_SERVER:-} dir=${SCCACHE_DIR:-} marker=${FF_RUST_CACHE_MARKER:-}
  local prefix=${SCCACHE_WEBDAV_KEY_PREFIX:-} cap=${UPLOAD_SECONDS:-300} cf up present big fail state rc
  if [ -z "$server" ] || [ -z "$prefix" ] || [ ! -d "$dir" ] || [ ! -e "$marker" ]; then
    say "nothing uploaded: the start step left no folder or marker to upload from"; return 0
  fi
  case "$cap" in ''|*[!0-9]*|0) warn "upload-seconds '$cap' is not a positive whole number; using 300"; cap=300 ;; esac
  write_token "$server" || return 0
  cf=${RUNNER_TEMP:-${TMPDIR:-/tmp}}/sccache-upload-$$.count
  SECONDS=0
  run_limited "$cap" upload_files "$server/cache" "$prefix" "$dir" "$marker" "$wtoken" "$cf" 2>/dev/null
  rc=$?
  up=0 present=0 big=0 fail=0 state=ok
  read -r up present big fail state < "$cf" 2>/dev/null
  rm -f "$cf"
  say "upload to the shared cache: uploaded $up, skipped $((present + big)) ($present already there, $big over 256 MiB), failed $fail, $SECONDS s"
  [ "$state" = fails ] && say "the upload gave up after 3 failures in a row"
  [ "$rc" -ne 0 ] && warn "the upload was stopped at its time limit of $cap s"
  return 0
}

if [ "$VERB" = stop ]; then
  if [ "${FF_RUST_CACHE_ON:-}" != 1 ] || [ -z "$scc" ]; then
    say "no compile cache was started; nothing to stop"; exit 0
  fi
  run_limited "$callsecs" "$scc" --show-stats 2>&1 | grep -iE 'hits|misses|errors'
  # Stopped before the upload, so nothing is still writing the local cache.
  run_limited "$callsecs" "$scc" --stop-server >/dev/null 2>&1
  [ "${FF_RUST_CACHE_UPLOAD:-}" = 1 ] && upload_main
  exit 0
fi

# ---- start ---------------------------------------------------------------------------------------

d=${BASH_SOURCE[0]}; case "$d" in */*) d=${d%/*} ;; *) d=. ;; esac
# shellcheck source=/dev/null
. "$d/cache-route.sh"
addr=${SERVER:-${FF_COMPILE_CACHE_URL:-}}
ff_cache_route "$addr"
if [ "$FF_CACHE_ROUTE" = local ]; then
  say "this job uses the host's folder cache (its workspace entry already holds the warm target directory); no compile cache to set up"
  exit 0
fi
if [ -z "$scc" ]; then
  say "no sccache here (FF_SCCACHE, or on PATH); building without a compile cache"; exit 0
fi

# A native path for GITHUB_ENV and the sccache server on Windows, where sccache is a Windows program.
nativepath() {
  if [ "${RUNNER_OS:-}" = Windows ] && command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi
}
# setenv NAME VALUE: for the sccache server started below and for the job's later steps.
setenv() {
  case "$2" in *$'\n'*|*$'\r'*) warn "$1 has a line break; not set"; return 1 ;; esac
  export "$1=$2"
  printf '%s=%s\n' "$1" "$2" >> "$genv"
}

# The write rule: a push to refs/heads/main (lothsahn: "Only CI builds of merged main may write"), the
# one ref the server grants a write token to; a repository whose default branch is another gets no writes.
write=0
if [ "${GITHUB_EVENT_NAME:-}" = push ] && [ "${GITHUB_REF:-}" = refs/heads/main ]; then
  write=1
fi

# The remote cache: one probe, no retry.
server=
if [ "$FF_CACHE_ROUTE" = lan ]; then
  server=$addr
  while [ "${server%/}" != "$server" ]; do server=${server%/}; done
elif [ -n "$addr" ]; then
  warn "the compile cache address is not an http(s) address this action can use; not using it"
fi
remote=0
if [ -n "$server" ]; then
  prefix=${GITHUB_REPOSITORY:-}; prefix=${prefix//\//_}
  if [ -z "$prefix" ]; then
    warn "no GITHUB_REPOSITORY to key the shared cache by; not using it"
  elif curl -fs --connect-timeout 1 --max-time 2 "$server/v1/health" >/dev/null 2>&1; then
    remote=1
  else
    say "the compile cache server ($server) is not reachable from here; carrying on without it"
  fi
fi

# A write job uploads at stop, if the server is there and the job can prove itself to it.
upload=0
if [ "$remote" = 1 ] && [ "$write" = 1 ]; then
  if [ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || [ -z "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]; then
    say "the shared cache is read-only for this job: it has no OIDC token (grant 'permissions: id-token: write')"
  else
    upload=1
  fi
fi

# The local cache. A job that uploads needs one to upload from, if the machine has none.
tmpd=${RUNNER_TEMP:-${TMPDIR:-/tmp}}
ldir=${LOCAL_DIR:-${FF_COMPILE_CACHE_DIR:-}}
if [ -z "$ldir" ] && [ "$upload" = 1 ]; then ldir=$tmpd/sccache-job-cache; fi
if [ -n "$ldir" ] && ! mkdir -p "$ldir" 2>/dev/null; then
  warn "cannot create the local compile cache folder '$ldir'; not using it"; ldir=; upload=0
fi

if [ -z "$ldir" ] && [ "$remote" = 0 ]; then
  say "no local cache folder and no reachable server; building without a compile cache"; exit 0
fi

gb=${LOCAL_GB:-${FF_COMPILE_CACHE_GB:-10}}
case "$gb" in ''|*[!0-9]*) warn "local-gb '$gb' is not a whole number; using 10"; gb=10 ;; esac

mode=READ_ONLY; [ "$write" = 1 ] && mode=READ_WRITE
if [ -n "$ldir" ]; then
  setenv SCCACHE_DIR "$(nativepath "$ldir")"
  setenv SCCACHE_CACHE_SIZE "${gb}G"
  setenv SCCACHE_LOCAL_RW_MODE "$mode"
fi
if [ "$remote" = 1 ]; then
  setenv SCCACHE_WEBDAV_ENDPOINT "$server/cache"
  setenv SCCACHE_WEBDAV_KEY_PREFIX "$prefix"
  # Never anything else, and never a token: see the header.
  setenv SCCACHE_WEBDAV_RW_MODE READ_ONLY
  setenv SCCACHE_WEBDAV_DISABLE_CREATE_DIR true
  setenv SCCACHE_CACHE_READ_TIMEOUT_SECS 5
fi
if [ -n "$ldir" ] && [ "$remote" = 1 ]; then
  setenv SCCACHE_MULTILEVEL_CHAIN disk,webdav
  setenv SCCACHE_MULTILEVEL_WRITE_ERROR_POLICY ignore
fi

# Paths under these count as relative, so the same crate at another workspace path is the same key.
sep=:; [ "${RUNNER_OS:-}" = Windows ] && sep=';'
bd=
addbd() { [ -n "$1" ] || return 0; bd=${bd:+$bd$sep}$1; }
addbd "${GITHUB_WORKSPACE:-}"; addbd "${CARGO_HOME:-}"; addbd "${RUNNER_TEMP:-}"
while IFS= read -r p; do addbd "${p%$'\r'}"; done <<< "${BASEDIRS:-}"
setenv SCCACHE_BASEDIRS "$bd"

# One sccache server per runner: the port FF Factory's installer gave this runner, else one its name picks
# (4300 plus a hash modulo 500, which two runners on a machine can share).
port=
case "${FF_SCCACHE_PORT:-}" in
  ''|*[!0-9]*) ;;
  *) if [ "$FF_SCCACHE_PORT" -ge 1 ] && [ "$FF_SCCACHE_PORT" -le 65535 ]; then port=$FF_SCCACHE_PORT; fi ;;
esac
if [ -z "$port" ]; then
  [ -z "${FF_SCCACHE_PORT:-}" ] || warn "FF_SCCACHE_PORT '$FF_SCCACHE_PORT' is not a port; using one picked by the runner's name"
  rn=${RUNNER_NAME:-$(hostname 2>/dev/null)}
  sum=$(printf '%s' "$rn" | cksum | cut -d' ' -f1)
  port=$((4300 + sum % 500))
fi
setenv SCCACHE_SERVER_PORT "$port"
setenv SCCACHE_IDLE_TIMEOUT 0
setenv SCCACHE_ERROR_LOG "$(nativepath "$tmpd/sccache-error.log")"

wrapper=$(nativepath "$scc")
setenv RUSTC_WRAPPER "$wrapper"

# A server left by an earlier job on this machine would still hold that job's settings: replace it.
run_limited "$callsecs" "$scc" --stop-server >/dev/null 2>&1
# The marker is older than anything this job writes to the local cache.
marker=
if [ "$upload" = 1 ]; then
  marker=$tmpd/sccache-start-marker
  if : > "$marker" 2>/dev/null; then
    marker=$(nativepath "$marker")
  else
    warn "cannot write the upload marker '$marker'; this job will not upload"; marker=; upload=0
  fi
fi
# The exit status of --start-server is the check: a WebDAV server that is refused, answers 503 or stalls
# fails its startup check and the client exits non-zero (or is killed at its time limit), while --show-stats
# would exit 0 with zero counts either way.
if run_limited "$startsecs" "$scc" --start-server >/dev/null 2>&1; then
  printf 'FF_RUST_CACHE_ON=1\n' >> "$genv"
  if [ "$upload" = 1 ]; then
    printf 'FF_RUST_CACHE_UPLOAD=1\nFF_RUST_CACHE_SERVER=%s\nFF_RUST_CACHE_MARKER=%s\n' "$server" "$marker" >> "$genv"
  fi
  lsum=none rsum=none
  [ -n "$ldir" ] && lsum="$ldir ($mode)"
  if [ "$remote" = 1 ]; then
    rsum="$server (READ_ONLY)"
    [ "$upload" = 1 ] && rsum="$rsum; this job uploads its new entries at stop"
  fi
  say "sccache is on: local $lsum, shared $rsum"
else
  # Later steps get an empty wrapper: cargo runs rustc itself.
  printf 'RUSTC_WRAPPER=\n' >> "$genv"
  warn "the sccache server did not start (see ${SCCACHE_ERROR_LOG:-its error log}); building without a compile cache"
  run_limited "$callsecs" "$scc" --stop-server >/dev/null 2>&1
fi
exit 0
