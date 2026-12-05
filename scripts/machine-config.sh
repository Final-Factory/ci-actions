#!/usr/bin/env bash
# machine-config.sh -- sourced by rust-cache.sh and ffbox-workspace.sh: the machine's compile-cache config.
#
# w7864. FF Factory's daemon keeps one file in each runner's work folder, `<work folder>/.ff-compile-cache.env` (the work
# folder is the parent of RUNNER_TEMP). ff_machine_config reads it, so that a step sees the same FF_COMPILE_CACHE_URL,
# FF_COMPILE_CACHE_DIR, FF_COMPILE_CACHE_GB, FF_COMPILE_CACHE_FENCE (w8297: the fence rust-cache.sh runs sccache in on Linux), FF_SCCACHE
# and FF_SCCACHE_PORT whichever script it is: both pick the route from
# the same address (cache-route.sh). Call it before anything reads those names. A change to the file reaches the next job,
# and nothing is restarted.
#
# The file is parsed, never sourced. Plain KEY=value lines: no quotes, no spaces around `=`, and a value is taken literally
# (quote characters stay in it, a `$(...)` is text and is not run). Only the six names are taken. A line with no value, a
# value with a control character (a CR or a tab as much as a line break), a comment and any other line are skipped. If a name
# is on two lines the first one with a value wins. A name the environment already has is left alone, EMPTY TOO, so an explicit
# variable, an action input and `FF_COMPILE_CACHE_URL=` (the way to opt out of the shared cache) win over the file. A missing
# or unreadable file is silent and means no machine config. On Git Bash RUNNER_TEMP is a Windows path
# (V:\ffw\_work\_temp): the backslashes become slashes, the work folder is cut from that, and cygpath -u converts the work
# folder (RUST_CACHE_CYGPATH names it, for the tests); without cygpath it stays V:/ffw/_work (which bash on Windows opens).
#
# Plain bash and POSIX tools. Prints one line when it took something.
ff_machine_config() {
  local d f lines line k v u win='' got=
  [ -n "${RUNNER_TEMP:-}" ] || return 0
  d=$RUNNER_TEMP
  case "$d" in *\\*|[A-Za-z]:*) win=1; d=${d//\\//} ;; esac
  while [ "${d%/}" != "$d" ] && [ -n "${d%/}" ]; do d=${d%/}; done
  case "$d" in */*) d=${d%/*} ;; *) return 0 ;; esac
  # The work folder is cut from the Windows path BEFORE cygpath (w8286): Git Bash mounts /tmp on the user's TEMP (usertemp in
  # its /etc/fstab), so in a job that set TEMP=RUNNER_TEMP, `cygpath -u RUNNER_TEMP` can answer /tmp, whose parent is no work
  # folder (measured on ffu-lothdesktop-2 and ffu-lothlaptop-1, ffu run 47430210661). The work folder itself is never TEMP.
  if [ -n "$win" ] && command -v "${RUST_CACHE_CYGPATH:-cygpath}" >/dev/null 2>&1; then
    u=$("${RUST_CACHE_CYGPATH:-cygpath}" -u "$d" 2>/dev/null) && [ -n "$u" ] && d=$u
  fi
  f=$d/.ff-compile-cache.env
  [ -f "$f" ] || return 0
  lines=$(head -c 8192 "$f" 2>/dev/null) || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    case "$line" in *=*) ;; *) continue ;; esac
    k=${line%%=*} v=${line#*=}
    case "$k" in
      FF_COMPILE_CACHE_URL|FF_COMPILE_CACHE_DIR|FF_COMPILE_CACHE_GB|FF_COMPILE_CACHE_FENCE|FF_SCCACHE|FF_SCCACHE_PORT) ;;
      *) continue ;;
    esac
    [ -n "$v" ] || continue
    case "$v" in *[[:cntrl:]]*) continue ;; esac
    [ -z "${!k+x}" ] || continue
    export "$k=$v"
    got="$got $k"
  done <<< "$lines"
  [ -z "$got" ] || echo "machine compile-cache config from $f:$got"
  return 0
}
