#!/usr/bin/env bash
# test-cache-route.sh -- cache-route.sh: which route an address takes. Offline.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$here/cache-route.sh"
pass=0 fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "  ok   $1"; else fail=$((fail + 1)); echo "  FAIL $1: got [$2], want [$3]"; fi; }

route() { FFGHR_GIT_MIRROR=${2:-} ff_cache_route "$1"; echo "$FF_CACHE_ROUTE"; }
M=git://m/x.git

echo "local: this machine"
for a in http://localhost http://localhost:8791 https://localhost:8791/ http://LOCALHOST:1/cache http://LocalHost \
         http://127.0.0.1 http://127.0.0.1:8791 https://127.0.0.1:8791/v1/health http://127.1.2.3:80 http://127.255.255.255 \
         'http://[::1]' 'http://[::1]:8791' 'https://[::1]:8791/x' HTTP://127.0.0.1:8791 'http://127.0.0.1?x=1' 'http://localhost#f'; do
  check "$a" "$(route "$a")" local
  check "$a, on an FFBox runner" "$(route "$a" $M)" local
done

echo "no address"
check "empty: none" "$(route '')" none
check "empty on an FFBox runner: local, so a runner not yet given an address keeps today's behaviour" "$(route '' $M)" local

echo "lan: any other http(s) address"
for a in http://192.168.51.250:8791 https://192.168.51.250 http://cache.lan:8791 http://ffbox:8791/ http://10.0.0.1 \
         http://128.0.0.1 http://126.255.255.255 http://localhost.example http://localhost.example:8791 http://mylocalhost \
         http://localhostx http://127.0.0.1.evil.com http://127.0.0.1.evil.com:8791 http://127.evil.com http://127.0.0.evil \
         http://127.0.0.1x http://127.0.0.256 http://127.0.0.1000 http://127.0.0 http://127.1 http://127.0.0.1.1 \
         http://0127.0.0.1 http://localhost. 'http://[::2]' 'http://[2001:db8::1]:8791' 'http://[::ffff:127.0.0.1]' \
         'http://[0:0:0:0:0:0:0:1]' http://evil.com/127.0.0.1 http://evil.com/localhost 'http://evil.com?h=127.0.0.1' \
         http://evil.com:80/@127.0.0.1; do
  check "$a" "$(route "$a")" lan
done
check "a lan address wins over the FFBox mirror variable" "$(route http://192.168.51.250:8791 $M)" lan

echo "refused (none), never local"
for a in 'http://user@127.0.0.1@evil' 'http://127.0.0.1@evil' 'http://localhost@evil.com' 'http://evil.com@localhost' \
         'http://user:pw@localhost' 'http://127.0.0.1:80@evil' 'http://[::1]@evil' 'http://[::1].evil.com' 'http://[::1]evil' \
         'http://[::1' 'http://::1' 'http://[]' 'http://' 'http:///x' 'http://:8791' 'http://localhost:' 'http://localhost:80a' \
         'http://localhost:8791:1' 'http://127.0.0.1 @evil' 'http://127.0.0.1 evil' $'http://127.0.0.1\n.evil.com' \
         $'http://evil.com\nhttp://127.0.0.1' $'http://127.0.0.1\t' 'http://127.0.0.1\@evil' 'http://127.0.0.1\.evil.com' \
         'http://evil_host' 'http://ex%61mple.com' 'http://127.0.0.1%2eevil.com' \
         ftp://localhost file:///tmp/x localhost 127.0.0.1 localhost:8791 //localhost 'x; touch pwned' ' http://localhost' \
         'http:/localhost' 'http:localhost' 'htp://localhost' 'xhttp://localhost' 'http://[::1]/x@y'; do
  r=$(route "$a")
  # the last one is a path with an @: fine, and local; every other must not be local
  if [ "$a" = 'http://[::1]/x@y' ]; then check "$a" "$r" local; else check "$(printf '%q' "$a")" "$r" none; fi
  r=$(route "$a" $M)
  if [ "$a" = 'http://[::1]/x@y' ]; then :; else check "$(printf '%q' "$a"), on an FFBox runner" "$r" none; fi
done

echo "no subshell and no external command"
# shellcheck disable=SC2030,SC2031  # the subshell is the test: each case starts from its own state
check "ff_cache_route runs in the caller's shell (it sets a variable)" "$(FF_CACHE_ROUTE=x; ff_cache_route http://localhost; echo "$FF_CACHE_ROUTE")" local
# shellcheck disable=SC2031
check "a refusal resets the previous answer" "$(ff_cache_route http://localhost; ff_cache_route 'http://u@localhost'; echo "$FF_CACHE_ROUTE")" none

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
