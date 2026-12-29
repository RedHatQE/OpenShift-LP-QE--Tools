# Data — source-of-truth lookups

Shared JSON tables for the BSOD detector. Scripts that need these values should read them from here; any inline
copy elsewhere has to be kept in sync by hand. Paths are relative to `apps/bsod-detector/`.

## Overview

| File | Contents | Role |
|---|---|---|
| `bugcheck-codes.json` | Bug-check (stop) code -> name and description | Stop-code name reference; non-null `relatedBugCheck` values in `host-signals.json` must resolve in it |
| `crash-control.json` | Desired `CrashControl` registry values, values that must be absent, dump types, page-file location | Desired guest crash-dump policy, checked read-only by `src/scripts/guest/validate-crash-settings.ps1`, which `src/scripts/host/preflight-rhov.sh` runs with it |
| `event-sources.json` | Crash-relevant Windows event log entries | Reference data only; not read at run time |
| `guestfs-image.json` | The pinned default guestfs image and where its digest comes from | Read by `src/scripts/host/preflight-rhov.sh` (image to probe and record) and `src/scripts/host/extract--guest-os--crash-info.sh` (default when run on its own) |
| `host-signals.json` | Host-side kernel-log patterns and Hyper-V enlightenments | Read by `src/scripts/host/collect-host-signals.sh` (host only) |

The golden-image configuration script `src/scripts/guest/configure--OS.ps1` reads none of these files, and neither
did the `golden-image-pre-reboot.ps1` and `golden-image-post-reboot.ps1` scripts it replaced; see
[Windows guest configuration](#windows-guest-configuration).

## Files

### `bugcheck-codes.json`
Bug-check (stop) code -> name + description. `codes` is keyed by the canonical `0x`-prefixed 8-digit hex string;
each entry has `name` and `description`.
- Curated subset (test-harness codes + common real-world crashes). Extend as needed.
- Cross-check: every non-null `relatedBugCheck` in `host-signals.json` must be a key here (see
  [Validation](#validation)).

### `crash-control.json`
Crash-dump registry configuration under `CrashControl`, dump-type semantics, values that must be absent, and the
page-file location. It describes only the desired guest state; configuring a guest is a separate step (see
[Windows guest configuration](#windows-guest-configuration)). "The validator" below is
`src/scripts/guest/validate-crash-settings.ps1`.
- `registryPath`: the `CrashControl` registry key.
- `crashDumpTypes`: named dump types and their `CrashDumpEnabled` value.
- `recommended.crashDumpType` and `recommended.values`: the desired values. The validator takes `CrashDumpEnabled`
  from `crashDumpTypes.<recommended.crashDumpType>` (or `-dumpType`), not from `recommended.values`, so keep the two
  consistent. It expects numbers as `DWord` and strings as `ExpandString`, and never treats a `DedicatedDumpFile`
  listed in `recommended.values` as desired.
- `recommended.absentValues`: names of `CrashControl` values that must not exist. The validator reports each one
  that is present as `must be absent`, and always checks `DedicatedDumpFile` this way, listed or not.
- `pageFile.path` and `pageFile.value`: where the `PagingFiles` registry value lives. The adequacy rule described in
  `pageFile.notes` (a `C:` entry whose initial and maximum sizes are both at least physical RAM + 257 MB) is
  calculated by the validator, not read from this file; `pageFile.notes` is descriptive text only.

Read-only validation flow:
- **Validation contract:** `src/scripts/guest/validate-crash-settings.ps1` loads this file (`-dataFile`, or the
  repository copy when it runs from the repository layout), checks each desired value under `registryPath` for
  presence, registry type and value, checks the required absences and the page file as described above, and reports
  the result in one JSON object (`mismatches`, `matchesRecommended`, `pageFile.adequate`). It never applies or repairs
  settings, never writes the registry, CIM or page file, never reboots, and never downloads, stages or runs any
  program.
- **Preflight:** `src/scripts/host/preflight-rhov.sh` transfers this file to the guest (`BSOD_DET__CRASH_CONTROL__FILE`
  overrides the host path) and runs the validator with `-dataFile`. It accepts only exactly one successful validator
  JSON result (`script` is `validate-crash-settings.ps1`, `action` is `validated`, `ok` is true) with no mismatches,
  `AutoReboot` = 0 and an adequate page file, and stops the run otherwise; preflight never changes crash settings.

### `event-sources.json`
Crash-relevant event log `log` / `source` / `eventId` entries with their `meaning`.
Covers traditional BugCheck events (System/1001), dirty shutdowns (6008),
boot markers (6009, 12, 13), Kernel-Power (41), WER buckets (Application/1001
including LiveKernelEvent), WHEA (18), and Kernel-LiveDump (System/1).
- **Consumers:** none in the active scripts; kept as reference for manual
  EventLog analysis (BugCheck, LiveKernelEvent, dirty shutdown).

### `guestfs-image.json`
The default guestfs image of a run, pinned by digest: preflight's probe Pod checks it for `bash` and `guestfish` and runs
a tiny compressed-archive round trip with the tools the offline extraction uses in it (`mkdir`, `mv`, `test`, `tar zc`), the
metadata records it as `recoveryImage`, and `bsod-watcher.sh` hands that recorded image to the offline extractor, which
runs it with `virtctl guestfs --image`. A digest-pinned `BSOD_DET__GUEST_FS__CTR_IMG` (or preflight's and the watcher's
`--guestfs-image`) replaces it for a run.
- `image`: `source.repository@source.digest`, the only field the scripts read.
- `source`: the repository, the tag the digest was taken from (`20261112_5c3989e66e`), the digest, its media type (an
  OCI image index) and its platforms. The digest is the one the registry reports for that tag. It was verified on
  2026-12-16 in two ways: the `manifest_digest` of the tag in the public Quay API
  (`https://quay.io/api/v1/repository/kubevirt/libguestfs-tools/tag/?specificTag=20261112_5c3989e66e`), and the
  SHA-256 of the raw manifest the registry serves for the tag, over verified TLS. The amd64 image's configuration names
  user 1001.
- To move to another image, read the new tag's digest from the registry and update `image`, `source.tag` and
  `source.digest` together; `test/test-json-validation.bats` checks that `image` is the repository at that digest. Then
  replace the old digest and tag wherever they are quoted: the READMEs and the tests that pin the exact default
  (`test/test-rhov-reliability.bats`, `test/test_recovery.py`, `test/test_guestfs_lifecycle.py`); search for the old
  digest to find them.

### `host-signals.json`
Linux/KVM **host-side** crash-correlation signals invisible from inside the guest: kernel-log patterns (e.g. Intel
split-lock `#AC` traps) and the Hyper-V enlightenment features (`tlbflush`, `ipi`, ...) to read from the libvirt
domain XML.
- `kernelLogSignals[]`: `id`, `pattern` (matched with `grep -P`) and `relatedBugCheck` (may be `null`), plus
  descriptive fields.
- `hypervEnlightenments[]`: `name`, `risk` and `element` (the domain XML element; `name` when absent), plus
  descriptive fields.
- **Consumer:** `src/scripts/host/collect-host-signals.sh` reads both lists, from exactly one JSON document (it refuses
  several); `bsod-watcher.sh` runs it after it detects a crash or freeze. `BSOD_DET__HOST_SIGNALS__FILE` overrides the path. Each non-null `relatedBugCheck` must resolve in
  `bugcheck-codes.json`.

## Windows guest configuration

Configuring the golden image is separate from this data: `src/scripts/guest/configure--OS.ps1` does not read
`crash-control.json` or any other file in this directory, so its values have to be kept in sync with
`crash-control.json` by hand, and no test compares them. See [`src/scripts/guest/README.md`](../scripts/guest/README.md)
for how to run it.

**Current:** `configure--OS.ps1` replaced the separate pre-reboot and post-reboot golden-image scripts in
[pull request #10](https://github.com/redhat-chai-bot/RedHatQE_OpenShift-LP-QE--Tools/pull/10). It runs standalone
inside the Windows guest, by hand, and can be run again: matching registry and page-file values are left as they are.
- It reads no JSON configuration file, including those in this directory; its values are hard-coded in the script.
  Its only JSON is the one-line result object (`success`, `needReboot`, `note`) it prints.
- Those values match `recommended.values` in `crash-control.json`: `CrashDumpEnabled` 7, `AutoReboot` 0,
  `AlwaysKeepMemoryDump` 1, `Overwrite` 1 and `LogEvent` 1 as `DWord`, and `DumpFile` `%SystemRoot%\MEMORY.DMP` as
  `ExpandString`. It compares the registry type as well as the data: a value with the right data but another type (for
  example `DumpFile` as `String`, which the validator reports as `wrong type`) is written again with its type, which
  also sets `needReboot`, so rerunning it and restarting Windows repairs that result.
- It deletes `C:\DedicatedDump.sys` (a locked file only produces a warning and is deleted on a later run) and the
  `DedicatedDumpFile` value if present, turns off the system-managed page file, and sets a single `pagefile.sys`
  entry on the system drive whose initial and maximum sizes are both at least RAM + 257 MB. The validator accepts
  only a `C:` entry, so the two agree only when the system drive is `C:`.
- It never restarts Windows. It reports `needReboot` when a change it made, a locked `C:\DedicatedDump.sys`, or an
  active page file that is missing or too small needs a restart; it is then run again without `-task` after the
  restart to verify. With `-task` it can also install the VirtIO storage drivers and the QEMU Guest Agent from the
  latest virtio-win ISO.

**Before pull request #10 (historical):** `golden-image-pre-reboot.ps1` wrote its own `CrashControl` values and
`golden-image-post-reboot.ps1` checked its own expected values. They did not match this table: the pre-reboot script
set and the post-reboot script required `DedicatedDumpFile`, and the pre-reboot script also wrote `MinidumpDir` and
created a fixed 4096 MB page file, so an image they prepared did not meet this policy.

A change to `recommended.values` or `recommended.absentValues` needs the same change in `configure--OS.ps1`, and a
page-file rule change must be made in that script and in the validator code. The validator checks a guest against
`crash-control.json`, not against any configuration script, regardless of how the guest was configured.

Neither the validator nor preflight runs `configure--OS.ps1` or compares its values with the validator's; preflight
names it only as the place where the QEMU Guest Agent is installed.

## Validation

Keep JSON valid and cross-references intact. The data tests need bats-core, jq, python3 and a `grep` that supports
`-P`; from `apps/bsod-detector/`:

```bash
bats test/test-json-validation.bats test/test-cross-references.bats
```

`test/run-tests.sh` runs them with the rest of the suite. Without bats-core, this subset of the checks runs from
`apps/bsod-detector/`:

```bash
for f in src/data/*.json; do python3 -c "import json;json.load(open('$f'))" \
  && echo "OK  $f" || echo "BAD $f"; done

# every host-signals relatedBugCheck should exist in bugcheck-codes.json
python3 - <<'EOF'
import json
hs=json.load(open('src/data/host-signals.json'))['kernelLogSignals']
bc=set(json.load(open('src/data/bugcheck-codes.json'))['codes'])
bad=[s['id']+':'+s['relatedBugCheck'] for s in hs if s.get('relatedBugCheck') and s['relatedBugCheck'] not in bc]
print("MISSING:",bad) if bad else print("all host-signals relatedBugCheck values resolve")
EOF
```
