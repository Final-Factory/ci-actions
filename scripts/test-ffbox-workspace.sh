#!/usr/bin/env bash
# test-ffbox-workspace.sh -- ffbox-workspace.sh against a fake FFBox image script. Offline.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
pass=0 fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "  ok   $1"; else fail=$((fail + 1)); echo "  FAIL $1: got [$2], want [$3]"; fi; }

# The fake image script: branch-key turns / into _2f (enough of the real key for these cases); restore
# and save log their arguments, one per line, after the verb.
cat > "$tmp/ws" <<'FAKE'
#!/usr/bin/env bash
case "$1" in
  branch-key) printf '%s\n' "${2//\//_2f}" ;;
  restore|save) shift; printf '%s\n' "$@" > "$TMPD/args.$VERBSEEN"; ;;
  *) exit 2 ;;
esac
FAKE
chmod +x "$tmp/ws"

run() {   # env assignments... ; prints the script's exit status
  : > "$tmp/out"; rm -f "$tmp"/args.*
  env TMPD="$tmp" VERBSEEN=x FFGHR_WORKSPACE="$tmp/ws" GITHUB_OUTPUT="$tmp/out" "$@" "$here/ffbox-workspace.sh" > "$tmp/log" 2>&1
  echo $?
}
out() { sed -n "s/^$1=//p" "$tmp/out"; }
args() { tr '\n' ' ' 2>/dev/null < "$tmp/args.x" | sed 's/ $//'; }

echo "caller mistakes"
check "an unknown verb fails" "$(run VERB=keep SCOPE=s FFGHR_GIT_MIRROR=git://m/x.git)" 2
check "no scope fails" "$(run VERB=restore FFGHR_GIT_MIRROR=git://m/x.git)" 2

echo "not FFBox"
check "exits 0" "$(run VERB=restore SCOPE=s FFGHR_GIT_MIRROR= REF_NAME=main)" 0
check "says ffbox=false" "$(out ffbox)" false
check "runs nothing" "$(args)" ""

echo "restore, a push"
check "exits 0" "$(run VERB=restore SCOPE=ffu-check FFGHR_GIT_MIRROR=git://m/x.git REF_NAME=main FALLBACK=main)" 0
check "says ffbox=true" "$(out ffbox)" true
check "and the branch key" "$(out branch)" main
check "the job's own branch, once" "$(args)" "ffu-check main"

echo "restore, a pull request"
run VERB=restore SCOPE=6000.3.19f1 FFGHR_GIT_MIRROR=git://m/x.git REF_NAME=77/merge HEAD_REF=fix/a BASE_REF=master \
    FALLBACK="master develop" TARGET=win64 >/dev/null
check "its head branch, its base, then the fallbacks, keyed and once each" "$(args)" \
    "--target win64 6000.3.19f1 fix_2fa master develop"
check "the key is the head branch's" "$(out branch)" fix_2fa

echo "restore, a branch named by the caller"
run VERB=restore SCOPE=s FFGHR_GIT_MIRROR=git://m/x.git REF_NAME=main HEAD_REF=x BASE_REF=y BRANCH=release/1 FALLBACK=main >/dev/null
check "that branch, then the fallbacks; not the pull request's base" "$(args)" "s release_2f1 main"

echo "save"
check "exits 0" "$(run VERB=save SCOPE=ffu-check FFGHR_GIT_MIRROR=git://m/x.git REF_NAME=main \
    EXCLUDE=$'./target/tmp\n\n./target/debug/incremental')" 0
check "names <key>@<scope>.tar, with each exclude" "$(args)" \
    "main@ffu-check.tar --exclude=./target/tmp --exclude=./target/debug/incremental"
run VERB=save SCOPE=s FFGHR_GIT_MIRROR=git://m/x.git REF_NAME=main >/dev/null
check "no excludes: the name alone" "$(args)" "main@s.tar"

echo "the route, by the cache address (w7864)"
M=git://m/x.git
check "a localhost address on FFBox: the host's folder cache" "$(run VERB=restore SCOPE=s FFGHR_GIT_MIRROR=$M REF_NAME=main SERVER=http://127.0.0.1:8791 FF_COMPILE_CACHE_URL=)" 0
check "  ffbox=true" "$(out ffbox)" true
check "  and it restores" "$(args)" "s main"
run VERB=save SCOPE=s FFGHR_GIT_MIRROR=$M REF_NAME=main SERVER=http://localhost FF_COMPILE_CACHE_URL= >/dev/null
check "  and saves" "$(args)" "main@s.tar"
run VERB=restore SCOPE=s FFGHR_GIT_MIRROR=$M REF_NAME=main SERVER= FF_COMPILE_CACHE_URL='http://[::1]:8791' >/dev/null
check "the runner's FF_COMPILE_CACHE_URL when the input is empty" "$(out ffbox) $(args)" "true s main"
for a in http://192.168.51.250:8791 https://cache.lan http://127.0.0.1.evil.com http://localhost.example 'http://user@127.0.0.1@evil' ftp://localhost; do
  check "FFBox with $a: exits 0" "$(run VERB=restore SCOPE=s FFGHR_GIT_MIRROR=$M REF_NAME=main SERVER="$a" FF_COMPILE_CACHE_URL=)" 0
  check "  says ffbox=false" "$(out ffbox)" false
  check "  runs nothing" "$(args)" ""
done
run VERB=save SCOPE=s FFGHR_GIT_MIRROR=$M REF_NAME=main SERVER=http://192.168.51.250:8791 FF_COMPILE_CACHE_URL= >/dev/null
check "a network address: save does nothing either" "$(out ffbox) [$(args)]" "false []"
run VERB=restore SCOPE=s FFGHR_GIT_MIRROR=$M REF_NAME=main SERVER=http://192.168.51.250:8791 FF_COMPILE_CACHE_URL=http://127.0.0.1:1 >/dev/null
check "the input beats the runner's address" "$(out ffbox)" false
run VERB=restore SCOPE=s FFGHR_GIT_MIRROR=$M REF_NAME=main SERVER= FF_COMPILE_CACHE_URL=http://192.168.51.250:8791 >/dev/null
check "a network address from the runner's config: nothing" "$(out ffbox) [$(args)]" "false []"
run VERB=restore SCOPE=s FFGHR_GIT_MIRROR= REF_NAME=main SERVER=http://127.0.0.1:8791 FF_COMPILE_CACHE_URL= >/dev/null
check "a localhost address off FFBox (no mirror variable): nothing, as ever" "$(out ffbox) [$(args)]" "false []"
check "the caller's mistakes still fail first" "$(run VERB=keep SCOPE=s FFGHR_GIT_MIRROR=$M SERVER=http://192.168.51.250:8791)" 2

echo "the machine's config file (w7864): workspace and rust-cache pick the same route from it"
# RUNNER_TEMP is <work folder>/_temp; the daemon's file is in the work folder. A fake curl logs the probe rust-cache makes of
# a network address; a localhost address is never probed.
mkdir -p "$tmp/work/_temp" "$tmp/fbin"
# shellcheck disable=SC2016  # the fake script expands its own variables
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "${!#}" >> "$TMPD/curl.log"\nexit 7\n' > "$tmp/fbin/curl"; chmod +x "$tmp/fbin/curl"
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/fbin/sccache"; chmod +x "$tmp/fbin/sccache"   # rust-cache stops early without one
F=$tmp/work/.ff-compile-cache.env
unset FF_COMPILE_CACHE_URL FF_COMPILE_CACHE_DIR FF_COMPILE_CACHE_GB FF_SCCACHE FF_SCCACHE_PORT   # the machine running the tests
both() {   # env assignments... ; workspace's ffbox output and the address rust-cache probed ("-" none)
  rm -f "$tmp/curl.log"; : > "$tmp/genv"
  run VERB=restore SCOPE=s FFGHR_GIT_MIRROR=$M REF_NAME=main RUNNER_TEMP="$tmp/work/_temp" "$@" >/dev/null
  env TMPD="$tmp" GITHUB_ENV="$tmp/genv" RUNNER_TEMP="$tmp/work/_temp" FFGHR_GIT_MIRROR=$M VERB=start GITHUB_REPOSITORY=o/r PATH="$tmp/fbin:/usr/bin:/bin" "$@" \
      "$here/rust-cache.sh" > "$tmp/rc.log" 2>&1
  printf '%s %s' "$(out ffbox)" "$(head -n 1 "$tmp/curl.log" 2>/dev/null || echo -)"
}
printf 'FF_COMPILE_CACHE_URL=http://192.168.51.250:8791\nFF_COMPILE_CACHE_DIR=%s\n' "$tmp/c" > "$F"
check "a network address only in the file: lan for both (workspace: ffbox=false; rust-cache probes it)" "$(both 2>/dev/null)" "false http://192.168.51.250:8791/v1/health"
rm -f "$tmp/curl.log"
printf 'FF_COMPILE_CACHE_URL=http://127.0.0.1:8791\nFF_COMPILE_CACHE_DIR=%s\n' "$tmp/c" > "$F"
check "a localhost address only in the file: local for both (ffbox=true; no probe)" "$(both 2>/dev/null)" "true -"
rm -f "$F"
check "no file and no address: local for both (as before)" "$(both 2>/dev/null)" "true -"
printf 'FF_COMPILE_CACHE_URL=http://192.168.51.250:8791\n' > "$F"
check "an explicit empty address beats the file for both: local" "$(both FF_COMPILE_CACHE_URL= 2>/dev/null)" "true -"
check "the environment's own address beats the file for both" "$(both FF_COMPILE_CACHE_URL=http://127.0.0.1:1 2>/dev/null)" "true -"
rm -f "$F"

echo "a failing image step never fails the job"
# shellcheck disable=SC2016  # the fake script's own $1, written literally
printf '#!/usr/bin/env bash\n[ "$1" = branch-key ] && { echo main; exit 0; }\nexit 1\n' > "$tmp/ws"
check "restore" "$(run VERB=restore SCOPE=s FFGHR_GIT_MIRROR=git://m/x.git REF_NAME=main)" 0
check "save" "$(run VERB=save SCOPE=s FFGHR_GIT_MIRROR=git://m/x.git REF_NAME=main)" 0
printf '#!/usr/bin/env bash\nexit 2\n' > "$tmp/ws"
check "an image without branch-key: nothing, exit 0" "$(run VERB=restore SCOPE=s FFGHR_GIT_MIRROR=git://m/x.git REF_NAME=main)" 0

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
