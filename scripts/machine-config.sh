#!/usr/bin/env bash
# machine-config.sh -- sourced by rust-cache.sh and ffbox-workspace.sh: the machine's compile-cache config.
#
# w7864. FF Factory's daemon keeps one file in each runner's work folder, `<work folder>/.ff-compile-cache.env` (the work
# folder is the parent of RUNNER_TEMP). ff_machine_config reads it, so that a step sees the same FF_COMPILE_CACHE_URL,
# FF_COMPILE_CACHE_DIR, FF_COMPILE_CACHE_GB, FF_SCCACHE and FF_SCCACHE_PORT whichever script it is: both pick the route from
# the same address (cache-route.sh). Call it before anything reads those names. A change to the file reaches the next job,
# and nothing is restarted.
#
# The file is parsed, never sourced. Plain KEY=value lines: no quotes, no spaces around `=`, and a value is taken literally
# (quote characters stay in it, a `$(...)` is text and is not run). Only the five names are taken. A line with no value, a
# value with a control character (a CR or a tab as much as a line break), a comment and any other line are skipped. If a name
# is on two lines the first one with a value wins. A name the environment already has is left alone, EMPTY TOO, so an explicit
# variable, an action input and `FF_COMPILE_CACHE_URL=` (the way to opt out of the shared cache) win over the file. A missing
# or unreadable file is silent and means no machine config. On Git Bash RUNNER_TEMP is a Windows path
# (V:\ffw\_work\_temp): cygpath -u converts it (RUST_CACHE_CYGPATH names it, for the tests), else the backslashes become slashes (which bash on Windows opens as they are).
#
# Plain bash and POSIX tools. Prints one line when it took something.
ff_machine_config() {
  local d f lines line k v got=
  [ -n "${RUNNER_TEMP:-}" ] || return 0
  d=$RUNNER_TEMP
  case "$d" in
    *\\*|[A-Za-z]:*) if command -v "${RUST_CACHE_CYGPATH:-cygpath}" >/dev/null 2>&1; then d=$("${RUST_CACHE_CYGPATH:-cygpath}" -u "$d" 2>/dev/null) || d=$RUNNER_TEMP; fi; d=${d//\\//} ;;
  esac
  while [ "${d%/}" != "$d" ] && [ -n "${d%/}" ]; do d=${d%/}; done
  case "$d" in */*) d=${d%/*} ;; *) return 0 ;; esac
  f=$d/.ff-compile-cache.env
  [ -f "$f" ] || return 0
  lines=$(head -c 8192 "$f" 2>/dev/null) || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    case "$line" in *=*) ;; *) continue ;; esac
    k=${line%%=*} v=${line#*=}
    case "$k" in
      FF_COMPILE_CACHE_URL|FF_COMPILE_CACHE_DIR|FF_COMPILE_CACHE_GB|FF_SCCACHE|FF_SCCACHE_PORT) ;;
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
