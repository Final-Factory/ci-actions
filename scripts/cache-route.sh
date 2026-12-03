#!/usr/bin/env bash
# cache-route.sh -- sourced by rust-cache.sh and ffbox-workspace.sh: which cache a job uses, by the cache
# address (w7864; lothsahn: the route is picked by the address, and FFBox's own runners are given a
# localhost one).
#
#   ff_cache_route ADDRESS     sets FF_CACHE_ROUTE to one of
#     local   the host is localhost, 127.a.b.c or [::1] (any port, either scheme): the cache is a folder on
#             this machine. An FFBox runner is configured with such an address, and with no address at all
#             while FFGHR_GIT_MIRROR is set, so a runner not yet given one keeps today's behaviour.
#     lan     any other http(s) address: a cache server across the network.
#     none    no address, or one this refuses (not http(s), a space, control character or backslash in it,
#             a user@ part, a port that is not digits, a host with anything but letters, digits, '.' and
#             '-'). Refused rather than guessed at: a parser that disagrees about where the host starts is
#             how `http://127.0.0.1@evil` would be taken for the local machine.
#
# ADDRESS is the action's `server` input, else the runner's FF_COMPILE_CACHE_URL; the caller picks. No
# subshell and no external command, so sourcing this and asking costs a job nothing measurable.
# Bash 3.2 (macOS) and Git Bash.

# shellcheck disable=SC2034  # FF_CACHE_ROUTE is the answer, read by the sourcing script
ff_cache_route() {
  local a=${1:-} rest auth host port inner o1 o2 o3 o4 o
  FF_CACHE_ROUTE=none
  if [ -z "$a" ]; then
    [ -n "${FFGHR_GIT_MIRROR:-}" ] && FF_CACHE_ROUTE=local
    return 0
  fi
  case "$a" in
    *[[:space:]]*|*[[:cntrl:]]*|*\\*) return 0 ;;
    [Hh][Tt][Tt][Pp]://*|[Hh][Tt][Tt][Pp][Ss]://*) rest=${a#*://} ;;
    *) return 0 ;;
  esac
  auth=${rest%%[/?#]*}
  case "$auth" in ''|*@*) return 0 ;; esac

  if [ "${auth#\[}" != "$auth" ]; then
    # An IPv6 literal: [..] then an optional :port. Only [::1] is this machine.
    case "$auth" in *\]*) ;; *) return 0 ;; esac
    inner=${auth#\[}; inner=${inner%%\]*}
    port=${auth#*\]}
    [ -n "$inner" ] || return 0
    case "$inner" in *[!0-9A-Fa-f:.]*) return 0 ;; esac
    host=$inner
  else
    host=${auth%%:*}
    port=${auth#"$host"}
    case "$host" in ''|*[!A-Za-z0-9.-]*) return 0 ;; esac
  fi
  case "$port" in
    '') ;;
    :*) case "${port#:}" in ''|*[!0-9]*) return 0 ;; esac ;;
    *) return 0 ;;
  esac

  FF_CACHE_ROUTE=lan
  case "$host" in
    ::1) FF_CACHE_ROUTE=local; return 0 ;;
    [Ll][Oo][Cc][Aa][Ll][Hh][Oo][Ss][Tt]) FF_CACHE_ROUTE=local; return 0 ;;
    127.*.*.*) ;;
    *) return 0 ;;
  esac
  # 127.a.b.c with every part a plain decimal number up to 255; 127.0.0.1.evil.com and the like are hosts.
  o1=${host%%.*}; rest=${host#*.}
  o2=${rest%%.*}; rest=${rest#*.}
  o3=${rest%%.*}; o4=${rest#*.}
  [ "$o1" = 127 ] || return 0
  for o in "$o2" "$o3" "$o4"; do
    case "$o" in ''|*[!0-9]*) return 0 ;; esac
    [ "${#o}" -le 3 ] && [ "$((10#$o))" -le 255 ] || return 0
  done
  FF_CACHE_ROUTE=local
  return 0
}
