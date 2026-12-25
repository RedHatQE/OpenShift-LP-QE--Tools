# Host Scripts

Scripts that run on the orchestration host (CI operator machine or laptop).

Current extraction contract: `extract--guest-os--crash-info.sh --metadata METADATA.json` reads the shared output directory from metadata and writes `guest-fs--crash-info--<partition>.tgz` from the complete set of one NTFS partition, recursively mapping raw pagefile.sys bytes to MEMORY.DMP and retaining EVTX source paths. The archive goes to a private temporary file in the output directory and replaces the final one only after the read-only archive check (`reliability.py validate-artifact --type archive`, the check the watcher also applies) accepts it, so a failed or rejected archive never replaces an existing one. It does not convert dump bytes, retain loose EVTX or generate JSON/checksums. Its final reliability summary call remains commented out. Its single EXIT trap runs the cleanup (this run's temporary archive, virtctl and the helper Pod) once, but only when Bash executes that trap: after a SIGKILL (for example the watcher's `--kill-after`, also while the cleanup is still running) or the rare TERM under the watcher's `timeout` that ends Bash without its EXIT trap, the temporary archive can be left and the helper Pod is not deleted by the extractor, and a signal in the instant between `mktemp` and recording the file's name leaves that file even when the trap runs. An interrupted or timed-out run therefore does not prove that the cleanup ran or completed (details under the `extract--guest-os--crash-info.sh` Responsibilities below). A successful exit does not establish that an archive was written (no partition may hold the complete set); the watcher still requires one new complete archive.

These scripts manage the full BSOD detection and artifact extraction pipeline orchestrated from outside the Kubernetes cluster.

---

## Files Overview

| File | Purpose |
|------|---------|
| `preflight-rhov.sh` | Fail-closed pre-run validation; generates recovery metadata |
| `bsod-watcher.sh` | Crash watcher run by `../bsod-pipeline/bsod-runner.sh`; reaches the guest only through `bridge--host-guest.py` |
| `extract--guest-os--crash-info.sh` | Offline NTFS artifact extraction from stopped guest disk |
| `bridge--host-guest.py` | QEMU Guest Agent bridge (`ping`, `exec`, `put`, `psfile`) on an explicit, validated target; the only guest path of the watcher and preflight |
| `reliability.py` | Artifact validation, decision logic, summary generation |
| `collect-host-signals.sh` | Parse host-side KVM/Hyper-V crash correlation signals |

---

## Script Overview

### Pipeline entry point: `../bsod-pipeline/bsod-runner.sh`

The entry point for one passive evidence run against a disposable test VM. Its
options, environment variables, effects and troubleshooting are in [`../bsod-pipeline/README.md`](../bsod-pipeline/README.md).
It runs `preflight-rhov.sh`, then `bsod-watcher.sh` with the preflight metadata and a readiness file, and sends no guest
command itself.

---

### `bsod-watcher.sh`

**Purpose**: Passive crash watcher started by `bsod-runner.sh` with `--metadata` and `--ready-file`; without `--metadata` it
runs `preflight-rhov.sh` itself. Run `bsod-watcher.sh --help` for the options.

- Reaches the guest only through `bridge--host-guest.py` next to it, and stops at startup when that file is missing.
- Arms with one bridge ping and a KubeVirt `Panicked` event watch, then writes the run ID to `--ready-file`.
- Pings every `--interval` seconds; after `--miss` missed pings, `reliability.py decision` decides from domstate, VMI phase,
  launcher-pod presence and the event watch whether to capture.
- Responds (capture, then the VM stop) only to a capture decision completed before the armed deadline; one completed at
  or after it ends the watch as expired, without capture or a VM stop, also when the crash began shortly before the
  deadline (the watcher cannot tell when it began), and logs `capture decision completed after the armed deadline`.
- Captures `domain-bsod.xml`, a screenshot, the KubeVirt memory dump (downloaded with `--port-forward` through a
  VirtualMachineExport it creates and then deletes by name and UID; see the export check below) and host signals, samples
  the dump write progress (next point), stops the VM and runs `extract--guest-os--crash-info.sh --metadata` with
  `BSOD_DET__GUEST_FS__CTR_IMG` set to the metadata's `recoveryImage`, the guestfs image preflight probed. It never restarts
  the VM.
- Memory export check: right before it creates its VirtualMachineExport, the watcher lists the VirtualMachineExports of
  the VM namespace once (`oc get virtualmachineexports.export.kubevirt.io -o json`, read-only, 30 s timeout plus a 5 s kill
  grace). An export whose source is the memory-dump PVC (that exact name, kind `PersistentVolumeClaim`, core API group:
  `apiGroup` absent, null or empty, as KubeVirt reads it), in any phase and from any creator, a terminating one included,
  stops the export step: a `memory` stage error names each blocker with its phase, the run creates no export, and it
  changes or deletes no existing export or PVC. A list that fails (denied, timed out or any other error), or output that is
  not one complete JSON `List` (or `VirtualMachineExportList`) of VirtualMachineExports each with a name and a source (for
  example another kind, or a partial list with a `continue` token or remaining items), stops the export step too, with its
  own message (the cause is in `watcher.log`); it is never taken as empty. The check runs in a subshell with xtrace off,
  so the list (every export of the namespace, with its labels, annotations and status) is not written to the trace; the
  watcher's trace resumes after it. As with any failed memory capture, the watcher then goes on (the summary fails; see the
  runner README). The account needs `list` on VirtualMachineExports in the namespace already (preflight checks it and
  grants nothing). This is a check, not an atomic lock: an export created after the list is read is not seen.
- Dump write progress: the guest disk's write counter (`virsh domstats --block` for the recorded disk target, evaluated by
  `reliability.py progress-step`) is sampled every `--interval` seconds. During the screenshot, memory dump and host-signal
  captures, a background sampler only logs it (`[during capture, informational only]`): what it sees, a quiet result (even
  `complete`) or statistics that stay unavailable for five samples in a row (after which it stops), is never carried
  forward, because writes can resume while the capture runs (a memory export can outlast an idle window). Once the capture
  returns, the watcher stops that sampler and waits until it has exited: a domstats read in progress finishes first and is
  not evaluated. It then requires a fresh window in a separate state file: a new baseline, then `--idle-samples` (default
  3) consecutive valid samples without write progress. Write progress starts the count again, and an unavailable or invalid
  sample (a regressed counter included) discards the window, so the next valid sample is a fresh baseline. When the window
  is not confirmed (the deadline below passes, or the statistics stay unavailable for five samples in a row), the watcher
  records `dump-completion` stage errors, which fail the summary, and still stops the VM, best effort; a terminated
  virt-launcher pod is then logged as expected instead of recorded as a statistics failure, but the window stays
  unconfirmed. A confirmed window shows only that no writes were seen during it: writes between its last sample and the
  stop are not observed, so it does not prove that Windows finished writing the dump, and the later archive check does not
  either.
- Dump write progress timing: `--quiesce-wait` (default 900 s) is the nominal budget, counted from the end of the capture;
  the wait for the sampler counts against it. Only a window sample that completes before that deadline counts, and no
  window request or pause starts after it. The VM stop is requested right after a confirmed window, so it comes at least
  `--idle-samples` × `--interval` seconds (15 s by default) after the capture. Past the budget, requests still running end
  by bounded process teardown: each window request (domstats read, evaluation, pod-phase read) gets only the time left,
  and each request of the capture sampler at most `--quiesce-wait` seconds (and its own 30 s or 20 s), so the one in
  progress at the handoff ends by the deadline too; `timeout(1)` sends TERM at the end of that time and KILL 5 s later,
  and the watcher's clock counts whole seconds. So the best-effort path starts at most about `--quiesce-wait` + 6 s after
  the capture. At exit, the cleanup waits for the sampler's request in progress within the same bounds.
- At startup, before preflight or any run file, it refuses an unpinned `--guestfs-image` or `BSOD_DET__GUEST_FS__CTR_IMG`,
  the two set to different images, and a legacy image setting that is not accepted (see
  [Legacy image settings](#legacy-image-settings)); an accepted one is dropped, so neither its preflight nor the extractor
  sees it. Right after reading the metadata (with `--metadata`, before any run file, cluster or guest call; a standalone
  watcher reads the metadata its own preflight wrote into the new run directory), it refuses metadata whose
  `recoveryImageContract` is missing or not `bash+guestfish-v2`, whose `recoveryImage` is missing or not digest-pinned,
  or whose `guestPvc` is not a non-empty one-line string matching preflight's `ValidName` pattern (lowercase
  alphanumerics and `-`, alphanumeric at both ends, no length limit), which the offline extraction needs, so the run
  is refused before arming and the VM is never stopped for a run that cannot recover, and a `--guestfs-image` or
  `BSOD_DET__GUEST_FS__CTR_IMG` that differs from it. Metadata of an earlier preflight (`v1`)
  cannot arm a run: its `recoveryImage` was only probed, never validated for the extraction, so the watcher neither
  upgrades nor completes it and asks for a fresh run (`bsod-runner.sh`, or the watcher without `--metadata`).
  The watcher adds the image to the environment only right before the extractor call, after its last bridge call (an
  image the operator exported is inherited as usual, and the bridge reads only its target variables).
- The run directory is checked by identity, not only by path: preflight records `outputDirIdentity`, the device and inode
  numbers of the run directory it approved on the validated evidence filesystem. Metadata without it cannot arm a run
  (start a fresh run). `stat -L` of the run directory must report that identity right after the watcher reads the
  metadata (before any run file), again with the VM stopped before the extraction, and once the extraction returns. A
  mismatch, as when the evidence mount went away or was replaced and the same path now reaches other storage, stops the
  watcher with an error on stderr and status 1, without a stage error, the summary or anything else written into the
  directory now at that path from then on; before the extraction, the extractor does not run (the VM is already
  stopped and is not restarted). The watcher passes the identity it verified to the extractor as
  `BSOD_DET__EVIDENCE__RUN_DIR_ID`, next to the image. On exit, also after such a refusal, its cleanup still stops its
  own processes and deletes the cluster resources it created, but removes its temporary `.domain-bsod.xml.tmp` only from
  the approved directory: it enters the directory the path reaches and removes the file there only when that directory has
  the recorded identity, so a directory the path reaches instead is left untouched (a temporary file left in the approved
  directory, which the path no longer reaches, stays there). The crash-time captures before the VM stop (domain XML,
  screenshot, memory dump, host signals) are not checked this way.
- The extraction is bounded by `BSOD_DET__TIMEOUT__RECOVERY` (default 3600 s). A failed or timed-out extraction, or one
  that returns success without exactly one new `guest-fs--crash-info--<partition>.tgz` that passes the read-only archive
  check (`reliability.py validate-artifact --type archive`), is recorded as a `recovery` stage error, so the summary and
  the run fail; any archive is left in place. A failed extraction's error gives its exit status and duration and points
  to `watcher.log`, which holds the extractor's output. Only for status 124 or 137 (what `timeout(1)` returns at the
  `BSOD_DET__TIMEOUT__RECOVERY` deadline: TERM, or KILL 5 s later) once the bound has elapsed does it add that the
  deadline may have expired. That stays a possibility, not a cause: the extractor can return 124 itself (its 900 s
  archive check) or be killed for another reason, and the watcher's clock counts whole seconds, so an exit in the last
  second before the deadline can count as the whole bound. Either status earlier is reported as a failure before the
  deadline.
- `BSOD_DET__TIMEOUT__ARMED` (or the legacy `BSOD_DET__ARMED__TIMEOUT`) must be set; `bsod-runner.sh` sets it.
- Output in the run directory: `watcher.log`, `stage-errors.jsonl`, `domain-bsod.xml`, `bsod-screenshot.png`,
  `vm-memory.elf.tar.gz`, `launcher-compute.log`, `host-signals.json`, the extractor's archive and
  `evidence-summary.json`, plus the run ID in the `--ready-file`.

---

### `bridge--host-guest.py`

**Purpose**: QEMU Guest Agent bridge with `ping`, `exec`, `put` and `psfile` and no crash launcher. Run
`bridge--host-guest.py --help` for the target settings and exit statuses.

- The target comes from `BSOD_DET__NS` (or `BSOD_DET__NAMESPACE`), `BSOD_DET__VM__NAME` and `BSOD_DET__POD__NAME`, validated
  before any `oc` call; the domain is always `<ns>_<vm>` and nothing is discovered.
- `psfile` adds no `-ExecutionPolicy` override, so the guest's configured policy applies.
- `put` and `psfile` upload in 64 KiB chunks. Each `guest-file-write` reply must acknowledge the whole chunk (an integer
  `count` equal to its length): a short, missing or malformed acknowledgment stops the upload with a one-line error
  (exit 1), the guest file handle is still closed, and `psfile` runs no script.
- `preflight-rhov.sh` runs it for every guest call: the agent ping, the read-only crash-settings validation and the two
  fixed read-only checks. `bsod-watcher.sh` runs it for its arming and watch pings.

---

### `preflight-rhov.sh`

**Purpose**: Fail-closed check of a passive run before a watcher is armed. Every failed check stops the script with
`preflight-rhov: ERROR: [<phase>] <message>`, which appears in the xtrace output on stderr, and a nonzero exit. On success
it writes the recovery metadata that `bsod-watcher.sh` and `extract--guest-os--crash-info.sh` read.

**Usage**:

```
preflight-rhov.sh --ns NS --vm VM --out RUN_DIR --metadata FILE --run-id ID \
    --evidence-mount MOUNT --evidence-volume-kind pvc|network|csi --evidence-storage-id ID \
    --snap-class CLASS [--guestfs-image IMAGE@sha256:DIGEST] --memory-dump-pvc PVC [--disk-target vda]
```

Unknown options and a non-empty `BSOD_DET__GUEST_AGENT__BIN` (not supported) are refused in the `args` phase, before any
tool, cluster or guest call.

Callers: `../bsod-pipeline/bsod-runner.sh`, and `bsod-watcher.sh` when started without `--metadata`. Each creates `RUN_DIR`
inside the evidence directory before it calls preflight.

**Prerequisites**:
- Local tools: `oc`, `virtctl` (with `memory-dump get` and `memory-dump download`), `jq`, `python3`, `sha256sum`, `findmnt`,
  `timeout`, `realpath`, `sync`.
- Host helpers in this directory: readable `reliability.py` (run by preflight and `bsod-watcher.sh`) and executable
  `extract--guest-os--crash-info.sh` and `collect-host-signals.sh` (run by `bsod-watcher.sh` after a crash), required even
  when the watcher's `BSOD_DET__HOST_SIGNALS__BIN` replaces one of them, plus a readable `bridge--host-guest.py` (found by
  name, Python 3.9 or later), through which preflight makes every guest call.
- Guest inputs: `validate-crash-settings.ps1` and `src/data/crash-control.json`.
- Cluster: a running VMI whose VM has `runStrategy: Manual`, one running `virt-launcher` Pod, a Block-mode guest PVC, a snapshot
  class whose driver matches the guest PVC provisioner, the VolumeSnapshot API, and the RBAC permissions listed in the script.
- Guestfs image: besides `bash` and `guestfish`, it must provide `mkdir`, `mv`, `test` and a `tar` that can write a
  compressed archive (`tar zc`), as the offline extraction uses them in it; the probe Pod checks them (see
  `recovery-image` below) and also reads the archive back with that `tar` (`tar zxO`), which a `tar` that writes gzip can
  do. The probe Pod sets `runAsNonRoot` without a user ID, so the image must run as a non-root user (the pinned
  default runs as user 1001), or the namespace
  must assign one (as the OpenShift `restricted-v2` SCC does). Otherwise the container does not start and the probe times out
  after 120 s.
- Guest: a golden image with a responding QEMU guest agent (`configure--OS.ps1 -task 0x02` installs and verifies it) and crash
  settings that already match `crash-control.json`.

**Guest validator**: preflight runs the read-only `src/scripts/guest/validate-crash-settings.ps1`, which replaced
`configure-dumps.ps1`. It compares the live crash settings with `crash-control.json` and changes nothing; it has no option
to download, stage or run any program. There is no fallback to `configure-dumps.ps1`, which changed guest settings.
`BSOD_DET__CONFIGURE__DUMPS` is only a deprecated alias for the validator path, and a file with any other name is refused.

**Input discovery**: input files are found by name, so preflight does not hardcode which directory each one is in.
`validate-crash-settings.ps1`, `crash-control.json`, `reliability.py` and `bridge--host-guest.py` are looked up in
`src/scripts/guest`, `src/scripts/host`, `src/scripts/bsod-pipeline` (skipped when absent) and `src/data`. Exactly one regular
file must match; a missing file or a name found in more than one directory is fatal.

**Phases (in order)**:

| Phase | Checks | Side effects |
|---|---|---|
| `args`, `tools`, `config` | Known flags (unknown ones and a non-empty `BSOD_DET__GUEST_AGENT__BIN` are refused); required tools; required values; run ID format; DNS-label names; evidence kind and storage ID; guestfs image digest pin and one image only; legacy image settings (see Legacy image settings); `BSOD_DET__EVIDENCE__MIN_FREE_GIB` format; validator override name | None |
| `local-inputs` | Watcher helpers in this directory (see Prerequisites); input discovery (above), including `guestfs-image.json` when no image is given; `virtctl memory-dump` support | None |
| `evidence-storage` | Evidence directory exists and is not a symlink. Without the identity marker (below): the filesystem that contains it (`findmnt -T`) is not `overlay`, `tmpfs`, `ramfs` or `rootfs` and is not the root filesystem (its mount target is not `/`), is a network filesystem for kind `network`, and has at least the free-space floor available | None |
| `run-output` | `--out` resolves to a direct child of the evidence directory named after the run ID; checked before it is created. A missing `RUN_DIR` is created only while the evidence directory is still on the device recorded for it in `evidence-storage` and, without the identity marker, `findmnt -T` reports for it the mount `evidence-storage` validated (same target and `MAJ:MIN`). Then, before preflight changes or writes anything in it, `RUN_DIR` must be a directory on that device, on that mount (not another filesystem mounted at `RUN_DIR`, nor the root filesystem when the evidence mount went away), and empty. A `RUN_DIR` refused by these checks is left as it was (one preflight created stays, empty). After the mode change and the durability probe its identity must still be the one checked, so a directory replaced in between is refused only after those changes; these are checks, not a lock (the window narrows, it does not close) | Creates `RUN_DIR` if missing; once it passed the checks, sets it to `0700`, writes and removes a durability probe file, and keeps its identity (`stat -L -c %d:%i`, device and inode) for the metadata |
| `vm` | VM `runStrategy: Manual`; VMI `Running`; one running launcher Pod; the libvirt disk maps to exactly one PVC (`reliability.py map-disk`); guest PVC is Block mode with a storage class and size | Temporary local files, removed on exit |
| `storage` | Evidence PVC (unless kind `network` with the identity marker) and memory-dump PVC are Bound and Filesystem mode; memory-dump PVC differs from the guest PVC; the memory-dump PVC's access modes do not include `ReadOnlyMany` (KubeVirt refuses a memory dump to such a claim; access modes that are not a list of names fail too); its reported capacity (`.status.capacity.storage`, existing or newly created) is at least 1.5 × the running VMI's memory (`.spec.domain.resources.requests.memory`, else `.spec.domain.memory.guest`; a VMI with neither fails; the VM template is not read for it); the capacity and that memory are both read as exact Kubernetes quantities, so a decimal suffix is a power of 1000 (`2G` is 2000000000 bytes and needs 3000000000, `2Gi` needs 3221225472), a fraction of a byte rounds the memory up (never understating the minimum, at most one byte over) and the capacity down, and a memory below one byte or a value preflight cannot read exactly fails; a missing, unreadable or smaller capacity fails (nothing is resized, replaced or deleted); snapshot driver matches the provisioner; VolumeSnapshot API present | Creates a missing PVC (ReadWriteOnce, guest storage class; evidence `BSOD_DET__EVIDENCE__STORAGE_SIZE`, memory-dump 1.5 × the running VMI's memory, rounded up) and waits up to 120 s for it to bind |
| `rbac` | `oc auth can-i` in the VM namespace: first `create` on the `pods/portforward` subresource (see Port-forward permission), then `get`, `list`, `create` and `delete` on `virtualmachineexports.export.kubevirt.io` (see VirtualMachineExport permissions), then the VM, Pod, event, PVC and VolumeSnapshot permissions listed in the script | None |
| `recovery-image` | A probe Pod checks the guestfs image for `bash` and `guestfish` and runs `guestfish --version`, then runs the extractor's archive steps on one tiny synthetic file: `mkdir -p`, `mv -T` and an external `test -d` on a staging directory, `tar zc -C <stage>/ ./` to standard output (compression included; its exit status counts), unpacked again with `tar` to compare the file's content. All must succeed within 120 s | Temporary Pod (restricted profile: non-root, `RuntimeDefault` seccomp, no privilege escalation, read-only root filesystem, all capabilities dropped, no service-account token) with a 1 MiB scratch `emptyDir` at `/tmp`, its only writable volume; no guest disk or PVC is mounted. Deleted afterwards and on exit |
| `guest` | Every call through `bridge--host-guest.py`: QEMU guest agent answers one of 5 pings; validator JSON is exactly one document with `script`, `action: validated`, `ok`, `matchesRecommended`, `pageFile.adequate` true and `current.AutoReboot` 0; `C:\Windows` present; `MEMORY.DMP` inventory | Uploads the validator and `crash-control.json` to `C:\Windows\Temp` |
| `metadata` | All metadata fields present | Writes `--metadata` (mode `0600`, through a temporary file) |

Preflight does not change the VM lifecycle, guest registry, page file or guest agent, and does not reboot the guest.

**Plain evidence directory**: the evidence directory no longer has to be a mount point. For kinds `pvc` and `csi` the kind is
recorded as declared; only kind `network` is checked against the filesystem type. Unless the identity marker is present with
kind `network`, a PVC named after `--evidence-storage-id` must still be Bound in the VM namespace, and preflight creates it when
it is missing. That PVC is not what backs the local evidence directory.

**Identity marker (test mode)**: when `<evidence directory>/.bsod-storage-identity` is a regular file whose content equals
`--evidence-storage-id`, the `findmnt`, filesystem type and free-space checks are skipped and the metadata records a fixed test
filesystem.

**Port-forward permission**: `bsod-watcher.sh` downloads the memory dump with `virtctl vmexport download --port-forward -n
<namespace>`, which opens a port-forward to the export server Pod: a request to that Pod's `portforward` subresource in the VM
namespace. Preflight checks it with `oc auth can-i create pods --subresource=portforward -n <namespace>`; written as
`pods/portforward`, `auth can-i` would check a Pod named `portforward` instead. A denial stops preflight in the `rbac` phase,
before the probe Pod and any guest call, with an error naming the subresource and the namespace. The check is a self access
review only. It does not open a port-forward, create an export or grant anything, and it does not check the other access the
download uses (the export's Service and token Secret, listing Pods; reading the VirtualMachineExport is checked, see below), that
the export server Pod is reachable, or the `get` verb that WebSocket port-forward requests are authorized with on clusters
without the `AuthorizePodWebsocketUpgradeCreatePermission` feature gate (on by default from Kubernetes 1.35).

**VirtualMachineExport permissions**: `bsod-watcher.sh` exports the memory-dump PVC through a VirtualMachineExport in the VM
namespace with exactly four verbs: `list` (an `oc get` of the namespace's exports right before the create, the memory
export check above), `create` (an `oc create` of its own), `get` (an `oc get` that polls its phase;
`virtctl vmexport download --keep-vme` reads it too and leaves it in place) and `delete` (a raw `oc delete` that removes
it). Right after the port-forward check, preflight runs
`oc auth can-i <verb> virtualmachineexports.export.kubevirt.io -n <namespace>` for `get`, `list`, `create` and `delete`, in
that order. Only exactly `yes` with exit status 0 passes. A `no` (also `no - <reason>`) stops preflight in the `rbac` phase with
`RBAC denies <verb> on virtualmachineexports.export.kubevirt.io in namespace <namespace>`; any other result (an API or
connection error without an answer, a timeout, any other output) stops it with `cannot check <verb> on ...` and the answer it
got, rather than being taken as permission; an error `oc` printed precedes it. Both happen before the probe Pod and any guest
call. These are self access reviews only: preflight does not create, list, read or delete an export, and grants nothing.

**Guestfs image**: the run has one image for the probe and the offline extraction: `--guestfs-image`, else
`BSOD_DET__GUEST_FS__CTR_IMG`, else the pinned default `image` of `src/data/guestfs-image.json` (found by name). It must be
digest-pinned, `IMAGE[:TAG]@sha256:<64 hex digits>` with a reference of letters, digits and `._/:-` only; anything else,
and a `--guestfs-image` that differs from a non-empty `BSOD_DET__GUEST_FS__CTR_IMG`, is refused in the `config` phase,
before any cluster call or file change (a missing or unpinned default, in `local-inputs`). The probe Pod runs it and the
metadata records it as `recoveryImage` with `recoveryImageContract` `bash+guestfish-v2`; `bsod-watcher.sh` hands exactly
that image to the extractor. Nothing is looked up in a registry, and a tag alone is never accepted.

#### Legacy image settings

The deprecated `--recovery-image` (preflight and `bsod-watcher.sh`) and `BSOD_DET__RECOVERY__IMAGE` named an image that
preflight only probed, never the one the offline extraction ran; the extraction no longer reads the older
`BSOD_DET__GUESTFS__NTFS_IMAGE`. None of them selects an image any more: taking a former probe-only image for the image
the extraction runs would change what it meant, and ignoring it would hide it. So every consumer (`bsod-runner.sh`,
preflight, the watcher and the extractor) handles a non-empty one the same way, before any cluster call or file change:

| Legacy setting given | Result |
|---|---|
| Alone, even a digest-pinned image or the pinned default | Refused with a migration message: give the image as `--guestfs-image` or `BSOD_DET__GUEST_FS__CTR_IMG`, or drop the legacy setting for the pinned default |
| Next to `--guestfs-image` or `BSOD_DET__GUEST_FS__CTR_IMG` naming another image | Refused as a conflict: drop the legacy setting |
| Next to `--guestfs-image` or `BSOD_DET__GUEST_FS__CTR_IMG` naming the same image | Accepted with a deprecation warning; that image is used, and the runner and the watcher drop the legacy setting before calling their helpers |

The runner, which has no `--guestfs-image`, accepts only `BSOD_DET__GUEST_FS__CTR_IMG` as the new setting; the fixture
compares its `recoveryImage` with `guestFsImage`. The runner checks them right after its arguments, its unsupported settings
and the pin of `BSOD_DET__GUEST_FS__CTR_IMG`; preflight, the watcher and the extractor after their argument and tool checks.
All refuse before any cluster call or file change.

An empty value counts as unset. To migrate, replace a former recovery image (such as a pinned
`quay.io/konveyor/oadp-vmfr-access` reference) with a digest-pinned guestfs image that `virtctl guestfs` can run, or drop
it for the pinned default: preflight checks the image for `bash` and `guestfish` and runs a tiny compressed-archive round
trip with the tools the extraction uses in it (see `recovery-image` above), but not the guest disk access of the
extraction itself, so an otherwise unsuitable one would still fail only in the extraction after a crash.
`BSOD_DET__RECOVERY__RESOLVE_TIMEOUT` (read only by `bsod-runner.sh`) bounded the
former registry lookup: a positive integer is accepted with a deprecation warning and has no effect, any other non-empty
value is refused.

**Environment variables**:

| Variable | Default | Purpose |
|---|---|---|
| `BSOD_DET__EVIDENCE__MOUNT`, `BSOD_EVIDENCE_VOLUME_KIND`, `BSOD_DET__EVIDENCE__STORAGE_ID` | — | Defaults for `--evidence-mount`, `--evidence-volume-kind`, `--evidence-storage-id` |
| `BSOD_DET__SNAPSHOT__CLASS`, `BSOD_DET__MEMORY__DUMP_PVC` | — | Defaults for `--snap-class`, `--memory-dump-pvc` |
| `BSOD_DET__GUEST_FS__CTR_IMG` | pinned image in `src/data/guestfs-image.json` | Default for `--guestfs-image`: the run's digest-pinned guestfs image |
| `BSOD_DET__RECOVERY__IMAGE`, `BSOD_DET__GUESTFS__NTFS_IMAGE` | — | Deprecated, never select an image: accepted only next to the same `--guestfs-image` or `BSOD_DET__GUEST_FS__CTR_IMG`, otherwise refused in the `config` phase (see Legacy image settings) |
| `BSOD_DET__EVIDENCE__MIN_FREE_GIB` | `20` | Free-space floor in GiB, a whole number from 0 to 999999 (0 disables the floor) |
| `BSOD_DET__EVIDENCE__STORAGE_SIZE` | `200Gi` | Size of an evidence PVC that preflight creates |
| `BSOD_DET__VALIDATE__CRASH_SETTINGS` | found by name | Guest validator path; the file must be named `validate-crash-settings.ps1` |
| `BSOD_DET__CONFIGURE__DUMPS` | — | Deprecated alias for `BSOD_DET__VALIDATE__CRASH_SETTINGS` (same name rule) |
| `BSOD_DET__CRASH_CONTROL__FILE` | found by name | `crash-control.json` path |
| `BSOD_DET__GUEST_AGENT__BIN` | — | Not supported: a non-empty value is refused in the `args` phase |

For `bridge--host-guest.py`, preflight exports `BSOD_DET__NAMESPACE`, `BSOD_DET__VM__NAME`, `BSOD_DET__POD__NAME` and
`BSOD_DET__DOMAIN__NAME`. Every guest call goes through the bridge: the agent ping, the read-only crash-settings
validation and the two fixed checks (guest paths, pre-crash dump inventory). The bridge's `psfile` adds no
execution-policy override, so a guest policy that blocks the validator stops the run with PowerShell's refusal followed
by `guest crash-setting validation failed (passive run: the guest execution policy applies, nothing is bypassed; a refusal shows above)`,
and it is not retried. That suffix is added to every failed validation, so the cause is the preceding output.

**Output**: the `--metadata` file (schema 2): `runId`, `outputDir`, `outputDirIdentity` (the run directory's device and inode
numbers, `<device>:<inode>` as `stat -L -c %d:%i` reports them; the watcher and the extractor write the extraction archive
only while the output directory still has them), `namespace`, `vm`, `launcherPod`, `domain`, `node`,
`guestPvc`, `diskName`, `diskTarget`, `memoryDumpPvc`, `snapshotClass`, `storageClass`, `storageProvisioner`, `storageSize`,
`volumeMode`, `recoveryImage` (the guestfs image), `recoveryImageContract` (`bash+guestfish-v2`; `v1` metadata recorded only
a probed image, so `bsod-watcher.sh` refuses it for arming and the extractor never uses its `recoveryImage`), `armedEpoch`,
`preCrashInventory` (`MEMORY.DMP`
only) and `evidenceMount` (`target`, `source`, `fsType`, `device`, `kind`, `id`). `evidenceMount.target` is the mount point that
contains the evidence directory, which can be a parent of it.

**Isolated tests**: the preflight cases in `test/test-rhov-reliability.bats` use stubbed `oc`, `virtctl` and `findmnt`
commands and an inert validator placeholder; the real `bridge--host-guest.py` carries every guest call to the stubbed `oc`,
which answers only the agent ping, file uploads and the three fixed read-only guest commands. They do not contact a
cluster or a guest. Most cases run the in-tree
script, so they also find the checkout's real helpers and `crash-control.json` by name. The discovery and helper cases use a
temporary app tree of placeholder files. Run them from `apps/bsod-detector` with:

```
bats --filter preflight test/test-rhov-reliability.bats
```

---

### `extract--guest-os--crash-info.sh`

**Purpose**: Offline NTFS artifact extraction from stopped VM disk.

**Usage**: `extract--guest-os--crash-info.sh --metadata METADATA.json [--guestfs-image IMAGE@sha256:DIGEST]`.
The extractor passes one image to `virtctl guestfs --image` as one argument: `--guestfs-image`, an explicit choice for a run
on its own; else `BSOD_DET__GUEST_FS__CTR_IMG`, which `bsod-watcher.sh` sets; else the pinned default `image` of
`src/data/guestfs-image.json`
(`quay.io/kubevirt/libguestfs-tools@sha256:409132560f8effdad2640c8cb978ac0441351d7d402638873bc550dd87c270b3`, the
`20261112_5c3989e66e` tag). It must be digest-pinned. An unpinned or malformed image, an unreadable default, the option and
the variable naming different images, and a legacy image variable that is not accepted (see
[Legacy image settings](#legacy-image-settings)) stop it before any file or cluster change. Its output names the image,
where it came from and whether preflight validated it (`Guestfs image: <image> (from <source>; <check>)`).

The image is never read from the metadata, but it is checked against the image a `bash+guestfish-v2` preflight recorded
(`recoveryImage`, which must then be digest-pinned; a missing or invalid one stops the extractor), so the pipeline and a
run on its own differ:

| Run | Image | Validated by preflight |
|---|---|---|
| By `bsod-watcher.sh` (the pipeline) | The metadata's `recoveryImage`, which the watcher exports as `BSOD_DET__GUEST_FS__CTR_IMG` after checking the `bash+guestfish-v2` contract | Yes: the image preflight's probe Pod ran for this run |
| On its own, image equal to the recorded one (`BSOD_DET__GUEST_FS__CTR_IMG` exported from the metadata, `--guestfs-image`, or the default the run recorded) | That image | Yes |
| On its own, `--guestfs-image` naming another image | Exactly that image, chosen explicitly; a `WARN:` line on stderr says preflight did not probe it | No |
| On its own, an exported `BSOD_DET__GUEST_FS__CTR_IMG` or the pinned default that differs from the recorded image | None: the extractor stops before any file or cluster change rather than run an image chosen implicitly (an inherited variable or the default), and names both ways out | — |
| On its own, metadata without that contract (`v1` or older) | `--guestfs-image`, else the variable, else the pinned default (the digest of the tag the extractor used to default to): the metadata records no extraction image, and a `v1` `recoveryImage`, which was only probed, is never used or compared | No |

To re-run the extractor by hand exactly as the pipeline does, export
`BSOD_DET__GUEST_FS__CTR_IMG="$(jq -r .recoveryImage METADATA.json)"` from `bash+guestfish-v2` metadata first. A run on
its own changes no access: it is the same read-only `guestfish --ro` session in the same helper Pod, and it adds no check
that preflight would have made.
Run it as an executable, as the watcher does; it is not a sourceable shell library.
The output directory comes only from metadata `.outputDir`; there is no extractor `--out` option (watcher and preflight keep theirs).
The extractor preserves the provided path spelling and accepts existing directory aliases and arbitrary directory names.
The directory must exist and be the run directory preflight approved (see Run directory identity below); a missing output
directory is not created.
Metadata `.runId` is read independently of the output directory name. Existing extraction artifacts do not trigger a stale-output rejection.
The extractor needs only `runId`, `outputDir`, `outputDirIdentity`, `namespace`, `vm` and `guestPvc` metadata fields; it reads
`recoveryImageContract` and `recoveryImage`, when present, only to compare the selected image with the recorded one.
JSON/parser/checksum generation is removed. Existing outputs are not parsed, validated or rewritten; the parser placeholder comment does not perform conversion.
It does not revalidate preflight-only storage fields (the `evidenceMount` record, storage class or size); of the image
fields it only compares its selection with a `bash+guestfish-v2` `recoveryImage` (above).

**Run directory identity**: preflight records the identity of the run directory it approved (`outputDirIdentity`, device
and inode numbers). The extractor requires it as `<device>:<inode>` in the metadata; a non-empty
`BSOD_DET__EVIDENCE__RUN_DIR_ID` (the watcher sets it to the identity it verified) must equal it. Otherwise it stops
before any file or cluster change. `stat -L` of the output directory (also through an alias) must report that identity
before the helper starts, again right before the temporary archive is created, once the temporary archive is open (the
open file must also be on the approved device), once the archive is written (before the read-only check) and once the
check returns (before the archive is renamed into place or rejected). The archive is written through that open
descriptor, so its bytes stay in the file checked then. A mismatch stops the extractor with status 1 and publishes no
archive; at the start, before any cluster call. No archive byte goes to a directory with other device and inode numbers
that the path reaches instead of the approved one; an empty temporary file opened there is removed. A run directory
replaced while the archive was written or checked can keep this run's hidden temporary file in the approved directory,
which the path no longer reaches.

Limits: the identity is a pair of numbers seen by this host. A remount that gives the same storage another device number
is refused too. Another filesystem that reuses the same device number and has a directory with the same inode number at
that path (a restored copy of the same export, for example) is not told apart. The rename is GNU `mv`, which copies if
the two paths reach different filesystems within the one `rename` call. The extractor's trace and the watcher's own log
lines still reach `watcher.log` by path.

Compatibility: run on its own, the extractor needs metadata from a preflight that records `outputDirIdentity`; older or
hand-written metadata without it is refused, and a missing output directory is no longer created. After a refusal,
restore the original mount (the same filesystem, so the same device number) and run the extractor again; starting the
stopped VM again for a new preflight can let Windows reuse the page file that holds the crash data.
Extraction inherits stdout/stderr (captured in `watcher.log` when called by the watcher); it creates no `extraction.log` or stage-error entries. The final summary invocation is commented out pending the Python refactor; pre-existing summary and stage-error files are not revalidated or modified.
`trap 'Cleanup "$?" "${guestfsPid}" "${guestfsStdIn}" "${hlprPod}" "${archiveTmp}"' EXIT` is the only cleanup; no custom
INT/TERM trap is added. Cleanup first removes this run's temporary archive (`archiveTmp`, set only while that file
exists, so an archive already renamed into place is never removed); a failed removal does not change the status. The
virtctl PID and stdin descriptor start as 0, so failures before virtctl starts make no kill, wait or delete calls. Cleanup deletes `hlprPod` with one blocking `oc delete --ignore-not-found --timeout=60s --wait=true` only
if this run's virtctl was still running when cleanup began; liveness is not proof that the same-name Pod is this run's
helper, and an exited virtctl has already requested deletion of any Pod it created. Cleanup always closes the owned
stdin descriptor and reaps virtctl. After a clean exit it reaps before deleting (virtctl attaches to the Running Pod
and exits on EOF); after a failure it deletes first, which also ends a virtctl wait on a Pending Pod. The exit status
is the delete failure, else the virtctl failure, else the original status. A terminating signal keeps its status
because Bash re-raises it after the trap. The trap sees the status of the last completed command (usually 0); when it
is 0, cleanup takes the clean-exit order and the reap lasts until virtctl exits (on EOF once attached, or after
upstream's 500s Pending limit).

**Responsibilities**:
- Validate preflight metadata integrity, and that the output directory is the run directory preflight approved
  (`outputDirIdentity`) before any write, before the temporary archive is created and written, before it is checked and
  before it is published or rejected
- Require the metadata target VM's printable status to be **Stopped**: `oc get vm` and the jq check run as one pipeline under `pipefail`, so a failed read stops the extractor before the helper starts, even when it printed a Stopped VM first (with the read's status, or jq's when the check fails too); the VM JSON goes only to jq, not to the trace. Empty/malformed responses and non-Stopped statuses block extraction too; no VMI absence or namespace-wide PVC scan is performed. This point-in-time status check is not an exclusive PVC lock.
- Reject a pre-existing `libguestfs-tools-<pvc>` Pod with one `oc get` before starting virtctl; it is never adopted or
  deleted.
- Run `virtctl -n <ns> guestfs --vm <vm> --image <image> <pvc>` as a Bash coprocess. Its PID is saved at once, its
  stdin write end moves to a descriptor owned by the extractor and its stdout goes to stderr. Upstream virtctl
  creates `libguestfs-tools-<pvc>` with container `libguestfs` and the block PVC at `/dev/vda`, waits up to 500s for
  Running, then attaches a TTY. Stdin EOF ends the attach, after which virtctl deletes the Pod without waiting.
- Wait natively on the named Pod: `oc wait --for=create --timeout=60s`, then `--for=condition=Ready --timeout=180s`
  (stdout discarded). `--for=create` needs an oc client built on kubectl 1.31 or later (OpenShift 4.18+). A virtctl
  exit before Pod creation is noticed only after the 60s create timeout, and a later one only when a wait or
  liveness check fails; cleanup then reports virtctl's failure status. virtctl must still run after the Ready wait
  and after extraction.
- Upstream exposes no Pod UID, so a same-name Pod created by someone else between the pre-check and virtctl's create
  cannot be told apart from this run's helper. A same-name Pod that does not use the PVC makes virtctl's own create
  fail, and upstream's deferred delete then removes it; the extractor cannot prevent that.
- Discover filesystems once through `FindNTFS "${hlprPod}" "${helperPodCtr}"`, whose required arguments select the
  pod/container independently of the caller's variables. The guestfish listing is parsed only after it succeeded, and
  the extractor takes FindNTFS's output in a checked assignment: a failed discovery (also one that listed some
  filesystems first) stops the extractor with its status, and one that lists no NTFS partition with status 1, before
  any partition is probed; the EXIT cleanup deletes the helper. The guest disk is only read, so the extraction can be
  run again.
- Probe each NTFS partition with readonly `guestfish -ra /dev/vda ... mount-ro ... ls /Windows`; failed probes continue to the next partition. `set-program virt-sh` sets an informative name, not a different executable.
- Iterate `fileArr` original keys, default empty mappings to the source path, normalize file/directory trailing slashes and anchor each final destination under the helper temporary directory. Recursively `copy-out` to the destination parent inside a subshell retaining `exec -a virt-sh`; then rename the source basename with native `mv -T` when necessary. A failed copy stops that helper Bash before rename and the outer loop continues independently. Each copy starts a separate guestfish session; the parent helper Bash survives the subshell exec to rename and reach its final `true`. Only a partition whose every requested file was copied is archived; otherwise the next partition is tried.
- Each partition stages into its own helper directory, `/tmp/bsod--guest-files--<epoch>--<partition>/`, so the files of different partitions never mix. For a partition whose every requested file was copied, test that directory inside the helper, then stream helper `tar zc` into a private `mktemp` file in the output directory, `.guest-fs--crash-info--<partition>.tgz.XXXXXX` (same filesystem, mode 0600; it does not match `guest-fs--crash-info--*.tgz`), and run the read-only archive check on it, bounded to 900 s. The check runs in the extractor's process group (`timeout --foreground`), so an interrupt or the watcher's TERM also stops it. If the check accepts it, it is renamed over `guest-fs--crash-info--<partition>.tgz` and scanning stops. If the check rejects it (status 1 with its own `"ok": false` verdict), it is removed and the next partition is tried. A tar failure, a failed rename or any other check result (a crash, or status 124 after 900 s, whose cause the extractor's own line in `watcher.log` names; `bsod-watcher.sh` reports it with its status and duration, and adds that its `BSOD_DET__TIMEOUT__RECOVERY` deadline may have expired when that bound has elapsed by then, for example when the bound is set at or below the time the earlier steps and the check take) removes it and exits with that status. The check reads the whole archive once within the extraction's time limit; the watcher reads it again in its own check. A failed or rejected archive never replaces or truncates an existing one. An interrupt or TERM during tar or the check normally runs the EXIT cleanup, which removes the temporary file, and
the extractor then ends by that signal. The cleanup runs only when Bash runs its EXIT trap, so the file can still be
left (as the helper Pod is then not deleted by the extractor either): after a SIGKILL (for example the watcher's
`--kill-after`, 5 s after its TERM, if the cleanup is still running), after a signal in the instant between `mktemp`
creating the file and the extractor recording its name, and in rare runs under the watcher's `timeout`, which sends
TERM to the extractor and again to its process group: in about 2% of inert test runs on that path, Bash ended by TERM
without running its EXIT trap. A file left this way is hidden, matches neither `guest-fs--crash-info--*.tgz` nor the
summary's classification, and never replaces an archive.
- Archive-only output has no loose EVTX or implicit unpacking. The extractor's final summary call is commented out, so a run whose discovery lists NTFS partitions but in which none gives an accepted archive (failed probes or copies, rejected archives) returns zero without one; an archive it writes passed the read-only archive check. The separate watcher `natural-rhov` summary does not require loose EVTX files, a checksum manifest or a stage result; it requires the archive, which the watcher and the summary check read-only (a complete gzip tar with `MEMORY.DMP` and both EVTX logs). The extractor no longer generates JSON or checksums.
- Do not invoke the commented final `reliability.py write-summary` call or write a fresh `extraction-summary.json`

**Output structure**:
```
guest-fs--crash-info--<partition>.tgz  (archive members: MEMORY.DMP, Windows/System32/winevt/Logs/System.evtx and
                                       Application.evtx)
```

**Offline analysis**: EVTX files are archive members, not loose `guestFS_*` outputs. Unpack manually into a separate directory before opening them in Windows Event Viewer. Raw pagefile.sys bytes may be archived as MEMORY.DMP; this is not conversion or validation of a Windows dump. DedicatedDump.sys and Minidump/ are not requested; no platform-specific dump availability or verdict is promised here. KubeVirt memory capture is a separate fallible watcher operation.

**Environment Variables**:

| Variable | Purpose |
|---|---|
| `BSOD_DET__GUEST_FS__CTR_IMG` | Digest-pinned `virtctl guestfs` image (set by `bsod-watcher.sh` to the recorded image) when `--guestfs-image` is not given; unset or empty uses the pinned default of `src/data/guestfs-image.json`. Either must equal the image `bash+guestfish-v2` metadata recorded |
| `BSOD_DET__RECOVERY__IMAGE`, `BSOD_DET__GUESTFS__NTFS_IMAGE` | Deprecated, never select an image: accepted only next to the same `--guestfs-image` or `BSOD_DET__GUEST_FS__CTR_IMG`, otherwise refused (see Legacy image settings) |
| `BSOD_DET__EVIDENCE__RUN_DIR_ID` | Set by `bsod-watcher.sh` to the run directory identity it verified (`<device>:<inode>`); when non-empty, it must equal the metadata's `outputDirIdentity`. Unset or empty, the extractor checks the output directory against the metadata's record alone |

---

### `collect-host-signals.sh`

**Purpose**: Parse host-side KVM/Hyper-V crash-correlation signals from pre-captured files.

**Called by**: `bsod-watcher.sh` → `CaptureHostSignals()` with `--vm <domain> --log-file launcher-compute.log --domain-xml domain-bsod.xml`

**Responsibilities**:
- Read `host-signals.json` only when it is exactly one JSON document with both rule lists as arrays (empty lists are
  allowed); several documents, or a list jq cannot read, exit 1 without output. Each list is read once, in a checked
  `jq` call, before any scan
- Scan `launcher-compute.log` for Intel split-lock `#AC` trap patterns defined in `host-signals.json`
- Only grep status 1 counts as no match for a signal; an invalid pattern or any other failed search exits 1 with the
  signal ID, without output
- Extract Hyper-V enlightenment feature states from `domain.xml` (tlbflush, ipi, vapic, spinlocks, synictimer)
- Detect if split-lock mitigation is applied (tlbflush + ipi both off)
- Generate crash-correlation assessment

**Operates fully offline** — reads pre-captured files, never connects to the node or pod directly (important for OpenShift/KubeVirt where kernel log and domain live in different pods).

**Output** (`host-signals.json`):
```json
{
  "ok": true,
  "vm": "windows-bsod_win-test-vm",
  "kernelSignals": [{"id": "split-lock-trap", "count": 0, "relatedBugCheck": "0x00020001", "matches": []}],
  "splitLockDetected": false,
  "hyperv": {"features": [{"name": "tlbflush", "state": "absent", "risk": "high", "present": false}, ...], "mitigationApplied": false},
  "assessment": ["No split-lock #AC traps found in the examined kernel-log window."]
}
```

**Data source**: `src/data/host-signals.json` — defines signal patterns and Hyper-V feature list.

---

### `reliability.py`

**Purpose**: Artifact validation, evidence integrity, and summary generation.

**Commands**:
- `decision` — crash capture decision from QGA misses + domstate + pvpanic
- `progress-step` — advance dump write progress state machine
- `validate-artifact` — check individual file format (screenshot/memory/dump/evtx/json/log/archive)
- `write-summary` — generate extraction-summary.json or evidence-summary.json
- `map-disk` — map libvirt disk target to VMI PVC

**Required artifact types per mode**:

| Mode | Required types |
|---|---|
| `natural-rhov` | screenshot, memory, log, json, archive |
| `rhov-snapshot-recovery` | memory, json |

No stage result file (such as the obsolete `events.json` or `parse-dump-header.json`) is required or interpreted; a
checksum manifest is verified only when present. Any other mode is recorded as an `unknown summary mode` stage error and
fails the summary.

**Note**: `dump` is not a required type in these modes. The current extractor does not extract dumps; this policy is not a platform-availability guarantee.

**Manifest validation rules**:
- Log files (`.log`, `.xml`) — exempt from manifest (still being written at manifest time)
- `checksums.sha256` — exempt from manifest (cannot be in its own manifest)
- Summary files (`extraction-summary.json`, `evidence-summary.json`) — excluded from scan (generated after manifest)
- All other classified artifacts — must have manifest entry and matching hash

---

## Execution Flow (Passive Watch)

The sequence below shows one run, started by an operator or a CI job, including a failed preflight and the armed
deadline; the tree after it lists each helper's steps.

```mermaid
sequenceDiagram
    autonumber
    participant C as Operator or CI job
    participant R as bsod-runner.sh
    participant P as preflight-rhov.sh
    participant B as bridge--host-guest.py
    participant G as Guest validator
    participant W as bsod-watcher.sh
    participant X as extract--guest-os--crash-info.sh
    C->>R: bsod-runner.sh [--mode watch]
    R->>R: validate settings, create the run directory
    R->>P: preflight
    P->>B: agent ping
    P->>B: psfile validate-crash-settings.ps1 with crash-control.json
    B->>G: upload both to C:\Windows\Temp, run the validator
    G->>G: compare the live crash settings and page file with crash-control.json (read-only)
    G-->>B: one JSON validation result
    B-->>P: validation result
    P->>B: read-only path and dump-inventory checks
    alt a preflight check fails, for example settings that do not match crash-control.json
        P-->>R: non-zero exit, the guest's settings unchanged
        R->>R: report that preflight failed, the watcher is never started
    else preflight succeeds
        P-->>R: recovery-metadata.json
        R->>W: start the watcher
        W->>B: agent ping
        W-->>R: watcher-ready with this run's ID
        R->>R: report the watcher armed
        loop until a crash happens on its own, or the armed deadline
            W->>B: agent ping (read-only)
        end
        alt a natural crash is detected (capture decision complete before the deadline)
            W->>W: capture evidence, stop the VM (existing recovery)
            W->>X: offline extraction of guest files
            W->>W: write evidence-summary.json
            W-->>R: exit status
            R->>R: check this run's summary and that the VM is Stopped
            Note over R,W: VM left Stopped, evidence retained,<br/>VM and disks neither deleted nor restarted
        else the armed deadline expires without a completed capture decision
            W->>W: record a detection stage error, write evidence-summary.json (not ok)
            W-->>R: exit 1, the VM is not stopped
        end
    end
    R-->>C: exit status (0 only when the run passed)
```

The diagram shows the passive path only. If detection is ambiguous, or a required capture step fails (the dump
monitor's baseline, the screenshot or the host signals), the watcher exits without stopping the VM. A failed memory dump
is best effort: it is recorded and fails the summary, but the watcher still stops the VM and runs the offline recovery
when the required captures succeeded. When preflight fails, the run directory exists but holds no evidence summary.
Preflight's and the runner's other effects (PVCs, a probe Pod, a best-effort domain patch and pre-crash copies) are
listed under the runner README's [Effects](../bsod-pipeline/README.md#effects).

```
../bsod-pipeline/bsod-runner.sh [--mode watch]
  ├─ preflight-rhov.sh
  │    ├─ Evidence directory, run output, VM, storage, RBAC and guestfs-image probe checks
  │    ├─ QGA ping (5 retries) via bridge--host-guest.py
  │    ├─ validate-crash-settings.ps1 (read-only, via bridge--host-guest.py) → settings and page file match crash-control.json
  │    ├─ Read-only guest path check and MEMORY.DMP inventory via bridge--host-guest.py
  │    └─ write recovery-metadata.json
  │
  ├─ bsod-watcher.sh (background)
  │    ├─ Ping via bridge--host-guest.py every 5s
  │    ├─ Capture decision after QGA miss threshold plus domain/VMI/pod evidence, or current KubeVirt Panicked event
  │    ├─ StartDumpMonitor: disk-write baseline, then a background sampler during the captures (informational only)
  │    ├─ CaptureScreenshot, CaptureMemory (→ vm-memory.elf.tar.gz)
  │    ├─ CaptureHostSignals
  │    ├─ WaitForDumpMonitor: stop the sampler, then a fresh window of --idle-samples idle samples within --quiesce-wait
  │    │    (not confirmed: dump-completion stage error, and the VM is still stopped, best effort)
  │    ├─ StopVMAndRecover: stop the VM; within 120s confirm Stopped, launcher Pod gone, guest PVC Bound
  │    ├─ extract--guest-os--crash-info.sh
  │    │    ├─ Require target VM printableStatus Stopped
  │    │    ├─ Create guestfs-ntfs pod
  │    │    ├─ Detect Windows partition dynamically
  │    │    ├─ Independent readonly guestfish copy-out per file
  │    │    ├─ Stream mapped guest-fs--crash-info--<partition>.tgz
  │    │    └─ EXIT trap cleanup, once, only when Bash runs the trap (no final summary invocation)
  │    └─ write evidence-summary.json (the VM stays Stopped)
  │
  ├─ Wait for watcher readiness; nothing is injected
  └─ Require watcher exit 0, an ok evidence-summary.json for this run and a Stopped VM
```

## Environment Variable Convention

All variables follow Red Hat Chaos Team naming: `BSOD_DET__[<COMPONENT>__]<NAME>`

- Prefix: `BSOD_DET`
- Component separator: `__` (double underscore)
- Multi-word within component: `_` (single underscore)

---

## Function Reference

### preflight-rhov.sh

**Purpose**: Fail-closed pre-run validation (see the `preflight-rhov.sh` section above for phases, inputs and outputs).

#### Helper Functions

| Function | Purpose |
|----------|---------|
| `Die()` | Record `preflight-rhov: ERROR: [<phase>] <message>` in the xtrace output and fail (the script exits through `errexit`) |
| `FindFile()` | Print the one path of a file name under `src/scripts/{guest,host,bsod-pipeline}` or `src/data`; fail on no match or on an ambiguous match |
| `ValidName()` | Validate Kubernetes DNS label format (lowercase alphanumerics and hyphens) |
| `RunTimed()` | Run a tool that has no timeout flag; TERM after N seconds, KILL 5 seconds later |
| `Cleanup()` | EXIT trap: delete the probe Pod if it was created and remove the temporary directory |
| `AwaitPhase()` | Poll a resource's `.status.phase` for up to 120 s; report Done, Failed or TimedOut |
| `EnsurePVC()` | Create a PVC only when it is reported missing, wait for it to bind, then require Bound and Filesystem mode; for the memory-dump PVC, also access modes without `ReadOnlyMany` and the minimum capacity |
| `CheckLegacyImage()` | Accept a non-empty legacy image setting, with a deprecation warning, only when it names the given guestfs image; fail otherwise (see Legacy image settings) |

INT and TERM exit with status 130 and 143; the EXIT trap still runs.

#### Output

- `--metadata` file (schema 2) with the VM, launcher Pod, disk/PVC mapping, storage, guestfs image, pre-crash inventory
  and evidence filesystem fields.

---

### extract--guest-os--crash-info.sh

**Purpose**: Offline NTFS artifact extraction from stopped VM disk via guestfs-ntfs pod.

#### Helper Functions

| Function | Purpose |
|----------|---------|
| `FindNTFS()` | Read filesystem discovery from the required helper pod/container |
| `CheckRunDir()` | Return 1, saying why, unless `stat -L` reports the approved identity for the given output directory |
| `Cleanup()` | EXIT-only: remove this run's temporary archive, close virtctl stdin, reap it, delete `hlprPod` if virtctl ran when cleanup began |

#### Extraction Flow

1. Select the guestfs image (`--guestfs-image`, else `BSOD_DET__GUEST_FS__CTR_IMG`, else the pinned default; legacy variables
   checked), read the five required metadata fields, check the selection against a `bash+guestfish-v2` recorded image, name
   the image, read the run directory identity and require the output directory to be that directory (it is not created).
2. Read the target VM and require its printableStatus Stopped in one `pipefail` pipeline (a failed read stops the
   extractor).
3. Reject a pre-existing helper, start the `virtctl guestfs` coprocess, then wait for its Pod to exist and be Ready.
4. Discover the NTFS partitions in a checked assignment (a failed discovery, or none listed, stops the extractor with
   that status). Probe each NTFS partition and copy the requested files independently into that partition's own helper directory. Archive only a complete set, into a private temporary file, and rename it over `guest-fs--crash-info--<partition>.tgz` only if the read-only archive check accepts it; otherwise try the next partition. The output directory's identity is checked again before the temporary file is created, once it is open, before the check and once the check returns.
5. Leave only `# Python Code to parse MEMORY.DMP` as a placeholder; no parser, JSON or checksum generation is performed.
6. Skip the commented final summary validator; the EXIT trap runs the cleanup once, only when Bash executes it (not after a SIGKILL, including the watcher's `--kill-after`, or the rare TERM that ends Bash without its EXIT trap). Native errors remain visible, but zero does not prove that an archive was written.

Output, when its stage succeeds: `guest-fs--crash-info--<partition>.tgz`. It may include raw pagefile.sys bytes named MEMORY.DMP; this rename is not conversion or validation as a Windows dump. No JSON/parser/checksum files, fresh extraction summary, loose EVTX or extraction log are produced. Existing watcher outputs are left unchanged.

---

### reliability.py

**Purpose**: Artifact validation, evidence integrity, and summary generation.

#### Key Functions

| Function | Purpose |
|----------|---------|
| `Emit()` | Print JSON to stdout and exit with code |
| `CrashDecision()` | Decide "capture" vs "observe" vs "fail" from QGA misses + domstate + pvpanic |
| `ParseDomstats()` | Extract disk write bytes for target device from virsh domstats output |
| `Domstats()` | Parse domstats from stdin; emit write bytes |
| `InitialProgressState()` | Create empty progress state machine for a disk device |
| `AdvanceProgress()` | State machine: track write progress, detect quiescence, complete on idle |
| `ProgressStep()` | Load state, parse domstats from stdin, advance, save state, emit result |
| `ValidatePng()`, `PngRows()`, `PngImageDataValid()` | Verify the PNG signature, chunk CRCs, a well-formed IHDR first, a PLTE before the image data of a palette image, consecutive IDAT chunks and IEND last, and that the combined IDAT data is one complete zlib stream, with nothing after it, inflating (in bounded steps of input and output) to exactly the scanlines IHDR describes, Adam7 passes included, each with a filter type of 0 to 4; an image above 32768 pixels per side or 256 MiB of decoded data is rejected without inflating its data |
| `ElfCoreLayout()`, `ValidateElf()` | Validate an ELF `ET_CORE` header and program header table extents (KubeVirt writes `e_ehsize` 0) |
| `ValidateMemoryTargz()` | Validate the KubeVirt `vm-memory.elf.tar.gz` (one ELF member); any unexpected error is reported as corrupt |
| `ValidateDump()` | Validate a PAGEDU64 (Windows kernel dump) header |
| `ValidateEvtx()` | Check EVTX magic header (ElfFile\x00) |
| `ValidateExtractionArchive()`, `TarTailStream` | Read the extraction archive once without extracting it: a complete gzip stream (trailer checked) holding a complete tar (after its last member, at least the two zero blocks of the end-of-archive marker and only zeros), at most 10000 plain relative files and directories, and each required file exactly once (a second entry at the same path after normalization, of any type, is rejected), non-empty and starting with its signature |
| `ArtifactType()` | Classify and validate file format (screenshot/memory/dump/evtx/json) |
| `Sha256File()` | Compute SHA256 hash of a file |
| `ValidateArtifact()` | Validate single artifact file; emit format + hash |
| `Classify()` | Classify file by name (screenshot, memory, evtx, json, log, checksums) |
| `WriteSummary()` | Load/validate manifest, scan artifacts, check required types, emit evidence-summary.json |
| `MapDisk()` | Map libvirt disk target to VMI PVC by parsing domain XML + VMI spec |

#### Artifact Validation Modes

| Mode | Required artifact types |
|------|------------------------|
| `natural-rhov` | screenshot, memory, log, json, archive |
| `rhov-snapshot-recovery` | memory, json |

Neither mode requires a loose EVTX file, a checksum manifest or a stage result; any other mode fails the summary as
unknown. Screenshots must be PNGs whose image data decodes to the image their header describes; dumps must be
PAGEDU64 with at least a complete 0x2000-byte header.

#### Commands

- `decision`: Crash capture decision from evidence
- `progress-step`: Advance dump write progress state machine
- `validate-artifact`: Validate individual file format
- `write-summary`: Generate evidence-summary.json
- `map-disk`: Map libvirt disk to VMI PVC

---

### collect-host-signals.sh

**Purpose**: Parse host-side KVM/Hyper-V crash-correlation signals from pre-captured files.

#### Helper Functions

| Function | Purpose |
|----------|---------|
| `warn()` | Print diagnostic message to stderr |
| `die()` | Print fatal error and exit with code 2 |
| `have()` | Return 0 if command exists on PATH |

#### Signal Analysis

1. **Kernel log retrieval** (lines 88–111):
   - Priority: `--log-file` (file) > `--dmesg` flag > `journalctl -k` (live)
2. **Scan kernel log** (lines 113–156):
   - Extract patterns defined in host-signals.json
   - Parse KVM thread, trap address, address space
   - Flag split-lock #AC traps
3. **Extract Hyper-V enlightenments** (lines 158–203):
   - Parse domain XML for feature elements (tlbflush, ipi, vapic, etc.)
   - Detect if mitigation applied (tlbflush + ipi both off)
4. **Generate assessment** (lines 206–227):
   - Correlate split-lock traps with Hyper-V config
   - Identify HYPERVISOR_ERROR (0x20001) signature

#### Output

```json
{
  "ok": true,
  "vm": "...",
  "collectedAt": "...",
  "kernelSignals": [...],
  "splitLockDetected": true|false,
  "hyperv": { "features": [...], "mitigationApplied": true|false },
  "assessment": ["..."],
  "warnings": ["..."]
}
```
