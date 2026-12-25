# BSOD Pipeline Runner

`bsod-runner.sh` is the entry point that chains the host helpers for one passive evidence run against one disposable
RHOV test VM: `../host/preflight-rhov.sh`, then `../host/bsod-watcher.sh` (which also runs the offline extraction).
Both reach the guest only through `../host/bridge--host-guest.py`; the runner itself sends no guest command. Apart from
input validation, two pre-crash copies, a best-effort domain patch and the final checks, the work is done by those
helpers; see [`../host/README.md`](../host/README.md) for their details.

Run `bsod-runner.sh --help` for the exact options and environment variables.

## Passive Only

The runner only watches: it injects nothing, deletes no dumps and waits for a crash that happens on its own, for
`BSOD_DET__ARMED__TIMEOUT` seconds (unset or empty: 3600, never prompted for). Preflight's guest checks and the domain
patch still apply (see [Effects](#effects)). `--mode watch` is optional and keeps working; nothing is prompted for, on
a terminal or not, and piped input is never read.

Before any check, lookup or call, the runner refuses any mode other than `watch`, positional arguments, and a non-empty
`BSOD_DET__CONFIRM_TARGET` or `BSOD_DET__GUEST_AGENT__BIN`, settings it does not support (an empty value counts as
unset); such a request never turns into a watch run.

The runner passes its deadline to the watcher as `BSOD_DET__TIMEOUT__ARMED` and refuses a caller's different value of
that name. Preflight sends every guest call, including the read-only crash-settings validation, through
`bridge--host-guest.py`, which adds no execution-policy override: a guest policy that blocks the validator stops the
run.

## Prerequisites

- **Target VM**: a disposable Windows test VM whose crash and stop are acceptable, with `runStrategy: Manual`, a
  Running VMI with exactly one running virt-launcher Pod, a responding QEMU guest agent, a Block-mode system-disk PVC
  with a storage class and size, and the crash dump settings and page file described in
  [`../guest/README.md`](../guest/README.md) (set with `configure--OS.ps1`; preflight only checks them).
- **Panic reporting**: the watcher's panic-event path (a KubeVirt `GuestPanicked` event for the VM seen since the
  watcher armed, checked once the missed-ping threshold is reached) works only if the VM reports a bug check to the
  hypervisor; without that, the capture decision rests on the other signals (domain state, VMI phase and launcher Pod).
  With an `isa` panic device, as in the example templates in [`../../spec/`](../../spec/README.md), Windows needs the
  virtio-win `pvpanic` driver, which `configure--OS.ps1` does not install. The runner's best-effort `pvpanic-pci`
  hot-add (see [Effects](#effects)) tries to add a separate device: it does not replace the guest driver and does not
  guarantee that a crash is reported.
- **One run per VM**: start no other runner or watcher against the same VM while a run is in progress.
- **Storage**: a VolumeSnapshot API and a snapshot class (`BSOD_DET__SNAPSHOT__CLASS`, default
  `ocs-storagecluster-rbdplugin-snapclass`) whose driver matches the system disk's provisioner.
- **Host tools**: `bash`, `oc` (logged in to the cluster), `jq`, `python3`, `timeout`, `setsid`, `findmnt`,
  `realpath`, `sha256sum`, `sync`, and `virtctl` with the `memory-dump`, `vmexport`, `vnc`, `stop` and `guestfs`
  commands. Preflight (and, for `setsid`, the watcher) stops when a required tool is missing. No registry tool
  (such as `skopeo`) is needed: nothing is looked up in a registry.
- **Client versions**: use the newest `oc` and `virtctl` versions supported for the target cluster, preferably from the
  **Command Line Tools** page of that cluster's OpenShift web console. In the shell and cluster context the run will
  use, compare each client's version with the server's using `oc version` and `virtctl version` (each makes a read-only
  API request); a difference alone does not mean they are incompatible. Supported does not mean identical, and a
  supported client does not guarantee that a run works. See the component README's
  [Tooling Verification](../../../README.md#tooling-verification).
- **Cluster access**: preflight checks the RBAC it relies on with `oc auth can-i` in the VM's namespace, including the
  `pods/portforward` permission the memory-dump download needs and `get`, `list`, `create` and `delete` on the
  VirtualMachineExports the watcher uses for that download; a denial or an access check without an answer stops it.
  The watcher and extraction also request memory dumps, take VNC screenshots, stop the VM and run a `virtctl guestfs`
  helper Pod; preflight does not check those other permissions.
- **Evidence directory**: `BSOD_DET__EVIDENCE__DIR` must be an existing directory, not a symlink; it does not have to
  be a mount point. A relative path is taken from the current directory (one starting with `-` is passed on as
  `./-...`). When it is unset or empty, the runner uses `${HOME}/bsod-evidence` (`HOME` must be absolute),
  which it creates (mode 0700) when nothing is there yet. A symlink or file at the default is refused, and an explicit
  directory is never created. Preflight checks the filesystem that contains it
  (`findmnt -T`): not `overlay`, `tmpfs`, `ramfs` or `rootfs`, not the root filesystem (a containing mount at `/`, as
  for a `HOME` on the root filesystem), a network filesystem for evidence kind `network`, and at least
  `BSOD_DET__EVIDENCE__MIN_FREE_GIB` (default 20) GiB free. Only the test identity marker (`.bsod-storage-identity`
  holding the storage ID) skips these filesystem checks.
- **Guestfs image**: one digest-pinned image serves the run. Preflight's probe Pod checks it (`bash`, `guestfish` and a
  tiny compressed-archive round trip with the tools the extraction uses),
  `recovery-metadata.json` records it as `recoveryImage`, and the watcher hands exactly that image to the offline
  extraction (`virtctl guestfs --image`). The default, pinned in `src/data/guestfs-image.json`, is the
  `20261112_5c3989e66e` tag of `quay.io/kubevirt/libguestfs-tools` at
  `sha256:409132560f8effdad2640c8cb978ac0441351d7d402638873bc550dd87c270b3`; a digest-pinned
  `BSOD_DET__GUEST_FS__CTR_IMG` (`IMAGE[:TAG]@sha256:<64 hex digits>`) replaces it, and any other value is refused
  before the run directory is created. The runner passes no image argument and looks nothing up; it checks an explicit
  value with xtrace off, so its own trace carries no digest (the error message still shows the value; preflight and the
  watcher trace it).
- **Deprecated settings**: the former default recovery image (resolved from `quay.io/konveyor/oadp-vmfr-access:latest`
  with `skopeo` at every run) only fed the probe, while extraction ran another image. So `BSOD_DET__RECOVERY__IMAGE`, and
  the older `BSOD_DET__GUESTFS__NTFS_IMAGE` that the extraction no longer reads, never select an image: alone, or next to
  a different `BSOD_DET__GUEST_FS__CTR_IMG`, a non-empty one is refused before any cluster call or file change (right
  after the argument, unsupported-setting and image-pin checks); next to the same
  `BSOD_DET__GUEST_FS__CTR_IMG` it is accepted with a deprecation warning and dropped, so preflight and the watcher see
  only `BSOD_DET__GUEST_FS__CTR_IMG`. To migrate, move a digest-pinned guestfs image that `virtctl guestfs` can run to
  `BSOD_DET__GUEST_FS__CTR_IMG`, or unset the old setting for the pinned default; a former recovery image is not
  necessarily such an image. `BSOD_DET__RECOVERY__RESOLVE_TIMEOUT` bounded the lookup, which no longer happens: a
  positive integer is accepted with a deprecation warning and has no effect, any other value is refused as before. See
  [Legacy image settings](../host/README.md#legacy-image-settings).

Before it creates the run directory or contacts the cluster or guest, the runner checks its arguments and refuses
unsupported settings, then checks the guestfs image settings (an explicit image's digest pin and the legacy settings above),
that the namespace, VM, snapshot class and memory-dump PVC names are
Kubernetes DNS labels, the evidence volume kind and storage ID, the timeouts,
and that the evidence directory exists and is not a symlink (or, for the default, that nothing is there yet); only after
that does it create a missing default.

## Passive Watch Usage

```bash
export BSOD_DET__NAMESPACE=<namespace> BSOD_DET__VM__NAME=<disposable-test-vm>
export BSOD_DET__ARMED__TIMEOUT=7200   # optional: seconds to stay armed (unset or empty: 3600)
bash src/scripts/bsod-pipeline/bsod-runner.sh --mode watch
```

Run from `apps/bsod-detector/`. The runner prints `watcher armed for <namespace>/<vm> (run <runId>)` once the watcher
has published readiness, then waits. Run the workload under test as usual; the runner does not interact with it.

`SIGINT` (Ctrl-C, exit status 130) or `SIGTERM` (143) ends the runner. A running preflight or watcher is asked to stop
at once: preflight deletes its probe Pod, and the watcher finishes its current step, removes only its own temporary
state and never deletes evidence. A signal that arrives during another step takes effect when that step returns; each
of those steps ends within 95 seconds (its timeout plus a 5-second kill grace).

## Effects

- Creates the run directory `<evidence mount>/<runId>/` (mode 0700), and with an unset or empty
  `BSOD_DET__EVIDENCE__DIR` first `${HOME}/bsod-evidence` (mode 0700) when it is missing. The helpers create their own
  temporary host files under `TMPDIR` or `/tmp` and normally remove them.
- Preflight runs and deletes a temporary guestfs-image probe Pod, and creates the memory-dump PVC
  (`BSOD_DET__MEMORY__DUMP_PVC`, default `<vm>-memdump`) and the evidence PVC (`BSOD_DET__EVIDENCE__STORAGE_ID`)
  when they are missing; neither PVC is deleted afterwards. It installs nothing on the guest: an unresponsive QEMU
  guest agent stops the run. It uploads the read-only `validate-crash-settings.ps1` and `crash-control.json` to
  `C:\Windows\Temp` (left there), checks without changing anything that the guest's crash settings and page file match
  `crash-control.json`, and stops when they do not. It also checks, read-only, that the guest's dump directory exists
  and records an existing `C:\Windows\MEMORY.DMP`, so a dump written later can be told apart.
- Before its first command in the virt-launcher Pod, checks that the launcher Pod and domain named in
  `recovery-metadata.json` belong to the selected VM: the VirtualMachine's UID must control the Running VMI of that name,
  whose UID must control the named Pod, Running, and the domain must be `<namespace>_<vm>`. A failed read or any mismatch
  stops the run before the domain patch, the pre-crash domain copy and the watcher (three reads, no new permission).
- Best effort, inside the virt-launcher Pod: hot-adds a `pvpanic-pci` device and persists `on_crash=preserve` in the
  libvirt definition. A failure only leaves a `WARN:` line in the trace.
- On a detected crash the watcher captures a screenshot, writes a memory dump to the memory-dump PVC and downloads it
  through a VirtualMachineExport (deleted afterwards; it creates none while another export whose source is that PVC
  exists), stops the VM and extracts guest files offline through a `virtctl guestfs` helper Pod, within
  `BSOD_DET__TIMEOUT__RECOVERY` (default 3600 s). A run passes only if the extraction leaves one complete new
  `guest-fs--crash-info--<partition>.tgz`. The watcher never restarts the VM, so it
  is left Stopped; the runner never starts it. If detection is ambiguous, or the dump monitor cannot take its baseline, or a screenshot or host-signal capture fails, the watcher exits without stopping the VM. An initial domain-XML capture failure only logs a warning and retains any earlier copy; the host-signal step retries if no copy exists, and only if that retry also fails does the watcher exit without stopping the VM. A memory dump failure (request rejected, API-reported failure, or timeout) is recorded as a stage error; the watcher still stops the VM and runs offline recovery (which copies `pagefile.sys`), but the recorded error always fails the summary verdict, even when recovery produces a complete archive. If the virt-launcher pod terminates while a memory dump is pending, the failure is logged without recording a stage error; the watcher still stops the VM and runs offline recovery, but the summary may still fail because the memory artifact is missing. In both cases the stop happens only when the other captures (dump monitor baseline, screenshot, host signals) succeeded, and the extraction runs only when the stop and the readiness checks after it succeed. Before the stop, the watcher waits for a fresh quiet window of the guest disk's writes after the captures, within `--quiesce-wait` (default 900 s, which the runner keeps; requests still running at its end are stopped within seconds); without one, it records a `dump-completion` stage error, which fails the summary, and still stops the VM best effort (see the [watcher](../host/README.md#bsod-watchersh)).
- If no crash happens before `BSOD_DET__ARMED__TIMEOUT`, the run fails (exit status 1) and the VM is not stopped.

## Artifacts

All files are in `<evidence mount>/<runId>/`. The runner itself writes:

| File | Content |
|---|---|
| `pre-bsod-domain.xml` | libvirt domain XML before the crash (removed again if the copy fails) |
| `vmi-spec.json` | VMI object before the crash (removed again if the copy fails) |

The helpers write `recovery-metadata.json` (preflight), `watcher-ready`, `watcher.log`, `stage-errors.jsonl`,
`evidence-summary.json` and the captured evidence (watcher and extraction); see
[Evidence Directory Contents](../../../README.md#evidence-directory-contents). A run passes only when the watcher exits
0, `evidence-summary.json` reports `ok: true` for this run ID, and the VM is Stopped.

## Troubleshooting

| Exit status or message | Meaning and next step |
|---|---|
| 2 with the usage text | An unsupported `--mode`, a positional argument or an unknown option. Run without arguments or with `--mode watch`. |
| `is not supported by this script; unset it` | `BSOD_DET__CONFIRM_TARGET` or `BSOD_DET__GUEST_AGENT__BIN` is set; unset it. Nothing was checked or called. |
| `is deprecated and no longer selects an image` | `BSOD_DET__RECOVERY__IMAGE` or `BSOD_DET__GUESTFS__NTFS_IMAGE` is set without `BSOD_DET__GUEST_FS__CTR_IMG`, or (`differs from BSOD_DET__GUEST_FS__CTR_IMG`) next to another image. Unset it, and set `BSOD_DET__GUEST_FS__CTR_IMG` to the digest-pinned guestfs image to probe and extract with if the pinned default does not suit. Nothing was created or called. |
| `WARN: ... is deprecated` | A deprecated setting was accepted: a legacy image setting naming the same image as `BSOD_DET__GUEST_FS__CTR_IMG`, or a valid `BSOD_DET__RECOVERY__RESOLVE_TIMEOUT`, which has no effect. Unset it. |
| `must identify the disposable RHOV test VM` | `BSOD_DET__NAMESPACE` or `BSOD_DET__VM__NAME` is unset or not a DNS label. |
| `must be positive integers` or `must be a positive integer` | Timeouts are whole seconds greater than zero, of at most 9 digits (checked as text, so a value cannot overflow the deadline arithmetic). |
| `BSOD_DET__TIMEOUT__ARMED (...) differs from the watcher deadline` | Unset `BSOD_DET__TIMEOUT__ARMED`, or give it the same value; the runner's deadline is `BSOD_DET__ARMED__TIMEOUT`. |
| `must be digest-pinned` | Use `IMAGE[:TAG]@sha256:<64 hex digits>` in `BSOD_DET__GUEST_FS__CTR_IMG`, or unset it for the pinned default. Nothing was created. |
| `must be Kubernetes DNS labels` or `must be pvc, network or csi` | Fix the snapshot class, memory-dump PVC, evidence volume kind or storage ID override. |
| `evidence mount must be an existing non-symlink directory` | Create the evidence directory (it need not be a mount point), or point `BSOD_DET__EVIDENCE__DIR` at its real path. A symlink or other file at the default `${HOME}/bsod-evidence` is refused, not replaced. |
| `preflight failed with status N` | The preceding `preflight-rhov: ERROR:` line names the refused check (for example `guest crash settings do not match the golden image`, `required guest dump paths are missing` or `recovery-image capability probe failed`, which means the guestfs image could not run `bash`, `guestfish` or the tiny compressed-archive round trip of its archive tools in the namespace). 124 means `BSOD_DET__PREFLIGHT__TIMEOUT` expired. |
| `memory-dump PVC <pvc> is already exported in namespace <namespace> by VirtualMachineExport <name> (phase <phase>), ...` | Another VirtualMachineExport whose source is the memory-dump PVC (any phase or creator; `terminating` while it is being removed) existed right before the watcher would have created its own, so the memory capture stopped there; the watcher goes on as after any failed memory capture, and the summary fails. The watcher changes and deletes none of them: check whether they are still needed before the next run. `cannot list the VirtualMachineExports ...` or `... could not be interpreted ...` means that the check itself failed (see `watcher.log`); it is never taken as no export. The check is not a lock. |
| `[rbac] RBAC denies <verb> on virtualmachineexports.export.kubevirt.io in namespace <namespace>` or `[rbac] cannot check <verb> on ...` | The account running the runner lacks that VirtualMachineExport permission in the VM namespace, or `oc auth can-i` gave no plain yes or no (an error it printed comes first; the message shows the answer). Ask a cluster administrator for the permission or fix the `oc` login; preflight grants nothing and stops before the probe Pod and the guest. |
| `[storage] memory-dump PVC <name> capacity ... is below the required N bytes`, `... reports no .status.capacity.storage string` or `... is not a Kubernetes quantity preflight can read exactly` | The memory-dump PVC (`BSOD_DET__MEMORY__DUMP_PVC`) must report a capacity of at least 1.5 × the running VMI's memory (N bytes, in the message). Preflight never resizes, replaces or deletes it: expand the PVC (when its storage class allows it), or name a larger or not yet existing PVC, which preflight then creates at that size. Preflight stops before the RBAC checks, the probe Pod and the guest. |
| `guest crash-setting validation failed (passive run: the guest execution policy applies, nothing is bypassed; a refusal shows above)` | Preflight runs the read-only validator under the guest's configured PowerShell execution policy, which preflight does not bypass. If the line before is PowerShell refusing to run the script, the policy blocked it: nothing was retried and no metadata was written, and the golden image's policy must let the uploaded validator run. Otherwise the preceding output names the failure. |
| `run directory ... is not the directory preflight approved` or `Output directory ... is not the run directory preflight approved` | The run directory path no longer reaches the directory preflight approved (`outputDirIdentity`): the evidence mount went away, was replaced or was remounted with another device number. Nothing more was written to the directory the path reaches now, and no archive was published there; an archive the extractor finished before the change stays, not checked by the watcher, in the approved directory. Restore the original mount to reach the evidence, then run the extractor on its own if no archive is there. Do not start the stopped VM again for a new run: Windows can then reuse the page file that holds the crash data. |
| `preflight metadata names the domain ...`, `cannot verify the identity of VirtualMachine ...`, `cannot verify that a Running VMI ... is controlled by VirtualMachine ...` or `launcher Pod ... is not the Running virt-launcher Pod of VMI ...` | The launcher Pod or domain in `recovery-metadata.json` is not that of the selected VM as the cluster reports it now (the VMI or its launcher Pod changed after preflight, or the record does not belong to this VM), or a read failed. The runner did not patch or copy the domain or start the watcher (preflight's effects above remain); start a new run. |
| `preflight metadata does not name the launcher Pod and domain` | Preflight wrote incomplete `recovery-metadata.json`; inspect it and start a new run. |
| `watcher exited (status N) before publishing readiness` or `watcher readiness timed out` | Inspect the runner output and, if present, `watcher.log` and `stage-errors.jsonl`. |
| `watcher/recovery pipeline failed with status N` | Inspect `stage-errors.jsonl`, `evidence-summary.json` and `watcher.log`. `armed observation phase exceeded` means the watcher completed no capture decision before the deadline: no crash happened, or one that began shortly before the deadline was not decided before it (`watcher.log` then shows `capture decision completed after the armed deadline` when it was decided later). The watcher does not stop the VM then. |
| `current-run evidence summary is absent or reports failure` | `evidence-summary.json` is missing, reports `ok: false` or belongs to another run. |
| `VM <ns>/<vm> is '<status>' after extraction, expected Stopped` or `cannot read the status of VM` | Check the VM with `oc get vm`; the runner does not change it. |

## Tests

[`test/test-bsod-runner.bats`](../../../test/test-bsod-runner.bats) covers argument validation, the refusal of
unsupported arguments and settings before any call, the absence of prompts (on a terminal and with piped input),
timeout validation, the guestfs image (an override passed unchanged, invalid values refused, legacy settings refused
alone or next to another image and accepted with a warning and dropped next to the same one, the deprecated timeout, no
registry tool needed), the watch run, failure paths, `SIGINT`/`SIGTERM` handling, and contract runs against the real
`preflight-rhov.sh` and `bsod-watcher.sh`, which reach the guest through the real `bridge--host-guest.py` (the default,
an override or an override with the same legacy image probed and recorded, and a failed probe that never arms the
watcher). Every cluster, guest and `virtctl`
command is a local mock in a cleared environment, and `skopeo` a tripwire that fails any call; no cluster, VM or
registry is contacted. The default driver `test/run-tests.sh` runs it with the other suites; to run it alone from the repository
root:

```bash
bats apps/bsod-detector/test/test-bsod-runner.bats
```

It needs `bats` (bats-core), `jq`, `python3` 3.9 or later, `timeout`, `setsid`, `realpath`, `findmnt`, `sha256sum` and
`sync`. The suite waits for its timeout cases and takes about a minute.

## Related

- [`../host/README.md`](../host/README.md): preflight, watcher, bridge and extraction details, and the
  [run sequence](../host/README.md#execution-flow-passive-watch).
- [`../guest/README.md`](../guest/README.md): guest configuration scripts.
- [`../../../README.md`](../../../README.md): evidence format and analysis.
