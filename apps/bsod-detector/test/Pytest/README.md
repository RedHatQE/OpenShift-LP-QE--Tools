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

## Paths

From the repository root:

| Path | Role |
|---|---|
| `apps/bsod-detector/test/Pytest/setup--fxt--BSODdet.sh.0` | Optional checkout-local virtualenv for this suite (see [Setup](#setup)) |
| `apps/bsod-detector/test/Pytest/requirements--pytest.txt` | pytest, the suite's only test-only dependency |
| `apps/bsod-detector/test/Pytest/run-tests--pytest.sh` | Offline suite runner |
| `apps/bsod-detector/test/Pytest/pytest--offline.ini` | Offline suite configuration |
| `apps/bsod-detector/test/Pytest/conftest.py` | Offline suite only: adds the import paths, registers every `fxt*` fixture of `FIXTURE_MODULES` (`fxtBSODdet` included) and never collects `live/` |
| `apps/bsod-detector/test/Pytest/live/pytest--live.ini` | Live watch configuration; with it, `live/` is pytest's root |
| `apps/bsod-detector/test/Pytest/live/conftest.py` | Live watch only: registers `fxtBSODdet` and takes its `--bsod-*` options; the offline guards are not loaded there |
| `apps/bsod-detector/test/Pytest/fixtures/BSODdet.py` | The one definition of `fxtBSODdet`, registered by both conftest files |

`conftest.py` and `live/conftest.py` are the tool's only conftest files, and each registers the fixtures for its own
root: neither imports the other, and no `pytest_plugins` list or `-p` plugin option is used (`test--setup.py` checks
this).

## Setup

Python 3.10 or later with pytest (the only test-only dependency). Either let the setup script prepare a virtualenv in
this checkout:

```bash
bash apps/bsod-detector/test/Pytest/setup--fxt--BSODdet.sh.0
. apps/bsod-detector/test/Pytest/.venv/bin/activate
```

or make one yourself:

```bash
python3 -m venv /tmp/bsod-detector-pytest
. /tmp/bsod-detector-pytest/bin/activate
pip install -r apps/bsod-detector/test/Pytest/requirements--pytest.txt
```

The setup script ([`setup--fxt--BSODdet.sh.0`](setup--fxt--BSODdet.sh.0); `-h` shows its usage):

- creates the virtualenv `apps/bsod-detector/test/Pytest/.venv` (git-ignored) with `python3 -m venv`, or reuses a
  complete one that is already there, and installs `requirements--pytest.txt` into it with pip from your configured
  package index;
- then lists each test file of this suite with its number of tests (`run-tests--pytest.sh --collect-only -qq`, run by
  the virtualenv's Python); no test runs. It drops `PYTEST_ADDOPTS` and `PYTEST_PLUGINS` for this listing, since
  either could load the live watch's `conftest.py` there, and `BASH_ENV`, which could set them again;
- takes no argument but `-h` or `--help` and needs no root. It deletes nothing, and in the checkout it writes only
  `.venv`; pip also uses its usual user cache and temporary files. A `.venv` that is a symlink or not a complete
  virtualenv (`pyvenv.cfg`, `bin/python` and `bin/activate`, which `venv` writes last) is refused and left as it is, so
  delete it yourself to start over;
- contacts no cluster, downloads or copies no detector (the suite uses the scripts of this checkout) and starts neither
  `bsod-runner.sh` nor the [live watch](#live-passive-watch-opt-in-outside-this-suite), whose terminal 1 makes its own
  virtualenv for every run and does not use `.venv`.

Its name, `.0` suffix included, is that of the setup script in public redhat-chaos/lp-chaos pull request #16 (commit
`5631973`), whose `setup.sh` runs only `setup--fxt--*.sh` files: the suffix keeps the script out of such a loop, so it
runs only when called by name. Unlike that script, it installs no detector. Its behaviour is tested with stand-ins (no
pip, network or cluster) in [`../test-pytest-setup.bats`](../test-pytest-setup.bats), which `../run-tests.sh` runs, and
its text in `test--setup.py`.

Optionally, once the setup script has created `.venv`, update pip in that virtualenv from the repository root:

```bash
apps/bsod-detector/test/Pytest/.venv/bin/python -m pip install --upgrade pip
apps/bsod-detector/test/Pytest/.venv/bin/python -m pip --version
```

The first command updates pip from your configured package index inside `apps/bsod-detector/test/Pytest/.venv` only;
the system Python and any other environment keep their pip (pip also uses its usual user cache and temporary files),
and the setup script itself never upgrades pip. The second shows the pip version that virtualenv now uses.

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
| `test--artifacts.py` | `Classify`, `ArtifactType`, `validate-artifact` output and `Sha256File` on synthetic PNG, dump, ELF, tar.gz, EVTX, JSON and log files (PNG image data: one filter byte per row, split IDAT, Adam7 and palette images pass; empty, short, long, cut or interrupted image data, a bad filter type, a missing PLTE, a bad bit depth and an oversized image fail), the read-only check of the offline extraction archive (complete, partial, empty, unsafe, linked, corrupt and truncated archives, a required file entered twice, a tar without its end-of-archive blocks or with a non-zero block after its members, and its member list against the extractor's file map, read as text), and the representative run directory: exactly its 13 top-level regular files with their kinds and formats, the archives read in memory, the pipeline log and the run-ID readiness marker, and each name's producer (read as text) |
| `test--evidence-summary.py` | `write-summary`: required kinds per mode (natural and snapshot recovery; unknown modes are refused), obsolete stage results neither required nor interpreted, checksum manifest (hashes, also of an optional kind, coverage, malformed, empty and duplicate lines), stage errors, skipped symlinks |
| `test--decisions.py` | `decision` outcomes and precedence, `AdvanceProgress`, the `progress-step` state file, `ParseDomstats`, and `map-disk` on the shared samples in [`../fixtures/`](../fixtures/) |
| `test--isolation.py` | The isolation rules below (inert self-tests), and that every fixture is registered |
| `test--unit/fixtures/test_BSODdet.py` | The opt-in `fxtBSODdet` fixture with an inert process stand-in: registration, no start at setup and no teardown, the opt-in for exactly the configured target, target and setting bounds, the exact `bsod-runner.sh` path, arguments and environment (inherited `BSOD_*` and bash startup settings removed), a non-executable runner and a failed start, result, timeout, kill and interruption handling |
| `test--live-watch.py` | The opt-in live watch package in `live/`, read as text or loaded as module copies and driven by stand-ins: never collected by this suite or a run pointed at a parent directory, its own configuration and a file name no other collector uses, only the fixture, three command-line options and three hooks, the target and evidence directory taken only from options typed on the command line (missing, malformed or untyped values refused, before collection too), indirect parametrization of the fixture only, and one `Watch()` call whose result the test asserts |
| `test--guest-configuration.py` | `configure--OS.ps1` and `validate-crash-settings.ps1`, read as text only (no PowerShell runs): `configure--OS.ps1`'s CrashControl values and types, registry keys, page-file rule and removed values agree with `crash-control.json` and the validator's rules; its documented task bits and JSON result; it never restarts Windows. Both scripts are ASCII. The validator's documented parameters, result fields, issue names and failure shape match its code, its result carries the values preflight accepts, and the fixed page-file entry `configure--OS.ps1` writes is the one it accepts under the documented policy |
| `test--extraction.py` | `extract--guest-os--crash-info.sh`, read as text only: the Stopped check comes before the `virtctl guestfs` helper, and every guestfish call opens the disk read-only with an allow-listed command set |
| `test--removed-paths.py` | Paths removed by merged base pull requests stay removed, and no current code, test or data file refers to them (only the setup's git-ignored `.venv` is skipped) |
| `test--setup.py` | `setup--fxt--BSODdet.sh.0`, read as text only (it never runs here): its shell options and arguments; `python3 -m venv` only where no `.venv` exists, and pip installing only `requirements--pytest.txt` (named index packages only, no path, URL or editable install) into that git-ignored `.venv`; besides those, only `run-tests--pytest.sh --collect-only -qq`, after `PYTEST_ADDOPTS`, `PYTEST_PLUGINS` and `BASH_ENV` are unset; no cluster, download, version-control, privilege, container, deletion or permission command and no `bsod-runner.sh`, watcher or live watch. The tool's conftest files, parsed (only the setup's `.venv` is skipped; other hidden directories stay in): exactly the two above, one definition per registered fixture, no `pytest_plugins` and no `-p` plugin option in either ini file, neither imports the other. This README names their exact paths, and the live terminals keep their own virtualenv |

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
`docs/guide--BSODdet.md` (the same relative names), and its `conftest.py` registration to `FIXTURE_MODULES`. Its
`setup--fxt--BSODdet.sh.0`, which downloads and installs the detector, gives only its name to this suite's setup
script, which prepares the checkout-local virtualenv (see [Setup](#setup)); this fixture uses the scripts of this
checkout. Not carried over: its CLI, VM, Krkn and ODF fixture, Krkn setup, roadmap and repository documentation
changes, which are unrelated to this tool.

Ownership: the cases in the *Here* column above test this tool's `fxtBSODdet` (`fixtures/BSODdet.py`), which the
live watch in `live/` also uses. `test--unit/fixtures/test_BSODdet.py` is the only test file that runs the fixture's
real `Watch()` offline (`test--live-watch.py` drives the live test with a stand-in), and none of its cases duplicates an
lp-chaos test. The fixture of public redhat-chaos/lp-chaos pull request #19, which builds on commit `5631973`, has a
different contract: it runs the watcher of an installed detector, `src/scripts/host/bsod-watcher.sh`, directly
through its own `CmdExec` instead of `bsod-runner.sh`, has no `BSOD_DET__FXT__WATCH_TARGET` opt-in, and returns a
`NamedDict` with `summary` and `summaryErr` but no `isPassed`. Its own unit and offline contract tests in that
repository (`src/PyTest/test--unit/fixtures/test_BSODdet.py` and the `fxtBSODdet` contract tests in
`src/PyTest/test--contract/`) own that contract. The table above maps only the cases of commit `5631973`.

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
  `conftest.py`, which it drives with stand-ins only. `test--setup.py` reads the setup script,
  `requirements--pytest.txt`, both ini files, the tool's `.gitignore` and this README as text, and parses the Python
  files of the tool's `test/` directory without running them.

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

- **Cluster context** (terminal 1 only): a host shell whose `oc` is logged in to the cluster that runs the VM. The
  fixture passes this environment to the runner apart from `BSOD_*` settings, and never reads, sets or logs
  credentials. The host tools and permissions are those of the runner README's
  [Prerequisites](../../src/scripts/bsod-pipeline/README.md#prerequisites). Check in this shell which `oc` and `virtctl`
  it resolves and their versions, as the app README's [Tooling Verification](../../README.md#tooling-verification)
  describes.
- **Target**: one disposable Windows test VM that you are authorized to watch and whose crash and stop are acceptable,
  already Running (`runStrategy: Manual`, a responding QEMU guest agent) and prepared with `configure--OS.ps1`. Neither
  the fixture nor the runner starts it.
- **Panic reporting**: the example VM templates in [`src/spec/`](../../src/spec/README.md) are optional; a custom
  Windows VM can be watched too. The watcher's panic-event path (a KubeVirt `GuestPanicked` event for the VM seen since
  the watcher armed, checked once the missed-ping threshold is reached) works only if the VM reports a bug check to the
  hypervisor; without that, the capture decision rests on the other signals (domain state, VMI phase and launcher Pod).
  With an `isa` panic device, as in the example, Windows needs the virtio-win `pvpanic` driver, which
  `configure--OS.ps1` does not install. The runner's best-effort `pvpanic-pci` hot-add (see **Side effects** below)
  tries to add a separate device: it does not replace the guest driver and does not guarantee that a crash is reported.
- **Storage**: an existing evidence directory, given as an absolute path that is not a symlink, which you can write to.
  Preflight refuses an `overlay`, `tmpfs`, `ramfs` or `rootfs` filesystem, the root filesystem (a containing mount at
  `/`, unless the test identity marker is present) and less than 20 GiB free (default). The
  system-disk PVC and the snapshot class must be as the runner README lists.
- **Side effects** (the runner README's [Effects](../../src/scripts/bsod-pipeline/README.md#effects)):
  - Preflight creates the memory-dump and evidence PVCs when they are missing and keeps them. It runs and deletes a
    probe Pod, and leaves the read-only validator and `crash-control.json` in the guest's `C:\Windows\Temp`.
  - The runner patches the domain on a best-effort basis (`pvpanic`, `on_crash=preserve`).
  - Only after a crash that happens on its own does the watcher capture evidence and stop the VM. Nothing restarts the
    VM, so it stays Stopped.
  - Unless the watcher completes its capture decision for such a crash before the deadline, the run fails and the VM is
    not stopped (also for a crash that began shortly before the deadline but was not decided before it).
- **One watch at a time**: no other `Watch()` call, runner or watcher against the same VM, and no parallel test runs.
- **Two terminals**: as the same user on the same host, with bash 4.4 or later, GNU coreutils (`mktemp`, `stat`,
  `tail` with `--pid`), GNU findutils (`find`) and util-linux `flock`, as on RHEL or Fedora. Terminal 2 makes no
  cluster call.

The package has its own configuration and stays out of every other run:

- [`live/pytest--live.ini`](live/pytest--live.ini) sets the import paths and collects only `watch--*.py`. Used as `-c`
  with `live/` as the only path, it makes `live/` pytest's root, so this suite's `conftest.py` and its offline guards
  are not loaded there. Spell both paths the same way, as terminal 1 below does.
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

Terminal 1 runs the watch. Terminal 2 follows the runner log and prints the run ID once the runner reports the watcher
armed. Nothing has to be copied from one terminal to the other: terminal 1 publishes its run through a private local
handoff (see [Handoff between the terminals](#handoff-between-the-terminals)).

### Terminal 1: run the watch

From the repository root, set the two values for your authorized test VM and your evidence directory, then paste the
rest unchanged. `bsodTarget` is the only place where the target is written: it sets both `--bsod-target` and the opt-in
`BSOD_DET__FXT__WATCH_TARGET`.

```bash
bsodTarget='<namespace>/<vm>'                    # The one authorized test VM.
bsodEvidenceDir='<absolute evidence directory>'  # Existing, readable and writable, not a symlink.

( set -euxo pipefail; shopt -s inherit_errexit
    umask 077   # Everything this terminal creates is private.
    typeset pytestDir="${PWD}/apps/bsod-detector/test/Pytest"
    typeset handoffDir="${XDG_RUNTIME_DIR:-${HOME}/.cache}/bsod-detector--live-watch"
    typeset dnsLabelRe='[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?'
    typeset runDir=''
    [ -f "${pytestDir}/live/pytest--live.ini" ] || { echo 'run this from the repository root' 1>&2; exit 1; }
    [[ "${bsodTarget}" =~ ^${dnsLabelRe}/${dnsLabelRe}$ ]] ||
        { echo "bsodTarget is not <namespace>/<vm>: ${bsodTarget}" 1>&2; exit 1; }
    if [[ "${bsodEvidenceDir}" != /* ]] || ! [ -d "${bsodEvidenceDir}" ] || [ -L "${bsodEvidenceDir}" ] ||
        ! [ -r "${bsodEvidenceDir}" ] || ! [ -w "${bsodEvidenceDir}" ] || ! [ -x "${bsodEvidenceDir}" ]; then
        echo "evidence directory ${bsodEvidenceDir}: not absolute, missing, a symlink or not readable and writable" 1>&2
        exit 1
    fi
    # The private handoff directory (mode 0700) and its lock: one live watch of this account at a time. A follower's
    #   check holds the lock for an instant only, hence a short wait instead of none.
    mkdir -p -- "${handoffDir}"
    if [ -L "${handoffDir}" ] || ! [ -O "${handoffDir}" ]; then
        echo "${handoffDir} is a symlink or not owned by you" 1>&2; exit 1
    fi
    chmod 700 -- "${handoffDir}"
    exec 9> "${handoffDir}/lock"
    flock -w 5 9 || { echo 'another live watch of this account is still running; wait until it ends' 1>&2; exit 1; }
    rm -f -- "${handoffDir}/current-run"
    # A new private directory (mode 0700) for this run: its own virtualenv and a new --basetemp.
    runDir="$(mktemp -d)"
    python3 -m venv "${runDir}/venv"
    "${runDir}/venv/bin/python" -m pip install -r "${pytestDir}/requirements--pytest.txt"
    # Publish the run for terminal 2: written aside, then renamed into place. BASHPID is this subshell, which `exec`
    #   turns into pytest; pytest keeps the lock until it exits.
    printf '%s\n' "${runDir}" "${bsodTarget}" "${BASHPID}" 1> "${handoffDir}/current-run.new"
    mv -f -- "${handoffDir}/current-run.new" "${handoffDir}/current-run"
    unset PYTEST_ADDOPTS
    export BSOD_DET__FXT__WATCH_TARGET="${bsodTarget}" PYTHONDONTWRITEBYTECODE=1
    exec "${runDir}/venv/bin/python" -m pytest -c "${pytestDir}/live/pytest--live.ini" "${pytestDir}/live" -v -s \
        --basetemp "${runDir}/basetemp" --bsod-target "${bsodTarget}" --bsod-evidence-dir "${bsodEvidenceDir}"
)
echo "exit status: $?"
```

- The opt-in exists only inside the subshell, for this run. `unset PYTEST_ADDOPTS` keeps options from the environment
  out, and `PYTHONDONTWRITEBYTECODE=1` keeps bytecode out of the checkout.
- Every run starts from a new local run directory from `mktemp -d` (mode 0700) with its own virtualenv and a new
  `--basetemp`, so no earlier runner log is emptied (pytest empties an existing `--basetemp` when it starts) and no
  other user can read the log. For another run, paste the block again instead of running pytest again in an earlier
  local run directory.
- pytest runs in the foreground, so its output, a failed test (with `logPath` in the assertion message) and its summary
  appear in this terminal. `exit status:` then shows pytest's exit status (for example 0: passed, 1: the test failed,
  because `Watch()` refused to start or `isPassed` is false, 2: interrupted, 4: usage error) or, after the message of
  the check that stopped the subshell before pytest, that check's status.
- To check the command without starting anything, append `--collect-only` to the pytest line: pytest lists the one
  test and exits. To change the watch deadline, append `--bsod-armed-timeout-sec <seconds>`.
- `Watch()` blocks until the runner exits. That covers preflight (bounded by `BSOD_DET__PREFLIGHT__TIMEOUT`, default
  1800 seconds), the watcher's start (`BSOD_DET__READY__TIMEOUT`, default 300 seconds), the armed watch of up to
  `armedTimeoutSec` and, after a crash, the capture and offline extraction; the fixture's `timeoutSec` bounds the whole
  run. While it waits, pytest prints nothing new here (terminal 2 shows the progress); `-s` shows the final `print`.
  Ctrl-C ends the test, and the fixture then asks its runner to stop (the guide's
  [Lifecycle and Results](docs/guide--BSODdet.md#lifecycle-and-results)).
- The local run directory stays for review: the trace at the start of this terminal shows it as `runDir`, and
  `logPath` lies under its `basetemp/`. Delete it once you no longer need the runner log.

### Terminal 2: follow the runner log and print the run ID

Open a second terminal on the same host, as the same user, before or during the run, and paste this block unchanged.
It needs no path, target or run ID.

```bash
( set -euo pipefail; shopt -s inherit_errexit
    # No xtrace: this terminal shows only the runner log and a few lines of its own.
    typeset handoffDir="${XDG_RUNTIME_DIR:-${HOME}/.cache}/bsod-detector--live-watch"
    typeset dnsLabelRe='[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?'
    typeset runDir='' target='' pytestPid='' runnerLog='' armedRe='' startStamp='' stamp=''
    typeset -i waitedSec=0 isRunning=0
    # The handoff as this terminal finds it (inode and modification time); a later publication changes them.
    startStamp="$(stat -c '%i %y' -- "${handoffDir}/current-run" 2> /dev/null)" || startStamp=''
    # 1. Up to 600 s for a run. The handoff counts when it changed after this terminal started (also for a run that
    #   ended at once) or when the pytest it names is alive while the lock is held; any other handoff is stale. Stamped
    #   before it is read, so the stamp is never newer than the content.
    while :; do
        stamp="$(stat -c '%i %y' -- "${handoffDir}/current-run" 2> /dev/null)" || stamp=''
        if [ -n "${stamp}" ] &&
            { read -r runDir && read -r target && read -r pytestPid; } 2> /dev/null 0< "${handoffDir}/current-run" &&
            [[ "${pytestPid}" =~ ^[1-9][0-9]*$ ]]; then
            if [ "${stamp}" != "${startStamp}" ] ||
                { kill -0 "${pytestPid}" 2> /dev/null && ! flock -n -s "${handoffDir}/lock" true 2> /dev/null; }; then
                break
            fi
        fi
        ((waitedSec < 600)) || { echo "no live watch in ${handoffDir} within 600 s" 1>&2; exit 1; }
        sleep 2; waitedSec+=2
    done
    if ! [[ "${target}" =~ ^${dnsLabelRe}/${dnsLabelRe}$ ]] || ! [ -d "${runDir}" ] || [ -L "${runDir}" ] ||
        ! [ -O "${runDir}" ]; then
        echo "unexpected handoff in ${handoffDir}/current-run" 1>&2; exit 1
    fi
    # 2. Up to 120 s for the fixture to start the runner; stop at once when pytest ends first.
    waitedSec=0
    while :; do
        if kill -0 "${pytestPid}" 2> /dev/null; then isRunning=1; else isRunning=0; fi
        runnerLog="$(find "${runDir}/basetemp" -mindepth 2 -maxdepth 2 -type f -name 'bsod-runner--*.log' \
            -print -quit 2> /dev/null)" || runnerLog=''
        [ -z "${runnerLog}" ] || break
        ((isRunning)) || { echo 'pytest ended before it started the runner; see terminal 1' 1>&2; exit 1; }
        ((waitedSec < 120)) || { echo 'pytest started no runner within 120 s; see terminal 1' 1>&2; exit 1; }
        sleep 2; waitedSec+=2
    done
    # 3. The runner log from its first line until pytest ends. The run ID comes only from the runner's own armed line.
    armedRe='^bsod-runner: watcher armed for '"${target}"' \(run ([0-9]{8}T[0-9]{6}Z-watch-[0-9]+-[0-9]+)\)\.$'
    echo "following the runner log of ${target} until pytest ends; Ctrl-C stops only this terminal" 1>&2
    tail -n +1 -F --pid="${pytestPid}" -- "${runnerLog}" | {
        typeset line='' runId=''
        while IFS= read -r line || [ -n "${line}" ]; do
            printf '%s\n' "${line}"
            if [ -z "${runId}" ] && [[ "${line}" =~ ${armedRe} ]]; then
                runId="${BASH_REMATCH[1]}"
                echo ">>> Run ID: ${runId} (the runner reports the watcher armed)"
            fi
        done
        if [ -n "${runId}" ]; then
            echo ">>> pytest ended; Run ID: ${runId}. The result is in terminal 1."
        else
            echo '>>> pytest ended before the runner reported the watcher armed: no Run ID. See terminal 1.'
        fi
    }
    true
)
```

- It waits up to 600 seconds for a run and then up to 120 seconds for the runner log. When pytest ends first, for
  example on a usage error, a refused `Watch()` or `--collect-only`, it says so at once and points to terminal 1, where
  pytest shows why. This needs terminal 2 to be running before that run ends: started later, it takes the ended run's
  handoff as stale and waits for the next run (Ctrl-C ends the wait).
- It shows the runner log from its first line, so starting it late misses nothing, and follows the log until pytest
  ends. It then stops by itself (`tail --pid`) with a last line that repeats the run ID or says that there is none.
- Ctrl-C stops only this terminal; the run in terminal 1 goes on. Paste the block again to follow the run from the
  first line.
- The run ID is printed only from the runner's line `bsod-runner: watcher armed for <namespace>/<vm> (run <runId>).`,
  matched as a whole line with this run's target and the runner's run ID format. The runner prints it only after it has
  read this run's ID back from the watcher's readiness marker. A shell trace line shows the `printf` command instead
  of this output, and the watcher's `preflight passed; ... (run=<runId>, ...)` line and preflight's output have other
  forms, so none of them can set it; pytest's own output, collection included, stays in terminal 1. The log is the one
  this run's fixture created in its new `--basetemp`, so the line comes from the current runner. Without that line, no
  run ID is printed.

### Handoff between the terminals

- **Where**: `${XDG_RUNTIME_DIR:-${HOME}/.cache}/bsod-detector--live-watch`, mode 0700; terminal 1 refuses it when it
  is a symlink or owned by someone else. It holds only `lock`, `current-run` and, while it is written,
  `current-run.new`. `current-run` names the local run directory, the target and pytest's process ID; no credential
  or log goes there. A shell where `XDG_RUNTIME_DIR` is set and one where it is not use different directories:
  terminal 2 then waits in vain, and its message names the directory it looked at.
- **Publication**: terminal 1 takes an exclusive lock on `lock` before it creates its local run directory, removes the
  previous run's `current-run`, and once the virtualenv is ready writes `current-run.new` and renames it to
  `current-run`. A rename in one directory replaces the file in one step, so a reader sees the whole old file, the whole
  new one, or none.
- **Stale handoff**: `exec` hands the lock to pytest (the runner does not inherit it), and the kernel releases it when
  pytest exits for any reason, including a kill or a closed terminal. Terminal 2 notes the inode and modification time
  of `current-run` when it starts and accepts the file only when the pytest it names is alive while the lock is held
  (only the lock holder publishes, and a run is that pytest from publication to exit), or when the file has changed
  since then (a run published after terminal 2 started, also one that ended at once); no clocks are compared. Any other
  handoff of an ended run is ignored, also in the instant between a new run taking the lock and removing it (unless
  its process ID was already reused by another live process of yours), and the next run removes it before it publishes
  its own. A terminal 2 that took the handoff
  just before its run ended shows that run's log to the end and stops.
- **Concurrent runs**: while the lock is held, a second terminal 1 of the same account waits 5 seconds (a follower's
  check holds the lock for an instant only) and then stops before it creates its local run directory or touches the
  handoff. So one run at a time writes `current-run`: it is absent while that run prepares its virtualenv, then names
  that run, and stays after the run ends. The lock covers only this account's handoff directory; the rule "One watch at
  a time" above still applies to other accounts and hosts. Any number of terminal 2 followers can run, since they only
  read.
- **Bounded waits**: terminal 2 waits at most 600 seconds for a run and 120 seconds for the runner log, and stops at
  once when pytest ends first. Following the log then lasts as long as the run, which the fixture bounds.

### Reading the runner log

The runner log (`logPath`, `bsod-runner--<n>.log` in the test's directory under `--basetemp`) holds the runner's and
the watcher's output, together with their shell trace. The watcher also writes its own lines (each prefixed with a UTC
time) to `watcher.log` in this run's directory under the evidence directory, `<evidence directory>/<runId>/`, which
stays with the evidence.

| Line | Meaning |
|---|---|
| A trace line containing `preflight-rhov: ERROR: [<phase>] ...`, then `bsod-runner: ERROR: preflight failed with status N` | Preflight refused a check. Nothing was armed and the VM was not stopped; `Watch()` returns with `summary` `None`, and terminal 2 prints no run ID. |
| `preflight passed; preparing watcher for <ns>/<vm> (run=<runId>, ...)` | Preflight passed. The watcher is starting but is not armed yet. |
| `bridge--host-guest.py ping and event watch healthy; watcher armed` | The watcher's own readiness line. |
| `bsod-runner: watcher armed for <ns>/<vm> (run <runId>).`, then `bsod-runner: watching passively; nothing is injected. ...` | Verified armed: the runner read this run's ID from the watcher's readiness marker, `<evidence directory>/<runId>/watcher-ready` (see [`watcher-ready`](../../README.md#watcher-ready-42-b)), and terminal 2 prints `>>> Run ID: <runId>`. The watcher is armed and observing the guest for a crash that happens on its own. A started test or a passed preflight does not mean the watcher is armed. |
| No new lines | Normal while armed: the watcher pings the guest every 5 seconds and logs only `missed ping <n>/<m> (domstate=...)`. Silence alone does not establish a hang. |
| `ERROR [detection]: armed observation phase exceeded <N>s without a crash`, then `bsod-runner: ERROR: watcher/recovery pipeline failed with status 1; ...` | The watcher completed no capture decision before the deadline: no crash happened on its own, or one that began shortly before the deadline was not decided before it. Exit status 1, `isPassed` false, and the VM is not stopped. |
| `dump progress: <status> (<reason>, writes=<bytes>) [<phase>]` | Logged only after a crash was detected, and only while disk statistics are available: the guest writing its dump to disk. Lines marked `[during capture, informational only]`, even `complete`, confirm nothing; the VM stop waits for a fresh `[post-capture window]` and `dump progress: post-capture window confirmed (...)`. A `WARN: dump write quiescence after the evidence capture is not confirmed` line comes before the stop: the watcher then attempts a best-effort VM stop. Only a following `VM stopped, virt-launcher pod gone, guest PVC <pvc> Bound; ...` line confirms the stop and the recovery readiness. Without it the VM's state is unknown (the stop or a readiness check may have failed, with an `ERROR [stop]: ...` line; a later check may have refused the recovery after the VM stopped; or the run may have been interrupted, not always with an error line): check the VM's status before assuming that it is Stopped or still running. Either way, the unconfirmed quiescence (a `dump-completion` stage error) fails the run (see the host README's [`bsod-watcher.sh`](../../src/scripts/host/README.md#bsod-watchersh)). |
| `download progress: <size>` | Logged every 30 seconds during the memory-dump download, only after a crash was detected; the download has no hard time limit. Slow progress alone does not establish a hang: check whether the reported size grows from one sample to the next and whether the evidence storage still has free space (for example with `df -h` on the evidence directory). Check locally; do not share or attach the crash dumps, which may contain host-identifying data. |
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
- [`setup--fxt--BSODdet.sh.0`](setup--fxt--BSODdet.sh.0) only prepares `.venv` from `requirements--pytest.txt`. Keep it
  that way: no download or copy of the detector, no cluster call or crash tooling, and no start of `bsod-runner.sh`,
  the watcher or the live watch.
- New tests use synthetic inputs and the fixtures above. Do not add tests that need a cluster, VM, guest, network,
  credentials or a real dump, or that start any process.
