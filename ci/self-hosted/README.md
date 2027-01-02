# Self-hosted Mac runner

The Apple workflows prefer a self-hosted Mac runner with the label `hc-apple-mini` and fall back
to the GitHub-hosted `xcode-27` runner. `.github/workflows/pick-runner.yml` makes the choice:

| Situation | Runner |
| --- | --- |
| Heartbeat ≤10 min old says online with an iOS 27 runtime, free disk ≥12 GB, actor trusted | self-hosted (waits in its queue when both slots are busy) |
| Heartbeat says offline or missing iOS 27 runtime | `xcode-27` |
| At least 4 jobs per slot already queued or running (the Mac is stuck) | `xcode-27` |
| Pull request from a fork, or without a `run-*` label and not written by the repository owner | `xcode-27` |
| Free disk on the Mac below 12 GB (the heartbeat then reports offline) | `xcode-27` |
| Heartbeat missing, unparsable or older than 10 min (Mac or heartbeat down) | `xcode-27` |
| Actor not trusted (fork pull requests, collaborators) | `xcode-27` |
| Repository variable `RUNNER_PREFERENCE=hosted` | `xcode-27` (kill switch) |
| Repository variable `RUNNER_PREFERENCE=self-hosted` | self-hosted without a heartbeat check (trusted actors only) |

The picker uses no secrets. The heartbeat (`heartbeat.sh`, a LaunchAgent on the Mac running
every 30 s) reads the status of every runner instance on the Mac (see below) with the Mac user's own `gh` login, checks free disk space and that an iOS 27 simulator runtime is installed, and writes the repository
variable `HC_MINI_RUNNER` as `{"online":bool,"busy":bool,"ts":<unix seconds>,"free_gb":<int>,"idle":<int>,"slots":<int>,"sim_ready":bool}` when the value
changes or at least once a minute. It uses about 120 API reads and at most 60 variable writes
per hour. The heartbeat can lag by up to a minute, so two runs may both pick the Mac; the later
one then waits in the runner queue.

Trusted actors are `HC_MINI_TRUSTED_ACTORS` (repository variable, space or comma separated),
defaulting to the repository owner.

A job that already chose the Mac does not fall back when the Mac dies afterwards. To recover, set the
repository variable `RUNNER_PREFERENCE=hosted`, cancel the run and re-run **all** jobs (re-running only
the failed ones keeps the old choice); delete the variable once the Mac is back.

## Security boundary

Runner selection in the workflow is not a security control: a fork pull request can rewrite
`runs-on`. The runner itself refuses such jobs through `job-started.sh`, which only accepts
`push`, `workflow_dispatch`, `schedule`, and `pull_request` events whose head repository is this
repository, started by an actor listed in `HC_TRUSTED_ACTORS` (runner `.env`, default
`flipped0119`). Keep that hook installed.

Collaborators with write access are refused as well: job code runs as the Mac user, which also
holds the `gh` login the heartbeat uses, so anyone whose code runs there could read that login.
The check is on who started the run, not on who wrote the code: a trusted actor who re-runs a
workflow, reopens a pull request, edits its description (this starts a run too) or dispatches a workflow on someone else's branch runs that
code on the Mac. Trusted actors are therefore the gatekeepers; only do that for code you have
read. Third-party actions are pinned to commit SHAs for the same reason. To open the Mac to more
people, run the runner as a separate macOS user without the `gh` login and keep the heartbeat
under the main user.

Release workflows (TestFlight, macOS release) resolve Swift packages into a per-job directory
instead of the package cache shared with pull-request jobs, and the TestFlight upload runs with
a per-job `HOME`.

## TestFlight on the self-hosted Mac

TestFlight uses the self-hosted runner only when the repository variable
`TESTFLIGHT_SELF_HOSTED` is `true`. Before enabling it, provision the reusable development
certificate (`ruby ci/provision_reusable_dev_cert.rb`) so `APPLE_DEV_CERT_P12_BASE64` and
`APPLE_DEV_CERT_PASSWORD` exist in the `ios-testflight` environment: without them Xcode would
create a new signing identity in the Mac user's default keychain, so the job refuses to run.
With them the certificate is imported into a temporary keychain that is only added to the
search list (never made the default) and deleted after the job.

## Installing the hooks

Install the hooks outside the runner and job directories, so job code cannot change them, and
point the runner at them:

```sh
HOOK_DIR=/Users/Shared/hc-apple-runner/hooks
RUNNER_DIR=~/actions-runner-happyclaw-apple
mkdir -p "$HOOK_DIR"
cp ci/self-hosted/job-started.sh ci/self-hosted/job-completed.sh ci/self-hosted/disk-cleanup.sh \
  ci/self-hosted/spm-cache.sh ci/self-hosted/ui-test-lock.sh ci/self-hosted/ci-sims.sh "$HOOK_DIR/"
chmod 755 "$HOOK_DIR" "$HOOK_DIR"/*.sh
cat >> "$RUNNER_DIR/.env" <<ENV
ACTIONS_RUNNER_HOOK_JOB_STARTED=$HOOK_DIR/job-started.sh
ACTIONS_RUNNER_HOOK_JOB_COMPLETED=$HOOK_DIR/job-completed.sh
HC_TRUSTED_ACTORS=flipped0119
ENV
(cd "$RUNNER_DIR" && ./svc.sh stop && ./svc.sh start)
```

Jobs fail early on the self-hosted runner if the job-started hook is not configured.

## Installing the heartbeat

Copy `heartbeat.sh` to `<runner>/heartbeat.sh` and load a LaunchAgent
(`com.flipped.hc-apple-runner-heartbeat`) that runs `/bin/bash <runner>/heartbeat.sh` with
`StartInterval` 30 and `RunAtLoad`. It needs `gh` logged in for the Mac user with access to this
repository; the log is `~/Library/Logs/hc-apple-runner-heartbeat.log`. `xcodegen`
and `jq` must be installed with Homebrew; jobs do not install packages on the Mac.

## Disk housekeeping

`disk-cleanup.sh` runs from the job-completed hook after every job and once a day from a
LaunchAgent (`com.flipped.hc-apple-runner-cleanup`, `StartCalendarInterval` 04:30, running
`/bin/bash <hook dir>/disk-cleanup.sh`; the daily run skips while a job is running). It only
removes what can be rebuilt:

- test result bundles in `<runner>/DerivedData`, archived first as one `.tar.gz` each when
  `HC_CI_ARCHIVE_DIR` is set (for example a NAS share). Archives go into
  `$HC_CI_ARCHIVE_DIR/hc-apple-ci/<date>/`, and retention only removes date directories in
  `hc-apple-ci` older than `HC_CI_ARCHIVE_DAYS` (14); nothing else in the share is touched, and
  `/`, `/Users`, `/Volumes` or the home directory itself are refused. An unreachable or hung share
  is given up after 10 s without blocking the hook. A network share needs macOS permission for
  processes started by launchd (Privacy & Security > Files and Folders > Network Volumes, or
  Full Disk Access for `/bin/bash`); without it the bundles are deleted unarchived and the
  summary line says `archive: unavailable`
- simulators whose runtime is no longer installed, runner diagnostic logs older than 14 days,
  and this project's Xcode DerivedData folders untouched for `HC_CLEANUP_STALE_DAYS` (3) days
- the whole `<runner>/DerivedData` when free space is still below `HC_CLEANUP_MIN_FREE_GB` (18;
  keep it above the heartbeat's 12 GB with room for one build, or every job starts cold)
- daily run only, and only while no runner instance runs a job (`ci-sims.sh purge-idle`):
  CI simulators that are not booted (`hc-ci-*` devices a cancelled job left behind, and the
  retired `ci-iphone` / `ci-ipad` devices) and not-booted clones in the XCTest device set, then
  the per-UDID launchd directories under `/private/var/tmp` of simulators that no longer exist in
  either device set (deleted by hand or by Xcode; 286 of them, 478 MB, had piled up). Nothing is
  removed if either device list fails or the default set is empty, and a directory that holds a
  socket (a running simulator, for example an Xcode Preview from another device set) or changed
  in the last day (`HC_SIMS_PRUNE_MIN_AGE_MIN`, 1440) is kept. The log records free space before and after; `du`
  over-counts simulator clones because they share APFS blocks

The job-completed hook's output appears in the job log, which is public, so the script prints
only a one-line summary without paths, and its standard error goes to the log file as well (`disk cleanup: 21 GB -> 24 GB free; build cache cleared:
no; archive: ok`); details go to the log file. Each destructive step checks again that no job has
started, and a lock left by a killed run is taken over once its process is gone. The first
archive failure (share full, hung or unmounted) stops archiving for that run: the remaining
bundles are deleted without waiting on the share again. If free space cannot be read, the
threshold step is skipped rather than clearing the build cache.
`disk-cleanup.sh --self-test` runs in CI.

Other simulators (including ones used by hand) are never deleted or erased; when space stays
low the log (`~/Library/Logs/hc-apple-runner-cleanup.log`) lists the largest ones.
`disk-cleanup.sh --report` prints the same list without deleting anything. Settings go in
`cleanup.env` next to the installed script (plain `VAR=value` lines), so machine paths stay out
of the repository. Install it with the hooks:

```sh
cp ci/self-hosted/disk-cleanup.sh ci/self-hosted/ci-sims.sh "$HOOK_DIR/" \
  && chmod 755 "$HOOK_DIR/disk-cleanup.sh" "$HOOK_DIR/ci-sims.sh"
```

## Ephemeral runner

`ephemeral-runner.sh` runs the runner as an ephemeral one: each registration takes exactly one
job, GitHub removes it afterwards, and the script wipes `<runner>/_work` and registers a fresh
runner with the same name and labels. No checkout, temp file or runner credential outlives its
job.

What it changes and what it does not:

- Registration tokens are fetched with the Mac user's existing `gh` login (the same login the
  heartbeat already uses; no new credential) and reach `config.sh` through
  `ACTIONS_RUNNER_INPUT_TOKEN`, not its command line. They expire after an hour and only allow
  registering a runner for this repository; the runner's own credentials (`.credentials*`) are
  deleted before every registration.
- Kept between jobs: the build cache (`<runner>/DerivedData`), the CI simulators and the hook
  settings in `<runner>/.env`. The Mac itself is not reset, so a job can still change the user's
  global state; the trusted-actor check in `job-started.sh` stays the security boundary.
- Failed token requests, failed registrations and runners that exit without taking a job (their
  `.runner` registration file is still there) back off from 30 s up to 15 min, so a broken runner
  does not loop on the API. A job that ends quickly, for example one rejected by
  `job-started.sh`, is a finished job and resets the back-off.
- The runner is registered with `--disableupdate`: it does not update itself. To upgrade, wait
  until it is idle, stop the LaunchAgent, unpack the new runner release over `<runner>` and start
  the LaunchAgent again. GitHub stops assigning jobs to runner versions it no longer supports, so
  check the version when jobs stop arriving.
- Stopping the LaunchAgent sends SIGTERM to the script, which sends SIGINT to the runner's whole
  process group so it cancels the current job and deregisters; after 45 s it kills the runner.
- Between two jobs the runner is unregistered for a few seconds; the heartbeat may report it
  offline for one beat, and a job picked in that window runs on a GitHub-hosted runner.

The log is `~/Library/Logs/hc-apple-runner-ephemeral.log`. To switch an installed runner over,
wait until it is idle, then replace its service:

```sh
cp ci/self-hosted/ephemeral-runner.sh <runner>/ && chmod 755 <runner>/ephemeral-runner.sh
cd <runner> && ./svc.sh stop && ./svc.sh uninstall
# LaunchAgent com.flipped.hc-apple-runner: ProgramArguments /bin/bash <runner>/ephemeral-runner.sh,
# RunAtLoad and KeepAlive true, ProcessType Interactive, ExitTimeOut 60 (above the script's
# 45 s grace for a cancelled job; launchd's default of 20 s would kill the runner mid-cancel).
```

`bash ci/self-hosted/ephemeral-runner.sh --self-test` runs the loop against stub commands; CI runs
it on every change.

To go back, unload that LaunchAgent and run `./config.sh` and `./svc.sh install && ./svc.sh start`
as when the runner was first set up.

## Two runner instances

The Mac runs two runner instances with the same label, so two Apple jobs build and test at the
same time; iOS UI test jobs are the exception and run one at a time (see below):

| Instance | Directory | Runner name | `.env` | LaunchAgent |
| --- | --- | --- | --- | --- |
| 1 | `~/actions-runner-happyclaw-apple` | `flippedmini-hc-apple` | no `HC_RUNNER_INSTANCE` | its existing service |
| 2 | `~/actions-runner-happyclaw-apple-2` | `flippedmini-hc-apple-2` | `HC_RUNNER_INSTANCE=2` | `com.flipped.hc-apple-runner-2` (ephemeral) |

What keeps two concurrent jobs apart:

- Build caches: each instance has its own `<runner>/DerivedData`, including its own
  SourcePackages and SwiftPM scratch directories; the low-disk clearing in `prepare-apple-runner`
  and in `disk-cleanup.sh` only removes the cache of the instance it runs for. The daily cleanup
  goes through the instances one by one and skips any that is running a job.
- Swift packages: `spm-cache.sh` keeps one resolved copy in `~/Library/Caches/hc-apple-ci/SourcePackages`.
  `prepare-apple-runner` seeds an instance's empty SourcePackages from it, and the job-completed
  hook publishes an instance's checkouts back when they changed, both under a `shlock` lock.
  Copies are APFS clones with the artifact paths in `workspace-state.json` rewritten, so the
  first resolution happens once per machine while builds never share checkouts.
- Simulators: names carry the instance (`HC_RUNNER_INSTANCE` from the runner `.env`), and the
  job-completed hook only shuts down its own instance's simulators.

Instance 2 runs `ephemeral-runner.sh` from its LaunchAgent with `HC_RUNNER_DIR`,
`HC_RUNNER_NAME=flippedmini-hc-apple-2` and `HC_RUNNER_LOG=~/Library/Logs/hc-apple-runner-2-ephemeral.log`
in `EnvironmentVariables`; its `.env` has the same hook settings as instance 1 plus
`HC_RUNNER_INSTANCE=2`. The runner binaries are an APFS clone of instance 1's (without its
registration, work directory and caches). To go back to one runner,
unload `com.flipped.hc-apple-runner-2` (the script deregisters the runner) and delete its
directory and simulators.

## One iOS UI test job at a time

Two iOS UI test jobs side by side (two builds and three simulators) pushed the 16 GB Mac to 24 GB
of swap and left 6 GB on the system disk. So `ui-test-lock.sh` lets only one of them run on the
whole Mac at a time: the release tests of two releases queue for the same lock. Pull requests
and pushes to main no longer run simulators. SwiftPM tests and the
macOS build do not take it and still run on both instances in parallel. A waiting job keeps its
runner instance busy, which is accepted.

- The "iOS UI Tests" job of the release tests takes the lock before it creates its simulators
  and keeps it until the job ends. A job waits up to 45 min
  (`HC_UI_LOCK_WAIT`), then fails; the self-hosted job timeouts include that wait.
- The lock is `~/Library/Caches/hc-apple-ci/ios-ui-test.lock`, created atomically, holding the
  PID of the job's `Runner.Worker` process and which run and job hold it (waiting jobs print
  that). It is released by an `always()` step and again by the job-completed hook (install
  `ui-test-lock.sh` next to it). A cancelled job or a crashed runner does not leave it stuck:
  a waiter takes the lock over as soon as that worker process is gone or no longer a
  `Runner.Worker`, and any lock older than 3 h (`HC_UI_LOCK_MAX_AGE`) is taken over too.
- GitHub Actions `concurrency` is not used for this: a group keeps only one pending run and
  cancels the others.
- `ui-test-lock.sh --self-test` runs in CI. To see who holds the lock: `cat` the lock file.
  To clear it by hand, delete the file.

## Sharing the Mac with interactive use

The Mac is also used by hand, so CI on it is sized to leave headroom rather than to finish first.
A release once ran the iPhone smoke tests on 4 Xcode parallel-testing clones next to SwiftPM tests
(3 packages × `-j 4`): load average 743 and 8.3 of 9.2 GB swap, and the Mac's own services stalled.

**Slim simulators.** `ci/sim_slim.sh` disables 175 background daemons (`ci/sim-slim-labels.txt`,
derived from [simslim](https://github.com/MobAI-App/simslim)) before a simulator's first boot.
launchd_sim keeps a simulator's `disable` overrides on the host, per UDID
(`/private/var/tmp/com.apple.CoreSimulator.SimDevice.<UDID>/disabled.plist`), and reads them at
boot, so writing that file while the device is shut down makes it boot slim at once. Measured on
this Mac (iPhone 18 Pro, iOS 27.2, 45 s after boot): 273 → 82 processes, 31.1 → 8.1 GB summed RSS,
417 % → 37 % CPU; 20 s after boot the stock device was at 666 % CPU. `assistantd`, `gamed`,
`sharingd`, `logd` and `diagnosticd` stay on (dictation, XCUITest launches, share sheets, the
runtime log audit).

**Own shards instead of Xcode clones.** Xcode's parallel testing clones the destination at test
time; clones get new UDIDs, so they never inherit the overrides, boot stock while the tests wait
(about 130 s of a 260 s smoke run), and the runtime log audit and the crash-report filter (both by
UDID) never saw them. Now `.github/actions/ci-simulator` creates `count` slim simulators per
destination that boot while the app builds, and `ci/run_ios_smoke_and_audit.sh` (`SIM_GROUPS`)
runs one `xcodebuild test-without-building` per simulator on a share of the plan, then audits every
one of them. `ci/ui_test_shards.py` balances the shares with LPT (longest-processing-time-first)
using per-test durations measured on this Mac (`~/Library/Caches/hc-apple-ci/ui-test-durations.json`,
including `Skipped` tests so opt-in and opposite-family `XCTSkip` cases do not inflate bin loads),
falling back to cold-start baseline weights (`ci/ui-test-durations-baseline.json`) before a runner
has measured them. `-only-testing` replaces a test plan's own selection, so all shards but one get
exact test methods from the plan, and the last one runs the plan minus those (`-skip-testing`),
which also covers the unit tests and anything the scan missed.

- Simulators per destination: repository variables `HC_UI_SIMS_SINGLE` (iPhone-only smoke,
  default 2) and `HC_UI_SIMS_DUAL` (iPhone and iPad each, default 2), 1-9; one for a dispatch
  `only_testing` filter. (They replace `HC_UI_WORKERS_*`, which counted Xcode clones.)
- **Wave concurrency cap (`HC_UI_MAX_CONCURRENT_SIMS`, default 2):** booting all 4 simulators of a
  full iPhone + iPad regression at once next to interactive use or SwiftPM tests caused CoreSimulator
  boot storms and swap thrashing. `.github/actions/ci-simulator` now accepts `max-booted` (default 2,
  tracked across steps via `HC_CI_BOOTED_COUNT`) so only the first wave (e.g., 2 iPhones) pre-boots
  during the build while the remaining simulators stay `Shutdown` (already slimmed).
  `ci/run_ios_smoke_and_audit.sh` runs shards in waves of at most `MAX_CONCURRENT_SIMS` (default 2 on
  self-hosted, 1 on hosted), auditing and shutting down each wave cleanly before booting the next
  wave (e.g., 2 iPhones → audit & shutdown → 2 iPads → audit & shutdown), keeping peak booted CI
  simulators strictly ≤2 with zero loss of test coverage. Simulators left without a shard are shut
  down before tests start.
- Shards run from the `.xctestrun` that build-for-testing wrote, so concurrent `xcodebuild`
  processes never load the project or resolve packages in the shared DerivedData. Their output is
  streamed with a `[shard N]` prefix.
- UI tests pass `-collect-test-diagnostics never` on self-hosted runners (`COLLECT_TEST_DIAGNOSTICS`):
  raw `.xcresult` bundles are never exported there, so the sysdiagnose-style logs a failure collects
  only slowed the run down.
- SwiftPM tests run under `nice -n 10`, sized by `spm-budget.sh` and re-read before each package
  wave: 2 packages × `-j 4` (`HC_SPM_WAVE`, `HC_SPM_JOBS`), or 1 package × `-j 2`
  (`HC_SPM_JOBS_SHARED`) while a UI test job holds the lock (`ui-test-lock.sh held`, read-only).
  `xcodebuild` invocations on self-hosted runners also run under `nice -n 10` with bounded
  `-jobs` (`HC_XCODEBUILD_JOBS`, preferring `DEV_JOBS`, else `clamp(hw.ncpu / 3, 2, 8)`).
  Simulators are started by CoreSimulator, not by the job, so the job's `nice` does not reach
  them; `run_ios_smoke_and_audit.sh` renices each simulator's `launchd_sim` and its processes
  instead (`SIM_NICE`, default 10 on self-hosted), and the app under test and the XCUITest runner,
  which it starts later, inherit that.
- `ci-sims.sh delete` also removes a deleted simulator's directory under `/private/var/tmp`
  (launchd.log and overrides); install the updated copy into the hook directory (see above).
- A failing UI test is retried up to twice on CI (`TEST_ITERATIONS`, default 3 when
  `RUNNER_ENVIRONMENT` is set, 1 locally; `-retry-tests-on-failure`). A test that passes only on a
  retry passes the run, and `ui_test_shards.py flaky` names it in a `Flaky UI test` warning.
- `ci-simulator` runs `simctl runtime dyld_shared_cache update --all` first: a no-op (0.1 s) once
  the cache exists, built once after an Xcode or runtime update.
- Pull requests run only the SwiftPM packages a change can affect (`ci/affected_packages.py`: a
  changed package plus every package that depends on it; app-only, docs and project files run
  none; anything else, or a new package, runs all). Pushes to main and releases run all.
- **Xcode 27.2 compilation caching (`COMPILATION_CACHE_ENABLE_CACHING=YES`):** enabled on
  self-hosted CI jobs (`ios-ci.yml` `build` and `ui-tests`), `ci/run_all_tests.sh`, and local
  `.dev.json` builds, storing the CAS at `<runner>/DerivedData/CompilationCache.noindex` with
  `COMPILATION_CACHE_LIMIT_SIZE=2G` (preserved during normal cleanup and reclaimed automatically
  only if low-disk DerivedData clearing triggers). All CAS-enabled invocations also pass Xcode 27's
  five path-independent relocatable flags (`COMPILATION_CACHE_ENABLE_DETACHED_KEY_QUERIES=YES`,
  `SWIFT_ENABLE_PREFIX_MAPPING=YES`, `SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES`,
  `CLANG_ENABLE_PREFIX_MAPPING=YES`, `CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES`) so cache keys stay
  portable across different `-derivedDataPath` directories, ephemeral checkouts, and worktrees.
  Measured on Xcode 27.2 (Build 27B52, 4 compile jobs):
  - iOS Simulator `build-for-testing` (same DerivedData, clean rebuild): **79.3 s → 15.6 s**
    (**5.1×**, 364 hits / 0 misses; 619 MB CAS)
  - iOS Simulator `build-for-testing` (fresh checkout mtimes, `incremental: false`):
    **66.4 s → 15.0 s** (**4.4×**)
  - macOS `HappyClawMac` Debug build (same DerivedData, clean rebuild): **70.8 s → 11.9 s**
    (**5.9×**, 377 hits / 0 misses; 1.3 GB combined CAS)
  - Release archive jobs (`release.yml`, `release: "true"`) intentionally keep CAS disabled to stay
    isolated from PR build caches and preserve unmapped archive debug paths.
- Self-tests of `sim_slim.sh`, `ui_test_shards.py`, `spm-budget.sh`, `affected_packages.py`, and
  `run_ios_smoke_and_audit.sh` run in CI.

## What the jobs do on the self-hosted Mac

- Build caches live in `<runner>/DerivedData` of the instance running the job (DerivedData,
  SourcePackages, SwiftPM scratch);
  it is cleared at two points: when a job starts with less than 15 GB free
  (`prepare-apple-runner`, so the job itself has room), and after a job when less than
  `HC_CLEANUP_MIN_FREE_GB` (18) is left (`disk-cleanup.sh`, so the next job rarely hits the first
  check and starts cold). The heartbeat reports the runner offline below 12 GB. Release archives
  (TestFlight, macOS release) always build in a fresh DerivedData under the job temp directory.
- iOS UI tests (release tests only) create a fresh iPhone and iPad simulator for the job,
  named `hc-ci-<instance>-<run id>-<attempt>-<family>` (`ci-sims.sh`), boot them while the
  app builds, and delete them in an `always()` step; the job-completed hook deletes any `hc-ci-*`
  device of its instance a cancelled job left behind (booted ones are shut down first), so
  nothing accumulates: the persistent CI simulators and their XCTest clones once grew to 44 GB.
  Other simulators on the Mac are never touched.
- The project builds once per configuration (`build-for-testing`); iPhone and iPad tests then
  run from the same products with `test-without-building` in bounded waves of at most 2 booted
  simulators at a time (`HC_UI_MAX_CONCURRENT_SIMS`).
- The job-completed hook deletes App Store Connect key files and temporary signing keychains
  left by an interrupted job.
- Job logs of this public repository are public. The job-started hook masks the Mac user's home
  directory, but GitHub still shows the runner name and the machine name in "Set up job".
