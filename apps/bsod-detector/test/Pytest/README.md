# Offline pytest suite

Parametrized pytest tests of the detector's passive helpers, on synthetic inputs only: artifact classification and
validation, evidence-summary metadata, capture decisions and dump-write progress in
[`src/scripts/host/reliability.py`](../../src/scripts/host/reliability.py), and contracts of the other scripts read as
text. No cluster, VM, guest, network, credential, real crash dump or child process is used, and nothing is crashed or
changed outside a temporary directory.

Everything in this suite is offline. Watching a real test VM is a run of the pipeline entry point `bsod-runner.sh`,
described in the [runner README](../../src/scripts/bsod-pipeline/README.md); this suite never starts it.

This suite is separate from [`../run-tests.sh`](../run-tests.sh), which runs the unittest and Bats suites and does not
run this one. This suite collects the `test--*.py` files in this directory, never the lower-case `test_*.py` unittest
modules next to this directory.

## Paths

From the repository root:

| Path | Role |
|---|---|
| `apps/bsod-detector/test/Pytest/setup--fxt--BSODdet.sh.0` | Optional checkout-local virtualenv for this suite (see [Setup](#setup)) |
| `apps/bsod-detector/test/Pytest/requirements--pytest.txt` | pytest, the suite's only test-only dependency |
| `apps/bsod-detector/test/Pytest/run-tests--pytest.sh` | Offline suite runner |
| `apps/bsod-detector/test/Pytest/pytest--offline.ini` | Offline suite configuration |
| `apps/bsod-detector/test/Pytest/conftest.py` | Adds the import path and registers every `fxt*` fixture of `FIXTURE_MODULES` |

`conftest.py` is the tool's only conftest file, and no `pytest_plugins` list or `-p` plugin option is used
(`test--setup.py` checks this).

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
  either could change what it collects or loads, and `BASH_ENV`, which could set them again;
- takes no argument but `-h` or `--help` and needs no root. It deletes nothing, and in the checkout it writes only
  `.venv`; pip also uses its usual user cache and temporary files. A `.venv` that is a symlink or not a complete
  virtualenv (`pyvenv.cfg`, `bin/python` and `bin/activate`, which `venv` writes last) is refused and left as it is, so
  delete it yourself to start over;
- contacts no cluster, downloads or copies no detector (the suite uses the scripts of this checkout) and starts neither
  `bsod-runner.sh` nor the watcher.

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
| `test--guest-configuration.py` | `configure--OS.ps1` and `validate-crash-settings.ps1`, read as text only (no PowerShell runs): `configure--OS.ps1`'s CrashControl values and types, registry keys, page-file rule and removed values agree with `crash-control.json` and the validator's rules; its documented task bits and JSON result; it never restarts Windows. Both scripts are ASCII. The validator's documented parameters, result fields, issue names and failure shape match its code, its result carries the values preflight accepts, and the fixed page-file entry `configure--OS.ps1` writes is the one it accepts under the documented policy |
| `test--extraction.py` | `extract--guest-os--crash-info.sh`, read as text only: the Stopped check comes before the `virtctl guestfs` helper, and every guestfish call opens the disk read-only with an allow-listed command set |
| `test--removed-paths.py` | Paths removed by merged base pull requests stay removed, and no current code, test or data file refers to them (only the setup's git-ignored `.venv` is skipped) |
| `test--setup.py` | `setup--fxt--BSODdet.sh.0`, read as text only (it never runs here): its shell options and arguments; `python3 -m venv` only where no `.venv` exists, and pip installing only `requirements--pytest.txt` (named index packages only, no path, URL or editable install) into that git-ignored `.venv`; besides those, only `run-tests--pytest.sh --collect-only -qq`, after `PYTEST_ADDOPTS`, `PYTEST_PLUGINS` and `BASH_ENV` are unset; no cluster, download, version-control, privilege, container, deletion or permission command and no `bsod-runner.sh` or watcher. The tool's conftest files, parsed (only the setup's `.venv` is skipped; other hidden directories stay in): exactly the one above, which imports none of the tool's modules and defines no fixture of its own, one definition per registered fixture, no `pytest_plugins` and no `-p` plugin option in the ini file. This README names their exact paths |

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
- The suite starts no process. The guard has no exemption for any command, argv or path, and no fixture starts one.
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
  (`test--artifacts.py`). `test--setup.py` reads the setup script, `requirements--pytest.txt`, the ini file, the
  tool's `.gitignore` and this README as text, and parses the Python files of the tool's `test/` directory without
  running them.

## Fixtures

The reusable fixtures and their helpers have one source each: the `bsod_fixture.libs` package in
[`../bsod_fixture/libs/`](../bsod_fixture/libs/) (`isolation.py`, `artifacts.py`, `components.py`).

| Fixture | Scope | Gives |
|---|---|---|
| `fxtOfflineModuleGuard` | module, autouse | The process and network refusals above |
| `fxtOfflineGuard` | function, autouse | The per-test environment above |
| `fxtEvidenceDir` | function | An empty run directory under `tmp_path` |
| `fxtArtifacts` | function | `ArtifactFactory` writing synthetic artifacts into `fxtEvidenceDir`, one at a time or as the representative run (`RepresentativeRun()`) |
| `fxtReliability` | module | `reliability.py` as a module |
| `fxtRunReliability` | function | `(argList) -> (exit status, JSON output)` for one `reliability.py` command |
| `fxtSampleFile` | function | `(name) -> path` of a read-only sample in `../fixtures/` |

`RepresentativeRun()` writes a fixture contract for one passive run directory (named after its run ID): the
12 files the runner, preflight, watcher and extractor write before the summary, which `write-summary` adds as the
13th. `test--artifacts.py` holds them to exactly `bsod-screenshot.png`, `domain-bsod.xml`, `evidence-summary.json`,
`guest-fs--crash-info--sda3.tgz`, `host-signals.json`, `launcher-compute.log`, `pre-bsod-domain.xml`,
`recovery-metadata.json`, `stage-errors.jsonl`, `vmi-spec.json`, `vm-memory.elf.tar.gz`, `watcher.log` and
`watcher-ready`, all regular files. The Windows dump copy is a small inert PAGEDU64 header inside the extraction
archive (laid out as `tar zc -C <dir> ./` writes it), never a top-level file, and the memory capture is a separate
synthetic ELF core archive. This is a fixture contract, not a claim that every real run writes all 13 entries or no
optional artifact.

## Conventions

- Configuration: [`pytest--offline.ini`](pytest--offline.ini) (`testpaths` this directory, `pythonpath` its parent
  so `bsod_fixture.libs` imports, `python_files = test--*.py`, `--import-mode=importlib`, no cache provider, strict
  markers and configuration, warnings are errors). Register any new marker there.
- [`conftest.py`](conftest.py) registers every `fxt*` fixture of the modules listed in
  `bsod_fixture.libs.FIXTURE_MODULES`, for this directory only; add a new fixture module to `../bsod_fixture/libs/` and
  to that list. When pytest is pointed at a parent directory (which does not read `pytest--offline.ini`),
  `conftest.py` adds the same `..` directory to the import path itself; such a run still collects only the unittest
  modules, since no file here matches pytest's default file name patterns.
- Naming follows the team Best Practices: test files `test--<area>.py`, tests `test_<Subject>_<ExpectedBehavior>`,
  fixtures `fxt<Name>`, helper functions in PascalCase, variables in camelCase, single-quoted strings.
- [`setup--fxt--BSODdet.sh.0`](setup--fxt--BSODdet.sh.0) only prepares `.venv` from `requirements--pytest.txt`. Keep it
  that way: no download or copy of the detector, no cluster call or crash tooling, and no start of `bsod-runner.sh`
  or the watcher.
- New tests use synthetic inputs and the fixtures above. Do not add tests that need a cluster, VM, guest, network,
  credentials or a real dump, or that start any process.
