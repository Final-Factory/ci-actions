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
# refs/heads/main, the one ref the server grants writes to) fills a local folder during the build and `stop`
# uploads it to the server, each PUT and the whole upload under a time limit.
#
# Nothing a pull request can write is ever uploaded. Pull request code runs as the same user on the same
# runner, so the machine's cache folder (FF_COMPILE_CACHE_DIR) is something a pull request can fill. A write
# job therefore does not read it: its disk level is a fresh folder of its own under RUNNER_TEMP, READ_WRITE,
# and `stop` uploads from that folder alone. Afterwards `stop` copies the folder's entries into the machine
# folder (a local copy, existing entries kept), so the next pull requests on a machine off the cache's network
# still get local hits. Every other job reads the machine folder READ_ONLY.
#
# start:
#   - local: an FFBox job. Its workspace entry from the host's folder cache already holds the warm target
#     directory, so this says so and does nothing more: no probe, no HTTP, no sccache.
#   - sccache is FF_SCCACHE (the installer's copy), else the one on PATH; none: nothing.
#   - lan: the server is probed with two short curls, each 1 s to connect and 2 s in all, no retry: its
#     /v1/health, then GET <prefix>/.sccache_check, the file sccache itself reads when it checks a WebDAV
#     level (2xx or 404 is a working store). An address that is not on this network costs a job at most two
#     seconds, then the job carries on with the local cache alone, or with none. none: the local cache alone,
#     or nothing. sccache's own check of the WebDAV level is switched off (SCCACHE_SKIP_CACHE_CHECK): in
#     0.20.1 it runs again after every miss, in READ_ONLY too, as a GET with no timeout, and a server that
#     stalls it would hang the build; the probe above stands in for it, once.
#   - Writing is a push to refs/heads/main, and only then, whatever a repository's default branch is. A write
#     job that can reach the server and has an OIDC token available (`permissions: id-token: write`) will
#     upload at stop. A write job that uploads, or that has a machine folder to copy into, uses the private
#     folder described above.
#   - Everything is exported to the job's later steps through GITHUB_ENV, and to the sccache server started
#     here. The server's start is checked by the exit status of `sccache --start-server` itself (not by
#     --show-stats, which exits 0 with zero counts when no server is running): a server that will not start
#     (its port held by something that does not answer, a broken sccache) clears RUSTC_WRAPPER for the later
#     steps, so cargo runs rustc itself instead of calling a wrapper that fails every compile. A start that
#     succeeds sets FF_RUST_CACHE_ON=1: this job started that server, and `stop` stops it only then.
#   - A server this job did not start is never touched. If anything accepts a connection on the port at
#     start (another runner's server, a server a killed job left behind), the cache is off for this job:
#     RUSTC_WRAPPER is cleared and nothing is stopped. SCCACHE_IDLE_TIMEOUT is 1800 s, so a server a killed job
#     left behind goes away by itself; a client that finds its server gone starts a new one with its own
#     environment, which holds every SCCACHE_* setting the job needs, so a long gap in a job is harmless.
#   - Every call of sccache has a time limit (run_limited below): 15 s for --start-server (sccache gives up
#     on a server that does not come up after 10 s), 5 s for the others. A start that times out is a failure.
#     SCCACHE_CACHE_READ_TIMEOUT_SECS=5 keeps a stalled cache read from holding a compile for a minute.
#   - SCCACHE_MULTILEVEL_* is set only when both the disk and the server are on: sccache 0.20.1 takes a
#     one-entry chain, but it behaves as the plain setting, which honours the read-only modes too.
#   - The WebDAV endpoint is $server/cache with no trailing slash: sccache joins it to the key prefix with
#     a slash of its own, and a trailing one makes every request path /cache//<prefix>/...
#   - Paths written to GITHUB_ENV are native on Windows (cygpath -m, when there is one): sccache is a
#     Windows program there.
# stop: print the hits, misses and errors and stop the server (only one this job started). Run it with
#   `if: always()`. On a write job that started with FF_RUST_CACHE_UPLOAD=1 it then uploads, with the job's
#   OIDC token (the ACTIONS_ID_TOKEN_REQUEST_* variables exist in every step of a job with `id-token: write`),
#   exchanged at $server/v1/token for a short-lived write token, masked and kept off every command line
#   (curl reads its config from stdin). It uploads each file of the private folder to the key sccache itself
#   would read it from. sccache's disk layout is <dir>/<k0>/<k1>/<key> and its WebDAV layout is
#   <prefix>/<k0>/<k1>/<k2>/<key>, k0 k1 k2 the first three characters of the 64-hex key (checked against
#   sccache 0.20.1: a file uploaded this way is a hit for a later read-only job). A file the server already
#   has (a HEAD answers 2xx: with both levels on, sccache copies what it reads from the server into the disk
#   level) is skipped, as is one over 256 MiB. Each PUT has 2 s to connect and 30 s in all; the upload stops
#   after 3 failures in a row, and the whole of it is bounded by UPLOAD_SECONDS (300). Then, on a write job
#   with a machine folder (FF_RUST_CACHE_COPY_TO), the private folder's entries are copied there, bounded by
#   RUST_CACHE_COPY_SECS (120). Neither step ever fails the job.
#
# Env (from action.yml): VERB (start|stop), SERVER (the cache address), LOCAL_DIR, LOCAL_GB, BASEDIRS (extra
# sccache base directories, one per line), UPLOAD_SECONDS. RUST_CACHE_START_SECS, RUST_CACHE_CALL_SECS,
# RUST_CACHE_COPY_SECS (15, 5 and 120) and RUST_CACHE_PROC (/proc) are for the tests. From the runner: GITHUB_EVENT_NAME, GITHUB_REF, GITHUB_REPOSITORY,
# GITHUB_WORKSPACE, GITHUB_ENV, CARGO_HOME, RUNNER_OS, RUNNER_NAME, RUNNER_TEMP, ACTIONS_ID_TOKEN_REQUEST_URL
# and ACTIONS_ID_TOKEN_REQUEST_TOKEN (present only when the job has `id-token: write`), FFGHR_GIT_MIRROR (an
# FFBox runner without an address is route local). From the machine: FF_COMPILE_CACHE_URL,
# FF_COMPILE_CACHE_DIR, FF_COMPILE_CACHE_GB, FF_SCCACHE, FF_SCCACHE_PORT (the installer's unique port for this
# runner's sccache server; else a hash of the runner's name). From the start step, for stop: FF_RUST_CACHE_ON,
# FF_RUST_CACHE_UPLOAD, FF_RUST_CACHE_SERVER, FF_RUST_CACHE_COPY_TO, and the SCCACHE_* it set.
#
# Never fails a job for a cache. Only a caller's mistake (an unknown verb) exits non-zero.
# Plain bash and POSIX tools, so it runs in Git Bash on Windows as well as on macOS and Linux.
set -uo pipefail
genv=${GITHUB_ENV:-/dev/null}

say() { echo "rust-cache: $*"; }
warn() { echo "::warning::rust-cache: $*"; }

# Under MSYS and Cygwin (Git Bash) a native Windows program can outlive the bash kill of its wrapper process.
winhost=0
case "$(uname -s 2>/dev/null)" in MINGW*|MSYS*|CYGWIN*) winhost=1 ;; esac

# run_limited SECONDS COMMAND [ARGS...]: run it, kill it if it is still going after SECONDS, and return its
# status (143 or 137 after a kill). Plain bash with a watchdog subshell: no `timeout`, which macOS lacks.
# The watchdog polls once a second so that it ends by itself once the command has. On a Windows host it also
# ends the native process and its children with taskkill, by the Windows pid MSYS keeps in /proc/PID/winpid
# (read while the process is still there); a failure of that is ignored. The bash kill follows.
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
    wp=
    [ "$winhost" = 1 ] && wp=$(cat "${RUST_CACHE_PROC:-/proc}/$pid/winpid" 2>/dev/null)
    # First: once the command is gone the caller stops this watchdog, which would cut the line short.
    if [ -n "$wp" ]; then taskkill //F //T //PID "$wp" || :; fi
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
startsecs=${RUST_CACHE_START_SECS:-15} callsecs=${RUST_CACHE_CALL_SECS:-5} copysecs=${RUST_CACHE_COPY_SECS:-120}

# Values that go into a curl config on stdin or into GITHUB_ENV are checked first: a line break or a
# quote would write a second setting.
safe() { case "$1" in ''|*[!A-Za-z0-9._~+/=-]*) return 1 ;; esac; }

tmpd=${RUNNER_TEMP:-${TMPDIR:-/tmp}}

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

# entry_key FILE DIR: succeeds, with the key in $ekey, when FILE is where sccache's disk level keeps an
# entry: DIR/<k0>/<k1>/<64-hex key>, and nothing else (CACHEDIR.TAG, a stray file, one in the wrong folder).
ekey=
# shellcheck disable=SC2329  # called from the functions run through run_limited
entry_key() {
  ekey=${1##*/}
  [ "${#ekey}" = 64 ] || return 1
  case "$ekey" in *[!0-9a-f]*) return 1 ;; esac
  [ "${1#"$2"/}" = "${ekey:0:1}/${ekey:1:1}/$ekey" ]
}

# shellcheck disable=SC2329  # run through run_limited
# upload_files ENDPOINT PREFIX DIR TOKEN COUNTFILE: PUT every cache entry under DIR. DIR is the job's own
# private folder: all of it is what this job's sccache wrote or read back from the server.
# Runs under run_limited, so it keeps its counts in COUNTFILE after each file: "uploaded present big failed
# state", state ok, or fails when it gave up after three failures in a row.
upload_files() {
  local ep=$1 prefix=$2 dir=$3 tok=$4 cf=$5
  local up=0 present=0 big=0 fail=0 consec=0 state=ok f url size
  printf '0 0 0 0 ok\n' > "$cf"
  while IFS= read -r f; do
    entry_key "$f" "$dir" || continue
    url=$ep/$prefix/${ekey:0:1}/${ekey:1:1}/${ekey:2:1}/$ekey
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
  done < <(find "$dir" -type f 2>/dev/null)
}

# The upload at the end of a write job.
upload_main() {
  local server=${FF_RUST_CACHE_SERVER:-} dir=${SCCACHE_DIR:-}
  local prefix=${SCCACHE_WEBDAV_KEY_PREFIX:-} cap=${UPLOAD_SECONDS:-300} cf up present big fail state rc
  if [ -z "$server" ] || [ -z "$prefix" ] || [ ! -d "$dir" ]; then
    say "nothing uploaded: the start step left no folder to upload from"; return 0
  fi
  case "$cap" in ''|*[!0-9]*|0) warn "upload-seconds '$cap' is not a positive whole number; using 300"; cap=300 ;; esac
  write_token "$server" || return 0
  cf=$tmpd/sccache-upload-$$.count
  SECONDS=0
  run_limited "$cap" upload_files "$server/cache" "$prefix" "$dir" "$wtoken" "$cf" 2>/dev/null
  rc=$?
  up=0 present=0 big=0 fail=0 state=ok
  read -r up present big fail state < "$cf" 2>/dev/null
  rm -f "$cf"
  say "upload to the shared cache: uploaded $up, skipped $((present + big)) ($present already there, $big over 256 MiB), failed $fail, $SECONDS s"
  [ "$state" = fails ] && say "the upload gave up after 3 failures in a row"
  [ "$rc" -ne 0 ] && warn "the upload was stopped at its time limit of $cap s"
  return 0
}

# shellcheck disable=SC2329  # run through run_limited
# copy_files SRC DST COUNTFILE: copy the cache entries of SRC (the job's private folder) into DST (the machine's
# folder) where DST has none yet. Each is copied to a temporary name and renamed, so a reader never sees half an
# entry; "copied existed failed" is kept in COUNTFILE after each file, as the run is under a time limit.
copy_files() {
  local src=$1 dst=$2 cf=$3 n=0 ex=0 fl=0 f d
  printf '0 0 0\n' > "$cf"
  while IFS= read -r f; do
    entry_key "$f" "$src" || continue
    d=$dst/${ekey:0:1}/${ekey:1:1}/$ekey
    if [ -e "$d" ]; then
      ex=$((ex + 1))
    elif mkdir -p "${d%/*}" 2>/dev/null && cp "$f" "$d.tmp$$" 2>/dev/null && mv "$d.tmp$$" "$d" 2>/dev/null; then
      n=$((n + 1))
    else
      rm -f "$d.tmp$$" 2>/dev/null; fl=$((fl + 1))
    fi
    printf '%s %s %s\n' "$n" "$ex" "$fl" > "$cf"
  done < <(find "$src" -type f 2>/dev/null)
}

# After the upload: the private folder's entries go into the machine's folder.
copy_main() {
  local src=${SCCACHE_DIR:-} dst=${FF_RUST_CACHE_COPY_TO:-} cf n ex fl rc
  [ -d "$src" ] && [ -d "$dst" ] || { say "nothing copied to the machine's cache folder: it or the job's own folder is gone"; return 0; }
  cf=$tmpd/sccache-copy-$$.count
  SECONDS=0
  run_limited "$copysecs" copy_files "$src" "$dst" "$cf" 2>/dev/null
  rc=$?
  n=0 ex=0 fl=0
  read -r n ex fl < "$cf" 2>/dev/null
  rm -f "$cf"
  say "copy to the machine's cache folder $dst: copied $n, already there $ex, failed $fl, $SECONDS s"
  [ "$rc" -ne 0 ] && warn "the copy was stopped at its time limit of $copysecs s"
  return 0
}

if [ "$VERB" = stop ]; then
  # FF_RUST_CACHE_ON is the start step's record that it started this job's server; without it there is
  # nothing of ours to stop, and a server on the port belongs to someone else.
  if [ "${FF_RUST_CACHE_ON:-}" != 1 ] || [ -z "$scc" ]; then
    say "no compile cache was started; nothing to stop"; exit 0
  fi
  # Into a file, not a pipe: a hung sccache could keep a pipe open past its kill.
  statf=$tmpd/sccache-stats-$$.txt
  run_limited "$callsecs" "$scc" --show-stats > "$statf" 2>&1
  grep -iE 'hits|misses|errors' "$statf"
  rm -f "$statf"
  # Stopped before the upload, so nothing is still writing the local cache.
  run_limited "$callsecs" "$scc" --stop-server >/dev/null 2>&1
  [ "${FF_RUST_CACHE_UPLOAD:-}" = 1 ] && upload_main
  [ -n "${FF_RUST_CACHE_COPY_TO:-}" ] && copy_main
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

# The remote cache: two short probes, no retry.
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
  elif ! curl -fs --connect-timeout 1 --max-time 2 "$server/v1/health" >/dev/null 2>&1; then
    say "the compile cache server ($server) is not reachable from here; carrying on without it"
  else
    # What sccache's own startup check of a WebDAV level reads: a GET of <prefix>/.sccache_check, where a 404
    # is as good as a 200. Anything else, or no answer, and the store is not usable.
    code=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 1 --max-time 2 "$server/cache/$prefix/.sccache_check" 2>/dev/null) || code=000
    case "$code" in
      2??|404) remote=1 ;;
      *) say "the compile cache's storage ($server/cache) does not answer a read (HTTP $code); carrying on without it" ;;
    esac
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

# The local cache. `mach` is the machine's folder. Every job but a write job reads it, read-only. A write job
# that uploads, or that has a machine folder to fill, reads a fresh folder of its own instead (see the header):
# nothing a pull request wrote there can reach the shared cache.
mach=${LOCAL_DIR:-${FF_COMPILE_CACHE_DIR:-}}
if [ -n "$mach" ] && ! mkdir -p "$mach" 2>/dev/null; then
  warn "cannot create the local compile cache folder '$mach'; not using it"; mach=
fi
ldir=$mach
copyto=
if [ "$write" = 1 ] && { [ "$upload" = 1 ] || [ -n "$mach" ]; }; then
  ldir=$tmpd/sccache-job-cache
  rm -rf "$ldir" 2>/dev/null
  if mkdir -p "$ldir" 2>/dev/null; then
    copyto=$mach
  else
    warn "cannot create the job's own cache folder '$ldir'; this job uses no local cache and uploads nothing"
    ldir=; upload=0
  fi
fi
if [ -z "$ldir" ] && [ "$remote" = 0 ]; then
  say "no local cache folder and no reachable server; building without a compile cache"; exit 0
fi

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

# A server this job did not start is not this job's to use or stop: another runner's, or one a killed job left
# behind. Anything that accepts a connection on the port is such a server.
# shellcheck disable=SC2329  # run through run_limited
port_held() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
if run_limited 2 port_held "$port" 2>/dev/null; then
  printf 'RUSTC_WRAPPER=\n' >> "$genv"
  say "port $port is already in use by a server this job did not start; leaving it alone and building without a compile cache"
  exit 0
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
  # sccache runs its check of the WebDAV level again after every miss, with no timeout; the probe at start
  # replaces it (see the header).
  setenv SCCACHE_SKIP_CACHE_CHECK true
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

setenv SCCACHE_SERVER_PORT "$port"
setenv SCCACHE_IDLE_TIMEOUT 1800
setenv SCCACHE_ERROR_LOG "$(nativepath "$tmpd/sccache-error.log")"

wrapper=$(nativepath "$scc")
setenv RUSTC_WRAPPER "$wrapper"

# The exit status of --start-server is the check: a client that cannot start its server exits non-zero (or
# is killed at its time limit), while --show-stats would exit 0 with zero counts either way.
if run_limited "$startsecs" "$scc" --start-server >/dev/null 2>&1; then
  printf 'FF_RUST_CACHE_ON=1\n' >> "$genv"
  if [ "$upload" = 1 ]; then
    printf 'FF_RUST_CACHE_UPLOAD=1\nFF_RUST_CACHE_SERVER=%s\n' "$server" >> "$genv"
  fi
  if [ -n "$copyto" ]; then
    printf 'FF_RUST_CACHE_COPY_TO=%s\n' "$(nativepath "$copyto")" >> "$genv"
  fi
  lsum=none rsum=none
  if [ -n "$ldir" ]; then
    lsum="$ldir ($mode)"
    [ "$ldir" != "$mach" ] && lsum="$lsum, the job's own"
  fi
  if [ "$remote" = 1 ]; then
    rsum="$server (READ_ONLY)"
    [ "$upload" = 1 ] && rsum="$rsum; this job uploads its entries at stop"
  fi
  say "sccache is on: local $lsum, shared $rsum"
else
  # Later steps get an empty wrapper: cargo runs rustc itself. The port was free a moment ago, so a server
  # there now is this start's own, half up.
  printf 'RUSTC_WRAPPER=\n' >> "$genv"
  warn "the sccache server did not start (see ${SCCACHE_ERROR_LOG:-its error log}); building without a compile cache"
  run_limited "$callsecs" "$scc" --stop-server >/dev/null 2>&1
fi
exit 0
