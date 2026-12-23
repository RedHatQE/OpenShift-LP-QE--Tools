# BSOD Detector

Detect, capture, and analyze Blue Screen of Death (BSOD) events on Windows VMs running under KubeVirt / OpenShift Virtualization (RHOV).

## Integration Status (Draft Pull Request #66)

[Draft pull request #66](https://github.com/redhat-chai-bot/RedHatQE_OpenShift-LP-QE--Tools/pull/66) combines these
component pull requests into one change against `feat/add-bsod-detector`:

| Pull request | Included |
|---|---|
| #65 | `src/scripts/host/bridge--host-guest.py`, the guest-agent bridge that `bsod-watcher.sh` uses and through which preflight sends every guest call, including the crash-settings validation. |
| #63 | `src/scripts/host/bsod-watcher.sh`, the passive crash watcher. |
| #64 | `src/scripts/bsod-pipeline/bsod-runner.sh`, the pipeline entry point; the former crash-injector directory is removed. |
| #57 | `src/data/crash-control.json`: `DedicatedDumpFile` must be absent; the page file is a `C:` entry of at least RAM + 257 MB. |
| #8 | `src/scripts/guest/validate-crash-settings.ps1`, a read-only crash-settings check that replaces `configure-dumps.ps1`. |
| #39 | `src/scripts/host/preflight-rhov.sh`: runs that check, accepts a plain evidence directory with a free-space floor, checks the `pods/portforward` permission and keeps the digest-pinned recovery image. It installs nothing on the guest: an unresponsive QEMU guest agent now stops the run instead of being installed. |
| #38 | `src/scripts/host/reliability.py`: simplified artifact validators (PNG screenshots, PAGEDU64 dumps of at least 0x2000 bytes, KubeVirt ELF memory archives). The commands the scripts use are unchanged; the unused `progress-sequence` is removed. The evidence summary requires only what a run produces (`natural-rhov`: screenshot, memory, log, json and the offline extraction archive, checked without extracting it): no loose EVTX file, checksum manifest or stage result such as `events.json` or `parse-dump-header.json`. |
| #36 | `src/scripts/host/collect-host-signals.sh`: simplified host-signal parser with the same options. |

The legacy standalone watcher is removed: `bsod-watcher.sh` is the only watcher, and the tests that covered the old one
now cover `bsod-watcher.sh` or were dropped where they asserted only legacy behaviour.

**Narrowed scope:** only the read-only validation and preflight parts of #8 and #39 are included. Their option to
download and stage a crash utility on the guest is left out, and nothing in this tool downloads, installs or stages one.

**Passive only:** `bsod-runner.sh` only watches for a crash that happens on its own (`--mode watch` is optional and
nothing is prompted for). Any other mode, positional arguments and the unsupported `BSOD_DET__CONFIRM_TARGET` and
`BSOD_DET__GUEST_AGENT__BIN` settings are refused before any check or call. `preflight-rhov.sh` makes every guest call
through the bridge with fixed read-only checks and refuses unknown options and `BSOD_DET__GUEST_AGENT__BIN`,
`bsod-watcher.sh` refuses unknown options, and `reliability.py write-summary` refuses unknown modes.

**Offline tests** (mocks and inert fixtures only; no cluster, VM or guest is contacted), from the repository root:
`bash apps/bsod-detector/test/run-tests.sh` runs the Python unit tests and then every Bats suite, including
`test-bsod-runner.bats` and `test-bsod-watcher.bats`. A single suite can be run directly, for example
`bats apps/bsod-detector/test/test-rhov-reliability.bats`. The suites need bats-core, jq, python3 and a `grep` that supports `-P`.
A separate offline pytest suite for the passive helpers in `reliability.py` (artifact validation, evidence summaries,
capture decisions) runs with `bash apps/bsod-detector/test/Pytest/run-tests--pytest.sh`; see
[`test/Pytest/README.md`](test/Pytest/README.md) for setup and selection.

**Opt-in test fixture:** `fxtBSODdet` in `test/Pytest/fixtures/BSODdet.py` lets a pytest test run one passive watch with
`bsod-runner.sh --mode watch` against one dedicated test VM. It starts the runner only when the test calls `Watch()` and
`BSOD_DET__FXT__WATCH_TARGET` names exactly that `<namespace>/<vm>`, and adds no command, option or VM lifecycle action
of its own; see [`test/Pytest/docs/guide--BSODdet.md`](test/Pytest/docs/guide--BSODdet.md). The offline pytest suite
covers it with an inert process stand-in. The packaged live watch in [`test/Pytest/live/`](test/Pytest/live/) runs it
for one authorized VM named on the command line; the pytest README's
[Live passive watch](test/Pytest/README.md#live-passive-watch-opt-in-outside-this-suite) runs it in one terminal and,
in a second, follows the runner log and prints the run ID once the runner reports the watcher armed.

**Proof of concept:** The BSOD detector watches for crashes; it does not initiate them. To learn how it validates
artifacts and produces evidence summaries without crashing a VM, run the offline pytest suite documented in
[the pytest README](test/Pytest/README.md).

---

## What the Pipeline Does

1. **Detects** suspected BSODs after the QGA miss threshold. Capture requires corroborating domain/VMI and launcher-pod evidence, or a current KubeVirt `Panicked` event. These signals identify an unresponsive guest; they do not independently prove a Windows bug-check.
2. **Captures** full physical memory via `virtctl memory-dump` → `vm-memory.elf.tar.gz`
3. **Captures** a VNC screenshot, libvirt domain XML, and launcher logs/host signals around the crash; after stopping the VM, extracts Windows EventLogs (`System.evtx`, `Application.evtx`) via guestfish NTFS read.
4. **Validates** all artifacts and generates `evidence-summary.json`

---

## Architecture

The runner is started by an operator or CI job, or by the opt-in pytest fixture `fxtBSODdet`; the
[fixture guide](test/Pytest/docs/guide--BSODdet.md#sequence) shows that sequence, including the bridge calls (read-only
checks; preflight first uploads the validator and its data file).

```
┌────────────────────────────────────────────────────────────┐
│               CI / Orchestration Host                      │
│           bsod-pipeline/bsod-runner.sh                     │
└────────┬───────────────────────────────────────────────────┘
         │
   ┌─────▼──────┐     ┌─────────────────┐     ┌────────────────────┐
   │ preflight  │     │ bsod-watcher.sh │     │extract--guest-os-- │
   │ -rhov.sh   │──►  │  (background)   │──►  │crash-info.sh       │
   └─────┬──────┘     └────────┬────────┘     └──────────┬─────────┘
         │                     │                          │
   QGA ping             virtctl memory-dump          guestfs-ntfs pod
   validate settings    VNC screenshot               guestfish NTFS mount
   recovery-metadata    domain-bsod.xml/host-signals tar stream → evidence dir
```

---

## Evidence Directory Contents

By default, a run writes under `${HOME}/bsod-evidence/` (created when missing); `BSOD_DET__EVIDENCE__DIR` can select another existing evidence directory, which preflight checks for a persistent filesystem that is not the root filesystem, and for free space. `src/scripts/bsod-pipeline/bsod-runner.sh` runs `bsod-watcher.sh`, which writes the watcher files below:

| File | Typical Size | Phase | Produced by | Description |
|---|---|---|---|---|
| `recovery-metadata.json` | ~1.3 KB | Pre-BSOD | `preflight-rhov.sh` | VM name, namespace, PVC names, storage class, guestfs image digest, armed epoch |
| `watcher-ready` | 42 B | Pre-BSOD | `bsod-watcher.sh` | Arming marker — written when watcher begins polling |
| `bsod-screenshot.png` | ~37 KB | At BSOD (VM frozen) | `bsod-watcher.sh` → `virtctl vnc screenshot` | VNC screenshot of the Windows blue screen |
| `vm-memory.elf.tar.gz` | ~1.5 GB | At BSOD (VM frozen) | `bsod-watcher.sh` → `virtctl memory-dump get` + `virtctl vmexport download --format gzip --port-forward` | **Primary memory artifact when capture succeeds.** KubeVirt exports physical RAM in ELF ET_CORE format independently of guest disk/pagefile state; API, PVC, export, or download failures are recorded and validated. Run `elf2dmp` offline to convert for WinDbg / Volatility |
| `domain-bsod.xml` | ~14 KB | At BSOD (VM frozen) | `bsod-watcher.sh` → `virsh dumpxml` inside virt-launcher | Complete libvirt XML at crash time — CPU, memory, disks, devices. Richer than `oc get vmi -o yaml` |
| `launcher-compute.log` | ~100–200 KB | At BSOD (VM frozen) | `bsod-watcher.sh` → `oc logs` on virt-launcher | Raw QEMU/KVM compute logs — split-lock traps, KVM internal errors, device events |
| `host-signals.json` | ~1.3 KB | At BSOD (VM frozen) | `bsod-watcher.sh` → `collect-host-signals.sh` | Parsed from `launcher-compute.log` — split-lock count, KVM error count, Hyper-V feature states (tlbflush/ipi/vapic/spinlocks/synictimer), risk assessment |
| `guest-fs--crash-info--<partition>.tgz` | varies | After VM stopped | `extract--guest-os--crash-info.sh` | Recursive source-to-destination mapping: raw pagefile.sys bytes stored as MEMORY.DMP plus EVTX files; no conversion, loose outputs or automatic unpacking. Required: the watcher and the evidence summary accept only a complete gzip tar with all three files (EVTX signatures checked), read without extracting it |
| `stage-errors.jsonl` | 0 B (success) | Throughout | `bsod-watcher.sh` | Watcher stage failures. Extraction does not append entries; native extraction output is inherited by the watcher log. |
| `evidence-summary.json` | ~3 KB | End of pipeline | `bsod-watcher.sh` → `reliability.py write-summary` | Final pipeline verdict: `ok: true/false`, missing artifact types, invalid artifacts |
| `watcher.log` | ~100–120 KB | Throughout | `bsod-watcher.sh` | Full timestamped execution trace of the entire pipeline |

**Timing overview**:
```
Pre-BSOD     → recovery-metadata.json, watcher-ready
At BSOD      → bsod-screenshot.png, vm-memory.elf.tar.gz (~5–10 min),
               domain-bsod.xml, launcher-compute.log, host-signals.json
After stop   → guest-fs--crash-info--<partition>.tgz (requested EVTX archive members),
               (no JSON/parser/checksum outputs)
End          → stage-errors.jsonl, evidence-summary.json, watcher.log
```

---

## Evidence Artifacts Deep Dive

This section explains what each artifact contains and how to use it, with illustrative examples from one run directory: `${HOME}/bsod-evidence/20261013T070250Z-watch-837674-22539`

### Pre-Crash Configuration

#### `recovery-metadata.json` (1.3 KB)
**What it contains**: Preflight validation results and infrastructure snapshot at pipeline start.

**Example fields**:
```json
{
  "runId": "20261013T070250Z-watch-837674-22539",
  "namespace": "windows-bsod",
  "vm": "win-test-vm",
  "launcherPod": "virt-launcher-win-test-vm-vtfdn",
  "domain": "windows-bsod_win-test-vm",
  "node": "worker-0.example.com",
  "memoryDumpPvc": "win-test-vm-memdump",
  "snapshotClass": "ocs-storagecluster-rbdplugin-snapclass",
  "recoveryImage": "quay.io/kubevirt/libguestfs-tools@sha256:4091...",
  "recoveryImageContract": "bash+guestfish-v2",
  "armedEpoch": 1791875063
}
```

**Use cases**:
- Verify target VM and namespace correctness
- Find exact launcher pod for manual debugging
- Confirm the guestfs image the probe and the offline extraction used (for reproducibility)
- Track infrastructure (node, storage class, snapshot class)

#### `watcher-ready` (42 B)
**What it contains**: Run ID; written when crash detection polling begins.

**Purpose**: Signals that the VM is armed and polling for BSOD events.

---

### Crash Evidence (Captured At BSOD)

#### `bsod-screenshot.png` (37 KB — PNG, 1280×800)
**What it contains**: VNC screenshot of Windows blue screen at crash time.

**Visual verification**:
- Blue screen appears → confirms BSOD was captured visually
- Windows error code visible (if legible) → helps forensic analysis
- Desktop state frozen → confirms VM-in-crash state

**How to view**:
```bash
file bsod-screenshot.png  # Verify PNG format
display bsod-screenshot.png  # View in X11
scp evidence/.../bsod-screenshot.png . && open bsod-screenshot.png
```

#### `vm-memory.elf.tar.gz` (787 MB — Gzipped TAR of ELF ET_CORE)
**What it contains**: **Full physical RAM dump** in ELF ET_CORE format.

**Example metadata**:
```
Format:  tar.gz[elf]
Size:    824,374,006 bytes (~824 MB)
Type:    memory
Valid:   true
SHA256:  077051eba4d8a9f9d6ed8059dadd38e875c2ca2d151472bd701bbe0d82b8fd89
```

**What's inside**:
```bash
tar -tzf vm-memory.elf.tar.gz
  # Output example:
  # 20261013T070250Z-watch-837674-22539/vm.memory.dump
  # (ELF core file containing full 16GB physical RAM)
```

**How to analyze**:
```bash
# 1. Extract the raw ELF file from the export archive
inner_file=$(tar -tzf vm-memory.elf.tar.gz | grep -i '\.memory\.dump$' | head -1)
tar -xzf vm-memory.elf.tar.gz -O "$inner_file" > memory.dump

# 2. Convert ELF → Windows DMP (offline, requires elf2dmp)
elf2dmp memory.dump memory-windows.dmp

# 3. Analyze with Volatility3
vol -f memory-windows.dmp windows.info.Info
vol -f memory-windows.dmp windows.crashinfo.CrashInfo
vol -f memory-windows.dmp windows.driverscan.DriverScan
```

**Why this is primary**: KubeVirt captures RAM directly from QEMU, independent of Windows pagefile, BSOD staging, or reboot state. Capture still depends on the KubeVirt API, PVC, export, and download stages succeeding; failures are recorded and validated.

#### `domain-bsod.xml` (14 KB — Libvirt domain definition)
**What it contains**: Complete QEMU/KVM configuration at crash time.

**Key sections**:
```xml
<domain type='kvm' id='1'>
  <name>windows-bsod_win-test-vm</name>
  <uuid>00000000-0000-0000-0000-000000000000</uuid>
  <memory unit='KiB'>16777216</memory>  <!-- 16 GB -->
  <currentMemory unit='KiB'>16777216</currentMemory>
  <vcpu placement='static' current='4'>16</vcpu>
  <cpu>
    <model fallback='allow'>EPYC-Genoa</model>
    <feature policy='require' name='topoext'/>
    <!-- CPU flags at crash time -->
  </cpu>
  <devices>
    <emulator>/usr/libexec/qemu-kvm</emulator>
    <disk type='block' device='disk'>
      <!-- Block device mappings, PVCs, images -->
    </disk>
    <interface type='bridge'>
      <!-- Network devices, MAC addresses -->
    </interface>
    <balloon model='virtio'>
      <!-- VirtIO balloon config -->
    </balloon>
  </devices>
</domain>
```

**Forensic value**:
- CPU model and flags → determine instruction set capabilities
- Memory and vCPU counts → validate test environment configuration
- Device order → map disk devices to Windows mount points
- BIOS/UEFI settings → secure boot state, firmware version
- PCI device assignments → hardware validation

**How to query**:
```bash
# Extract specific fields
grep -A5 "<cpu>" domain-bsod.xml  # CPU config
grep "<driver" domain-bsod.xml     # Disk/device drivers
grep "<emulator>" domain-bsod.xml  # QEMU version
```

#### `launcher-compute.log` (138 KB — Raw virt-launcher/QEMU logs)
**What it contains**: Timestamped compute logs from virt-launcher pod (QEMU stderr/stdout).

**What to look for**:
```
Split-lock AC traps (WRMSR events on locked memory access)
KVM internal errors (vcpu fault, page fault anomalies)
Device errors (disk I/O timeouts, NIC resets)
Hyper-V enlightenment interactions
Guest instruction emulation failures
```

**Example search**:
```bash
grep -i "split-lock" launcher-compute.log  # CPU lock issues
grep -i "kvm error" launcher-compute.log    # Hypervisor errors
grep -i "vcpu" launcher-compute.log         # vCPU state
```

#### `host-signals.json` (1.3 KB — Parsed kernel signals)
**What it contains**: Structured analysis of `launcher-compute.log` for forensic signals.

**Example content**:
```json
{
  "ok": true,
  "vm": "windows-bsod_win-test-vm",
  "collectedAt": "2026-10-13T07:12:08Z",
  "kernelSignals": [
    {
      "id": "split-lock-trap",
      "count": 0,
      "relatedBugCheck": "0x00020001",
      "matches": []
    },
    {
      "id": "kvm-internal-error",
      "count": 0,
      "relatedBugCheck": null,
      "matches": []
    }
  ],
  "splitLockDetected": false,
  "hyperv": {
    "features": [
      { "name": "tlbflush", "state": "absent", "risk": "high", "present": false },
      { "name": "ipi", "state": "on", "risk": "high", "present": true },
      { "name": "vapic", "state": "on", "risk": "low", "present": true }
    ]
  }
}
```

**Interpretation**:
- `split-lock-trap.count > 0` → CPU memory locking issues; may affect Windows thread synchronization
- `kvm-internal-error.count > 0` → Hypervisor-level faults; potential infrastructure instability
- `hyperv.features.tlbflush = "absent"` and `risk = "high"` → Translation lookaside buffer flush optimization unavailable; performance impact
- `hyperv.ipi = "present"` → Inter-processor interrupts optimized

---

### Windows Crash Event Logs (Extracted After VM Shutdown)

#### Archive member `Windows/System32/winevt/Logs/System.evtx` (11 MB)
**What it contains**: Windows System EventLog — kernel events, crashes, shutdowns.

**Key events**:
- **Event 1001 (BugCheck)**: BSOD event with bugcheck code, parameters, and timestamp
- **Event 6008 (Dirty shutdown)**: Ungraceful shutdown (triggered by AutoReboot=0)
- **Event 7000-7009**: Driver load failures, service errors around crash

**How to analyze (offline)**:
```bash
run_dir=/path/to/run
archive=/path/to/guest-fs--crash-info--PARTITION.tgz
mkdir -p "$run_dir/offline-guest-files"
tar -xzf "$archive" -C "$run_dir/offline-guest-files"
# Open "$run_dir"/offline-guest-files/Windows/System32/winevt/Logs/System.evtx in Windows Event Viewer
```

**What to look for in Event 1001**:
```
BugCheckCode: 0x01  (APC_INDEX_MISMATCH) or other code
BugCheckParameter1, 2, 3, 4: Faulting address, context, CPU state
DumpFile: C:\Windows\MEMORY.DMP or C:\DedicatedDump.sys (if written)
TimestampUTC: Exact crash time
```

#### Archive member `Windows/System32/winevt/Logs/Application.evtx` (6.4 MB)
**What it contains**: Windows Application EventLog — app-level events.

**Key events**:
- **Application/1001 (LiveKernelEvent)**: System health data logged by crashed process
- **Application/1000**: Generic app crash events
- **.NET Framework events** (if applicable): CLR faults

**How to analyze**:
Extract it with the commands above and open it in Windows Event Viewer.

#### `parse-dump-header.json` (legacy)
**Not generated by the current extractor, and no longer required or interpreted by the evidence summary.** Runs from
earlier versions may contain a stub bug-check result of that name; the extractor leaves it untouched, and the summary
inventories and checksums it like any other JSON file without reading its `ok` field.

#### `events.json` (legacy)
**Not generated by the current extractor, and no longer required or interpreted by the evidence summary.** Runs from
earlier versions may contain a stub `events.json`; the extractor leaves it untouched, and the summary inventories and
checksums it like any other JSON file without reading its `ok` field.

**Purpose**: No EVTX parser ships with the tool; open extracted `.evtx` files in Windows Event Viewer.

---

### Metadata and Validation

#### `checksums.sha256` (915 B)
**Not generated by the current extractor, and not required by the evidence summary**, which verifies a manifest only when one is present. Existing manifests are left untouched; the example below applies only to separately obtained manifests, which may be stale after a rerun.
**What it contains**: SHA-256 manifest of all evidence files for integrity verification.

**Example**:
```
077051eba4d8a9f9d6ed8059dadd38e875c2ca2d151472bd701bbe0d82b8fd89  vm-memory.elf.tar.gz
42d27f087986031ee07523a8b44a1f6dad46d138f06c5727d5647cfa454988fc  bsod-screenshot.png
36db7f84419faf026f535626bb2b6a2d76ef9be8ded7f960bed2a46bbf1ce9fb  domain.xml
...
```

**How to verify**:
```bash
cd "${HOME}/bsod-evidence/<run ID>"  # or the run directory under BSOD_DET__EVIDENCE__DIR
sha256sum -c checksums.sha256  # Verify all files
```

#### Historical extraction trace example
The former `extraction.log` is no longer produced. Extraction now inherits stdout/stderr, captured in `watcher.log` by the watcher. The following historical trace illustrates the extraction steps.

**Example**:
```
[12:53:12] Starting guestfish extraction for partition sda3
[12:53:13] Mounting /dev/sda3 (NTFS) read-only
[12:53:14] Downloading /Windows/System32/winevt/Logs/System.evtx
[12:53:25] Downloaded 11M in 11 seconds (1.0 MB/s)
[12:53:25] Downloading /Windows/System32/winevt/Logs/Application.evtx
[12:53:35] Downloaded 6.1M in 10 seconds (0.6 MB/s)
[12:53:35] Unmounting /dev/sda3
[12:53:36] Extraction complete
```

**Current diagnostic path**: extraction inherits stdout/stderr into `watcher.log`; it does not produce this separate log. The trace above is an illustrative older format.

#### `extraction-summary.json` (3.2 KB)
**Not produced by the current extractor**: its final validator call is commented out. The following illustrates the optional validator format, not a promised output.

**Key fields per artifact**:
```json
{
  "artifacts": [
    {
      "type": "memory",
      "format": "tar.gz[elf]",
      "path": "vm-memory.elf.tar.gz",
      "size": 824374006,
      "sha256": "077051eba4d8a9f9d6ed8059dadd38e875c2ca2d151472bd701bbe0d82b8fd89",
      "valid": true
    },
    {
      "type": "evtx",
      "format": "evtx",
      "path": "guestFS_sda3/Windows/System32/winevt/Logs/System.evtx",
      "size": 10555392,
      "sha256": "162deb75eeaa6525499281b1b42b4d48d2761d77c0579d9cf1833e8d25faa1f1",
      "valid": true
    }
  ],
  "invalidArtifacts": [],
  "missingRequiredArtifactTypes": [],
  "ok": true
}
```

**Interpretation**:
- `valid: true` → File structure validated (PNG is valid PNG, ELF is valid ELF, etc.)
- `invalidArtifacts: []` → No corrupt files
- `missingRequiredArtifactTypes: []` → All required artifact types present

#### `stage-errors.jsonl` (0 B on success)
**What it contains**: JSONL file — one line per pipeline stage failure.

**Example (on failure)**:
```json
{"stage":"preflight","error":"qemu guest agent became unavailable","at":"2026-10-13T07:12:00Z"}
{"stage":"memory-capture","error":"virtctl vmexport download failed","at":"2026-10-13T07:25:00Z"}
```

**Interpretation**: Empty file (0 B) = clean run. Non-empty = failures to investigate.

#### `evidence-summary.json` (3.2 KB)
**What it contains**: Final pipeline verdict and complete artifact inventory.

**Example**:
```json
{
  "ok": true,
  "runId": "20261013T070250Z-watch-837674-22539",
  "vm": "win-test-vm",
  "namespace": "windows-bsod",
  "mode": "natural-rhov",
  "artifacts": [
    { "type": "screenshot", "path": "bsod-screenshot.png", "size": 37842, "valid": true },
    { "type": "memory", "path": "vm-memory.elf.tar.gz", "size": 824374006, "valid": true },
    { "type": "archive", "path": "guest-fs--crash-info--sda3.tgz", "size": 10555392, "valid": true },
    { "type": "log", "path": "launcher-compute.log", "size": 137764, "valid": true },
    { "type": "log", "path": "domain.xml", "size": 13992, "valid": true },
    { "type": "json", "path": "host-signals.json", "size": 1278, "valid": true }
  ],
  "invalidArtifacts": [],
  "missingRequiredArtifactTypes": [],
  "stageErrors": []
}
```

**Quick checks**:
```bash
jq '.ok' evidence-summary.json           # true = pipeline passed
jq '.missingRequiredArtifactTypes' ...   # [] = all required artifacts present
jq '.invalidArtifacts' ...               # [] = all files structurally valid
```

#### `watcher.log` (170 KB)
**What it contains**: Full timestamped execution trace of the entire pipeline.

**Example sections**:
```
[07:02:50] preflight passed; preparing watcher for windows-bsod/win-test-vm
[07:02:51] qemu guest agent and event watch healthy; watcher armed
[07:10:50] missed ping 1/2 (domstate=paused)
[07:10:55] missed ping 2/2 (domstate=paused)
[07:10:55] corroborated crash/freeze detected (domstate=paused)
[07:10:55] waiting 60 seconds for VNC to become responsive...
[07:11:55] KubeVirt memory-dump request submitted
[07:20:50] validated KubeVirt memory dump: vm-memory.elf.tar.gz
[07:20:55] VNC screenshot captured
[07:12:08] captured launcher/domain diagnostics for node worker-0.example.com
```

**Use for**: Debugging timing issues, understanding detection flow, finding which step failed.

---

### Summary Workflow

**To analyze a run**:

1. **Quick health check**:
   ```bash
   run_dir=/path/to/run
   jq '.ok' "$run_dir"/evidence-summary.json
   jq '.missingRequiredArtifactTypes' "$run_dir"/evidence-summary.json
   ```

2. **Visual confirmation**:
   ```bash
   file "$run_dir"/bsod-screenshot.png
   display "$run_dir"/bsod-screenshot.png  # See blue screen
   ```

3. **Check infrastructure**:
   ```bash
   jq '.node, .snapshotClass, .storageClass' "$run_dir"/recovery-metadata.json
   ```

4. **Parse host signals** (CPU flags, hypervisor state):
   ```bash
   jq '.hyperv.features[] | select(.risk=="high")' "$run_dir"/host-signals.json
   ```

5. **Extract and analyze memory dump** (offline; the extracted files go to the current directory):
   ```bash
   inner_file=$(tar -tzf "$run_dir"/vm-memory.elf.tar.gz | grep -i '\.memory\.dump$' | head -1)
   tar -xzf "$run_dir"/vm-memory.elf.tar.gz -O "$inner_file" > memory.dump
   elf2dmp memory.dump memory-windows.dmp
   vol -f memory-windows.dmp windows.crashinfo.CrashInfo
   ```

6. **Extract Windows event logs** (offline), then open the `.evtx` files in Windows Event Viewer:
   ```bash
   run_dir=/path/to/run
   archive=/path/to/guest-fs--crash-info--PARTITION.tgz
   mkdir -p "$run_dir/offline-guest-files"
   tar -xzf "$archive" -C "$run_dir/offline-guest-files"
   ```

---

## Platform Limitations (KVM + VirtIO Balloon)

| Artifact | Status | Reason |
|---|---|---|
| `vm-memory.elf.tar.gz` | Expected; validated when capture succeeds | KubeVirt virtctl — independent of Windows disk state; API/storage/export failures are recorded |
| `System.evtx` / `Application.evtx` | Extracted when recovery succeeds | Offline guestfish NTFS read after VM stopped; missing/invalid artifacts are reported |
| `MEMORY.DMP` (on-disk) | ❌ Not captured | `AutoReboot=0` prevents boot that copies DedicatedDump.sys → MEMORY.DMP |
| `Minidump/*.dmp` | Not captured in the observed test configuration | Requires `pagefile.sys`; the documented Windows Server 2022 KVM runs did not materialize one |
| `vm-memory-windows.dmp` | ❌ Not in pipeline | elf2dmp disabled (17GB, run offline) |
| Volatility outputs | ❌ Not in pipeline | Developer tool, run offline against vm-memory.elf.tar.gz |

### Why MINIDUMP and MEMORY.DMP Were Unavailable in the Observed Test Configuration

**Observed in this test configuration**: Windows Server 2022 on KVM with VirtIO Balloon did not create `pagefile.sys` on demand during the documented runs. The pipeline uses `AutoReboot=0` to freeze the VM at BSOD, preventing the post-crash reboot that would copy staged crash dumps to disk.

#### Attempts to enable pagefile.sys on KVM

| Approach | Execution | Observed Behavior | Failure Reason | Reference |
|---|---|---|---|---|
| **Registry Set-ItemProperty** | Run PowerShell: `Set-ItemProperty HKLM:\...\CrashControl -Name "PagingFiles" -Value "C:\pagefile.sys 1024 2048"` after crash config | Registry entry created successfully; reboot applied. Post-reboot check: **pagefile.sys never appeared on disk**. Free RAM remained 15.8GB. | Windows Server 2022 lazy-allocates pagefile only when memory pressure (page faults) occurs. With 16GB VM and no memory-intensive workload, threshold never reached. | configure-dumps.ps1, commit e7c2ca4 |
| **WMI Win32_PageFileSetting** | Create via PowerShell: `$pf = ([WMICLASS]'Win32_PageFileSetting').CreateInstance()` → Set-CimInstance. Reboot. | Pagefile created at reboot, enumerated via `Get-Volume`; immediately deallocated seconds later (Windows detected unused state). Free RAM still ~16GB. Minidump folder remained empty. | Same lazy-allocation. Windows deallocates pagefile if no page faults occur within observability window. BSOD events don't consume enough RAM to force allocation. | commit 2886457 |
| **.NET Registry API** | Direct registry write: `[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey(...).SetValue("PagingFiles", ...)` + reboot. | No observable difference from Set-ItemProperty. Registry shows paging file path; no actual `.sys` file created on disk. | Identical root cause — OS-level lazy allocation decision, not registry visibility. | commit 3dfa5ad |
| **TestLimit64 memory stress** | Download TestLimit64.exe via QGA (ARG_MAX limit hit on first attempt). Retry: VM-side `Invoke-WebRequest` download; ran `TestLimit64.exe -m 14000` to consume 14GB RAM. | **Memory consumed: 5.5GB** (measured via Task Manager `Committed` memory). Guest free RAM dropped to 10.4GB. **Pagefile.sys still not created.** Stress process held memory but no page fault threshold reached. | Consumed memory was allocated in RAM (not paging). No physical page faults triggered — Windows doesn't need to allocate pagefile if RAM still available for allocation. Buffer pool writes are cached, not forcing paging. | commit 1f8a1c2, 2024-10-12 debugging session |
| **Balloon inflation via KubeVirt API** | Attempted `virtctl set memory-balloon vm --memory-amount X -n ns` to forcibly deflate available RAM. | **Memory pressure achieved: 1.4GB free** (rest held by balloon). Guest reported 14.6GB reserved. **Pagefile.sys not created.** Balloon took effect but Windows still deferred allocation. | KubeVirt balloon implementation on this cluster does not generate sufficient page-fault pressure to trigger Windows pagefile creation. Balloon reserves RAM but doesn't force OS to page. | commit 7e4a5f9, 2024-10-12 afternoon |
| **Chaos krkn-lib memory-stress pod** | Deployed chaos pod with `pod-memory-stress` scenario (memory: limit=6GB, request=6GB) into cluster. Monitored for guest memory pressure. | **Host-side memory pressure: clear**. Guest `Free Memory` polling via QGA: **still reported 14.4GB free**. No host-to-guest pressure translation. Pagefile.sys never created. | Host memory pressure (pod eviction / swap) doesn't force guest OS paging decisions. Guest and host memory namespaces are isolated; hypervisor can't mandate guest OS behavior. | commit 4c2d8f1, 2024-10-12 revert to a8babfa |
| **DedicatedDumpFile workaround (historical, not used)** | Pre-allocated `C:\DedicatedDump.sys` (RAM + 1MB) at golden image build and set the `DedicatedDumpFile` registry value; no reboot was needed at pipeline runtime. Not used now: `DedicatedDumpFile` must be absent; the validator requires that, preflight rejects a guest with it set, and `configure--OS.ps1` removes it. Do not configure it. | **Crash staging works:** DedicatedDump.sys receives crash dump on BSOD. Dump write succeeds without pagefile. EventLog entries created. **Minidump directory remains empty.** | DedicatedDumpFile bypasses pagefile for kernel dump staging. However, Windows Minidump feature (small user-mode process dumps, crash report generation) **has no bypass** — requires pagefile to exist. Minidump is separate from kernel dump. | **Historical**, all commits after a8babfa; superseded by the crash-control contract |

#### Pagefile allocation attempts in the observed Windows Server 2022 KVM setup

1. **Lazy allocation by design**: Windows Server 2022 defers pagefile creation until memory pressure (page faults) actually occurs
2. **The tested VM did not reach critical memory**: the 16GB VM retained free RAM; BSOD events (including the documented TestLimit64 run) did not trigger pagefile creation
3. **No hypervisor-level forcing**: KVM has no directive to force a guest to allocate pagefile — this is a Windows OS-level decision
4. **VirtIO Balloon limitations**: Balloon inflation (if supported) would only help on VMs with excess free RAM, not on constrained VMs; even then, guest OS still decides when to allocate pagefile

#### Impact on dump artifacts

| Dump type | Requires | Current status | Mitigation |
|---|---|---|---|
| **Kernel dump (MEMORY.DMP)** | Pagefile OR `DedicatedDumpFile` + reboot | Not observed on disk with this `AutoReboot=0` pipeline configuration | Use `vm-memory.elf.tar.gz` when the KubeVirt capture stages succeed |
| **Minidump (.dmp files)** | Pagefile | Not produced in observed runs | No supported workaround is documented for this test configuration |
| **Full physical RAM (vm-memory.elf.tar.gz)** | KubeVirt VirtualMachineExport | Expected when KubeVirt dump/export stages succeed | **Primary artifact** — hand to developer for elf2dmp + volatility |

#### Key Findings from Each Approach

**Registry-based approaches (Set-ItemProperty, WMI, .NET API)**
- Registry configuration visible post-reboot but pagefile not materialized
- Windows lazily allocates pagefile on first page fault, not on boot
- No observable difference between registry APIs — all respect OS lazy-allocation policy

**Memory pressure approaches (TestLimit64, Balloon inflation)**
- **TestLimit64**: Successfully consumed 5.5GB RAM (free RAM: 10.4GB remaining). Stress process held memory in RAM without triggering page faults. No pagefile created.
- **Balloon inflation**: Successfully reduced guest free memory to 1.4GB (14.6GB reserved). Pagefile still not created. Balloon reserves RAM but does not force OS paging decisions.
- **Chaos pod stress**: Clear host-side memory pressure (pod approaching eviction threshold). Guest isolation prevents host pressure from forcing guest OS paging. Guest free memory remained 14.4GB despite host contention.

**Observed insight**: In the documented runs, the tested VM did not materialize a pagefile after the registry, memory-stress, balloon, and host-pressure attempts. A BSOD event consumes no additional memory — crash happens in kernel context, not in user-mode allocation.

**DedicatedDumpFile partial success**
- Kernel dump staging works (MEMORY.DMP equivalent) via pre-allocated file
- Minidump files were not produced in the observed configuration; the tested setup requires a pagefile
- The two dump types are separate Windows subsystems; fixing one doesn't fix the other

#### Conclusion

**MEMORY.DMP and Minidump have not been produced in the observed KVM/VirtIO Balloon configuration** due to:
1. Windows Server 2022 lazy pagefile allocation on KVM
2. Pipeline requirement for `AutoReboot=0` to freeze VM and capture evidence (prevents post-crash reboot that would copy DedicatedDump.sys → MEMORY.DMP to disk)
3. No hypervisor-level mechanism to force pagefile creation — this is a guest OS decision
4. Even with extreme memory stress (5.5GB consumed, free RAM 10.4GB; or 1.4GB free with balloon), pagefile allocation was not triggered

When capture succeeds, `vm-memory.elf.tar.gz` contains the physical-memory artifact used for offline analysis; developers must run `elf2dmp` offline to convert it to Windows DMP format for WinDbg. System EventLog event 1001 may record the bug-check code and parameters, but it does not supply a minidump crash stack.

---

## Artifact Collection Methods — Tested Alternatives

This section documents what we tested for extracting forensic artifacts and why current methods are optimal.

### Domain.xml Extraction (libvirt domain configuration)

**Current method**: `virsh dumpxml` inside virt-launcher pod ✅

**Alternatives tested**:

| Method | Status | Test Result | Why It Failed |
|---|---|---|---|
| **`virtctl expand`** | Tested ✅ | Command exists; returns VirtualMachine with expanded instancetype/preference | Wrong scope — returns Kubernetes object, not libvirt domain definition. Missing CPU flags, BIOS settings, device models. |
| **`oc get vmi -o yaml`** | Tested ✅ | Returns KubeVirt VirtualMachineInstance YAML with status info | Incomplete — Kubernetes perspective only. Missing libvirt internals (QEMU emulator path, loader config, exact device parameters). |
| **libvirt Python bindings** | Tested ✅ | `import libvirt` fails — `ModuleNotFoundError` | Not installed in virt-launcher pod. Would require `pip install libvirt-python` (no package manager in minimal pod). |
| **Direct libvirt socket** | Tested ✅ | Socket `/var/run/libvirt/virtqemud-sock` exists and accessible | Possible but impractical — requires implementing libvirt RPC protocol parser (100+ lines of protocol code). High risk, low ROI. |
| **`virsh dumpxml`** | ✅ Current | Executed inside virt-launcher pod; returns complete 322-line XML | Perfect. All CPU, device, memory, BIOS config available. No dependencies. Reliable. |

**Conclusion**: `virsh dumpxml` is the **only practical method** for getting complete libvirt domain configuration. No viable replacement.

---

### QGA Execution Method (PowerShell script execution on guest)

**Current method**: `virsh qemu-agent-command` via QMP (QEMU Machine Protocol) ✅

**Alternatives tested**:

| Method | Status | Test Result | Why It Failed |
|---|---|---|---|
| **`virtctl exec`** | Tested ✅ | Command not found in virtctl help output | Does not exist in virtctl. No native guest execution in KubeVirt CLI. |
| **guestfish** | Tested ✅ | Only works on local libvirt domains; fails on remote K8s VMs with `Domain not found` | Cannot access VMs over Kubernetes network. Designed for offline NTFS reads (VM stopped). |
| **Direct QMP socket** | Tested ✅ | Socket exists at `/var/run/libvirt/qemu/run/...`; connection possible but complex | Would require QMP protocol implementation (handshake, JSON-RPC commands). Complex, error-prone, no advantage over virsh wrapper. |
| **`virtctl ssh`** | Possible ⚠️ | Not tested (would work if SSH configured on guest) | Requires SSH server installed on Windows (non-default). Would add security/maintenance overhead. |
| **`virsh qemu-agent-command`** | ✅ Current | Executes PowerShell scripts reliably; returns stdout/stderr JSON | Optimal. Single command, full SYSTEM privilege, works through QMP tunnel, no network setup needed. |

**Conclusion**: `virsh qemu-agent-command` is the **best method** for executing guest commands on Windows VMs in KubeVirt. No viable replacement justifies complexity.

---

### Memory Dump Capture (full physical RAM)

**Current method**: `virtctl memory-dump get` + `virtctl vmexport download` ✅

**Why this is optimal**:

| Aspect | Advantage |
|---|---|
| VM frozen | Physical RAM snapshot is consistent (crash-safe) |
| ELF format | Native format for volatility3, elf2dmp, memory forensics tools |
| Gzip compression | Reduces 1.5GB → 800MB (50% reduction) |
| HTTP streaming | Firewall-friendly, no node-level access, works over K8s network |
| Self-signed cert | No PKI overhead, virtctl handles internally |
| Pure KubeVirt API | No virsh, no libvirt socket, no hypervisor dependencies |
| Reliability | Works even when guest BSOD'd; hypervisor captures directly from QEMU |

**Alternative (not used)**:
- Direct QEMU `/dev/vda` block device read (would require node access, no live freezing, unreliable)

---

## Offline EventLog Extraction (guestfs-ntfs Pod)

The `.evtx` files are extracted from the stopped VM's NTFS disk into `guest-fs--crash-info--<partition>.tgz` using a guestfish pod — **no SSH or Windows reboot required**. No loose EVTX files are retained or automatically unpacked. The watcher summary (`natural-rhov`) validates the archive itself: it requires the `guest-fs--crash-info--<partition>.tgz` artifacts and does not expect loose EVTX files. The extractor summary call remains commented out. Earlier loose-file sample outputs above require separately unpacked files; the active extractor does not perform that step.

### How it works

```
Stop VM (virtctl stop)
    ↓
Run directory still the one preflight approved (outputDirIdentity), checked by the watcher and the extractor
Reject a pre-existing libguestfs-tools-<pvc> Pod (never adopted or deleted)
virtctl guestfs --vm <vm> --image <image> <pvc> as a coprocess with owned stdin
oc wait --for=create (60s), then --for=condition=Ready (180s)
Block PVC attached as /dev/vda inside the libguestfs container
    ↓
Readonly guestfish Windows probe per NTFS partition
Independent file sessions: helper mkdir -p, guestfish -ra /dev/vda
  run : mount-ro /dev/sda3 / : copy-out <source> <helper-directory> : umount-all
    ↓
Only a partition whose every requested file was copied (staged in /tmp/bsod--guest-files--<epoch>--<partition>/):
Helper test -d, then helper tar zc -C <directory>/ ./ → private temporary file in the run directory
Read-only archive check → accepted: renamed to guest-fs--crash-info--<partition>.tgz; rejected: removed, next partition
    ↓
Close virtctl stdin, reap virtctl, delete the Pod if virtctl ran when cleanup began
```

**One guestfish session** = one QEMU startup for all target files. Multiple separate sessions caused pod OOM on the second file transfer.

### Dynamic partition detection

```
guestfish list-filesystems returns:
  /dev/sda1: vfat   ← EFI System Partition (skipped — not NTFS)
  /dev/sda2: (none) ← MSR partition (skipped — no filesystem)
  /dev/sda3: ntfs   ← Windows system partition in this example ← extracted here
  /dev/sda4: ntfs   ← WinRE recovery partition (skipped — no evtx files)

The first NTFS partition, in listing order, whose complete set (page file, System.evtx, Application.evtx) copies and
passes the read-only archive check is extracted. This is a heuristic: it does not establish the partition's Windows
drive identity or prove that it is C:\.
```

The partition name (`sda3`) is detected dynamically every run — never hardcoded.

### Security context (Baseline PSS — no escalation)

```yaml
runAsNonRoot: true
seccompProfile:
  type: RuntimeDefault
allowPrivilegeEscalation: false
capabilities:
  drop: ["ALL"]
```

virtctl owns the helper Pod spec (upstream `pkg/virtctl/guestfs`): the security context above, one
`devices.kubevirt.io/kvm` limit, no CPU or memory budget, no `force_kvm` setting and pull policy `IfNotPresent`.
It mounts the PVC read-write and keeps the default service-account token; guestfish sessions stay read-only.
`--vm` (virtctl v1.6.0+) copies the VM's tolerations, affinity, node selector and template labels.
`oc wait --for=create` needs an oc client built on kubectl 1.31 or later (OpenShift 4.18+). virtctl
refuses a PVC used by any other Pod, in any phase. The image is the one preflight probed and recorded; without a
digest-pinned `BSOD_DET__GUEST_FS__CTR_IMG` it is the pinned default of `src/data/guestfs-image.json` (the
`20261112_5c3989e66e` tag, verified against the registry):

```
quay.io/kubevirt/libguestfs-tools@sha256:409132560f8effdad2640c8cb978ac0441351d7d402638873bc550dd87c270b3
```

Lifecycle tests mock virtctl and oc; they do not prove scheduling, KVM availability or guestfish success.

---

## Quick Start

Before the run, check the clients as [Tooling Verification](#tooling-verification) describes.

```bash
export BSOD_DET__VM__NAME=<your-vm-name>
export BSOD_DET__NAMESPACE=<your-namespace>
# Optional: another digest-pinned guestfs image for preflight's probe and the offline extraction. When unset or empty,
# the pinned default in src/data/guestfs-image.json is used; nothing is looked up in a registry.
# export BSOD_DET__GUEST_FS__CTR_IMG="<registry>/<repository>@sha256:<digest>"

# Passive: waits up to BSOD_DET__ARMED__TIMEOUT seconds (default 3600) for a crash that happens on its own.
bash apps/bsod-detector/src/scripts/bsod-pipeline/bsod-runner.sh --mode watch
```

See [`src/scripts/bsod-pipeline/README.md`](src/scripts/bsod-pipeline/README.md) for all options. To create a disposable
test VM from templates, see [`src/spec/README.md`](src/spec/README.md).

Check result:
```bash
run=/path/to/run
cat $run/stage-errors.jsonl | jq .
cat $run/evidence-summary.json   | jq '{ok,stageErrors,missingRequiredArtifactTypes,invalidArtifacts}'
tail -30 $run/watcher.log
```

---

## Tooling Verification

A live run uses client tools on the host that starts it and tools inside cluster images. The checks below show what a
run will start; they are not end-to-end validation: a suitable client does not prove that a memory export, the
`virtctl guestfs` helper Pod or a capture works on a given cluster. Nothing in this tool installs or updates a client.

**`oc` and `virtctl` (live passive watch)**

- Use the newest `oc` and `virtctl` that the cluster's release or vendor supports for that cluster, not the newest
  upstream release. On OpenShift, the web console's **Command Line Tools** page (under **?**) offers the cluster's `oc`
  and, with OpenShift Virtualization, its `virtctl`
  ([oc](https://github.com/openshift/openshift-docs/blob/main/modules/cli-installing-cli-web-console-linux.adoc),
  [virtctl](https://github.com/openshift/openshift-docs/blob/main/modules/virt-installing-virtctl-binary.adoc)); other
  offerings document their own download. Kubernetes supports `kubectl` within one minor version of the API server
  ([version skew policy](https://kubernetes.io/releases/version-skew-policy/#kubectl)). The offline extraction's own
  minimums, for `oc wait --for=create` and `virtctl guestfs --vm`, are under
  [Security context](#security-context-baseline-pss--no-escalation).
- The runner starts `oc`; preflight (with its guest bridge), the watcher and the extractor start `oc` and `virtctl`, as
  the `PATH` of the launching shell resolves them. The
  [live watch](test/Pytest/README.md#live-passive-watch-opt-in-outside-this-suite) passes terminal 1's environment to
  the runner without `BSOD_*` settings, exported functions and bash startup variables. Check the clients in that shell
  before the run, and that the first entry `type -a` lists is the intended file, not an alias or a function:

  ```bash
  type -a oc virtctl
  oc version --client
  virtctl version --client
  ```

  Without `--client`, both also print the server's version (a read-only API call), so you can compare each client with
  the cluster.
- Export port symptom: the watcher downloads the memory dump with `virtctl vmexport download --port-forward`. A
  `virtctl` that forwards to a fixed Service port 443 fails against an export Service that does not declare port 443,
  such as a headless one serving port 8443, with a message containing `does not have a service port 443` in
  `watcher.log` and the `memory` stage error `virtctl vmexport download failed` in `stage-errors.jsonl` (recorded, not
  retried; the memory artifact is missing, so the summary fails). KubeVirt made new export Services headless, serving
  port 8443, and made `virtctl` choose the port from the Service: 443 for ClusterIP export Services, 8443 for headless
  ones ([kubevirt/kubevirt#19551](https://github.com/kubevirt/kubevirt/pull/19551), the release-1.9 backport of
  [kubevirt/kubevirt#18606](https://github.com/kubevirt/kubevirt/pull/18606)). The `virtctl vmexport` of the upstream
  [v1.10.0 tag](https://github.com/kubevirt/kubevirt/blob/v1.10.0/pkg/virtctl/vmexport/vmexport.go) selects the port
  this way; it is an upstream example, not a supported minimum or a validated combination.

**`guestfish` (guestfs image)**

- `guestfish` runs only in the run's guestfs image: in preflight's probe Pod (`recovery-image` phase) and in the
  `virtctl guestfs` helper Pod of the offline extraction. A `guestfish` installed on the host is not used and is no
  substitute for that check.
- The image is the run's one digest-pinned guestfs image (runner README
  [Prerequisites](src/scripts/bsod-pipeline/README.md#prerequisites)); a tag alone, such as `latest`, is refused.
  Record the image a run used, with `run` set as in [Quick Start](#quick-start):

  ```bash
  jq -r .recoveryImage "$run/recovery-metadata.json"
  ```

- A passed `recovery-image` phase is that image's capability check (`bash`, `guestfish --version` and a tiny
  compressed-archive round trip, non-root with a read-only root filesystem); it does not show that guestfish can start
  its appliance, or that the helper Pod can be scheduled or attach the guest disk. `recovery-metadata.json` is written
  only after this phase passes, so its `recoveryImage` is the image that passed.

**Other tools**

- `virsh` runs inside the virt-launcher Pod through `oc exec`; the pipeline needs no `virsh` on the host. The other host
  tools are listed under the runner README's [Prerequisites](src/scripts/bsod-pipeline/README.md#prerequisites);
  preflight, the watcher and the extractor check their main tools with `command -v` and stop when one is missing.
- Offline tests need no cluster tools; their prerequisites are under
  [Integration Status](#integration-status-draft-pull-request-66), in the runner README's
  [Tests](src/scripts/bsod-pipeline/README.md#tests) and in the [pytest README](test/Pytest/README.md#setup). They use
  synthetic inputs and inert stand-ins, so they check neither the live clients nor the guestfs image.

Record with each live run the client versions, the cluster's version where your access allows, and the `recoveryImage`
digest; redact cluster URLs, host and registry names, local paths, user names, namespaces and VM names before you share
them.

---

## Architecture

```
bsod-pipeline/bsod-runner.sh [--mode watch]
  │
  ├── Arguments, unsupported settings, names, explicit image digest and evidence mount checked before any cluster call
  ├── preflight-rhov.sh
  │               ├── One digest-pinned guestfs image (BSOD_DET__GUEST_FS__CTR_IMG or src/data/guestfs-image.json), probed
  │               ├── Auto-create memory-dump PVC if missing
  │               ├── Auto-create evidence PVC if missing
  │               ├── QGA ping (5 retries) via bridge--host-guest.py
  │               ├── Read-only crash-settings check (validate-crash-settings.ps1) via bridge--host-guest.py
  │               ├── Read-only guest path check and pre-crash dump inventory via bridge--host-guest.py
  │               └── Write recovery-metadata.json (recoveryImage: the probed guestfs image)
  ├── Best-effort pvpanic hot-add + on_crash=preserve; pre-bsod-domain.xml + vmi-spec.json
  ├── host/bsod-watcher.sh --metadata recovery-metadata.json (background)
  │               ├── Arm: ping via bridge--host-guest.py, Panicked event watch, publish watcher-ready
  │               ├── Ping every 5s → crash decision (reliability.py)
  │               ├── Capture domain-bsod.xml, screenshot, vm-memory.elf.tar.gz, host signals (disk writes sampled, logged only)
  │               ├── Fresh post-capture disk-write quiet window (--idle-samples within --quiesce-wait), else a best-effort stop
  │               ├── Stop the VM (never restarted)
  │               ├── extract--guest-os--crash-info.sh (metadata-only offline NTFS archive, recorded guestfs image)
  │               └── evidence-summary.json
  ├── Wait for watcher readiness (this run's ID in watcher-ready); nothing is injected
  └── Require watcher exit 0, an ok evidence-summary.json for this run and a Stopped VM
```

---

## Evidence Artifacts

The pipeline attempts to write the following artifacts under a timestamped directory in the evidence directory (by default `${HOME}/bsod-evidence/`):

| File | Size | Phase | Description |
|---|---|---|---|
| `recovery-metadata.json` | ~1.2 KB | Pre-BSOD | VM name, namespace, PVC names, storage class, guestfs image digest, armed epoch |
| `watcher-ready` | 42 B | Pre-BSOD | Arming marker — written when watcher begins polling |
| `vmi-spec.json` | ~13 KB | Pre-BSOD | KubeVirt VMI spec via `oc get vmi -o json` — available even when virt-launcher pod is Failed |
| `pre-bsod-domain.xml` | ~13 KB | Pre-BSOD | Pre-crash domain XML copy written by `bsod-runner.sh` before arming (removed again if the copy fails) |
| `bsod-screenshot.png` | ~16 KB | At BSOD | VNC screenshot of the Windows blue screen |
| `vm-memory.elf.tar.gz` | 1.5–2.5 GB | At BSOD | **Primary dump artifact.** Full physical RAM in ELF ET_CORE format via KubeVirt. Capture is independent of Windows pagefile state but can fail at the API, PVC, export or download stages |
| `domain-bsod.xml` | ~13 KB | At BSOD | Libvirt domain XML captured at crash detection time (state=crashed/paused) |
| `launcher-compute.log` | 100–400 KB | At BSOD | Raw QEMU/KVM compute container logs |
| `host-signals.json` | ~1.3 KB | At BSOD | Parsed KVM signals — split-lock traps, KVM errors, Hyper-V feature states |
| `guest-fs--crash-info--<partition>.tgz` | varies | After stop | Archive of mapped raw pagefile.sys bytes as MEMORY.DMP and EVTX files; no dump conversion or automatic unpacking |
| `stage-errors.jsonl` | 0 B (success) | Throughout | One JSON line per stage failure. Empty on clean run |
| `evidence-summary.json` | ~3 KB | End | Final pipeline verdict — `ok: true/false`, artifact inventory, stage errors |
| `watcher.log` | 500 KB–1 MB | Throughout | Full timestamped execution trace |

NTFS partitions are discovered dynamically. The extractor consumes only `--metadata METADATA.json`; `outputDir` comes from that file, and the directory must still be the run directory preflight approved (`outputDirIdentity`, its device and inode numbers; see the host README). Its final summary validator remains commented out pending the Python refactor: no fresh `extraction-summary.json` is produced, and exit zero does not prove that an archive was written. An archive it writes holds the complete set of one partition and passed the read-only archive check before it replaced the final file; a failed or rejected archive never replaces an existing one. The watcher summary (`natural-rhov`) validates the archive directly; archive-only output is the expected shape and loose EVTX files are not required.

---

## Platform Constraints — MEMORY.DMP and Minidump

The retained extractor maps raw `/pagefile.sys` to the archive member `MEMORY.DMP`. Naming raw bytes this way does not convert, parse or validate a Windows crash dump.

No actual MEMORY.DMP/DedicatedDump.sys/Minidump extraction or dump conversion is enabled. JSON/parser/checksum generation is removed; Python reliability and watcher verdict changes remain deferred.

**Primary memory artifact when capture succeeds:** `vm-memory.elf.tar.gz`. API, storage, export and download failures can prevent it from being produced. Developers may attempt offline conversion with `elf2dmp` for WinDbg/Volatility.

---

## Offline Analysis (Developer Tools)

These are **not called by the pipeline** — run manually on captured artifacts. The offline EVTX parser has been removed; open extracted `.evtx` files in Windows Event Viewer.

```bash
# Convert ELF → Windows DMP for WinDbg / Volatility
tar -xzf vm-memory.elf.tar.gz
elf2dmp [inner-elf-file] memory-windows.dmp

# Volatility3 analysis
vol -f memory-windows.dmp windows.info.Info
vol -f memory-windows.dmp windows.crashinfo.CrashInfo
vol -f memory-windows.dmp windows.driverscan.DriverScan
```

---

## Golden Image Setup

Run `configure--OS.ps1` inside the VM, in an elevated PowerShell session, **before sealing the image**. It sets the
crash-dump registry values and a fixed page file of RAM + 257 MB and removes `DedicatedDumpFile`; when it reports
`needReboot`, restart Windows and run it again without `-task` to verify.

```powershell
# Crash-dump registry values and page file only (also the verification run after a restart)
.\src\scripts\guest\configure--OS.ps1

# Also install the VirtIO storage drivers (0x01) and the QEMU Guest Agent (0x02)
.\src\scripts\guest\configure--OS.ps1 -task 0x03
```

Preflight never changes these settings: it runs the read-only `validate-crash-settings.ps1` and stops when they do not
match `src/data/crash-control.json`. A `watch`-mode preflight runs it under the image's own PowerShell execution policy,
without an override, so that policy must allow the uploaded script. See [`src/scripts/guest/README.md`](src/scripts/guest/README.md).

**Driver compatibility:** All three storage drivers (viostor, vioscsi, storahci) are installed in the image. Windows PnP activates only the one matching the hardware presented at boot — installing all three has no impact on VM operations.

---

## Files

Each directory's README documents its files:

| Directory | Documentation |
|---|---|
| `src/scripts/bsod-pipeline/` | [Runner README](src/scripts/bsod-pipeline/README.md): passive watch usage, effects, artifacts and troubleshooting of `bsod-runner.sh` |
| `src/scripts/host/` | [Host README](src/scripts/host/README.md): preflight, watcher, bridge, offline extractor, `reliability.py` and host-signal parser |
| `src/scripts/guest/` | [Guest README](src/scripts/guest/README.md): `configure--OS.ps1`, run by hand, and the read-only `validate-crash-settings.ps1` that preflight runs |
| `src/data/` | [Data README](src/data/README.md): each data file and the scripts that read it; `bugcheck-codes.json` and `event-sources.json` are reference data that no script reads at run time |
| `src/spec/` | [Spec README](src/spec/README.md): templates for one disposable test VM, rendered with `envsubst` and applied by an operator; no script applies them |
| `test/Pytest/` | [Pytest README](test/Pytest/README.md): the offline pytest suite, `fxtBSODdet` (guide in `docs/`) and the opt-in live watch in two terminals |

The tracked files, as `LC_ALL=C.UTF-8 tree -a --dirsfirst --noreport apps/bsod-detector` lists them in a `git archive`
export of the repository (no local or ignored files), with its non-breaking indentation spaces made plain; the
comments are added by hand:

```text
apps/bsod-detector
├── src
│   ├── data                                      # Shared JSON data: codes, policy, events, image, signals
│   │   ├── README.md                             # Each data file and the scripts that read it
│   │   ├── bugcheck-codes.json                   # Bug-check codes (reference data, not read at run time)
│   │   ├── crash-control.json                    # Guest crash-dump policy, checked read-only by preflight
│   │   ├── event-sources.json                    # Event log entries (reference data, not read at run time)
│   │   ├── guestfs-image.json                    # Pinned default guestfs image (preflight probe, extraction)
│   │   └── host-signals.json                     # Kernel-log patterns and Hyper-V enlightenments
│   ├── scripts
│   │   ├── bsod-pipeline
│   │   │   ├── README.md
│   │   │   └── bsod-runner.sh                    # Pipeline entry point (passive watch)
│   │   ├── guest
│   │   │   ├── README.md
│   │   │   ├── configure--OS.ps1                 # Golden-image crash settings and page file (run by hand)
│   │   │   └── validate-crash-settings.ps1       # Read-only check run by preflight-rhov.sh
│   │   └── host
│   │       ├── README.md
│   │       ├── bridge--host-guest.py             # QGA bridge for preflight and the watcher
│   │       ├── bsod-watcher.sh                   # Watcher run by bsod-runner.sh
│   │       ├── collect-host-signals.sh           # Host-signal parser (reads host-signals.json), run by the watcher
│   │       ├── extract--guest-os--crash-info.sh  # Offline NTFS extraction
│   │       ├── preflight-rhov.sh                 # Pre-run validation; writes the metadata
│   │       └── reliability.py                    # Crash decision, artifact checks, summary
│   └── spec                                      # Disposable test VM templates (envsubst)
│       ├── README.md                             # Applying the templates: order, S3 Secret, startup
│       ├── dv.yaml                               # VM root disk: CSI clone of the source
│       ├── namespace.yaml                        # Namespace with Pod Security labels
│       ├── source-dv.yaml                        # Golden image import from S3
│       └── vm-spec.yaml                          # Test VM (runStrategy Manual)
├── test
│   ├── Pytest                                    # Offline pytest suite and opt-in live watch
│   │   ├── docs
│   │   │   └── guide--BSODdet.md                 # fxtBSODdet guide
│   │   ├── fixtures
│   │   │   ├── BSODdet.py                        # Opt-in fxtBSODdet fixture
│   │   │   └── __init__.py
│   │   ├── live                                  # Opt-in live passive watch, never collected offline
│   │   │   ├── conftest.py                       # Live watch only: fxtBSODdet and its command-line options
│   │   │   ├── pytest--live.ini                  # Live-only pytest configuration, used only via -c
│   │   │   └── watch--BSODdet.py                 # The one live test: Watch() of the authorized VM (operator opt-in)
│   │   ├── test--unit
│   │   │   └── fixtures
│   │   │       └── test_BSODdet.py               # Offline unit test of fxtBSODdet (inert process stand-in)
│   │   ├── README.md                             # Suite README: setup, selection, live watch
│   │   ├── conftest.py                           # Fixture registration and guards
│   │   ├── pytest--offline.ini                   # Offline suite configuration
│   │   ├── requirements--pytest.txt              # Test-only dependency (pytest)
│   │   ├── run-tests--pytest.sh                  # Offline pytest suite runner
│   │   ├── setup--fxt--BSODdet.sh.0              # Optional checkout-local .venv
│   │   ├── test--artifacts.py                    # Offline test modules (test--<area>.py)
│   │   ├── test--decisions.py
│   │   ├── test--evidence-summary.py
│   │   ├── test--extraction.py
│   │   ├── test--guest-configuration.py
│   │   ├── test--isolation.py
│   │   ├── test--live-watch.py
│   │   ├── test--removed-paths.py
│   │   └── test--setup.py
│   ├── bsod_fixture                              # Fixture libraries for the pytest suites
│   │   ├── libs
│   │   │   ├── __init__.py
│   │   │   ├── artifacts.py
│   │   │   ├── components.py
│   │   │   └── isolation.py
│   │   └── __init__.py
│   ├── fixtures                                  # Synthetic cluster and domain samples shared by all three suites
│   │   ├── domain-rootdisk.fixture
│   │   ├── domstats-missing.json
│   │   ├── domstats-no-progress.json
│   │   ├── domstats-progress.json
│   │   ├── pods-running.json
│   │   ├── pvc-evidence.json
│   │   ├── pvc-memory-dump.json
│   │   ├── pvc-rootdisk.json
│   │   ├── storageclass.json
│   │   ├── vm-always.json
│   │   ├── vm-manual.json
│   │   ├── vmi-running.json
│   │   └── volumesnapshotclass.json
│   ├── run-tests.sh                              # Offline unittest and Bats suites (not the pytest suite)
│   ├── test-bsod-runner.bats                     # Bats suites (test-*.bats)
│   ├── test-bsod-watcher.bats
│   ├── test-cross-references.bats
│   ├── test-helper.bash                          # Shared Bats helper
│   ├── test-host-signals.bats
│   ├── test-json-validation.bats
│   ├── test-pytest-setup.bats
│   ├── test-rhov-reliability.bats
│   ├── test_extractor_contract.py                # Python unittest modules (test_*.py)
│   ├── test_guestfs_lifecycle.py
│   ├── test_recovery.py
│   ├── test_recursive_mapping.py
│   └── test_reliability.py
├── .AI_HISTORY.md                                # Significant changes and decisions
├── .AI_README.md                                 # Agent notes for this tool
├── .gitignore                                    # Build artifacts, runtime output, the pytest .venv
└── README.md                                     # (this file)
```

---

## Environment Variables

| Variable | Required | Default | Description |
|---|---|---|---|
| `BSOD_DET__VM__NAME` | **Yes** | — | Target VM name — no default |
| `BSOD_DET__NAMESPACE` | **Yes** | — | Kubernetes namespace — no default |
| `BSOD_DET__ARMED__TIMEOUT` | No | `3600` (also when empty; never prompted for) | Watcher deadline in seconds; `bsod-runner.sh` passes it to the watcher as `BSOD_DET__TIMEOUT__ARMED` |
| `BSOD_DET__EVIDENCE__DIR` | No | `${HOME}/bsod-evidence` (created when missing, absolute `HOME` required) | Evidence storage root; an explicit value must already exist |
| `BSOD_DET__EVIDENCE__MIN_FREE_GIB` | No | `20` | Free space preflight requires on the filesystem that contains the evidence directory (0 disables) |
| `BSOD_DET__SNAPSHOT__CLASS` | No | — | Storage snapshot class |
| `BSOD_DET__MEMORY__DUMP_PVC` | No | — | Memory dump PVC name |
| `BSOD_DET__READY__TIMEOUT` | No | `300` | Watcher readiness timeout. It, `BSOD_DET__ARMED__TIMEOUT` and `BSOD_DET__PREFLIGHT__TIMEOUT` (runner), and the watcher's counts and its armed, memory and recovery budgets, are whole numbers of at most 9 digits; the watcher's preflight and capture budgets go only to `timeout(1)`, which also accepts suffixed durations |
| `BSOD_DET__TIMEOUT__RECOVERY` | No | `3600` | Seconds the watcher allows the offline extraction; a timeout is recorded as a `recovery` stage error and fails the run |
| `BSOD_DET__PREFLIGHT__TIMEOUT` | No | `1800` | Timeout of the whole preflight run in `bsod-runner.sh`; a watcher that runs preflight itself defaults to `300` |
| `BSOD_DET__GUEST_FS__CTR_IMG` | No | Pinned image in `src/data/guestfs-image.json` | The run's digest-pinned guestfs image: preflight probes it and the offline extraction runs it |
| `BSOD_DET__RECOVERY__IMAGE`, `BSOD_DET__GUESTFS__NTFS_IMAGE` | No | — | Deprecated; they never select an image. Accepted, with a warning, only next to the same `BSOD_DET__GUEST_FS__CTR_IMG` (or the same `--guestfs-image` of preflight, the watcher or the extractor), otherwise refused before any cluster call or file change by the runner, preflight, the watcher and the extractor (see [Legacy image settings](src/scripts/host/README.md#legacy-image-settings)) |
| `BSOD_DET__RECOVERY__RESOLVE_TIMEOUT` | No | — | Deprecated, no effect (nothing is looked up): a positive integer is accepted by `bsod-runner.sh` with a warning, any other non-empty value refused |

### Time Budgets

Each budget bounds one step and starts when that step starts; the main steps below run one after another, and a
background disk-write sampler runs alongside the capture steps. There is no overall deadline: once the watcher is
armed (it has `BSOD_DET__READY__TIMEOUT` to get there), the runner waits for it without a limit, and the memory export
download has no time limit, so adding up the defaults gives no bound on a run.

```text
bsod-runner.sh: BSOD_DET__ARMED__TIMEOUT (unset or empty: 3600 s) -> bsod-watcher.sh as BSOD_DET__TIMEOUT__ARMED
bsod-watcher.sh
├─ armed watch ......................... BSOD_DET__TIMEOUT__ARMED; ends at a capture decision, a failed one or expiry
└─ response (only after a capture decision completed before that deadline, which no longer applies)
   ├─ crash-time domain XML ............ read (30 s request timeout)
   ├─ pause for VNC .................... 60 s
   ├─ dump-write baseline .............. domstats 30 s, evaluation 20 s; a sampler then runs until the quiet window
   ├─ screenshot ....................... BSOD_DET__TIMEOUT__CAPTURE (default 300 s)
   ├─ screenshot validation ............ 30 s, fixed
   ├─ memory dump ...................... request 90 s, dump BSOD_DET__TIMEOUT__MEMORY (default 1800 s), export Ready
   │                                     300 s, download without a time limit, validation 60 s, association removal 60 s
   ├─ host-signal collector ............ 60 s, fixed (after the launcher log and domain XML reads)
   ├─ quiet window, VM stop ............ --quiesce-wait (default 900 s), stop 90 s, readiness checks 120 s
   ├─ offline extraction ............... BSOD_DET__TIMEOUT__RECOVERY (default 3600 s)
   │  └─ check before publishing ....... 900 s per archive, fixed; nested: counts against the extraction budget
   ├─ archive check after extraction ... 900 s, fixed
   └─ evidence summary ................. 900 s, fixed (after a 10 s pause)
```

- **Armed deadline**: `bsod-runner.sh` uses `BSOD_DET__ARMED__TIMEOUT` (unset or empty: 3600) and passes it to the
  watcher as `BSOD_DET__TIMEOUT__ARMED`; a different `BSOD_DET__TIMEOUT__ARMED` is refused. A watcher started on its own
  reads `BSOD_DET__TIMEOUT__ARMED`, else `BSOD_DET__ARMED__TIMEOUT`, and has no default. The deadline counts from the
  start of the watch; the response starts only for a capture decision completed before it. A decision completed at or
  after it expires the run (no capture, no VM stop). The deadline does not bound the response.
- **Other watcher budgets**: `BSOD_DET__TIMEOUT__CAPTURE`, `BSOD_DET__TIMEOUT__MEMORY` and
  `BSOD_DET__TIMEOUT__RECOVERY`, else the legacy `BSOD_DET__CAPTURE__TIMEOUT` and `BSOD_MEMORY_CAPTURE_TIMEOUT`
  (none for recovery), else the defaults above. The runner sets none of them; the watcher reads them from the
  environment it inherits. A failed memory capture does not stop the response.
- **Extraction**: `BSOD_DET__TIMEOUT__RECOVERY` bounds `extract--guest-os--crash-info.sh`. Inside it, the extractor
  checks each archive before publishing it, each check within 900 s; that time counts against the extraction budget, and
  a check still running when the budget expires ends with the extractor.
- **After the extraction**: the watcher's own read of the archive and the evidence summary have separate, fixed 900 s
  budgets that start in turn after the extractor returns; neither is part of `BSOD_DET__TIMEOUT__RECOVERY`, and neither
  can be set. A step that fails through the watcher's `Fatal` path (an expired watch included) writes the summary with
  the same budget; a run-directory identity refusal, an error before arming or a signal writes none.
- **Screenshot and collector**: `BSOD_DET__TIMEOUT__CAPTURE` bounds only `virtctl vnc screenshot`; validating the image
  has its own 30 s. The host-signal collector has its own 60 s.
- Commands bounded with `timeout(1)` get up to 5 s more to exit when they ignore the TERM. Waits that poll (the armed
  watch, the memory dump, export readiness) check their deadline between polls, so the poll in progress can end after
  it.

### Host-Signal Collector Performance

The watcher runs `collect-host-signals.sh` with `--vm <domain>`, `--log-file launcher-compute.log` (the whole compute
container log that `oc logs`, with a 30 s request timeout, returned; no `--since` or `--tail`) and
`--domain-xml domain-bsod.xml`, against the rules in `src/data/host-signals.json`, within 60 s. The collector reads
the whole log into memory, makes one `grep -P` pass over it for each kernel-log rule, and its xtrace also writes the log
once into `watcher.log`. Its other sources, `--dmesg` or `journalctl -k --since` (default `2 hours ago`) instead of
`--log-file` and `virsh dumpxml` instead of `--domain-xml`, apply only when it runs on its own without those options;
the watcher always passes both. No supported log size is established: the offline suite only checks that one
synthetic log (5,000 split-lock lines plus one matching line of about 200,000 characters, about 0.75 MB) is parsed
correctly within 60 s, a regression check, not a limit. Before stating a limit or changing the 60 s budget, measure
with representative launcher logs and domain XML on the intended host.
