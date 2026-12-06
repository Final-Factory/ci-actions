#!/usr/bin/env bash
# rust-cache.sh -- the rust-cache action's one step: put sccache in front of rustc with a local disk
# cache and, when the machine can reach one, the shared compile cache server (ffbox ffcompilecache).
#
# w7864, w8290. The decisions (lothsahn): every build writes the machine's local cache folder ("Accept the risk,
# let every build write to it", w8290); only CI builds of merged main write the shared cache server;
# a worker that cannot reach the server "should just fall back to doing a build as they would when the
# cache is not available"; the server's address is a parameter, "passed in via a config in the worker",
# so nothing here names one: the `server` input, else the machine's FF_COMPILE_CACHE_URL (FF Factory's daemon
# writes it, with the machine's other cache settings, to `<runner work folder>/.ff-compile-cache.env`, which
# machine-config.sh reads; an environment variable of the same name wins, empty too). A second cache on another network
# is a change to that config.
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
# uploads its entries to the server, each PUT and the whole upload under a time limit.
#
# Every job writes the machine's cache folder (FF_COMPILE_CACHE_DIR) directly, READ_WRITE, held to the machine's
# cap (local-gb) by the stop step, which refuses links (trim_files). Pull request code runs as the same user on the
# same runner. The accepted risk (lothsahn, w8290): a tampered build can plant an entry that later builds on the
# machine reuse.
#
# A push to main reads and writes that folder like every other job (w8507). lothsahn, 2026-12-06, about the cache on
# pushes to main: "Stop worrying about whether workers poison the cache. Make it work so that we get the maximum speed
# up. Workers generally do trustworthy things, but we want to block most mistakes". (Until then a main push built in
# a fresh folder of its own, so that nothing a pull request left in the machine folder could reach the shared server,
# and it compiled cold: minutes on Windows.) What the push uploads is held to the entries it wrote or used: `start`
# makes a marker file before the server starts, and `stop` uploads only the entries of the machine folder that are
# newer than it (find -newer; sccache 0.20.1's disk level sets an entry's mtime to now when it reads it as a hit).
# An entry another job left there before the start, which this job did not use, is not uploaded: that blocks most
# mistakes. The accepted risk, plainly: an entry another job planted in the machine folder that the main push then
# reuses, or one a concurrent job on the same machine writes during the main push, can be uploaded to the shared
# server. A machine with no usable folder, whose push to main can upload, builds in a fresh folder of its own under
# RUNNER_TEMP, READ_WRITE, and `stop` uploads all of it.
#
# start:
#   - local: an FFBox job. Its workspace entry from the host's folder cache already holds the warm target
#     directory, so this says so and does nothing more: no probe, no HTTP, no sccache.
#   - sccache is FF_SCCACHE (the installer's copy), else the one on PATH; none: nothing.
#   - lan: the server is probed with two short curls, no retry, that share one deadline of 3 s: its
#     /v1/health (1 s to connect, 2 s in all), then GET <prefix>/.sccache_check, the file sccache itself reads
#     when it checks a WebDAV level (2xx or 404 is a working store), with what is left of the 3 s. An address
#     that is not on this network costs a job about 3 s at most, then the job carries on with the local cache
#     alone, or with none. none: the local cache alone, or nothing. sccache's own check of the WebDAV level is
#     switched off (SCCACHE_SKIP_CACHE_CHECK): in 0.20.1 it runs again after every miss, in READ_ONLY too, as a
#     GET with no timeout, and a server that stalls it would hang the build; the probe above stands in for it, once.
#   - A server that passes the probes and then stalls costs every cache miss SCCACHE_CACHE_READ_TIMEOUT_SECS
#     (3 s) of the build's critical path. Hence the breaker: start launches a background loop (a subshell,
#     its pid in RUNNER_TEMP, killed by stop) that probes /v1/health every 5 s, 1 s to connect and 2 s in all;
#     after 2 failures in a row it writes a marker and restarts this job's sccache server, on the same port with
#     the same disk level, without the WebDAV settings. Clients in flight fall back to compiling locally (an
#     sccache server that goes away mid-build does not fail the build). stop reports it and uploads nothing.
#   - Writing the shared server is a push to refs/heads/main, and only then, whatever a repository's default
#     branch is. Such a job that can reach the server and has an OIDC token available (`permissions: id-token:
#     write`) will upload at stop what it wrote or used in the machine's folder (above), or all of its own folder
#     when it has no machine folder. Every job reads and writes the machine's folder directly.
#   - Everything is exported to the job's later steps through GITHUB_ENV, and to the sccache server started
#     here. The server's start is checked by the exit status of `sccache --start-server` itself (not by
#     --show-stats, which exits 0 with zero counts when no server is running): a server that will not start
#     (a broken sccache, a hang) clears RUSTC_WRAPPER for the later steps, so cargo runs rustc itself instead
#     of calling a wrapper that fails every compile; the server is stopped then only if its own report
#     (--show-stats --stats-format=json: its base directories, or its disk folder) says it is this job's.
#     A start that succeeds sets FF_RUST_CACHE_ON=1: this job started that server, and `stop` stops it only then.
#   - A server this job did not start is never touched. If anything accepts a connection on the port at
#     start (another runner's server, a server a killed job left behind), the cache is off for this job:
#     RUSTC_WRAPPER is cleared and nothing is stopped. SCCACHE_IDLE_TIMEOUT is 1800 s, so a server a killed job
#     left behind goes away by itself; a client that finds its server gone starts a new one with its own
#     environment, which holds every SCCACHE_* setting the job needs, so a long gap in a job is harmless.
#   - Every call of sccache has a time limit (run_limited below): 15 s for --start-server (sccache gives up
#     on a server that does not come up after 10 s), 5 s for the others. A start that times out is a failure.
#     SCCACHE_CACHE_READ_TIMEOUT_SECS=3 keeps a stalled cache read from holding a compile for a minute.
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
#   (curl reads its config from stdin). It uploads each entry of the folder to the key sccache itself would
#   read it from: with a machine folder (FF_RUST_CACHE_UPLOAD_DIR) only those newer than the start step's marker
#   (FF_RUST_CACHE_UPLOAD_SINCE), which stop reads along the folder's physical path (real_dir), through no link;
#   with a folder of the job's own, all of them. sccache's disk layout is <dir>/<k0>/<k1>/<key> and its WebDAV layout is
#   <prefix>/<k0>/<k1>/<k2>/<key>, k0 k1 k2 the first three characters of the 64-hex key (checked against
#   sccache 0.20.1: a file uploaded this way is a hit for a later read-only job). A file the server already
#   has (a HEAD answers 2xx: with both levels on, sccache copies what it reads from the server into the disk
#   level) is skipped, as is one over 256 MiB; those HEADs are one curl process (its config on stdin), not one
#   per entry. First /v1/health is probed (1 s to connect, 2 s in all): a server that does not answer means no
#   upload. Each PUT has 2 s to connect and 30 s in all; the upload ends at the first curl exit 7 (cannot
#   connect) or 28 (timed out), after 3 failures in a row, and at the latest at UPLOAD_SECONDS (120). If the
#   breaker tripped, nothing is uploaded. Then, on a job with a machine folder (FF_RUST_CACHE_TRIM), the machine
#   folder is trimmed to local-gb (FF_RUST_CACHE_GB): the oldest files by mtime go first, and stray temp files
#   over an hour old. The trim is bounded by RUST_CACHE_COPY_SECS (120). Neither step ever fails the job.
#
# Env (from action.yml): VERB (start|stop), SERVER (the cache address), LOCAL_DIR, LOCAL_GB, BASEDIRS (extra
# sccache base directories, one per line), UPLOAD_SECONDS. RUST_CACHE_START_SECS, RUST_CACHE_CALL_SECS,
# RUST_CACHE_COPY_SECS (15, 5 and 120), RUST_CACHE_BREAKER_SECS (5), RUST_CACHE_PROC (/proc) and RUST_CACHE_CYGPATH (cygpath) are for the tests. From the runner: GITHUB_EVENT_NAME, GITHUB_REF, GITHUB_REPOSITORY,
# GITHUB_WORKSPACE, GITHUB_ENV, CARGO_HOME, RUNNER_OS, RUNNER_NAME, RUNNER_TEMP, ACTIONS_ID_TOKEN_REQUEST_URL
# and ACTIONS_ID_TOKEN_REQUEST_TOKEN (present only when the job has `id-token: write`), FFGHR_GIT_MIRROR (an
# FFBox runner without an address is route local). From the machine: FF_COMPILE_CACHE_URL,
# FF_COMPILE_CACHE_DIR, FF_COMPILE_CACHE_GB, FF_COMPILE_CACHE_FENCE (Linux: FF Factory's ff-landlock.py), FF_SCCACHE, FF_SCCACHE_PORT (the daemon's unique port for this
# runner's sccache server; else a hash of the runner's name), from the environment or, for those it does not
# have, from `<dirname RUNNER_TEMP>/.ff-compile-cache.env` (machine-config.sh). From the start step, for stop: FF_RUST_CACHE_ON,
# FF_RUST_CACHE_UPLOAD, FF_RUST_CACHE_SERVER, FF_RUST_CACHE_UPLOAD_DIR, FF_RUST_CACHE_UPLOAD_SINCE, FF_RUST_CACHE_TRIM,
# FF_RUST_CACHE_GB, FF_RUST_CACHE_SCC (the sccache it started, which stop runs first), and the SCCACHE_* it set.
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

# The machine's compile-cache config (machine-config.sh: `<dirname RUNNER_TEMP>/.ff-compile-cache.env`, FF Factory's daemon's),
# read here, at the start of every step, before anything below reads the FF_* names. ffbox-workspace.sh reads it the same way.
d=${BASH_SOURCE[0]}; case "$d" in */*) d=${d%/*} ;; *) d=. ;; esac
# shellcheck source=/dev/null
. "$d/machine-config.sh"
ff_machine_config

tmpd=${RUNNER_TEMP:-${TMPDIR:-/tmp}}

case "${VERB:-}" in
  start|stop|_trim|_sweep|_mkdir) ;;
  *) echo "::error::rust-cache: verb must be start or stop, not '${VERB:-}'"; exit 2 ;;
esac

# The sccache to run: the installer's, else the one on PATH.
scc=
if [ -n "${FF_SCCACHE:-}" ]; then
  if [ -x "$FF_SCCACHE" ]; then scc=$FF_SCCACHE; else warn "FF_SCCACHE ($FF_SCCACHE) is not executable"; fi
fi
[ -n "$scc" ] || scc=$(command -v sccache 2>/dev/null) || scc=
# stop: the sccache the start step ran (FF_RUST_CACHE_SCC, which it put in GITHUB_ENV) comes first, so stop never
# depends on reading the machine config a second time. w7864: on LothDesktop a stop step found no sccache though
# its start had one (run 47312614026), and the job's entries never reached the machine's folder.
if [ "$VERB" = stop ] && [ -n "${FF_RUST_CACHE_SCC:-}" ]; then
  if [ -x "$FF_RUST_CACHE_SCC" ]; then scc=$FF_RUST_CACHE_SCC; else warn "FF_RUST_CACHE_SCC ($FF_RUST_CACHE_SCC) is not executable"; fi
fi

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
# upload_files ENDPOINT PREFIX DIR TOKEN COUNTFILE [SINCE]: PUT every cache entry under DIR. With SINCE (a file), only
# entries newer than it: DIR is then the machine's folder, and what this job wrote or used (a disk hit sets the entry's mtime
# to now) is newer than the marker the start step made; what other jobs left before it is not. Without SINCE, DIR is the
# job's own folder: all of it is what this job's sccache wrote or read back from the server. find follows no link.
# Runs under run_limited, so it keeps its counts in COUNTFILE as it goes: "uploaded present big failed
# state", state ok; fails when it gave up after three failures in a row; dead when the server did not
# answer (curl exit 7, cannot connect, or 28, timed out) and the rest was not tried.
upload_files() {
  local ep=$1 prefix=$2 dir=$3 tok=$4 cf=$5 since=${6:-} newer=()
  [ -z "$since" ] || newer=(-newer "$since")
  local up=0 present=0 big=0 fail=0 consec=0 state=ok f url size rc ncand nres
  local cand=$cf.cands heads=$cf.heads have=$cf.have todo=$cf.todo
  printf '0 0 0 0 ok\n' > "$cf"
  : > "$cand"
  while IFS= read -r f; do
    entry_key "$f" "$dir" || continue
    size=$(wc -c < "$f" 2>/dev/null) || continue
    size=${size// /}
    if [ "${size:-0}" -gt 268435456 ]; then
      big=$((big + 1))
    else
      printf '%s\t%s/%s/%s/%s/%s/%s\n' "$f" "$ep" "$prefix" "${ekey:0:1}" "${ekey:1:1}" "${ekey:2:1}" "$ekey" >> "$cand"
    fi
  done < <(find "$dir" -type f ${newer[@]+"${newer[@]}"} 2>/dev/null)
  printf '%s %s %s %s %s\n' "$up" "$present" "$big" "$fail" "$state" > "$cf"
  [ -s "$cand" ] || return 0
  # What the server has already: one curl process, its URLs in a config on stdin, a line "status url" each.
  # --fail-early ends it at the first transfer error (no connection, a timeout), not after one timeout per entry.
  while IFS=$'\t' read -r f url; do
    printf 'url = "%s"\noutput = "/dev/null"\n' "$url"
  done < "$cand" | curl -s -I --fail-early --connect-timeout 2 --max-time 10 -w '%{http_code} %{url_effective}\n' -K - > "$heads" 2>/dev/null
  rc=${PIPESTATUS[1]}
  ncand=$(wc -l < "$cand" | tr -d ' '); nres=$(wc -l < "$heads" | tr -d ' ')
  if [ "$rc" -ne 0 ] || [ "$nres" -lt "$ncand" ]; then
    printf '%s %s %s %s dead\n' "$up" "$present" "$big" "$fail" > "$cf"; return 0
  fi
  awk '$1 ~ /^2[0-9][0-9]$/ { print $2 }' "$heads" > "$have"
  present=$(wc -l < "$have" | tr -d ' ')
  if [ -s "$have" ]; then awk -F'\t' 'NR == FNR { h[tolower($0)] = 1; next } !(tolower($2) in h)' "$have" "$cand" > "$todo"; else cp "$cand" "$todo"; fi
  printf '%s %s %s %s %s\n' "$up" "$present" "$big" "$fail" "$state" > "$cf"
  while IFS=$'\t' read -r f url; do
    printf 'header = "Authorization: Bearer %s"\n' "$tok" \
      | curl -fs --connect-timeout 2 --max-time 30 -K - -T "$f" "$url" >/dev/null 2>&1
    rc=$?
    if [ "$rc" -eq 0 ]; then
      up=$((up + 1)); consec=0
    else
      fail=$((fail + 1)); consec=$((consec + 1))
      case "$rc" in 7|28) state=dead ;; esac
      [ "$consec" -ge 3 ] && [ "$state" = ok ] && state=fails
    fi
    printf '%s %s %s %s %s\n' "$up" "$present" "$big" "$fail" "$state" > "$cf"
    [ "$state" = ok ] || return 0
  done < "$todo"
}

# The upload at the end of a write job.
upload_main() {
  local server=${FF_RUST_CACHE_SERVER:-} dir=${SCCACHE_DIR:-} since=
  local prefix=${SCCACHE_WEBDAV_KEY_PREFIX:-} cap=${UPLOAD_SECONDS:-120} cf up present big fail state rc
  # The machine's folder (w8507): only what is newer than the start step's marker, read along its physical path (real_dir),
  # never through a link. A marker that is gone uploads nothing, never the whole folder.
  # A job that used the machine's folder (stop trims it) without the folder setting would take SCCACHE_DIR, on a host with no
  # fence the whole machine folder: refused here as well, not only by start's order of settings (review w8507).
  if [ -z "${FF_RUST_CACHE_UPLOAD_DIR:-}" ] && [ -n "${FF_RUST_CACHE_TRIM:-}" ]; then
    say "nothing uploaded: this job used the machine's cache folder, and the start step left no marker to upload by"; return 0
  fi
  if [ -n "${FF_RUST_CACHE_UPLOAD_DIR:-}" ]; then
    since=${FF_RUST_CACHE_UPLOAD_SINCE:-}
    if [ -z "$since" ] || [ ! -f "$since" ] || [ -L "$since" ] || ! real_dir "$FF_RUST_CACHE_UPLOAD_DIR"; then
      say "nothing uploaded: the machine's cache folder or the start step's marker is gone, or the folder is a link"; return 0
    fi
    dir=$rdir
  fi
  if [ -z "$server" ] || [ -z "$prefix" ] || [ ! -d "$dir" ]; then
    say "nothing uploaded: the start step left no folder to upload from"; return 0
  fi
  case "$cap" in ''|*[!0-9]*|0) warn "upload-seconds '$cap' is not a positive whole number; using 120"; cap=120 ;; esac
  if ! curl -fs --connect-timeout 1 --max-time 2 "$server/v1/health" >/dev/null 2>&1; then
    say "nothing uploaded: the shared cache server ($server) does not answer"; return 0
  fi
  write_token "$server" || return 0
  cf=$tmpd/sccache-upload-$$.count
  SECONDS=0
  run_limited "$cap" upload_files "$server/cache" "$prefix" "$dir" "$wtoken" "$cf" "$since" 2>/dev/null
  rc=$?
  up=0 present=0 big=0 fail=0 state=ok
  read -r up present big fail state < "$cf" 2>/dev/null
  rm -f "$cf" "$cf.cands" "$cf.heads" "$cf.have" "$cf.todo"
  say "upload to the shared cache: uploaded $up, skipped $((present + big)) ($present already there, $big over 256 MiB), failed $fail, $SECONDS s"
  [ "$state" = fails ] && say "the upload gave up after 3 failures in a row"
  [ "$state" = dead ] && say "the shared cache server stopped answering; the rest of the upload was not tried"
  [ "$rc" -ne 0 ] && warn "the upload was stopped at its time limit of $cap s"
  return 0
}

# real_dir DIR: the folder's own path, with no link in it, in $rdir; fails when DIR is a link itself (trailing slashes
# do not hide one: review w8290 D4) or is not a folder. Workers may write the machine's folder under shared_lock
# off or warn, so what is done in it is done from inside it, never along a path a link swapped in can redirect.
rdir=
# shellcheck disable=SC2329  # called from the functions run through run_limited
real_dir() {
  local p=$1
  while [ "${#p}" -gt 1 ] && { [ "${p%/}" != "$p" ] || [ "${p%\\}" != "$p" ]; }; do p=${p%/}; p=${p%\\}; done
  [ -d "$p" ] && [ ! -L "$p" ] || return 1
  rdir=$(cd -P -- "$p" 2>/dev/null && pwd -P) && [ -n "$rdir" ]
}

# abspath P: P as an absolute path in $apath (a Windows one, V:/... or V:\..., as Git Bash gives RUNNER_TEMP and
# SCCACHE_DIR, is absolute already: review w8290), so it still names the same file after a cd.
apath=
# shellcheck disable=SC2329  # called from the functions run through run_limited
abspath() {
  case "$1" in /*|[A-Za-z]:[/\\]*) apath=$1 ;; *) apath=$PWD/$1 ;; esac
}

# shellcheck disable=SC2329  # called from trim_files
# into_sub REAL SUB [make]: cd into REAL/SUB (SUB is "<k0>/<k1>" or "preprocessor/<k0>/<k1>"), making each missing
# folder with `make`, and only when every step is a real folder of REAL: a link there fails. A check, not a lock:
# a worker that can write the folder (shared_lock off or warn) and swaps a link in and out while it runs can still redirect one (review w8290, measured: 10 in 16,595 with a k0 swapped
# by renamex_np), as it can sccache's own writes and evictions; that is the shared_lock follow-up's, not this script's.
into_sub() {
  local real=$1 sub=$2 make=${3:-} part rest=$2/ at=$1
  cd -P -- "$real" 2>/dev/null || return 1
  while [ -n "$rest" ]; do
    part=${rest%%/*}; rest=${rest#*/}
    if [ -n "$make" ] && [ ! -e "$part" ] && [ ! -L "$part" ]; then mkdir -- "$part" 2>/dev/null; fi
    [ -d "$part" ] && [ ! -L "$part" ] && cd -P -- "$part" 2>/dev/null || return 1
    at=$at/$part
  done
  # after cd -P, PWD is the physical path (no fork for pwd -P per entry)
  [ "$PWD" = "$real/$sub" ] && [ "$at" = "$real/$sub" ]
}

# shellcheck disable=SC2329  # run through run_limited
# trim_files DST COUNTFILE GB: hold DST to GB gigabytes, counting into the fourth number of COUNTFILE: stray temp files
# over an hour old go, then the oldest entries by mtime until it is under. Only files where sccache keeps an entry are
# listed (<k0>/<k1>/<64-hex key>, and preprocessor/<k0>/<k1>/<key>), by a find that follows no link, run from inside
# DST; each is deleted from inside its own folder (into_sub), so a link that is in the folder never takes a delete out
# of it (w8290: workers may write it under shared_lock off or warn; review w8290 D1/D2; into_sub says what a racing
# swap still can). A
# listed path holds no newline: no name of the layout can, and a line a newline split off holds no '/', so it is dropped.
trim_files() {
  local dst=$1 cf=$2 gbcap=$3 n=0 ex=0 fl=0 ev=0 p lst capb total real
  abspath "$cf"; cf=$apath
  read -r n ex fl ev < "$cf" 2>/dev/null
  real_dir "$dst" || return 0
  real=$rdir
  cd -P -- "$real" 2>/dev/null || return 0
  find . -mindepth 3 -maxdepth 4 -type f -name '.sccachetmp-*' -mmin +60 \
    \( -path './[0-9a-f]/[0-9a-f]/*' -o -path './preprocessor/[0-9a-f]/[0-9a-f]/*' \) -delete 2>/dev/null
  case "$gbcap" in ''|*[!0-9]*|0) return 0 ;; esac
  lst=$cf.lst
  # "mtime size path" for each file: GNU stat, else BSD stat.
  if stat -c %Y . >/dev/null 2>&1; then
    find . -mindepth 3 -maxdepth 4 -type f \( -path './[0-9a-f]/[0-9a-f]/*' -o -path './preprocessor/[0-9a-f]/[0-9a-f]/*' \) \
      -exec stat -c '%Y %s %n' {} + > "$lst" 2>/dev/null
  else
    find . -mindepth 3 -maxdepth 4 -type f \( -path './[0-9a-f]/[0-9a-f]/*' -o -path './preprocessor/[0-9a-f]/[0-9a-f]/*' \) \
      -exec stat -f '%m %z %N' {} + > "$lst" 2>/dev/null
  fi
  grep -E '^[0-9]+ [0-9]+ \./(preprocessor/)?[0-9a-f]/[0-9a-f]/[0-9a-f]{64}$' "$lst" | sort -n > "$lst.e"
  capb=$((gbcap * 1073741824))
  total=$(awk '{ t += $2 } END { printf "%.0f", t }' "$lst.e")
  if [ "${total:-0}" -gt "$capb" ]; then
    awk -v cap="$capb" -v tot="$total" '{ if (tot > cap) { print $3; tot -= $2 } }' "$lst.e" > "$lst.d"
    while IFS= read -r p; do
      p=${p#./}
      if into_sub "$real" "${p%/*}" && [ -f "${p##*/}" ] && [ ! -L "${p##*/}" ] && rm -f -- "${p##*/}" 2>/dev/null; then
        ev=$((ev + 1))
        printf '%s %s %s %s\n' "$n" "$ex" "$fl" "$ev" > "$cf"
      fi
    done < "$lst.d"
  fi
  cd / || return 0
}

# sweep_files DIR CF: run inside the narrow fence (the folder and a fresh folder of the fence's own, fence_dir) before
# each start of the server:
# removes every file in the folder with a second name (a hard link: one to a file outside, made before the workers'
# fences refused them, w8297, would have the server write that file; sccache makes none (and the copy that once ran here made none since
# review w8297 round 5 S1), and everything that is neither a file nor a folder
# (a symbolic link, which then leads nowhere; a FIFO at CACHEDIR.TAG, which would hang the server's first read). find
# -delete removes each by its name in the folder find holds open (review w8297 N1: `-exec rm {} +` resolved the path
# again, so a folder swapped for a link meanwhile led the rm to files the fence granted). Then it
# writes CACHEDIR.TAG as sccache 0.20.1 would, so the server, which rewrites it lazily (File::create, at its first
# lookup) only when its bytes differ, finds it as it wants it and does not write it. The count in CF.
# shellcheck disable=SC2329  # called through in_fence
sweep_files() {
  local n m
  # It fails (and the folder is not used) unless it swept the folder it was given, by that physical path, and left no
  # such entry behind (review w8297 round 4 S3: a folder swapped meanwhile was "swept" with nothing removed).
  real_dir "$1" && [ "$rdir" = "$1" ] || return 1
  cd -P -- "$rdir" 2>/dev/null && [ "$(pwd -P)" = "$1" ] || return 1
  n=$(find . -xdev -type f -links +1 -print -delete 2>/dev/null | wc -l | tr -d ' ')
  m=$(find . -xdev ! -type f ! -type d -print -delete 2>/dev/null | wc -l | tr -d ' ')
  put_tag .
  [ ! -d preprocessor ] || [ -L preprocessor ] || put_tag preprocessor
  printf '%s\n' "$(( ${n:-0} + ${m:-0} ))" > "$2"
  [ "$(pwd -P)" = "$1" ] && [ -z "$(find . -xdev \( -type f -links +1 -o ! -type f ! -type d \) -print 2>/dev/null | head -n 1)" ]
}
# put_tag DIR: DIR/CACHEDIR.TAG as sccache writes it (its disk cache's and its preprocessor cache's), unless it is so
# already: written to a new temp file beside it (mktemp: O_EXCL, never through a link), then renamed over the old name,
# which replaces a link there instead of following it (mv -T, GNU; -h, BSD: never into a folder a link leads to). Review
# w8297 N2: a link planted between a remove and a write would have taken the write.
put_tag() {
  local t
  if [ -f "$1/CACHEDIR.TAG" ] && [ ! -L "$1/CACHEDIR.TAG" ] && printf '%s\n' "$sctag" | cmp -s - "$1/CACHEDIR.TAG"; then return 0; fi
  t=$(mktemp "$1/.ff-tag.XXXXXX" 2>/dev/null) || return 0
  if printf '%s\n' "$sctag" > "$t" && { mv -fT -- "$t" "$1/CACHEDIR.TAG" 2>/dev/null || mv -fh -- "$t" "$1/CACHEDIR.TAG" 2>/dev/null; } && [ ! -e "$t" ]; then return 0; fi
  rm -f -- "$t"
}
# CACHEDIR_TAG_CONTENTS of sccache 0.20.1 (src/lru_disk_cache/mod.rs), less its last newline.
sctag=$(printf 'Signature: 8a477f597d28d172789f06886806bc55\n#\n# This file is a cache directory tag created by sccache.\n# For information about cache directory tags, see:\n#\thttps://bford.info/cachedir/')

# The stop step's trim of the machine's folder runs as this script again, inside the fence (fence_build): VERB _trim
# (and the start's _sweep), the function's arguments after it.
case "$VERB" in
  _trim) trim_files "$@"; exit 0 ;;
  _sweep) sweep_files "$@"; exit ;;
  _mkdir) mkdir -- "$1" 2>/dev/null; exit 0 ;;
esac

# ---- the fence (w8297) ---------------------------------------------------------------------------
# Workers may write the machine's folder under shared_lock off or warn, and plant links in it: at CACHEDIR.TAG, which
# sccache 0.20.1 rewrites with File::create (following a link) at a server's first lookup when its bytes differ, even
# READ_ONLY; at a <k0> or <k1> folder, which its writes and evictions follow; or swapped in while the trim above runs.
# Outside a fence, the server and the trim would write or delete wherever such a link leads, with the machine user's
# rights. So on Linux and macOS every process that writes the machine's folder runs inside a write fence: the sccache
# server (and the compilers it runs) may write only that folder and this job's own folders (its temp folders, its
# workspace, an absolute CARGO_TARGET_DIR), the sweep and the trim only that folder and the job's temp folder. A link
# there then leads nowhere else. The machine's folder is given to the fence by the physical path phys_dir checked, never
# resolved again (fence_build's exact folder): a worker that swaps the folder itself for a link gets no fence around
# where it leads (Linux: ff-landlock.py --rw-nofollow grants nothing for a link; macOS: Seatbelt checks the path a write
# resolves to, which is then outside the profile's). Linux: FF Factory's ff-landlock.py (FF_COMPILE_CACHE_FENCE, from
# the machine config: the daemon's own copy, which workers cannot write), run by python3 -I; macOS: sandbox-exec.
# If the fence cannot be built or does not hold, the machine's folder is not used (fail closed): the job builds with
# its own folder or none. Windows has none: a sandboxed (Low integrity) worker cannot make a junction or a hard link
# to a folder or file it cannot write, nor a symbolic link at all, but it can move in one a Medium process made in its
# own folder (all measured on GitHub's Windows runner, w8297), a route inside the runner port's, which a Low worker
# reaches and lothsahn accepted (w8219, which covers this route: their words of 2026-12-04 and on w8290, recorded on w8297); no request for a Windows runner fence is open. A system this script does not know gets no fence, so no machine folder.
fence_os=unknown
case "${RUST_CACHE_TEST_UNAME:-$(uname -s 2>/dev/null)}" in Linux) fence_os=landlock ;; Darwin) fence_os=seatbelt ;; MINGW*|MSYS*|CYGWIN*) fence_os=none ;; esac
fence=() fence_why='' fence_rps=()
# fence_build EXACT FOLDER...: the command prefix that runs a program able to write only those folders, in `fence`; fails
# with the reason in fence_why. On a host that needs no fence, `fence` is empty. EXACT is the machine's folder, by the
# physical path phys_dir gave: it must still resolve to itself (else it fails), and Linux's fence grants it without
# following a link (--rw-nofollow), as every later run of the fence opens it again. Each other FOLDER (the job's own,
# which workers cannot write) that exists is given by its physical path.
fence_build() {
  local ex=$1 p rp rps=() scr py prof
  fence=() fence_why='' fence_rps=()
  [ "$fence_os" != none ] || return 0
  [ "$fence_os" != unknown ] || { fence_why="this script has no write fence for $(uname -s 2>/dev/null)"; return 1; }
  for p in "$@"; do
    [ -n "$p" ] && [ -d "$p" ] || continue
    rp=$(cd -P -- "$p" 2>/dev/null && pwd -P) || continue
    if [ "$p" = "$ex" ] && [ "$rp" != "$ex" ]; then fence_why="the machine's folder $ex is now a link (or under one), to $rp"; return 1; fi
    case "$rp" in
      /) fence_why="a folder to write is the root"; return 1 ;;
      /*) ;;
      *) continue ;;
    esac
    case "$rp" in *'"'*|*\\*|*[[:cntrl:]]*) fence_why="a folder to write has a quote, a backslash or a control character in its path ($rp)"; return 1 ;; esac
    rps+=("$rp")
  done
  fence_rps=(${rps[@]+"${rps[@]}"})
  case "$fence_os" in
    landlock)
      scr=${FF_COMPILE_CACHE_FENCE:-}
      case "$scr" in /*) ;; *) fence_why="this machine's config names no fence (FF_COMPILE_CACHE_FENCE, FF Factory's ff-landlock.py)"; return 1 ;; esac
      [ -f "$scr" ] && [ ! -L "$scr" ] || { fence_why="the fence FF_COMPILE_CACHE_FENCE ($scr) is not a file"; return 1; }
      if [ -x /usr/bin/python3 ]; then py=/usr/bin/python3; else py=$(command -v python3 2>/dev/null) || { fence_why="no python3 to run the fence"; return 1; }; fi
      fence=("$py" -I "$scr" --rw /dev --rw /proc)
      for p in ${rps[@]+"${rps[@]}"}; do if [ "$p" = "$ex" ]; then fence+=(--rw-nofollow "$p"); else fence+=(--rw "$p"); fi; done
      fence+=(--) ;;
    seatbelt)
      [ -x /usr/bin/sandbox-exec ] || { fence_why="no /usr/bin/sandbox-exec"; return 1; }
      prof='(version 1)(allow default)(deny file-write*)'
      prof="$prof"'(allow file-write* (literal "/dev/null") (literal "/dev/zero") (literal "/dev/tty") (literal "/dev/dtracehelper")'
      prof="$prof"' (literal "/dev/random") (literal "/dev/urandom") (regex #"^/dev/fd/[0-9]+$"))'
      for p in ${rps[@]+"${rps[@]}"}; do prof="$prof(allow file-write* (subpath \"$p\"))"; done
      fence=(/usr/bin/sandbox-exec -p "$prof") ;;
  esac
}
# fence_holds INSIDE [NEXT]: the fence lets a file be made in INSIDE (a folder it may write) and refuses one in a folder
# outside it that this job can write (its home folder, else /var/tmp), and one in NEXT (the folder that holds the
# machine's) when this job can write that and no grant covers it. A fence that does not run, or lets a write outside
# through, does not hold; nor does one with no such folder to try. (`true >`, not `: >`: a redirect that fails on the
# special builtin `:` ends a POSIX sh, measured in CI as exit 2 under Landlock.)
fence_holds() {
  local in=$1/.ff-fence-probe-$$ out='' nx='' d g rc
  [ "$fence_os" != none ] || return 0
  for d in "${HOME:-}" /var/tmp; do
    [ -n "$d" ] && [ -d "$d" ] && [ -w "$d" ] || continue
    d=$(cd -P -- "$d" 2>/dev/null && pwd -P) || continue
    for g in ${fence_rps[@]+"${fence_rps[@]}"}; do case "$d/" in "$g"/*) d=; break ;; esac; done
    [ -n "$d" ] || continue
    out=$d/.ff-rust-cache-fence-probe-$$; break
  done
  [ -n "$out" ] || { fence_why="there is no folder outside it to try a write in"; return 1; }
  d=${2:-}
  if [ -n "$d" ] && [ -d "$d" ] && [ -w "$d" ] && d=$(cd -P -- "$d" 2>/dev/null && pwd -P); then
    for g in ${fence_rps[@]+"${fence_rps[@]}"}; do case "$d/" in "$g"/*) d=; break ;; esac; done
    [ -z "$d" ] || [ "$d/.ff-rust-cache-fence-probe-$$" = "$out" ] || nx=$d/.ff-rust-cache-fence-probe-$$
  fi
  rm -f "$in"
  # shellcheck disable=SC2016  # $1, $2 and $3 are the inner sh's arguments
  run_limited "$callsecs" "${fence[@]}" /bin/sh -c 'true > "$1" || exit 3; if (true > "$2") 2>/dev/null; then exit 4; fi; if [ -n "$3" ] && (true > "$3") 2>/dev/null; then exit 5; fi; exit 0' sh "$in" "$out" "$nx" >/dev/null 2>&1
  rc=$?
  if [ -f "$out" ] || { [ -n "$nx" ] && [ -f "$nx" ]; }; then
    rm -f "$out"; [ -z "$nx" ] || rm -f "$nx"; rm -f "$in"; fence_why="a write outside the fence went through"; return 1
  fi
  rmdir "$out" 2>/dev/null   # the tests' stand-in fence refuses with a folder there
  [ -z "$nx" ] || rmdir "$nx" 2>/dev/null
  if [ ! -f "$in" ] || [ "$rc" -ne 0 ]; then rm -f "$in"; fence_why="the fence did not run (exit $rc)"; return 1; fi
  rm -f "$in"
}
# phys_dir DIR: DIR's physical path in $pdir, only when neither DIR nor the folder that holds it is a link: its
# grandparent's physical path and the two names (review w8297 round 3 B1: a link swapped in for the folder above, which
# a macOS worker may write under sharedLock off or warn, would have moved the whole job to a folder of the worker's
# choosing; the grandparent, FF Factory's root, no worker can write). fence_build takes that path as its exact folder and does not resolve it again: a link swapped in for DIR later
# leads where no fence reaches (see "the fence" above); one swapped in before is refused here.
pdir=
phys_dir() {
  local d b pp rp gp
  d=$(dirname -- "$1") b=$(basename -- "$1")
  gp=$(cd -P -- "$(dirname -- "$d")" 2>/dev/null && pwd -P) || return 1
  pp=$(cd -P -- "$d" 2>/dev/null && pwd -P) || return 1
  rp=$(cd -P -- "$1" 2>/dev/null && pwd -P) || return 1
  [ "$pp" = / ] || [ "$pp" = "${gp%/}/$(basename -- "$d")" ] || return 1
  [ "$rp" = "${pp%/}/$b" ] || return 1
  pdir=$rp
}
# in_fence SECS VERB ARGS...: this script's VERB (_trim, _sweep) under run_limited, inside `fence` when there is one.
self=${BASH_SOURCE[0]}
in_fence() {
  local secs=$1 v=$2
  shift 2
  if [ "${#fence[@]}" -eq 0 ]; then
    case "$v" in _trim) run_limited "$secs" trim_files "$@" ;; _sweep) run_limited "$secs" sweep_files "$@" ;; esac
  else
    run_limited "$secs" env VERB="$v" "${fence[@]}" bash "$self" "$@" >/dev/null
  fi
}
# fence_dir: a new empty folder in the job's temp folder, in $fwd, the only one besides the machine's that the narrow
# fence (the sweep, the trim) may write: their count and list files go there. Review w8297 N1: a fence that
# granted all of the job's temp folder let a link swapped in for the machine's folder lead a delete there.
fwd=
fence_dir() {
  fwd=$(mktemp -d "$tmpd/ff-fence.XXXXXX" 2>/dev/null) && [ -d "$fwd" ] && [ ! -L "$fwd" ] || { fence_why="no folder of its own could be made in $tmpd"; fwd=; return 1; }
}
# stop_fence DST: the fence for the stop step's trim of DST (it and a new folder of its own, fence_dir), or a
# warning and a failure when it cannot be built or does not hold. DST is the physical path the start step checked and
# handed on; one that resolves to anything else now (the folder, or one that holds it, swapped for a link) is refused
# (review w8297 S6).
fdst=
stop_fence() {
  fdst=$1
  if [ "$fence_os" != none ]; then
    phys_dir "$1" && [ "$pdir" = "$1" ] || { warn "the machine's cache folder $1 is left as it is: it is a link, under one, or gone (w8297)"; return 1; }
    fdst=$pdir
  fi
  if ! fence_dir || ! fence_build "$fdst" "$fwd" || ! fence_holds "$fwd" "$(dirname -- "$fdst")"; then
    warn "the machine's cache folder $1 is left as it is: its write fence ${fence_why:-failed} (w8297)"
    return 1
  fi
}

# The entries of a disk cache folder in sccache's layout (<k0>/<k1>/<64-hex key>, preprocessor/<k0>/<k1>/<key>), counted
# without following a link (find -P, the folder entered with cd -P): the stop step says how many this job added (w8290).
count_entries() {
  ( cd -P -- "$1" 2>/dev/null || exit 0
    find . -mindepth 3 -maxdepth 4 -type f \( -path './[0-9a-f]/[0-9a-f]/*' -o -path './preprocessor/[0-9a-f]/[0-9a-f]/*' \) 2>/dev/null \
      | grep -cE '^\./(preprocessor/)?[0-9a-f]/[0-9a-f]/[0-9a-f]{64}$' )
}

# After a job that wrote the machine's folder directly (w8290): its server never evicts (see start), so the folder is
# held to its cap here.
trim_main() {
  local dst=${FF_RUST_CACHE_TRIM:-} cf ev rc
  [ -d "$dst" ] || return 0
  stop_fence "$dst" || return 0
  cf=${fwd:-$tmpd}/sccache-trim-$$.count
  printf '0 0 0 0\n' > "$cf"
  SECONDS=0
  in_fence "$copysecs" _trim "$fdst" "$cf" "${FF_RUST_CACHE_GB:-}" 2>/dev/null
  rc=$?
  ev=0
  read -r _ _ _ ev < "$cf" 2>/dev/null
  rm -f "$cf" "$cf.lst" "$cf.lst.e" "$cf.lst.d"
  say "the machine's cache folder $dst held to ${FF_RUST_CACHE_GB:-?} GB: evicted $ev, $SECONDS s"
  [ "$rc" -ne 0 ] && warn "the trim was stopped at its time limit of $copysecs s"
  return 0
}

# The sccache server on this job's port, by its own report (--show-stats --stats-format=json, in a file, not a
# pipe). who_json sets $wj to that report on one line, or fails when nothing answers.
wj=
who_json() {
  local f=$tmpd/sccache-who-$$.json
  wj=
  run_limited "$callsecs" "$scc" --show-stats --stats-format=json > "$f" 2>/dev/null || { rm -f "$f"; return 1; }
  wj=$(tr -d '\n\r' < "$f"); rm -f "$f"
  case "$wj" in *'"cache_location"'*) ;; *) wj=; return 1 ;; esac
}
# server_is_ours: succeeds when that server is this job's: its folder is this job's SCCACHE_DIR (one level), or
# its base directories are this job's SCCACHE_BASEDIRS (each with the slash sccache adds). A server that did
# not answer, or that is someone else's, is not ours: it is left alone.
server_is_ours() {
  local b rest p want='' sep=:
  who_json || return 1
  local sd=${srv_dir:-${SCCACHE_DIR:-}}
  if [ -n "$sd" ]; then
    case "$wj" in *'"cache_location":"Local disk: '*"$sd"*) return 0 ;; esac
  fi
  [ "${RUNNER_OS:-}" = Windows ] && sep=';'
  b=${wj#*'"basedirs":['}
  [ "$b" != "$wj" ] || return 1
  b=${b%%]*}
  rest=${SCCACHE_BASEDIRS:-}
  while [ -n "$rest" ]; do
    p=${rest%%"$sep"*}
    if [ "$p" = "$rest" ]; then rest=; else rest=${rest#*"$sep"}; fi
    case "$p" in */) ;; *) p=$p/ ;; esac
    want=${want:+$want,}\"$p\"
  done
  [ -n "$want" ] && [ "$b" = "$want" ]
}

# The breaker (see the header). The pid of the loop and its marker are in the runner's temp folder, where both
# steps of the job find them.
brk_pid=$tmpd/sccache-breaker.pid brk_mark=$tmpd/sccache-breaker.tripped
# The server on the machine's folder (w8297): srv_dir and srv_cap are its folder and cap, given to the server alone, and
# srvfence the fence it runs in. The job's own SCCACHE_DIR is then a folder of its own, so a server a client starts by
# itself (the one it talks to has gone: idle timeout, a crash) starts outside the fence on that folder, never on the
# machine's. Empty: the server takes the job's settings as they are.
# Its TMPDIR is one the fence grants: sccache --start-server waits on a socket in a temp folder (/tmp when TMPDIR is
# unset, as on the runners; w8297 CI saw the fenced server "did not start" under Landlock with it unset).
srv_dir='' srv_cap='' srvfence=() sweepfence=() sweepfwd=
# sweep_mach DIR: sweep_files on the machine's folder DIR in the narrow fence (before the server starts, and before
# breaker_trip starts it again: a link moved in since is gone before it runs).
sweep_mach() {
  local n=0 rc
  fence=(${sweepfence[@]+"${sweepfence[@]}"})
  printf '0\n' > "$sweepfwd/sweep.count"
  in_fence "$callsecs" _sweep "$1" "$sweepfwd/sweep.count" 2>/dev/null
  rc=$?
  read -r n < "$sweepfwd/sweep.count" 2>/dev/null; rm -f "$sweepfwd/sweep.count"
  [ "${n:-0}" = 0 ] || warn "removed $n link(s) (a hard link, a symbolic link) or other non-file(s) from the machine's compile cache folder (w8297)"
  return "$rc"
}
# shellcheck disable=SC2329  # called by start and breaker_trip
start_server() {
  if [ -n "$srv_dir" ]; then
    run_limited "$startsecs" env SCCACHE_DIR="$srv_dir" SCCACHE_CACHE_SIZE="$srv_cap" TMPDIR="${TMPDIR:-$tmpd}" ${srvfence[@]+"${srvfence[@]}"} "$scc" --start-server
  else
    run_limited "$startsecs" "$scc" --start-server
  fi
}
# shellcheck disable=SC2329  # run by breaker_loop
breaker_trip() {
  local n=0
  date +%s > "$brk_mark" 2>/dev/null
  server_is_ours || return 0
  unset SCCACHE_WEBDAV_ENDPOINT SCCACHE_WEBDAV_KEY_PREFIX SCCACHE_WEBDAV_RW_MODE SCCACHE_WEBDAV_DISABLE_CREATE_DIR \
        SCCACHE_CACHE_READ_TIMEOUT_SECS SCCACHE_SKIP_CACHE_CHECK SCCACHE_MULTILEVEL_CHAIN SCCACHE_MULTILEVEL_WRITE_ERROR_POLICY
  if [ -z "${SCCACHE_DIR:-}" ]; then
    # Remote only so far: sccache must not fall back to its default folder; a small folder of this job's own.
    mkdir -p "$tmpd/sccache-fallback-cache" 2>/dev/null
    export SCCACHE_DIR; SCCACHE_DIR=$(nativepath "$tmpd/sccache-fallback-cache")
    export SCCACHE_CACHE_SIZE=2G SCCACHE_LOCAL_RW_MODE=READ_WRITE
  fi
  while [ "$n" -lt 3 ]; do
    n=$((n + 1))
    run_limited "$callsecs" "$scc" --stop-server >/dev/null 2>&1
    # a sweep that did not finish: the server starts again on the job's own folder, not the machine's (review w8297 round 4)
    [ -z "$srv_dir" ] || sweep_mach "$srv_dir" >/dev/null 2>&1 || { srv_dir=''; srvfence=(); }
    start_server >/dev/null 2>&1
    # A client that found the server gone in that gap started one of its own, with the WebDAV settings.
    who_json || continue
    case "$wj" in *'"cache_location":"Multi-level'*) continue ;; esac
    return 0
  done
}
# shellcheck disable=SC2329  # run in the background by start
breaker_loop() {
  local fails=0 n=0 every=${RUST_CACHE_BREAKER_SECS:-5} sp=
  trap 'rm -f "$brk_pid"' EXIT
  # stop ends the loop with TERM: not left waiting for its sleep.
  trap '[ -z "$sp" ] || kill "$sp" 2>/dev/null; exit 0' TERM
  while [ "$n" -lt 4320 ]; do
    sleep "$every" & sp=$!
    wait "$sp"
    n=$((n + 1))
    # Health alone misses a server whose storage stalls while /v1/health answers: also read the file
    # sccache's own check reads (any HTTP answer within 2 s counts; 000 is a timeout or a refusal).
    if curl -fs --connect-timeout 1 --max-time 2 "$server/v1/health" >/dev/null 2>&1 \
      && [ "$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 1 --max-time 2 "$server/cache/$prefix/.sccache_check" 2>/dev/null)" != 000 ]; then
      fails=0
    else fails=$((fails + 1)); fi
    if [ "$fails" -ge 2 ]; then breaker_trip; return 0; fi
  done
}

if [ "$VERB" = stop ]; then
  # FF_RUST_CACHE_ON is the start step's record that it started this job's server; without it there is
  # nothing of ours to stop, and a server on the port belongs to someone else.
  if [ "${FF_RUST_CACHE_ON:-}" != 1 ]; then
    say "no compile cache was started; nothing to stop"; exit 0
  fi
  if [ -z "$scc" ]; then
    warn "the start step started sccache, but this step finds none (FF_RUST_CACHE_SCC '${FF_RUST_CACHE_SCC:-}', FF_SCCACHE '${FF_SCCACHE:-}', none on PATH): its server is left to its idle timeout and nothing is trimmed or uploaded"
    exit 0
  fi
  bp=; [ -s "$brk_pid" ] && read -r bp < "$brk_pid"
  case "$bp" in ''|*[!0-9]*) ;; *) kill "$bp" 2>/dev/null ;; esac
  rm -f "$brk_pid"
  # Into a file, not a pipe: a hung sccache could keep a pipe open past its kill.
  statf=$tmpd/sccache-stats-$$.txt
  run_limited "$callsecs" "$scc" --show-stats > "$statf" 2>&1
  # All of it (w8290): the requests, the non-cacheable reasons and the cache's own location, not only hits and misses,
  # so a job whose server saw nothing says so.
  echo "::group::rust-cache: sccache's counts for this job"; cat "$statf"; echo "::endgroup::"
  rm -f "$statf"
  elog=$tmpd/sccache-error.log
  if [ -s "$elog" ]; then
    echo "::group::rust-cache: the last lines of sccache's error log"; tail -n 40 "$elog"; echo "::endgroup::"
  fi
  if [ -s "$tmpd/sccache-entries.start" ]; then
    { read -r e0; IFS= read -r edir; } < "$tmpd/sccache-entries.start"
    e1=$(count_entries "$edir")
    case "$e0$e1" in *[!0-9]*|'') ;; *) say "the local cache folder $edir holds $e1 entries, $((e1 - e0)) more than when this job started (other jobs on the machine count too)" ;; esac
    rm -f "$tmpd/sccache-entries.start"
  fi
  # Stopped before the upload, so nothing is still writing the local cache.
  run_limited "$callsecs" "$scc" --stop-server >/dev/null 2>&1
  if [ -e "$brk_mark" ]; then
    say "the shared cache stopped answering during this job (the breaker tripped): sccache went on with the local cache alone; nothing is uploaded"
  elif [ "${FF_RUST_CACHE_UPLOAD:-}" = 1 ]; then
    upload_main
  fi
  [ -n "${FF_RUST_CACHE_TRIM:-}" ] && trim_main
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
# RUST_CACHE_CYGPATH names the command, so the tests can take it away on a host whose /usr/bin has one (Git Bash).
cyg=${RUST_CACHE_CYGPATH:-cygpath}
nativepath() {
  if [ "${RUNNER_OS:-}" = Windows ] && command -v "$cyg" >/dev/null 2>&1; then "$cyg" -m "$1"; else printf '%s' "$1"; fi
}
# setenv NAME VALUE: for the sccache server started below and for the job's later steps.
setenv() {
  case "$2" in *[[:cntrl:]]*) warn "$1 has a control character; not set"; return 1 ;; esac
  export "$1=$2"
  printf '%s=%s\n' "$1" "$2" >> "$genv"
}
# The other writes to GITHUB_ENV: a value with a control character (a CR as much as a line break) would write a second or a
# garbled setting, so it is refused.
putenv() {
  case "$2" in *[[:cntrl:]]*) warn "$1 has a control character; not written"; return 1 ;; esac
  printf '%s=%s\n' "$1" "$2" >> "$genv"
}

# The shared server's write rule: a push to refs/heads/main (lothsahn: "Only CI builds of merged main may
# write"), the one ref the server grants a write token to. The machine's own folder is written by every job (w8290).
write=0
if [ "${GITHUB_EVENT_NAME:-}" = push ] && [ "${GITHUB_REF:-}" = refs/heads/main ]; then
  write=1
fi

# The remote cache: two short probes with one deadline of 3 s between them, no retry.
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
  elif p0=$SECONDS; ! curl -fs --connect-timeout 1 --max-time 2 "$server/v1/health" >/dev/null 2>&1; then
    say "the compile cache server ($server) is not reachable from here; carrying on without it"
  else
    # What sccache's own startup check of a WebDAV level reads: a GET of <prefix>/.sccache_check, where a 404
    # is as good as a 200. Anything else, or no answer, and the store is not usable. What is left of the 3 s.
    left=$((3 - (SECONDS - p0))); [ "$left" -ge 1 ] || left=1
    code=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 1 --max-time "$left" "$server/cache/$prefix/.sccache_check" 2>/dev/null) || code=000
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

# mkdir_in DIR: makes DIR when it is missing. With a fence (Linux, macOS) the last folder is made inside a fence that may
# write only the folder that holds it, by the physical path phys_dir gave it (that folder and its parent no link): a link
# swapped in for that folder meanwhile leads the mkdir nowhere, as for the server (review w8297 S6, round 3 B1: an
# unfenced mkdir there made <X>/sccache wherever a swapped link led). The folders above it, which no fenced worker can
# write, mkdir -p makes.
mkdir_in() {
  local d
  [ ! -d "$1" ] || [ -L "$1" ] || return 0
  [ "$fence_os" != none ] || { mkdir -p "$1" 2>/dev/null; return; }
  d=$(dirname -- "$1")
  mkdir -p "$d" 2>/dev/null && phys_dir "$d" || return 1
  d=$pdir
  fence_build "$d" "$d" && fence_holds "$d" "$(dirname -- "$d")" || return 1
  in_fence "$callsecs" _mkdir "$d/$(basename -- "$1")" 2>/dev/null
  [ -d "$1" ] && [ ! -L "$1" ]
}
# The local cache. `mach` is the machine's folder, which every job reads and writes directly (w8290), a push to main
# too (w8507): that one uploads at stop only the entries newer than a marker made at its start (see the header). A fresh
# folder of its own is for a push to main that can upload but has no usable `mach`.
mach=${LOCAL_DIR:-${FF_COMPILE_CACHE_DIR:-}}
# a trailing slash (or backslash, Windows) would make -L see the folder behind a link (review w8290 D4)
while [ "${#mach}" -gt 1 ] && { [ "${mach%/}" != "$mach" ] || [ "${mach%\\}" != "$mach" ]; }; do mach=${mach%/}; mach=${mach%\\}; done
if [ -n "$mach" ] && [ -L "$mach" ]; then
  # review w8290 D1: workers may write the folder's parent; the server and the trim below run outside any fence
  warn "the local compile cache folder '$mach' is a link; not using it"; mach=
elif [ -n "$mach" ] && [ "$fence_os" != none ] && [ -L "$(dirname -- "$mach")" ]; then
  # review w8297 S6: the mkdir below runs outside any fence
  warn "the folder that holds the local compile cache folder '$mach' is a link; not using it"; mach=
elif [ -n "$mach" ] && ! mkdir_in "$mach"; then
  warn "cannot create the local compile cache folder '$mach'; not using it"; mach=
fi
# w8297: on Linux and macOS whatever writes the machine's folder runs in a write fence (see "the fence" above). Its server
# may write that folder, this job's temp folders, its workspace and an absolute CARGO_TARGET_DIR set by now (where the
# compilers it runs write: a target folder named only in .cargo/config.toml, or set by a later step, outside these is
# not writable, and such a build fails); the sweep, and the stop step's trim, run in a narrower one (the folder
# and the job's temp folder). No fence: no machine folder.
if [ -n "$mach" ] && [ "$fence_os" != none ]; then
  if phys_dir "$mach"; then mach=$pdir; else warn "not using the machine's compile cache folder '$mach': it is a link or gone (w8297)"; mach=; fi
fi
if [ -n "$mach" ] && [ "$fence_os" != none ]; then
  dtemp='' dcache=''
  if [ "$fence_os" = seatbelt ]; then
    dtemp=$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null) || dtemp=
    dcache=$(getconf DARWIN_USER_CACHE_DIR 2>/dev/null) || dcache=
  fi
  tdir=${CARGO_TARGET_DIR:-}; case "$tdir" in /*) ;; *) tdir= ;; esac
  # one not made yet would get no grant, and the fenced compilers could not write it (review w8297 round 3)
  [ -z "$tdir" ] || [ -e "$tdir" ] || mkdir -p "$tdir" 2>/dev/null
  mup=$(dirname -- "$mach")
  # The server's grants are the job's own folders: one that is / or the home folder, or holds the machine folder, would
  # grant far more, so such a job does not use the folder (review w8297 round 5 S3: they were taken on trust).
  wide=
  for g in "$tmpd" "${TMPDIR:-}" "${GITHUB_WORKSPACE:-}" "$tdir"; do
    [ -n "$g" ] || continue
    gp=$(cd -P -- "$g" 2>/dev/null && pwd -P) || gp=$g
    hp=$(cd -P -- "${HOME:-/nonexistent}" 2>/dev/null && pwd -P) || hp=
    case "$gp" in /|"$hp"|"$hp"/) wide=$g ;; esac
    case "$mach/" in "${gp%/}"/*) wide=$g ;; esac
  done
  if [ -n "$wide" ]; then
    warn "not using the machine's compile cache folder '$mach': the job's folder '$wide' is / or the home folder or holds it (w8297)"; mach=
  elif fence_dir && sweepfwd=$fwd && fence_build "$mach" "$fwd" && fence_holds "$fwd" "$mup" && sweepfence=("${fence[@]}") \
    && fence_build "$mach" "$tmpd" "${TMPDIR:-}" "${GITHUB_WORKSPACE:-}" "$tdir" "$dtemp" "$dcache" && fence_holds "$tmpd" "$mup"; then
    srvfence=("${fence[@]}")
    # The server may not write the tag (the sweep wrote it as it wants it): on macOS, where a rule can name one file.
    [ "$fence_os" != seatbelt ] || srvfence[2]="${srvfence[2]}(deny file-write* (literal \"$mach/CACHEDIR.TAG\") (literal \"$mach/preprocessor/CACHEDIR.TAG\"))"
    # a sweep that did not finish (its time limit) leaves the folder unused (review w8297 round 3)
    sweep_mach "$mach" || { warn "not using the machine's compile cache folder '$mach': its sweep did not finish, or the folder moved or kept a link (w8297)"; mach=; }
  else
    warn "not using the machine's compile cache folder '$mach': its write fence ${fence_why:-failed} (w8297)"; mach=
  fi
fi
ldir=$mach
if [ "$write" = 1 ] && [ "$upload" = 1 ] && [ -z "$mach" ]; then
  ldir=$tmpd/sccache-job-cache
  rm -rf "$ldir" 2>/dev/null
  if ! mkdir -p "$ldir" 2>/dev/null; then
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
case "$gb" in ''|*[!0-9]*) gb=0 ;; *) [ "${#gb}" -le 6 ] && gb=$((10#$gb)) || gb=0 ;; esac
[ "$gb" -ge 1 ] || { warn "local-gb '${LOCAL_GB:-${FF_COMPILE_CACHE_GB:-10}}' is not a whole number from 1 to 999999; using 10"; gb=10; }

# Every local level is written (w8290), the machine's folder and a job's own alike. A job's own folder is its server's
# to trim (local-gb). The machine's folder is not: workers can write in it, and sccache's eviction, outside any fence,
# deletes by the paths it indexed, through any link a worker swapped in after (review w8290 D1/D2; read from the sccache 0.20.1 source). So on
# the machine's folder the server's cap is far above anything the folder reaches (it never evicts) and stop holds the
# folder to local-gb with find, which refuses links (trim_files).
mode=READ_WRITE
cap="${gb}G"
trim=
if [ -n "$ldir" ] && [ "$ldir" = "$mach" ]; then cap=1000000G; trim=$mach; fi
if [ -n "$ldir" ] && [ "$ldir" = "$mach" ] && [ "${#srvfence[@]}" -gt 0 ]; then
  # w8297: the machine's folder is the fenced server's alone (start_server); the job's own settings name a folder of its own.
  srv_dir=$ldir srv_cap=$cap
  own=$tmpd/sccache-own-cache
  mkdir -p "$own" 2>/dev/null
  setenv SCCACHE_DIR "$(nativepath "$own")"
  setenv SCCACHE_CACHE_SIZE "${gb}G"
  setenv SCCACHE_LOCAL_RW_MODE "$mode"
elif [ -n "$ldir" ]; then
  setenv SCCACHE_DIR "$(nativepath "$ldir")"
  setenv SCCACHE_CACHE_SIZE "$cap"
  setenv SCCACHE_LOCAL_RW_MODE "$mode"
fi
if [ "$remote" = 1 ]; then
  setenv SCCACHE_WEBDAV_ENDPOINT "$server/cache"
  setenv SCCACHE_WEBDAV_KEY_PREFIX "$prefix"
  # Never anything else, and never a token: see the header.
  setenv SCCACHE_WEBDAV_RW_MODE READ_ONLY
  setenv SCCACHE_WEBDAV_DISABLE_CREATE_DIR true
  # A read of a server that stalls costs this much per crate until the breaker trips (see the header).
  setenv SCCACHE_CACHE_READ_TIMEOUT_SECS 3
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
# sccache 0.20.1 hashes every CARGO_* variable into the key, so CARGO_HOME must be the same on both sides of a
# shared cache whether or not the runner set it: export its effective value (a native form on Windows).
cargohome=${CARGO_HOME:-}
if [ -z "$cargohome" ] && [ -n "${HOME:-}" ]; then
  cargohome=$HOME/.cargo
  if [ "${RUNNER_OS:-}" = Windows ] && command -v "$cyg" >/dev/null 2>&1; then cargohome=$("$cyg" -w "$cargohome"); fi
fi
if [ -n "$cargohome" ]; then setenv CARGO_HOME "$cargohome" || cargohome=; fi
addbd "${GITHUB_WORKSPACE:-}"; addbd "$cargohome"; addbd "${RUNNER_TEMP:-}"
while IFS= read -r p; do addbd "${p%$'\r'}"; done <<< "${BASEDIRS:-}"
setenv SCCACHE_BASEDIRS "$bd"

setenv SCCACHE_SERVER_PORT "$port"
setenv SCCACHE_IDLE_TIMEOUT 1800
# Several servers now write the machine's folder (w8290). sccache 0.20.1's disk level is one writer's: each server
# indexes the folder when it starts and evicts by that index, and a delete that fails other than "not found" panics
# the server (src/lru_disk_cache/mod.rs, measured and sourced in w8290). A server that is gone must not fail the
# build: the client then compiles locally, as a plain build would.
setenv SCCACHE_IGNORE_SERVER_IO_ERROR 1
setenv SCCACHE_ERROR_LOG "$(nativepath "$tmpd/sccache-error.log")"

wrapper=$(nativepath "$scc")
setenv RUSTC_WRAPPER "$wrapper"

# A push to main that reads the machine's folder uploads at stop what is newer than this marker (w8507), so it is made
# before the server starts: every entry the job writes or reads from then on is newer. If it cannot be made, nothing is
# uploaded: stop would otherwise have no way to tell this job's entries from the folder's.
upsince=
if [ "$upload" = 1 ] && [ -n "$ldir" ] && [ "$ldir" = "$mach" ]; then
  upsince=$tmpd/sccache-upload-since
  rm -f "$upsince" 2>/dev/null
  if ! { : > "$upsince"; } 2>/dev/null || [ ! -f "$upsince" ] || [ -L "$upsince" ]; then
    warn "cannot make the upload marker '$upsince'; this job uploads nothing"
    upsince=; upload=0
  fi
fi

# The exit status of --start-server is the check: a client that cannot start its server exits non-zero (or
# is killed at its time limit), while --show-stats would exit 0 with zero counts either way.
if start_server >/dev/null 2>&1; then
  printf 'FF_RUST_CACHE_ON=1\n' >> "$genv"
  putenv FF_RUST_CACHE_SCC "$scc"
  if [ "$upload" = 1 ]; then
    # FF_RUST_CACHE_UPLOAD comes last: stop uploads only when it is 1, and without the two folder settings it would take
    # SCCACHE_DIR, which on a host with no fence is the whole machine folder.
    if [ -n "$upsince" ]; then
      putenv FF_RUST_CACHE_UPLOAD_DIR "$(nativepath "$mach")" && putenv FF_RUST_CACHE_UPLOAD_SINCE "$(nativepath "$upsince")" \
        && putenv FF_RUST_CACHE_SERVER "$server" && putenv FF_RUST_CACHE_UPLOAD 1
    else
      putenv FF_RUST_CACHE_SERVER "$server" && putenv FF_RUST_CACHE_UPLOAD 1
    fi
  fi
  if [ -n "$trim" ]; then
    putenv FF_RUST_CACHE_TRIM "$(nativepath "$trim")" && putenv FF_RUST_CACHE_GB "$gb"
  fi
  # An earlier start step of this job (the action used twice) may have left its breaker.
  bp=; [ -s "$brk_pid" ] && read -r bp < "$brk_pid"
  case "$bp" in ''|*[!0-9]*) ;; *) kill "$bp" 2>/dev/null ;; esac
  rm -f "$brk_pid" "$brk_mark"
  # Under the job, not the step: nohup'd, off the step's output, and ended by stop (or by its own lifetime cap). Without
  # a pid file stop could not end it: no breaker then.
  if [ "$remote" = 1 ] && : > "$brk_pid" 2>/dev/null; then
    ( trap '' HUP; breaker_loop ) </dev/null >/dev/null 2>&1 &
    printf '%s\n' "$!" > "$brk_pid"
  fi
  lsum=none rsum=none
  if [ -n "$ldir" ]; then
    lsum="$ldir ($mode)"
    [ "$ldir" != "$mach" ] && lsum="$lsum, the job's own"
    [ -n "$srv_dir" ] && lsum="$lsum, its server in a write fence (w8297)"
  fi
  if [ "$remote" = 1 ]; then
    rsum="$server (READ_ONLY)"
    if [ "$upload" = 1 ]; then
      if [ -n "$upsince" ]; then rsum="$rsum; this job uploads what it wrote or used since its start, at stop"; else rsum="$rsum; this job uploads its entries at stop"; fi
    fi
  fi
  say "sccache is on: local $lsum, shared $rsum"
  # The local folder's entries now, for stop's count of what this job wrote (w8290).
  rm -f "$tmpd/sccache-entries.start"
  if [ -n "$ldir" ]; then printf '%s\n%s\n' "$(count_entries "$ldir")" "$ldir" > "$tmpd/sccache-entries.start"; fi
else
  # Later steps get an empty wrapper: cargo runs rustc itself. The port was free a moment ago, so a server
  # there now is most likely this start's own, half up; it is stopped only when its own report says it is
  # this job's, and anything else is left alone.
  printf 'RUSTC_WRAPPER=\n' >> "$genv"
  warn "the sccache server did not start (see ${SCCACHE_ERROR_LOG:-its error log}); building without a compile cache"
  if server_is_ours; then
    run_limited "$callsecs" "$scc" --stop-server >/dev/null 2>&1
  else
    say "the server on port $port is not shown to be this job's; leaving it alone"
  fi
fi
exit 0
