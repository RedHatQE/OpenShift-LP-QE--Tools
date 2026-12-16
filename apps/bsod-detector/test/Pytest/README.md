# Offline pytest suite

Parametrized pytest tests of the detector's passive helpers, on synthetic inputs only: artifact classification and
validation, evidence-summary metadata, capture decisions and dump-write progress in
[`src/scripts/host/reliability.py`](../../src/scripts/host/reliability.py), and the opt-in `fxtBSODdet` fixture with an
inert process stand-in. No cluster, VM, guest, network, credential, real crash dump or child process is used, and
nothing is crashed or changed outside a temporary directory.

Everything in this suite is offline. Watching a real test VM is a separate, opt-in run of the packaged `fxtBSODdet`
watch in [`live/`](live/), which this suite never collects; see
[Live passive watch](#live-passive-watch-opt-in-outside-this-suite).

This suite is separate from [`../run-tests.sh`](../run-tests.sh), which runs the unittest and Bats suites and does not
run this one. This suite collects the `test--*.py` files in this directory and the fixture unit tests
`test--unit/fixtures/test_<Fixture>.py`, never the lower-case `test_*.py` unittest modules next to this directory.

## Setup

- Python 3.10 or later with pytest (the only test-only dependency):
  ```bash
  python3 -m venv /tmp/bsod-detector-pytest
  . /tmp/bsod-detector-pytest/bin/activate
  pip install -r apps/bsod-detector/test/Pytest/requirements--pytest.txt
  ```

## Run

From the repository root (the script changes into this directory and sets `PYTHONDONTWRITEBYTECODE=1`):

```bash
bash apps/bsod-detector/test/Pytest/run-tests--pytest.sh
```

Equivalent without the script:

```bash
cd apps/bsod-detector/test/Pytest && PYTHONDONTWRITEBYTECODE=1 python3 -m pytest -c pytest--offline.ini
```

Run this way, the suite writes no pytest cache and no bytecode into the repository. Temporary directories are kept only
for failed tests (`tmp_path_retention_policy = failed`). A run without `PYTHONDONTWRITEBYTECODE=1` can leave
`__pycache__/` directories in this directory tree and under `../bsod_fixture/`; they are ignored by git and safe to
delete.

The synthetic artifact simulation alone runs the same way. It covers artifact validation, the representative run
directory (with its `watcher-ready` readiness marker and `watcher.log`) and evidence summaries, all on synthetic files
in temporary directories:

```bash
bash apps/bsod-detector/test/Pytest/run-tests--pytest.sh -v test--artifacts.py test--evidence-summary.py
```

## Selection

Arguments after the script name go to pytest:

| Goal | Arguments |
|---|---|
| By name | `-k Classify`, `-k 'Summary and not Unknown'` |
| One file | `test--decisions.py` |
| One case | `'test--decisions.py::test_MapDisk_MapsTheLibvirtTargetToItsClaim[only-disk]'` |
| List without running | `--collect-only -q` |

| File | Covers |
|---|---|
| `test--artifacts.py` | `Classify`, `ArtifactType`, `validate-artifact` output and `Sha256File` on synthetic PNG, dump, ELF, tar.gz, EVTX, JSON and log files, the read-only check of the offline extraction archive (complete, partial, empty, unsafe, linked, corrupt and truncated archives, and its member list against the extractor's file map, read as text), and the representative run directory: exactly its 13 top-level regular files with their kinds and formats, the archives read in memory, the pipeline log and the run-ID readiness marker, and each name's producer (read as text) |
| `test--evidence-summary.py` | `write-summary`: required kinds per mode (natural and snapshot recovery; unknown modes are refused), obsolete stage results neither required nor interpreted, checksum manifest (hashes, coverage, malformed, empty and duplicate lines), stage errors, skipped symlinks |
| `test--decisions.py` | `decision` outcomes and precedence, `AdvanceProgress`, the `progress-step` state file, `ParseDomstats`, and `map-disk` on the shared samples in [`../fixtures/`](../fixtures/) |
| `test--isolation.py` | The isolation rules below (inert self-tests), and that every fixture is registered |
| `test--unit/fixtures/test_BSODdet.py` | The opt-in `fxtBSODdet` fixture with an inert process stand-in: registration, no start at setup and no teardown, the opt-in for exactly the configured target, target and setting bounds, the exact `bsod-runner.sh` path, arguments and environment (inherited `BSOD_*` and bash startup settings removed), a non-executable runner and a failed start, result, timeout, kill and interruption handling |
| `test--live-watch.py` | The opt-in live watch package in `live/`, read as text or loaded as module copies and driven by stand-ins: never collected by this suite or a run pointed at a parent directory, its own configuration and a file name no other collector uses, only the fixture, three command-line options and three hooks, the target and evidence directory taken only from options typed on the command line (missing, malformed or untyped values refused, before collection too), indirect parametrization of the fixture only, and one `Watch()` call whose result the test asserts |
| `test--guest-configuration.py` | `configure--OS.ps1` and `validate-crash-settings.ps1`, read as text only (no PowerShell runs): `configure--OS.ps1`'s CrashControl values and types, registry keys, page-file rule and removed values agree with `crash-control.json` and the validator's rules; its documented task bits and JSON result; it never restarts Windows. Both scripts are ASCII. The validator's documented parameters, result fields, issue names and failure shape match its code, its result carries the values preflight accepts, and the fixed page-file entry `configure--OS.ps1` writes is the one it accepts under the documented policy |
| `test--extraction.py` | `extract--guest-os--crash-info.sh`, read as text only: the Stopped check comes before the `virtctl guestfs` helper, and every guestfish call opens the disk read-only with an allow-listed command set |
| `test--removed-paths.py` | Paths removed by merged base pull requests stay removed, and no current code, test or data file refers to them |

### Coverage of merged base pull requests

How the changes of public pull requests #60, #10, #19, #48, #2 and #3 appear on this branch and which offline tests
cover them. Nothing from them is re-imported: removed files stay removed, and only current, passive behaviour is
tested.

| Pull request | On this branch | Offline coverage |
|---|---|---|
| #60, merged into #10's branch, and #10: `configure--OS.ps1` replaces `golden-image-pre-reboot.ps1` and `golden-image-post-reboot.ps1`; guest README | `src/scripts/guest/configure--OS.ps1`, byte-identical to both pull requests' version; the two old scripts are absent | `test--guest-configuration.py` and `test--removed-paths.py`. Not covered: running the script (PowerShell configuration, downloads, driver and agent installation) |
| #19: removes `apps/bsod-detector/archieve/` and `image/container/bsod-detector/` (58 files) | All 58 files are absent | `test--removed-paths.py` (both directories absent, no reference from code, tests or data) |
| #2: adds `extract--guest-os--crash-info.sh` and the recovery and mapping unittests, removes `extract-crash-info.sh` | The extractor (since changed by #3 and later pull requests), `test_recovery.py`, `test_recursive_mapping.py`; `extract-crash-info.sh` is absent. Its fixtures, container files, `test_container_contract.py` and the earlier standalone watcher were removed later | `test_recursive_mapping.py` (mapping, read-only copies, existing outputs), `test--artifacts.py` (file map, archive layout), `test--extraction.py` and `test--removed-paths.py`. `test_recovery.py` stays as it is, with its pre-existing failures from extractor changes; its superseded expectations (for example JSON stubs and checksum manifests) are not added again |
| #3: the extractor manages its helper with `virtctl guestfs` and drops the guestfs Pod fixtures | Helper lifecycle in the extractor; the fixtures are absent | `test_guestfs_lifecycle.py` and `test_recursive_mapping.py` (lifecycle, no adoption of a foreign Pod, cleanup, with mocks; not duplicated here) and `test--removed-paths.py` |
| #48: adopts the prow-analyzer-style sub-directory `.AI_README.md` | Present. Two of its notes named files this tree does not have (the archived `src/data/trigger-methods.json` and a `vm/` test harness); they are corrected | Not applicable: agent instructions, no behaviour to test |

### Parity with the lp-chaos BSODdet unit cases

`fxtBSODdet` follows the BSODdet fixture of public redhat-chaos/lp-chaos pull request #16 (commit `5631973`), adapted
to a watch-only adapter of `bsod-runner.sh`. Each case of its `src/PyTest/test--unit/fixtures/test_BSODdet.py` maps
to `test--unit/fixtures/test_BSODdet.py` as follows; the cases named *adapted* test the same intent against this
fixture's contract.

| Upstream case (parameters) | Here |
|---|---|
| `test__DEF__FXT_CFG_DefaultsToNoExtraWatcherOptionsOrEnvironment` | Adapted: `test_CfgBSODdet_DefaultsCarryNoOptionEnvironmentOrKubeconfigSetting` (exact fields and defaults) |
| `test__DEF__FXT_CFG_ResolvesArtRootAtImport` (default, environment) | Adapted: `test_FxtBSODdet_TakesNothingFromTheEnvironment` (four variables, at setup and at import); a relative or empty evidence directory is refused, not resolved (`test_Watch_RefusesAnUnboundedOrInvalidSettingBeforeAnyStart`, `evidence-relative`, `evidence-empty`) |
| `test__BD__VALID__WATCH_OPTS_ListsManagedAndIntentionalOptions` | Excluded: there is no watcher-option list; the runner always gets the fixed `--mode watch` (`test_RunnerContract_TheFixedEntryPointTakesTheFixtureArgumentsAndSettings`) |
| `test_Init_StoresRequestAndInstanceParameters` | Adapted: `test_BSODdet_StoresItsSettingsAndKeepsConfigurationAndResultsFrozen` |
| `test_Watch_RunsWatcherThenReturnsRunSummary` | Existing: `test_Watch_StartsOnlyTheFixedRunnerWithExactlyTheTargetSettings`, `test_Watch_ReturnsThisRunsDirectoryAndPassingSummary`; adapted: `test_Watch_ReadsTheSummaryOnlyAfterTheRunnerEndsAndLogsTheOutcome` |
| `test_Watch_AppendsWatchOptsAndKeepsFixtureKubeconfigLast` | Adapted: `test_Watch_AppliesOverridesToOneCallAndLeavesTheEnvironmentUnchanged`. Excluded: appended watcher options, caller environment overrides and kubeconfig handling, which the fixture refuses (`test_FxtBSODdet_RefusesSettingsItDoesNotSupportBeforeAnyStart`) or never sets (exact environment in the existing runner test) |
| `test_Watch_ResolvesOverriddenArtRootForWatcherAndOutDir` | Existing: every `Watch` test passes the evidence directory for that call, which sets `BSOD_DET__EVIDENCE__DIR` and the run-directory lookup; relative paths are refused instead of resolved |
| `test_Watch_ReturnsNoSummaryWhenWatcherWroteNone` | Existing: `test_Watch_ReportsAFailedOrUnprovenRunAsNotPassed` (`no-summary`, `no-run-directory`) |
| `test_Watch_PropagatesOtherSummaryErrors` (read error, parse error) | Adapted to this fixture's contract, which returns `summary=None` with the exit status instead of raising after a long run: `test_Watch_ReturnsNoSummaryWhenTheSummaryCannotBeRead`, and the existing `summary-not-json`, `summary-not-an-object` and symlinked-summary cases |
| `test_Watch_RejectsFixtureManagedOrIntentionalOptions` (8 option sets) | Adapted with inert values: `test_FxtBSODdet_RefusesSettingsItDoesNotSupportBeforeAnyStart` (eight settings refused at setup and per call, nothing started) and the existing `test_FxtBSODdet_RefusesUnknownSettingsBeforeAnyStart`. No option reaches the runner, so the target and run ID cannot be overridden |
| `test_FxtBSODdet_YieldsFrozenObjectThenLogsTeardown` (four fields) | Adapted: `test_FxtBSODdet_GivesAFrozenObjectWhoseRunnerUsesItsConfiguration` (`cfg`, `bsodDet`); existing `test_FxtBSODdet_HasNoTeardown`: there is no teardown, so no teardown log |
| `test_FxtBSODdet_UsesDefaultsWithoutParametrization` | Existing: `test_FxtBSODdet_IsRegisteredAndItsSetupStartsNothing` |

Of that pull request's other files, the fixture and its guide correspond to `fixtures/BSODdet.py` and
`docs/guide--BSODdet.md` (the same relative names), and its `conftest.py` registration to `FIXTURE_MODULES`. Not carried
over: the setup script that downloads and installs the detector (this fixture uses the scripts of this checkout), and
its CLI, VM, Krkn and ODF fixture, Krkn setup, roadmap and repository documentation changes, which are unrelated to this
tool.

## Isolation

The rules live in [`../bsod_fixture/libs/isolation.py`](../bsod_fixture/libs/isolation.py). They are checks against
accidental process or network use by this suite and the code it calls, not a security sandbox: code can still reach the
operating system in ways they do not see (for example through `ctypes` or a C extension), so the suite runs only trusted
local code.

- `fxtOfflineModuleGuard` (autouse, module scope, so it also covers module-scoped fixtures) refuses, for each whole test
  module:
  - through stand-ins: `subprocess.Popen` (and so `subprocess.run`, `call` and `check_output`), the `os` process
    functions (`system`, `popen`, `fork`, `forkpty`, `posix_spawn`, `posix_spawnp`, exec and spawn), socket `connect`
    and `connect_ex`, `socket.create_connection` and `socket.getaddrinfo`;
  - through an audit hook: the interpreter audit events `subprocess.Popen`, `os.system`, `os.exec`, `os.fork`,
    `os.forkpty`, `os.posix_spawn`, `os.spawn`, `socket.connect`, `socket.getaddrinfo`, `socket.gethostbyname`,
    `socket.gethostbyaddr`, `socket.getnameinfo`, `socket.sendto` and `socket.sendmsg`, which C code raises too (for
    example a raw `_socket` connect).

  Both raise `ExternalAccessBlocked`. That is not an `Exception`, so broad handlers in the code under test cannot absorb
  it. The audit hook stays installed for the rest of the pytest process but does nothing outside a suite module. The
  tests call `reliability.py` in-process, and it uses neither processes nor sockets.
- Every test module requires `fxtOfflineModuleGuard` and `fxtOfflineGuard` by name (`pytestmark`), so a run without
  `conftest.py` (for example `--noconftest`) errors at setup instead of running unguarded.
- `fxtOfflineGuard` (autouse, function scope) gives each test an empty `HOME`, a `KUBECONFIG` that does not exist, and no
  Kubernetes service, proxy or SSH agent variables.
- The suite starts no process. The guard has no exemption for any command, argv or path. The only fixture that can
  start one, `fxtBSODdet`, starts `bsod-runner.sh` only when an opt-in test calls `Watch()`; here every such start
  goes to an inert stand-in (`test--unit/fixtures/test_BSODdet.py`), and a real one would be refused.
- `reliability.py` is imported from its file by
  [`../bsod_fixture/libs/components.py`](../bsod_fixture/libs/components.py) and its commands run in-process;
  importing it runs nothing.
- The self-tests in `test--isolation.py` are inert, so a missing guard makes them fail without starting a process or
  opening a socket: a stand-in is recognized by inspection before it is called, the subprocess helpers run only with
  `Popen` recognized as the stand-in and its real backend replaced by a sentinel, and the audit hook is driven by
  synthetic `sys.audit` events (which perform no operation).
- All inputs are built by [`../bsod_fixture/libs/artifacts.py`](../bsod_fixture/libs/artifacts.py) (headers, chunk
  CRCs and ELF program headers only) or read from the shared samples in `../fixtures/`. The exceptions are scripts
  read as text only (never run) to check contracts: the extractor's file map and the producers' run-directory paths
  (`test--artifacts.py`), and the runner's interface (`test--unit/fixtures/test_BSODdet.py`). `test--live-watch.py`
  also reads both ini files as text and loads module copies of `live/conftest.py`, `live/watch--BSODdet.py` and
  `conftest.py`, which it drives with stand-ins only.

## Fixtures

The reusable fixtures and their helpers have one source each: the `bsod_fixture.libs` package in
[`../bsod_fixture/libs/`](../bsod_fixture/libs/) (`isolation.py`, `artifacts.py`, `components.py`) and
`fixtures.BSODdet` in [`fixtures/BSODdet.py`](fixtures/BSODdet.py), documented in
[`docs/guide--BSODdet.md`](docs/guide--BSODdet.md).

| Fixture | Scope | Gives |
|---|---|---|
| `fxtOfflineModuleGuard` | module, autouse | The process and network refusals above |
| `fxtOfflineGuard` | function, autouse | The per-test environment above |
| `fxtEvidenceDir` | function | An empty run directory under `tmp_path` |
| `fxtArtifacts` | function | `ArtifactFactory` writing synthetic artifacts into `fxtEvidenceDir`, one at a time or as the representative run (`RepresentativeRun()`) |
| `fxtReliability` | module | `reliability.py` as a module |
| `fxtRunReliability` | function | `(argList) -> (exit status, JSON output)` for one `reliability.py` command |
| `fxtSampleFile` | function | `(name) -> path` of a read-only sample in `../fixtures/` |
| `fxtBSODdet` | function | `FxtObjBSODdet` whose `bsodDet.Watch()` runs `bsod-runner.sh --mode watch` for an opted-in target only; setup starts nothing (see [`docs/guide--BSODdet.md`](docs/guide--BSODdet.md)) |

`RepresentativeRun()` writes a fixture contract for one passive run directory (named after its run ID): the
12 files the runner, preflight, watcher and extractor write before the summary, which `write-summary` adds as the
13th. `test--artifacts.py` holds them to exactly `bsod-screenshot.png`, `domain-bsod.xml`, `evidence-summary.json`,
`guest-fs--crash-info--sda3.tgz`, `host-signals.json`, `launcher-compute.log`, `pre-bsod-domain.xml`,
`recovery-metadata.json`, `stage-errors.jsonl`, `vmi-spec.json`, `vm-memory.elf.tar.gz`, `watcher.log` and
`watcher-ready`, all regular files. The Windows dump copy is a small inert PAGEDU64 header inside the extraction
archive (laid out as `tar zc -C <dir> ./` writes it), never a top-level file, and the memory capture is a separate
synthetic ELF core archive. This is a fixture contract, not a claim that every real run writes all 13 entries or no
optional artifact.

## Live passive watch (opt-in, outside this suite)

The offline wrapper above never starts the runner: its guard refuses every process. To watch a real test VM, an
operator runs the packaged watch in [`live/`](live/): a variant of the example in
[`docs/guide--BSODdet.md`](docs/guide--BSODdet.md) that takes the target from the command line and asserts `isPassed`.
That run only watches. It starts the existing `bsod-runner.sh --mode watch`, which runs preflight and then the
watcher, injects nothing and waits for a crash that happens on its own (see the runner README's
[Passive Only](../../src/scripts/bsod-pipeline/README.md#passive-only)).

Before you start:

- **Cluster context**: a host shell whose `oc` is logged in to the cluster that runs the VM. The fixture passes this
  environment to the runner apart from `BSOD_*` settings, and never reads, sets or logs credentials. The host tools
  and permissions are those of the runner README's
  [Prerequisites](../../src/scripts/bsod-pipeline/README.md#prerequisites).
- **Target**: one disposable Windows test VM that you are authorized to watch and whose crash and stop are acceptable,
  already Running (`runStrategy: Manual`, a responding QEMU guest agent) and prepared with `configure--OS.ps1`. Neither
  the fixture nor the runner starts it.
- **Storage**: an existing evidence directory, given as an absolute path that is not a symlink, which you can write to.
  Preflight refuses an `overlay`, `tmpfs`, `ramfs` or `rootfs` filesystem and less than 20 GiB free (default). The
  system-disk PVC and the snapshot class must be as the runner README lists.
- **Side effects** (the runner README's [Effects](../../src/scripts/bsod-pipeline/README.md#effects)):
  - Preflight creates the memory-dump and evidence PVCs when they are missing and keeps them. It runs and deletes a
    probe Pod, and leaves the read-only validator and `crash-control.json` in the guest's `C:\Windows\Temp`.
  - The runner patches the domain on a best-effort basis (`pvpanic`, `on_crash=preserve`).
  - Only after a crash that happens on its own does the watcher capture evidence and stop the VM. Nothing restarts the
    VM, so it stays Stopped.
  - Without such a crash before the deadline, the run fails and the VM is not stopped.
- **One watch at a time**: no other `Watch()` call, runner or watcher against the same VM, and no parallel test runs.

The package has its own configuration and stays out of every other run:

- [`live/pytest--live.ini`](live/pytest--live.ini) sets the import paths and collects only `watch--*.py`. Used as `-c`
  with `live/` as the only path, it makes `live/` pytest's root, so this suite's `conftest.py` and its offline guards
  are not loaded there. Spell both paths the same way, as the example below does.
- [`live/conftest.py`](live/conftest.py) registers `fxtBSODdet` and configures it, through indirect parametrization,
  from `--bsod-target <namespace>/<vm>`, `--bsod-evidence-dir <dir>` and, optionally, `--bsod-armed-timeout-sec
  <seconds>`, typed on the command line. It never takes them from the environment (`PYTEST_ADDOPTS` included) or an
  ini file; without them, pytest stops with a usage error before collecting anything.
- [`live/watch--BSODdet.py`](live/watch--BSODdet.py) has one test: it calls `Watch()` once, prints the exit status,
  `outDir` and `logPath`, and asserts `isPassed`.
- This suite's `conftest.py` never collects `live/` when pytest walks a directory, so neither the offline wrapper, a
  run pointed at a parent directory nor CI imports or runs it. A path inside `live/` named explicitly in such a run
  also loads this suite's guards, which refuse any start. Nothing starts at import or collection, and `Watch()`
  refuses to start the runner unless `BSOD_DET__FXT__WATCH_TARGET` names exactly the target given with
  `--bsod-target`.

An example, run from the repository root. The namespace, VM and evidence directory are the guide's example names:
replace all three, and keep `--bsod-target` and `BSOD_DET__FXT__WATCH_TARGET` identical. Each run uses a new temporary
directory with its own virtualenv and `--basetemp`.

```bash
bsodTestDir="$(pwd)/apps/bsod-detector/test"

# A new temporary directory outside the checkout for this run: its own virtualenv and --basetemp.
runDir="$(mktemp -d)"
python3 -m venv "${runDir}/venv"
"${runDir}/venv/bin/python" -m pip install -r "${bsodTestDir}/Pytest/requirements--pytest.txt"
baseTemp="${runDir}/basetemp"
echo "basetemp: ${baseTemp}"

# In a subshell: stop if the evidence directory is missing, not writable or a symlink; otherwise set the operator's
#   opt-in for the same target and run the packaged watch, whose pytest exit status becomes the subshell's.
(
    [ -d /srv/bsod-evidence ] && [ -w /srv/bsod-evidence ] && [ ! -L /srv/bsod-evidence ] ||
        { echo 'evidence directory /srv/bsod-evidence is missing, not writable or a symlink' >&2; exit 1; }
    unset PYTEST_ADDOPTS
    export BSOD_DET__FXT__WATCH_TARGET='bsod-test/win-test-vm' PYTHONDONTWRITEBYTECODE=1
    exec "${runDir}/venv/bin/python" -m pytest -c "${bsodTestDir}/Pytest/live/pytest--live.ini" \
        "${bsodTestDir}/Pytest/live" -v -s --basetemp "${baseTemp}" \
        --bsod-target bsod-test/win-test-vm --bsod-evidence-dir /srv/bsod-evidence
)
```

- `PYTHONDONTWRITEBYTECODE=1` keeps bytecode out of the checkout, and `unset PYTEST_ADDOPTS` keeps options from the
  environment out. The opt-in exists only inside the subshell, for this run.
- To check the command without starting anything, add `--collect-only`: pytest lists the one test and exits.
- The subshell's exit status is pytest's, or 1 when the evidence directory check stopped it; `echo $?` right after it
  shows the status.
- Do not reuse a `--basetemp`: pytest empties an existing one when it starts, which deletes the earlier run's runner
  log. For another run, start again from a new `mktemp -d` directory instead of running pytest again in this one.
- `Watch()` blocks until the runner exits. That covers preflight (bounded by `BSOD_DET__PREFLIGHT__TIMEOUT`, default
  1800 seconds), the watcher's start (`BSOD_DET__READY__TIMEOUT`, default 300 seconds), the armed watch of up to
  `armedTimeoutSec` and, after a crash, the capture and offline extraction; the fixture's `timeoutSec` bounds the whole
  run. While it waits, pytest prints nothing new; `-s` shows the final `print`. Ctrl-C ends the test, and the fixture
  then asks its runner to stop (the guide's [Lifecycle and Results](docs/guide--BSODdet.md#lifecycle-and-results)).

To follow the run, open a second terminal and set `baseTemp` to the path the first one printed. The runner log
(`logPath`, `bsod-runner--<n>.log` in the test's directory under `--basetemp`) holds the runner's and the watcher's
output, together with their shell trace:

```bash
baseTemp='<the basetemp path printed above>'
until runnerLog="$(find "${baseTemp}" -name 'bsod-runner--*.log' -print -quit 2>/dev/null)" && [ -n "${runnerLog}" ]; do
    sleep 5
done
tail -F "${runnerLog}"
```

The watcher also writes its own lines (each prefixed with a UTC time) to `watcher.log` in the run directory. Once the
armed line below names the run ID, in the same second terminal:

```bash
runId="$(sed -n 's/^bsod-runner: watcher armed for .* (run \(.*\))\.$/\1/p' "${runnerLog}")"
tail -F "/srv/bsod-evidence/${runId}/watcher.log"
```

| Line | Meaning |
|---|---|
| A trace line containing `preflight-rhov: ERROR: [<phase>] ...`, then `bsod-runner: ERROR: preflight failed with status N` | Preflight refused a check. Nothing was armed and the VM was not stopped; `Watch()` returns with `summary` `None`. |
| `preflight passed; preparing watcher for <ns>/<vm> (run=<runId>, ...)` | Preflight passed. The watcher is starting but is not armed yet. |
| `bridge--host-guest.py ping and event watch healthy; watcher armed` | The watcher's own readiness line. |
| `bsod-runner: watcher armed for <ns>/<vm> (run <runId>).`, then `bsod-runner: watching passively; nothing is injected. ...` | Verified armed: the runner read this run's ID from the watcher's readiness marker, `<evidence directory>/<runId>/watcher-ready` (see [`watcher-ready`](../../README.md#watcher-ready-42-b)). The watcher is armed and observing the guest for a crash that happens on its own. A started test or a passed preflight does not mean the watcher is armed. |
| No new lines | Normal while armed: the watcher pings the guest every 5 seconds and logs only `missed ping <n>/<m> (domstate=...)`. Silence alone does not establish a hang. |
| `ERROR [detection]: armed observation phase exceeded <N>s without a crash`, then `bsod-runner: ERROR: watcher/recovery pipeline failed with status 1; ...` | No crash happened on its own before the deadline: exit status 1, `isPassed` false, and the VM is not stopped. |
| `dump progress: <status> (<reason>, writes=<bytes>)` | Logged only after a crash was detected, and only while disk statistics are available: the guest writing its dump to disk. |
| `download progress: <size>` | Logged every 30 seconds during the memory-dump download, only after a crash was detected; the download has no hard time limit. Slow progress alone does not establish a hang: check whether the reported size grows from one sample to the next and whether the evidence storage still has free space (for example `df -h /srv/bsod-evidence`). Check locally; do not share or attach the crash dumps, which may contain host-identifying data. |
| `bsod-runner: evidence verified in <outDir>; VM <ns>/<vm> left Stopped.` | The run passed: exit status 0 and `isPassed` true. |

## Conventions

- Configuration: [`pytest--offline.ini`](pytest--offline.ini) (`testpaths` this directory, `pythonpath` this
  directory and its parent so `fixtures` and `bsod_fixture.libs` import, `python_files = test--*.py test_[A-Z]*.py`,
  `--import-mode=importlib`, no cache provider, strict markers and configuration, warnings are errors). Register any
  new marker there.
- [`conftest.py`](conftest.py) registers every `fxt*` fixture of the modules listed in
  `bsod_fixture.libs.FIXTURE_MODULES`, for this directory only; add a new fixture module to `fixtures/` or
  `../bsod_fixture/libs/` and to that list. When pytest is pointed at a parent directory (which does not read
  `pytest--offline.ini`), `conftest.py` adds the same `.` and `..` directories to the import path itself and leaves
  `test--unit/` out, so such a run still collects only the unittest modules.
- Naming follows the team Best Practices: test files `test--<area>.py` (fixture unit tests
  `test--unit/fixtures/test_<Fixture>.py`, as in lp-chaos), tests `test_<Subject>_<ExpectedBehavior>`,
  fixtures `fxt<Name>`, helper functions in PascalCase, variables in camelCase, single-quoted strings.
- [`live/`](live/) holds only the opt-in live watch, with its own `pytest--live.ini`; `conftest.py` here never
  collects it. Offline tests do not go there.
- New tests use synthetic inputs and the fixtures above. Do not add tests that need a cluster, VM, guest, network,
  credentials or a real dump, or that start any process.
