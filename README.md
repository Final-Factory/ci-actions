# ci-actions

Final Factory's portable CI steps. A job written with these runs unchanged on the FFBox build
server's runners (`ffgithubrunners`), on GitHub's hosted runners, or on any other self-hosted
machine. Which one is the `runs-on` line alone.

```yaml
jobs:
  checks:
    runs-on: ${{ vars.FF_LINUX_RUNNER || 'ffgithubrunners' }}
    steps:
      - uses: Final-Factory/ci-actions/checkout@v1
      - uses: Final-Factory/ci-actions/setup@v1
        with: { node: '24', gitleaks: 8.30.1 }
      - run: npm ci && npm test
      - uses: Final-Factory/ci-actions/upload@v1
        if: failure()
        with: { name: report, path: report }
```

| Action | On FFBox | Anywhere else |
|---|---|---|
| `checkout` (`fetch-depth`, `ref`, `clean`) | asks the host to bring its mirror of the repository up to this commit and points git at it, then `actions/checkout` | `actions/checkout` |
| `setup` (`node`, `gitleaks`, `shellcheck`) | checks the image has each at the version asked for; a missing one fails, naming the line of ffbox `scripts/Dockerfile` to bump | uses what the runner has at that version, installs the rest: `actions/setup-node`, gitleaks from its release (checked against the release's checksums file), shellcheck from apt or brew |
| `playwright` (`browsers`, `working-directory`, `with-deps`) | checks the baked browsers are for this `@playwright/test`; a mismatch fails, naming the line to bump | `npx playwright install [--with-deps] <browsers>` |
| `upload` (`name`, `path`, `retention-days`) | `ffbox-handoff`: hands the zip and the job's own credential to the host, which uploads it | `actions/upload-artifact` |
| `workspace` (`verb`, `scope`, `branch`, `fallback`, `target`, `exclude`, `server`) | `restore` (before `checkout`, which keeps `clean: false`): unpacks the newest cache entry the host mounted for this pool, trying the job's branch, its pull request's base, then `fallback`; `save` (at the end): offers the workspace as `<branch>@<scope>.tar`, which the host keeps only from the repository's own `rebuild-caches.yml` on its default branch. The work and the branch key are the image's `/opt/ffghr/ffghr-workspace.sh`, one script for every repository (`scripts/ffbox-workspace.sh`). Only on the host's folder route (see "Which cache a job uses"); a network cache address makes it do nothing | nothing (a cold job) |
| `rust-cache` (`verb`, `server`, `local-dir`, `local-gb`, `basedirs`, `upload-seconds`) | nothing: FFBox jobs use the host's folder cache, whose workspace entry already holds the warm target directory | `start`: sccache in front of rustc, with a local disk cache and the shared compile cache server when the machine can reach it; `stop`: prints its hits and misses and, on a push to `main`, uploads the entries the job built and copies them into the machine's folder. See below |

**A pull request merged before its jobs start.** GitHub deletes the test merge (`refs/pull/N/merge`) once a pull request
is merged or closed, so on FFBox a job still queued cannot fetch it. `checkout` then tests the pull request's head commit
instead, with a warning (`scripts/ffbox-mirror.sh`). A job that reads the merge itself (`git diff HEAD^1..HEAD`, as
ff-factory's vm-scripts plan does) sees only the head's last commit then; the push run on the base branch covers the
merge.

An FFBox runner is recognised by `FFGHR_GIT_MIRROR`, which only the FFBox host sets when it starts
the container. Each action but `rust-cache` has an output `ffbox`: `true` when the host's folder cache is used (an FFBox
runner on the `local` route), `false` otherwise, including an FFBox runner given a network (LAN) cache address, where the
host workspace cache is off (see "Which cache a job uses").

## The shared Rust compile cache (`rust-cache`)

```yaml
permissions:
  contents: read
  id-token: write      # a push to main proves itself to the cache server at `stop`; pull requests do not need it
jobs:
  build:
    runs-on: ${{ vars.FF_LINUX_RUNNER || 'ffgithubrunners' }}
    steps:
      - uses: Final-Factory/ci-actions/checkout@v1
      - uses: Final-Factory/ci-actions/rust-cache@v1
        with: { verb: start }
      - run: cargo build --locked
        env:
          CARGO_INCREMENTAL: 0   # incremental compiles of workspace crates are not cached by sccache
      - uses: Final-Factory/ci-actions/rust-cache@v1
        if: always()
        with: { verb: stop }
```

`start` (before the first `cargo` step) puts [sccache](https://github.com/mozilla/sccache) in front of `rustc`: a local
disk cache and, when the machine can reach one, the shared compile cache server (ffbox `ffcompilecache`), which sccache
only ever reads. `stop` (at the end) prints the hits, misses and errors, stops sccache and, on a push to `main`, uploads
the entries the job added. It must run with `if: always()`, and on a writing job the workflow needs
`permissions: id-token: write`, or nothing is uploaded. Neither verb ever fails a job for a cache; only an unknown `verb`
does. Set `CARGO_INCREMENTAL=0` for the build: sccache does not cache incremental compiles, so without it the workspace's
own crates are never cached. Keep the build's `CARGO_*` environment equal to the other side of the shared cache: sccache
0.20.1 hashes every `CARGO_*` variable into its keys, so a job and a slot that differ in any of them never hit each other
(one review measured 0 of 13 hits because `CARGO_HOME` was set on one side only). The slot set is `CARGO_HOME` and
`CARGO_PROFILE_DEV_DEBUG=line-tables-only`; `start` exports `CARGO_HOME` itself (see below), and a caller sets the rest
(`CARGO_PROFILE_DEV_DEBUG` and any other `CARGO_*`) the same as the slots do, or the slots will not hit.

| Input | |
|---|---|
| `verb` | `start` or `stop`. Required |
| `server` | The shared cache, `http://host:port`. Empty: `FF_COMPILE_CACHE_URL`, from the runner's environment or the machine's config file (below). Neither: no shared cache. Nothing in this repository or in a workflow names an address, so a second cache on another network is a change to that machine's config, not to a workflow |
| `local-dir` | The local cache folder. Empty: `FF_COMPILE_CACHE_DIR` (environment or the machine's config file); neither: no local cache |
| `local-gb` | The local cache's size limit in GB. Empty: `FF_COMPILE_CACHE_GB` (environment or the machine's config file), else 10 |
| `upload-seconds` | The most time `stop` may spend uploading, in seconds. Default 120 |
| `basedirs` | More folders to treat as the root of a path, one per line. The workspace, `CARGO_HOME` and the runner's temp folder are always in, so the same crate at another path is the same cache key |

### Which cache a job uses

The cache address picks the route, the same way for `rust-cache` and `workspace` (`scripts/cache-route.sh`, tested by
`scripts/test-cache-route.sh`). The address is the `server` input, else `FF_COMPILE_CACHE_URL` (the runner's environment, else the machine's config file below).

| Route | The address | What it means |
|---|---|---|
| `local` | `localhost`, `127.a.b.c` or `[::1]`, any port, either scheme. **FFBox passes its runners a localhost address.** Also no address at all while `FFGHR_GIT_MIRROR` is set, so an FFBox runner not yet given one keeps today's behaviour | The cache is a folder on this machine: the host's. `workspace` restores and saves as it always has (a direct folder lookup and copy, no HTTP). `rust-cache` prints that the job uses the host's folder cache, whose workspace entry already holds the warm target directory, and does nothing more: no probe, no HTTP |
| `lan` | any other `http(s)` address | A cache server across the network. `rust-cache` probes it, then uses it over WebDAV. `workspace` does nothing: whole workspaces are not served over the LAN |
| `none` | no address (and no `FFGHR_GIT_MIRROR`), or one this refuses | `rust-cache` uses the local disk alone, or nothing. `workspace` does nothing |

An address is refused (`none`) rather than guessed at when it is not `http(s)`, has a space, control character or `\` in
it, a `user@` part, a port that is not digits, or a host with anything but letters, digits, `.` and `-`: parsers disagree
about where the host starts in `http://127.0.0.1@evil`, so it is never taken for the local machine. Look-alikes such as
`127.0.0.1.evil.com` and `localhost.example` are network hosts (`lan`), never `local`. A machine that runs a cache server on
its own loopback is `local` too, so `rust-cache` does nothing there: point it at the machine's network address instead.

`FF_SCCACHE` (also from the machine's config) is the sccache to run, else the one on `PATH`; with neither, `start` does nothing.

**The machine's config file.** FF Factory's daemon keeps one file in each runner's work folder, `<work folder>/.ff-compile-cache.env`
(the work folder is the parent of `RUNNER_TEMP`, so `V:\ffw\r1\_work` for a `RUNNER_TEMP` of `V:\ffw\r1\_work\_temp`), with
`KEY=value` lines for `FF_COMPILE_CACHE_URL`, `FF_COMPILE_CACHE_DIR`, `FF_COMPILE_CACHE_GB`, `FF_COMPILE_CACHE_FENCE` (Linux), `FF_SCCACHE` and `FF_SCCACHE_PORT`.
`rust-cache` and `workspace` both read it first (`scripts/machine-config.sh`), so they see the same address and pick the same
route, a change applies to the next job, and nothing on the runner is restarted. It is parsed, never sourced: only those five
names are taken. A value is taken literally: no quote stripping (`"x"` keeps its quotes), a `$(...)` in it is text and is not
run. A line with no value, a value with a control character (a tab or a stray CR as much as a line break) and any line that is
not exactly `NAME=value` (spaces around the `=`, a comment, `export`) are skipped. If a name is on two lines, the first one
with a value wins. A name the runner's environment already has is left alone, empty too, so an explicit variable, an action
input and `FF_COMPILE_CACHE_URL=` (the way to opt out of the shared cache) win over the file. On Git Bash the Windows `RUNNER_TEMP` is converted with
`cygpath -u` (else its backslashes become slashes). A missing or unreadable file is silent and means no machine config.

- **FFBox runners do nothing.** Their address is a localhost one (route `local`), so they keep using the host's folder
  cache through `workspace`, and get no slower. A LAN address on an FFBox runner, in `server:` or in `FF_COMPILE_CACHE_URL`,
  turns the host workspace cache off: `workspace` does nothing (`ffbox=false`) and `rust-cache` uses the network cache.
- **A machine off the cache's network builds as it always did.** On the `lan` route `start` makes two short probes (curl, no retry, 1 second
  to connect, one shared deadline of 3 seconds): `$server/v1/health` (2 at most), then a `GET` of `$server/cache/<prefix>/.sccache_check`, the file
  sccache itself reads when it checks a WebDAV level (a 2xx or 404 is a working store). An unreachable, refusing or stalled
  server costs the job at most 3 seconds, then it carries on with the local cache alone, or none.
  sccache's own check is switched off (`SCCACHE_SKIP_CACHE_CHECK=true`): in 0.20.1 it runs again after every cache miss,
  read-only included, as a `GET` with no timeout, so a server that stalled it would hang the build. The probe stands in for it, once, at start.
- **sccache never writes to the network.** It always runs with `SCCACHE_WEBDAV_RW_MODE=READ_ONLY` and no token, because
  sccache 0.20.1 waits for a cache write before it answers and its WebDAV client has no timeout: a server that stalls
  a PUT would hang the cargo build (`SCCACHE_CACHE_READ_TIMEOUT_SECS` covers reads only, and `ignore` ignores errors, not
  hangs). Nothing secret is in `GITHUB_ENV` or in the sccache server's environment.
- **Only a push to `main` writes the shared server** (the event is `push` and the ref is `refs/heads/main`, whatever the
  repository's default branch is; the server grants writes to nothing else). **Every job writes the machine's local folder**
  (`FF_COMPILE_CACHE_DIR`, w8290, lothsahn: "Accept the risk, let every build write to it"): every job but a push to `main`
  reads and writes it directly, `READ_WRITE`, and the server read-only. Its sccache server never evicts there (its cap is
  `1000000G`): sccache's own eviction deletes by the path it indexed at the first compile, through any link a worker swaps
  in later (review w8290), so `stop` holds the folder to `local-gb` instead, with the same trim as the copy below
  (`the machine's cache folder ... held to N GB: evicted X`). The folder may pass `local-gb` while jobs run. The accepted
  risk: a tampered build can plant an entry that later builds on that machine reuse. A machine folder that is itself a link
  (a trailing slash does not hide one) is not used.
  **Every process that touches the machine folder runs in a write fence (w8297)**, since a worker on an FF Factory machine
  may plant a link in it: the sccache server, the copy and the trim may write only the machine folder and the job's own
  folders (its temp folders, workspace and target). On Linux the fence is FF Factory's Landlock script, named by the
  machine's config file (`FF_COMPILE_CACHE_FENCE`); a Linux runner without it, or where it does not hold, does not use
  the machine folder (nor does a system other than Linux, macOS or Windows). On macOS it is `sandbox-exec`. Before the
  server starts on the folder, a sweep inside the fence removes every link and hard-linked file in it; a sweep that does
  not finish, or a folder that moved or kept a link, sends the job to its own folder instead. A job whose temp folder,
  workspace or target is `/`, the home folder or holds the machine folder does not use it either. Windows has no fence:
  see FF Factory's docs/ffu-sandboxes.md "The compile cache" (w8297; the route stays open within the risk lothsahn accepted in w8219, and no request for a Windows runner fence is open).
  Pull request code runs as the same user on the same runner, so the machine folder is something a pull request can
  fill, and a push to `main` must not publish what is in it: nothing a pull request leaves in the machine folder is
  uploaded. (Processes of the same user can still tamper with the job's own folder and with the sccache binary, as they can
  with the toolchain; this keeps a pull request's leftovers out of the shared cache, it is not a sandbox.) A writing job therefore does not read it: its local level is a
  fresh folder of its own under `RUNNER_TEMP` (`sccache-job-cache`, emptied at start, capped by `local-gb`), read-write,
  with the server read-only behind it. The upload is `stop`'s, and it is from that folder alone: it exchanges
  the job's GitHub OIDC token (audience `ffcompilecache`; the `ACTIONS_ID_TOKEN_REQUEST_*` variables exist in every step of
  a job with `id-token: write`) at `$server/v1/token` for a short-lived write token, masks both tokens, and keeps them
  off every command line (curl reads its config from stdin). It then uploads every file in the folder,
  sccache's `<dir>/<k0>/<k1>/<key>` to the server's `<prefix>/<k0>/<k1>/<k2>/<key>` (`k2` is the key's third
  character), each with its own `curl --connect-timeout 2 --max-time 30`. A file over 256 MiB is skipped, and so is one the
  server already has (a `HEAD` first, for every entry from one curl process: with both levels, sccache copies a shared hit into the
  local disk, and it would otherwise be sent back). Before any of that `stop` probes `$server/v1/health` (1 s to connect, 2 in all) and uploads
  nothing if it does not answer; the upload ends at the first curl exit 7 (cannot connect) or 28 (timed out), so a server that
  went away costs seconds, not one timeout per entry. Three other failures in a row also end it, and the whole upload has the time limit
  `upload-seconds` (default 120). `stop` prints `uploaded, skipped, failed` counts and the seconds. Without `id-token: write`, or if the
  server refuses the token, nothing is uploaded and the log says so. A job that does not run `stop` (or runs it without
  `if: always()` and fails earlier) uploads nothing.
  After the upload, `stop` copies the folder's entries into the machine folder (a local `cp`, an existing entry is kept,
  120 seconds at most, never failing the job), so pull requests on this machine hit what the push built, and a machine
  that cannot reach the server (no upload) still builds its pull requests from a warm local cache. Each file is copied to
  `<k0>/<k1>/.sccachetmp-<key>-<pid>-<random>`, from inside that folder and only when every step to it is a real folder
  (a link there counts the entry as failed), opened with noclobber under a random name, and renamed over the key when whole (`mv -fT`, BSD `mv -fh`: a rename
  replaces a link at the key and never follows it; w8297), and counted only when the temp name is gone (sccache removes that prefix itself, and never reads it as an
  entry), so a killed copy leaves no half entry under a key. Then the copy holds the machine folder to `local-gb`: stray temp
  files over an hour old go, then the oldest entries by modification time until it is under the limit. The trim lists
  only sccache's entry layout (`<k0>/<k1>/<64-hex key>` and `preprocessor/<k0>/<k1>/<key>`) with a `find` run from inside
  the folder that follows no link, and deletes each file from inside its own folder, so no link in the folder and no name with a
  newline in it takes a delete outside. These are checks, not locks: where a worker can write the folder (shared_lock off
  or warn on FF Factory machines), one that swaps a link in and out while the copy or trim runs can still redirect one
  (review w8290, measured: 10 times in 16,595), as it can sccache's own writes; on macOS and Linux the write fence above keeps any such
  redirect inside the machine folder and the job's own folders (w8297). Where the folder is locked to workers, nothing in it changes under the trim but the jobs' own servers.
  Two more effects of several servers on one folder: a server that starts deletes every `.sccachetmp*` file in the
  folder, so a copy running then loses those entries (counted failed), and a read-only server's hits do not refresh an
  entry's time, so entries only locked slots hit are evicted first. A `local-gb` of 0 or one that is not a number trims nothing.
- **A shared cache that stops answering mid-job is dropped (the breaker).** A server that passed `start` and then stalls would
  cost every uncached crate `SCCACHE_CACHE_READ_TIMEOUT_SECS` (3 s) on the build's critical path. So `start` also launches a small
  background loop under the job (`nohup`-style, off the step's output, its pid in `RUNNER_TEMP/sccache-breaker.pid`, ended by
  `stop`) that probes `$server/v1/health` every 5 seconds (1 s to connect, 2 in all). After 2 failures in a row it writes
  `sccache-breaker.tripped` and restarts the job's sccache server on the same port with the same mode and limit, on the
  same folder only after a fresh sweep of the machine folder succeeds (else on the job's own folder, w8297), without the WebDAV and multi-level settings and the read timeout; clients in flight fall back to local compiles
  (a stopped server does not fail a build). If the sccache server on the port is not shown to be this job's, it is left alone.
  `stop` then says the breaker tripped and uploads nothing, and still copies to the machine folder. Never fails the job.
- **Keys never cross repositories.** `SCCACHE_WEBDAV_KEY_PREFIX` is `<owner>_<repo>` of the job's repository.
- **A server this job did not start is never stopped.** If anything accepts a connection on the sccache port at `start`
  (another runner's server, one a killed job left behind), the cache is off for the job: `RUSTC_WRAPPER` is cleared with one
  log line, and nothing is stopped or reconfigured. `start` records that it started its server by setting `FF_RUST_CACHE_ON=1`
  in `GITHUB_ENV`; `stop` stops the server and prints the stats only then. `SCCACHE_IDLE_TIMEOUT` is 1800 seconds, so a server
  a killed job left behind goes away by itself, and a client that finds its server gone (idled out in a long gap) starts a new one
  with the client's own environment, which holds every `SCCACHE_*` setting.

On Windows the paths `start` writes to `GITHUB_ENV` (`SCCACHE_DIR`, `SCCACHE_ERROR_LOG`, the wrapper and the copy target) are
converted with `cygpath -m` when it exists. When a time limit kills a call, it also runs `taskkill //F //T` on the
process's Windows pid (from `/proc/<pid>/winpid`), because a bash kill does not reach a native child there. **The Windows
paths (`cygpath`, `taskkill`) are written from the documentation and are not verified on Windows.**
`start` sets, for the later steps and for the sccache server it starts: `RUSTC_WRAPPER`, `SCCACHE_DIR`,
`SCCACHE_CACHE_SIZE` (`local-gb` for a push to `main`'s own folder, `1000000G` on the machine folder), `SCCACHE_LOCAL_RW_MODE` (`READ_WRITE`, w8290), `SCCACHE_WEBDAV_ENDPOINT` (`$server/cache`, no trailing slash), `SCCACHE_WEBDAV_KEY_PREFIX`, `SCCACHE_WEBDAV_RW_MODE` (always `READ_ONLY`),
`SCCACHE_WEBDAV_DISABLE_CREATE_DIR`, `SCCACHE_SKIP_CACHE_CHECK`, `SCCACHE_CACHE_READ_TIMEOUT_SECS=3` (a stalled cache read stops holding a compile for a minute; only with a shared cache),
`SCCACHE_BASEDIRS` (separated by `;` on Windows, `:` elsewhere), and `CARGO_HOME` (its value when set, else `$HOME/.cargo`, in the
Windows form from `cygpath -w` there; always exported, and always one of the base directories),
`SCCACHE_SERVER_PORT` (the runner's `FF_SCCACHE_PORT` when the machine's config sets one, which is how two runners on one machine
get different servers; else 4300 plus a hash of the runner's name modulo 500, which can collide, and then the second job finds the port held and builds without a cache), `SCCACHE_IDLE_TIMEOUT=1800` and `SCCACHE_ERROR_LOG`. When both the disk and the server are on, also
`SCCACHE_MULTILEVEL_CHAIN=disk,webdav` and `SCCACHE_MULTILEVEL_WRITE_ERROR_POLICY=ignore`; with one level they are left unset
(sccache 0.20.1 takes a one-entry chain, but it behaves as the plain setting, and the plain read-only modes work). Whether the server started is the exit status of `sccache --start-server` (`--show-stats` exits 0 with zero stats when no
server runs, so it proves nothing). If it fails (a broken sccache, or a start that times out), `RUSTC_WRAPPER` is cleared in `GITHUB_ENV` and
the server is stopped (only when its own `--show-stats --stats-format=json` report shows it is this job's, by its folder or its base directories; another's, or one that does not answer, is left alone), so cargo runs `rustc` itself. A server that answers the health probe but not the storage read, or one that answers 503 on the
storage read, is not used at all (`start` does not get as far as sccache), so a job never starts with a store that fails;
a store that fails later is ignored while the disk level is on (`ignore`), and is a plain miss in a read-only chain.
Every call of sccache has a time limit, 15 s for `--start-server` (sccache itself gives up after 10 s) and 5 s
for the others, and `stats` goes to a file and is read from there rather than through a pipe, so the limit can kill it. `scripts/rust-cache.sh` is the implementation; `scripts/test-rust-cache.sh` tests it offline
against a fake sccache, a fake curl and a listener for the held-port case. `scripts/test-rust-cache-real.sh` runs it with the real
sccache 0.20.1 and rustc against `scripts/fake-webdav.py` (a fake cache server on the runner's network address): a push to
`main`, then pull requests, then a server that stops answering; the `rust-cache with the real sccache` job of `test.yml`
runs it on Linux and macOS.

## Rules for changing this repository

- **Pin every `uses:` by full commit id, from an owner on the FFBox host's `action_cache_owners`
  (`actions`, `Final-Factory`).** An FFBox container cannot download actions. The host archives every
  branch and tag commit of this repository, and every third-party action its `action.yml` files pin by
  commit, into the cache the runner reads (ffbox `scripts/actioncache.py`). A tag or another owner is
  refused there and fails the job at "Set up job". `scripts/check-pins.sh` checks both, in CI.
- **Callers pin a major version, `@v1`.** The runner resolves the tag to its commit and finds that
  commit in the FFBox host's cache, which archives every branch and tag commit of this repository
  (the newest 300) about a minute after it is pushed. To release a change: push it to `main`, wait
  for this repository's tests to pass and about a minute for the host, then move the tag:
  `git tag -f v1 <commit> && git push -f origin v1`. Moving it before the host has the commit fails
  FFBox jobs at "Set up job" for that minute. A change that breaks a caller is `v2`, and callers
  move to it themselves. Pinning `@main` also works, with every push live at once.
- **`ffbox-handoff` is pinned by commit inside `upload`.** In a composite action `./` means the job's
  workspace, not this repository, so changing it takes two commits: the change, then the pin.
- **This repository is public.** A public repository's workflows can use its actions; nothing here is
  secret.
- A repository whose jobs run on FFBox must be on the host's `extra_mirrors` (ffbox `config.md`), or
  the host refuses to mirror it and `checkout` fails there.

## Choosing where a job runs

| | FFBox (`ffgithubrunners`) | GitHub-hosted (`ubuntu-latest`, ...) | Another self-hosted machine |
|---|---|---|---|
| **Cost** | no per-minute charge; the box's power and its capacity, shared with the game's builds and agent runs (`githubrunner.pool.max` jobs at once, 8 today) | **free for public repositories** on standard runners. Private: per minute from January 2026, Linux $0.006, Windows $0.010, macOS $0.062, after the plan's included minutes | no per-minute charge (GitHub postponed its announced $0.002/min self-hosted fee indefinitely; public repositories were always exempt); the machine and its upkeep |
| **Egress** | fenced: the npm registry, Unity and GitHub's Actions service only; never `github.com` or `api.github.com` | open | whatever the machine allows |
| **Isolation** | a fresh container per job, every capability dropped, single-use registration | a fresh VM per job | **persistent unless you make it otherwise**: one job's files, processes and credentials are there for the next |
| **Tools** | baked into the image (`setup` checks the versions); no `sudo` | installed per job; `sudo` | as installed |
| **Who can land a job** | any org repository naming `ffgithubrunners` (or `self-hosted`, which these runners also carry today); fork pull requests are refused by a job-started hook | anyone, in their own VM | any org repository naming its labels, **including fork pull requests on a public repository** unless the repository requires approval |

**Security, for a self-hosted runner and a public repository.** GitHub recommends against self-hosted
runners for public repositories: a fork's pull request can run arbitrary code on the machine. FFBox
is built for it (single-use containers, the fence, the fork guard, no secret in any job). Before
pointing a public repository's jobs at any other self-hosted machine: require approval for outside
contributors (Settings, Actions, General), use single-use (`--ephemeral` or JIT) registrations, give
the runner its own labels (a bare `self-hosted` reaches every runner in the organisation that kept
the default labels), and keep secrets out of jobs that a pull request can trigger.

**Visual baselines differ by runner.** Screenshot tests compare against images rendered on one
machine's fonts. A job moved between FFBox and GitHub's runners needs its baselines rendered again.
