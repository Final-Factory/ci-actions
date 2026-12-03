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
# start:
#   - local: an FFBox job. Its workspace entry from the host's folder cache already holds the warm target
#     directory, so this says so and does nothing more: no probe, no HTTP, no sccache.
#   - sccache is FF_SCCACHE (the installer's copy), else the one on PATH; none: nothing.
#   - lan: the server is probed once with one short curl (1 s to connect, 2 s in all, no retry): an address
#     that is not on this network costs a job at most two seconds, then the job carries on with the local
#     cache alone, or with none. none: the local cache alone, or nothing.
#   - Writing is a push to refs/heads/main, and only then: the server grants writes to that ref alone,
#     whatever a repository's default branch is, and the client asks for no more. On the server that is proven
#     with the job's GitHub OIDC token (audience ffcompilecache), exchanged at $server/v1/token for a
#     short-lived write token, which is masked before anything can print it. The token is not in GITHUB_ENV
#     and not in the sccache server's environment either (a same-user child compile can read a process's
#     environment: /proc/PID/environ, macOS KERN_PROCARGS2). It goes into a temporary sccache config file
#     (SCCACHE_CONF, mode 600, under RUNNER_TEMP) that exists only while `sccache --start-server` runs and is
#     deleted the moment that returns, whatever the outcome; the server reads it at startup and keeps the
#     token in its memory. Until then a process of the same user could read the file, which is why it is kept
#     that short. The server started this way gets its WebDAV settings from that file alone (sccache lets the
#     SCCACHE_WEBDAV_* variables replace the file's section, so they are unset for that one process). The
#     later steps are told the server is READ_ONLY with no token, so a server sccache restarts on its own
#     (one that died) runs read-only. No token (the job lacks `permissions: id-token: write`, or the server
#     refuses, or the file cannot be written): the server is read-only for this job. The local disk is
#     read-write only when the job may write.
#   - Everything else is exported to the job's later steps through GITHUB_ENV, and to the sccache server
#     started here. The server's start is checked by the exit status of `sccache --start-server` itself
#     (not by --show-stats, which exits 0 with zero counts when no server is running): a server that will
#     not start (WebDAV refused, 503, stalled, its port held by something that does not answer) clears
#     RUSTC_WRAPPER for the later steps, so cargo runs rustc itself instead of calling a wrapper that fails
#     every compile. A start that succeeds sets FF_RUST_CACHE_ON=1, which `stop` looks for.
#   - Every call of sccache has a time limit (run_limited below): 15 s for --start-server (sccache gives up
#     on a server that does not come up after 10 s), 5 s for the others. A start that times out is a failure.
#     SCCACHE_CACHE_READ_TIMEOUT_SECS=5 keeps a stalled cache read from holding a compile for a minute.
#   - SCCACHE_MULTILEVEL_* is set only when both the disk and the server are on: sccache 0.20.1 takes a
#     one-entry chain, but it behaves as the plain setting, which honours the read-only modes too.
#   - The WebDAV endpoint is $server/cache with no trailing slash: sccache joins it to the key prefix with
#     a slash of its own, and a trailing one makes every request path /cache//<prefix>/...
# stop: print the hits, misses and errors and stop the server. Run it with `if: always()`.
#
# Env (from action.yml): VERB (start|stop), SERVER (the cache address), LOCAL_DIR, LOCAL_GB, BASEDIRS (extra sccache base
# directories, one per line). RUST_CACHE_START_SECS and RUST_CACHE_CALL_SECS (15 and 5) are for the tests. From the runner: GITHUB_EVENT_NAME,
# GITHUB_REF, GITHUB_REPOSITORY, GITHUB_WORKSPACE, GITHUB_ENV, CARGO_HOME, RUNNER_OS, RUNNER_NAME,
# RUNNER_TEMP, ACTIONS_ID_TOKEN_REQUEST_URL and ACTIONS_ID_TOKEN_REQUEST_TOKEN (present only when the job
# has `id-token: write`), FFGHR_GIT_MIRROR (an FFBox runner without an address is route local). From the machine: FF_COMPILE_CACHE_URL, FF_COMPILE_CACHE_DIR,
# FF_COMPILE_CACHE_GB, FF_SCCACHE. From the start step, for stop: FF_RUST_CACHE_ON.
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

if [ "$VERB" = stop ]; then
  if [ "${FF_RUST_CACHE_ON:-}" != 1 ] || [ -z "$scc" ]; then
    say "no compile cache was started; nothing to stop"; exit 0
  fi
  run_limited "$callsecs" "$scc" --show-stats 2>&1 | grep -iE 'hits|misses|errors'
  run_limited "$callsecs" "$scc" --stop-server >/dev/null 2>&1
  exit 0
fi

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

# Values that go into a curl config on stdin or into GITHUB_ENV are checked first: a line break or a
# quote would write a second setting.
safe() { case "$1" in ''|*[!A-Za-z0-9._~+/=-]*) return 1 ;; esac; }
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
remote=0 wtoken=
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

if [ "$remote" = 1 ] && [ "$write" = 1 ]; then
  if [ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || [ -z "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]; then
    say "the shared cache is read-only for this job: it has no OIDC token (grant 'permissions: id-token: write')"
  elif ! safe "$ACTIONS_ID_TOKEN_REQUEST_TOKEN"; then
    say "the shared cache is read-only for this job: the OIDC request token is not one this action can pass on"
  else
    # Both tokens go through curl's config on stdin, never its arguments, and are masked the moment
    # they are known.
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
    [ -n "$wtoken" ] || say "the shared cache is read-only for this job: the server did not grant a write token"
  fi
fi

# The local cache.
ldir=${LOCAL_DIR:-${FF_COMPILE_CACHE_DIR:-}}
if [ -n "$ldir" ] && ! mkdir -p "$ldir" 2>/dev/null; then
  warn "cannot create the local compile cache folder '$ldir'; not using it"; ldir=
fi

if [ -z "$ldir" ] && [ "$remote" = 0 ]; then
  say "no local cache folder and no reachable server; building without a compile cache"; exit 0
fi

gb=${LOCAL_GB:-${FF_COMPILE_CACHE_GB:-10}}
case "$gb" in ''|*[!0-9]*) warn "local-gb '$gb' is not a whole number; using 10"; gb=10 ;; esac

mode=READ_ONLY; [ "$write" = 1 ] && mode=READ_WRITE
if [ -n "$ldir" ]; then
  setenv SCCACHE_DIR "$ldir"
  setenv SCCACHE_CACHE_SIZE "${gb}G"
  setenv SCCACHE_LOCAL_RW_MODE "$mode"
fi
rmode=READ_ONLY
if [ "$remote" = 1 ]; then
  [ -n "$wtoken" ] && rmode=READ_WRITE
  setenv SCCACHE_WEBDAV_ENDPOINT "$server/cache"
  setenv SCCACHE_WEBDAV_KEY_PREFIX "$prefix"
  # Later steps see READ_ONLY and no token whatever this job may do; the server started below gets the
  # token from a config file, read at its start.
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

# One sccache server per runner on a machine that has several, on a port the runner's name picks.
rn=${RUNNER_NAME:-$(hostname 2>/dev/null)}
sum=$(printf '%s' "$rn" | cksum | cut -d' ' -f1)
setenv SCCACHE_SERVER_PORT $((4300 + sum % 500))
setenv SCCACHE_IDLE_TIMEOUT 0
setenv SCCACHE_ERROR_LOG "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/sccache-error.log"

wrapper=$scc
if [ "${RUNNER_OS:-}" = Windows ] && command -v cygpath >/dev/null 2>&1; then
  wrapper=$(cygpath -m "$scc")
fi
setenv RUSTC_WRAPPER "$wrapper"

# The write token's temporary config file (see the header). Anything in a TOML string that could end it
# early keeps the job read-only.
conf=
if [ -n "$wtoken" ]; then
  conf=${RUNNER_TEMP:-${TMPDIR:-/tmp}}/sccache-conf-$$.toml
  case "$server$prefix" in
    *\"*|*\\*|*\'*) conf= ;;
    *)
      if ! ( umask 077; set -C; printf '[cache.webdav]\nendpoint = "%s/cache"\nkey_prefix = "%s"\ntoken = "%s"\ndisable_create_dir = true\n' \
               "$server" "$prefix" "$wtoken" > "$conf" ) 2>/dev/null || ! chmod 600 "$conf" 2>/dev/null; then
        rm -f "$conf" 2>/dev/null; conf=
      fi ;;
  esac
  if [ -z "$conf" ]; then
    wtoken=; rmode=READ_ONLY
    say "the shared cache is read-only for this job: the token's config file could not be written"
  else
    trap 'rm -f "$conf"' EXIT
  fi
fi

# A server left by an earlier job on this machine would still hold that job's settings, a write token
# among them: replace it.
run_limited "$callsecs" "$scc" --stop-server >/dev/null 2>&1
# The exit status of --start-server is the check: a WebDAV server that is refused, answers 503 or stalls
# fails its startup check and the client exits non-zero (or is killed at its time limit), while --show-stats
# would exit 0 with zero counts either way. With a token the server's WebDAV settings come from the config
# file alone: sccache lets any SCCACHE_WEBDAV_* variable replace that section, so none may be set.
started=0
if (
  if [ -n "$conf" ]; then
    unset SCCACHE_WEBDAV_ENDPOINT SCCACHE_WEBDAV_KEY_PREFIX SCCACHE_WEBDAV_RW_MODE \
          SCCACHE_WEBDAV_DISABLE_CREATE_DIR SCCACHE_WEBDAV_TOKEN
    export SCCACHE_CONF=$conf
  fi
  run_limited "$startsecs" "$scc" --start-server >/dev/null 2>&1
); then
  started=1
fi
[ -n "$conf" ] && rm -f "$conf"
if [ "$started" = 1 ]; then
  printf 'FF_RUST_CACHE_ON=1\n' >> "$genv"
  lsum=none rsum=none
  [ -n "$ldir" ] && lsum="$ldir ($mode)"
  [ "$remote" = 1 ] && rsum="$server ($rmode)"
  say "sccache is on: local $lsum, shared $rsum"
else
  # Later steps get an empty wrapper: cargo runs rustc itself.
  printf 'RUSTC_WRAPPER=\n' >> "$genv"
  warn "the sccache server did not start (see ${SCCACHE_ERROR_LOG:-its error log}); building without a compile cache"
  run_limited "$callsecs" "$scc" --stop-server >/dev/null 2>&1
fi
exit 0
