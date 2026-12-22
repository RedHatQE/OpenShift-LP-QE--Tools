#!/usr/bin/env bats
# bsod-watcher.sh, offline: the watcher's own functions run here against a fake clock and mocked commands; no cluster, VM, crash
# trigger or memory dump is involved. Covered: the crash response from the dump monitor to the evidence summary (CrashResponse and
# StopVMAndRecover, with mocked `oc`, `virtctl`, extractor and summary writer, including the 10s stabilization pause, the bounded
# extraction and the read-only check of the archive it must leave, run by the real reliability.py on tiny dummy archives), the
# memory dump download and the cleanup of the VirtualMachineExport the run created (DownloadMemoryDump), the armed deadline of the
# watch loop (Watch, with mocked pings, domain state and crash decision whose durations only move the fake clock), and the --help
# and unknown-argument handling of the script itself. The startup and arming tests run the whole script instead, with mocked commands
# and the real 1 s pause of Arm: without bridge--host-guest.py next to it the watcher stops before any command; with it, the
# arming ping runs the bridge on the target of synthetic preflight metadata and the watcher stops before it arms. They use copies
# of the watcher next to an inert file at the bridge's path, and the shipped watcher next to the real bridge.

load test-helper

setup() {
  typeset watcher="${REPO_ROOT}/src/scripts/host/bsod-watcher.sh"
  typeset -g sentinelDir=''
  setup_temp
  export MOCK_BIN="${BATS_TMPDIR}/mockbin" MOCK_DIR="${BATS_TMPDIR}/mock"
  # The synthetic digest-pinned guestfs image that the synthetic preflight metadata records.
  SYNTHETIC_IMAGE="registry.test/guestfs:synthetic@sha256:$(printf '5%.0s' {1..64})"; export SYNTHETIC_IMAGE
  typeset -ga armArgArr=()
  # A client that escaped the mocks would find no cluster: neither a kubeconfig nor the in-cluster settings of a pod.
  export KUBECONFIG="${BATS_TMPDIR}/no-kubeconfig"; unset KUBERNETES_SERVICE_HOST KUBERNETES_SERVICE_PORT
  unset "${!BSOD_DET__@}" || true
  REAL_TIMEOUT="$(command -v timeout)"; export REAL_TIMEOUT
  REAL_PYTHON="$(command -v python3)"; export REAL_PYTHON
  REAL_SLEEP="$(command -v sleep)"; export REAL_SLEEP
  mkdir -p "${MOCK_BIN}" "${MOCK_DIR}"
  # The watcher ends by calling Main unconditionally, so load everything before its traps: settings and functions only. Xtrace is
  # left out to keep the output readable; the option line is the only other change.
  [ "$(grep -c '^trap Cleanup EXIT$' "${watcher}")" -eq 1 ]
  export WATCHER_FUNCTIONS="${BATS_TMPDIR}/watcher-functions.sh"
  sed -e 's/^set -euxo pipefail; shopt -s inherit_errexit$/set -euo pipefail; shopt -s inherit_errexit/' \
    -e '/^trap Cleanup EXIT$/,$d' "${watcher}" > "${WATCHER_FUNCTIONS}"
  [ "$(grep -c '^set -euo pipefail; shopt -s inherit_errexit$' "${WATCHER_FUNCTIONS}")" -eq 1 ]
  [ "$(grep -c '^Main ' "${WATCHER_FUNCTIONS}")" -eq 0 ]
  MakeMocks
  export FAKE_CLOCK="${BATS_TMPDIR}/fake-clock.sh"; MakeFakeClock "${FAKE_CLOCK}"
  typeset -g driver="${BATS_TMPDIR}/driver.sh"; MakeDriver "${driver}"
  # The CLI tests run this exact copy, so that nothing the script does relative to its own location reaches the repository.
  typeset -g appWatcher="${BATS_TMPDIR}/app/src/scripts/host/bsod-watcher.sh"
  mkdir -p "${appWatcher%/*}"; cp "${watcher}" "${appWatcher}"
  true
}

teardown() {
  # Only the directory the CLI test created; never a path inherited from the environment.
  [[ "${sentinelDir:-}" != /tmp/bsod-watcher-sentinel.* ]] || rm -rf "${sentinelDir}"
  teardown_temp
}

# MakeMocks: every command the tested functions run, each recorded in order in MOCK_DIR/calls; anything unexpected is also recorded
# in MOCK_DIR/unexpected and fails. MOCK_BIN holds the shared timeout(1) shim and summary writer; MOCK_BIN/recovery holds the `oc`
# and `virtctl` of the stop and recovery, MOCK_BIN/export those of the memory dump export, MOCK_BIN/watch those of the watch
# loop, MOCK_BIN/arm the bridge stand-in and the `python3`, `oc` and `virtctl` of the arming tests, and MOCK_BIN/real the `oc`
# and `virtctl` of the shipped watcher's arming test. Only the driver, RunCli and RunArm put them first on PATH; the driver points the watcher's script directory at
# MOCK_DIR/host for the extractor and reliability.py.
MakeMocks() {
  mkdir -p "${MOCK_BIN}/recovery" "${MOCK_BIN}/export" "${MOCK_BIN}/watch" "${MOCK_BIN}/arm" "${MOCK_BIN}/real" \
    "${MOCK_DIR}/host"
  cat > "${MOCK_BIN}/timeout" <<'EOF'
#!/usr/bin/env bash
# Recording shim: logs the arguments of each timeout(1) call, then runs the real timeout(1).
set -euo pipefail; shopt -s inherit_errexit
printf '%s\n' "$*" >> "${MOCK_DIR}/timeout-calls"
exec "${REAL_TIMEOUT}" "$@"
EOF
  cat > "${MOCK_BIN}/python3" <<'EOF'
#!/usr/bin/env bash
# Mock python3: the evidence summary writer is only recorded; the read-only archive check of a dummy archive runs the real
# reliability.py (linked into MOCK_DIR/host). For the watch loop, the bridge ping (MOCK_DIR/host/bridge--host-guest.py, never
# created) always misses and the crash decision prints MOCK_DECISION. Anything else is unexpected.
set -euo pipefail; shopt -s inherit_errexit
printf 'python3 %s\n' "$*" >> "${MOCK_DIR}/calls"
[[ "$#" -ne 2 || "${1} ${2}" != "${MOCK_DIR}/host/bridge--host-guest.py ping" ]] || exit 1
[[ "${1:-}" == "${MOCK_DIR}/host/reliability.py" ]] || { printf '%s\n' "$*" >> "${MOCK_DIR}/unexpected"; exit 97; }
case "${2:-} ${3:-} ${4:-} ${5:-}" in
  ('write-summary '*) ;;
  ("validate-artifact --type archive --path") exec "${REAL_PYTHON}" -B "$@";;
  ('decision '*) printf '%s\n' "${MOCK_DECISION:?}";;
  (*) printf '%s\n' "$*" >> "${MOCK_DIR}/unexpected"; exit 97;;
esac
true
EOF
  cat > "${MOCK_BIN}/recovery/oc" <<'EOF'
#!/usr/bin/env bash
# Mock oc: at the first probe the VM is Stopped, its launcher pod is gone and the guest PVC is Bound; anything else fails.
set -euo pipefail; shopt -s inherit_errexit
printf 'oc %s\n' "$*" >> "${MOCK_DIR}/calls"
case "$*" in
  ('--request-timeout='*'s get vm synthetic-vm -o jsonpath={.status.printableStatus} -n synthetic-ns') printf 'Stopped';;
  ('--request-timeout='*'s get pod virt-launcher-synthetic --ignore-not-found -o name -n synthetic-ns') ;;
  ('--request-timeout='*'s get pvc synthetic-pvc -o jsonpath={.status.phase}{"/"}{.metadata.deletionTimestamp} -n synthetic-ns')
    printf 'Bound/';;
  (*) printf '%s\n' "$*" >> "${MOCK_DIR}/unexpected"; exit 97;;
esac
true
EOF
  cat > "${MOCK_BIN}/recovery/virtctl" <<'EOF'
#!/usr/bin/env bash
# Mock virtctl: only the VM stop request is expected.
set -euo pipefail; shopt -s inherit_errexit
printf 'virtctl %s\n' "$*" >> "${MOCK_DIR}/calls"
[[ "$*" == 'stop synthetic-vm -n synthetic-ns' ]] || { printf '%s\n' "$*" >> "${MOCK_DIR}/unexpected"; exit 97; }
true
EOF
  cat > "${MOCK_BIN}/export/oc" <<'EOF'
#!/usr/bin/env bash
# Mock oc: creates the run's export (the submitted object is kept in MOCK_DIR/export-create.json and a UID printed), reports it
# Ready and accepts the raw DELETE of exactly that export (its DeleteOptions are kept in MOCK_DIR/export-delete.json); anything
# else, such as listing or deleting other exports, fails.
set -euo pipefail; shopt -s inherit_errexit
typeset exportPath='/apis/export.kubevirt.io/v1beta1/namespaces/synthetic-ns/virtualmachineexports/bsod-memdump-synthetic-run'
printf 'oc %s\n' "$*" >> "${MOCK_DIR}/calls"
case "$*" in
  ('--request-timeout=30s create -f - -o jsonpath={.metadata.uid}') cat > "${MOCK_DIR}/export-create.json"; printf 'synthetic-uid';;
  ('--request-timeout=30s get virtualmachineexport bsod-memdump-synthetic-run -n synthetic-ns -o jsonpath={.status.phase}')
    printf 'Ready';;
  ("--request-timeout=30s delete -f - --raw ${exportPath}") cat > "${MOCK_DIR}/export-delete.json";;
  (*) printf '%s\n' "$*" >> "${MOCK_DIR}/unexpected"; exit 97;;
esac
true
EOF
  cat > "${MOCK_BIN}/export/virtctl" <<'EOF'
#!/usr/bin/env bash
# Mock virtctl: only an export download is expected; it writes a synthetic dump to --output and exits with MOCK_DOWNLOAD_STATUS.
set -euo pipefail; shopt -s inherit_errexit
typeset output=''
printf 'virtctl %s\n' "$*" >> "${MOCK_DIR}/calls"
[[ "${1:-} ${2:-}" == 'vmexport download' ]] || { printf '%s\n' "$*" >> "${MOCK_DIR}/unexpected"; exit 97; }
while (($#)); do
    if [[ "${1}" == --output ]]; then output="${2:?}"; shift 2; else shift; fi
done
printf 'synthetic dump\n' > "${output:?}"
exit "${MOCK_DOWNLOAD_STATUS:?}"
EOF
  cat > "${MOCK_DIR}/host/extract--guest-os--crash-info.sh" <<'EOF'
#!/usr/bin/env bash
# Mock offline extractor: with MOCK_EXTRACT_TERM=ignore it ignores TERM from its start, so only a KILL stops it. It records its
# arguments, sleeps MOCK_EXTRACT_SLEEP seconds, writes the dummy archive MOCK_EXTRACT_ARCHIVE names into the run directory with
# `tar zc -C <dir> ./` as the real extractor does (complete: a page file copy and both EVTX logs; partial: no System.evtx;
# corrupt: not a gzip stream; two: two archives; none), with MOCK_EXTRACT_REPLACE set replaces the run directory at its path by
# an empty one (as when its mount went away or was replaced), reports its exit status on STDERR and exits with
# MOCK_EXTRACT_STATUS.
# The guestfs image it got (BSOD_DET__GUEST_FS__CTR_IMG) goes to MOCK_DIR/extract-image, the run directory identity it got
# (BSOD_DET__EVIDENCE__RUN_DIR_ID) to MOCK_DIR/extract-run-dir-id, and the legacy image variables it inherited to
# MOCK_DIR/extract-legacy.
set -euo pipefail; shopt -s inherit_errexit
[[ "${MOCK_EXTRACT_TERM:-}" != ignore ]] || trap '' TERM
typeset tree="${MOCK_DIR}/extract-tree" archive="${MOCK_DIR}/out/guest-fs--crash-info--sda3.tgz"
printf 'extract %s\n' "$*" >> "${MOCK_DIR}/calls"
printf '%s\n' "${BSOD_DET__GUEST_FS__CTR_IMG-<unset>}" > "${MOCK_DIR}/extract-image"
printf '%s\n' "${BSOD_DET__EVIDENCE__RUN_DIR_ID-<unset>}" > "${MOCK_DIR}/extract-run-dir-id"
printf '%s %s\n' "${BSOD_DET__RECOVERY__IMAGE-<unset>}" "${BSOD_DET__GUESTFS__NTFS_IMAGE-<unset>}" > "${MOCK_DIR}/extract-legacy"
sleep "${MOCK_EXTRACT_SLEEP:-0}"
rm -rf "${tree}"; mkdir -p "${tree}/Windows/System32/winevt/Logs"
printf 'synthetic page file copy' > "${tree}/MEMORY.DMP"
printf 'ElfFile\000synthetic' > "${tree}/Windows/System32/winevt/Logs/System.evtx"
printf 'ElfFile\000synthetic' > "${tree}/Windows/System32/winevt/Logs/Application.evtx"
case "${MOCK_EXTRACT_ARCHIVE:-complete}" in
  (complete) tar zc -C "${tree}/" ./ > "${archive}";;
  (partial) rm "${tree}/Windows/System32/winevt/Logs/System.evtx"; tar zc -C "${tree}/" ./ > "${archive}";;
  (corrupt) printf 'not a gzip stream' > "${archive}";;
  (two) tar zc -C "${tree}/" ./ > "${archive}"; tar zc -C "${tree}/" ./ > "${archive%sda3.tgz}sda2.tgz";;
  (none) ;;
esac
[[ -z "${MOCK_EXTRACT_REPLACE:-}" ]] || { mv -T -- "${MOCK_DIR}/out" "${MOCK_DIR}/out.approved"; mkdir -m 0700 -- "${MOCK_DIR}/out"; }
echo "mock extractor: exiting with status ${MOCK_EXTRACT_STATUS:?}" >&2
exit "${MOCK_EXTRACT_STATUS}"
EOF
  ln -s "${REPO_ROOT}/src/scripts/host/reliability.py" "${MOCK_DIR}/host/reliability.py"
  cat > "${MOCK_BIN}/arm/bridge" <<'EOF'
#!/usr/bin/env bash
# Bridge stand-in, run by the python3 mock below for `python3 .../bridge--host-guest.py`: accepts only `ping`, records it in
# MOCK_DIR/calls as `bridge ping` and, in MOCK_DIR/bridge-env, every BSOD_DET__ variable it got except the BSOD_DET__TIMEOUT__ARMED
# that the test itself passes to the watcher, and exits with MOCK_PING_STATUS.
set -euo pipefail; shopt -s inherit_errexit
typeset name='' targetEnv=''
typeset -a nameArr=()
printf 'bridge %s\n' "$*" >> "${MOCK_DIR}/calls"
[[ "$*" == ping ]] || { printf '%s\n' "$*" >> "${MOCK_DIR}/unexpected"; exit 97; }
mapfile -t nameArr < <(compgen -e | LC_ALL=C sort)
for name in "${nameArr[@]}"; do
    [[ "${name}" != BSOD_DET__* || "${name}" == BSOD_DET__TIMEOUT__ARMED ]] || targetEnv+="${targetEnv:+ }${name}=${!name}"
done
printf '%s\n' "${targetEnv}" >> "${MOCK_DIR}/bridge-env"
exit "${MOCK_PING_STATUS:?}"
EOF
  cat > "${MOCK_BIN}/arm/python3" <<'EOF'
#!/usr/bin/env bash
# Mock python3: the bridge file at the watcher's sibling path is never run; like python3, a missing file fails with status 2, else
# the call goes to the bridge stand-in above. The evidence summary writer is only recorded. Anything else fails.
set -euo pipefail; shopt -s inherit_errexit
printf 'python3 %s\n' "$*" >> "${MOCK_DIR}/calls"
case "${1:-}" in
  (*/bridge--host-guest.py)
    [[ -e "${1}" ]] || { echo "mock python3: can't open file '${1}'" >&2; exit 2; }
    shift; exec "${MOCK_BIN}/arm/bridge" "$@";;
  (*/reliability.py) [[ "${2:-}" == write-summary ]] || { printf '%s\n' "$*" >> "${MOCK_DIR}/unexpected"; exit 97; };;
  (*) printf '%s\n' "$*" >> "${MOCK_DIR}/unexpected"; exit 97;;
esac
true
EOF
  cat > "${MOCK_BIN}/watch/oc" <<'EOF'
#!/usr/bin/env bash
# Mock oc for the watch loop: the domain is paused, the VMI Running and its launcher pod present. Anything else fails.
set -euo pipefail; shopt -s inherit_errexit
printf 'oc %s\n' "$*" >> "${MOCK_DIR}/calls"
case "$*" in
  ('--request-timeout=10s exec -n synthetic-ns virt-launcher-synthetic -- virsh domstate synthetic-ns_synthetic-vm')
    printf 'paused\n';;
  ('--request-timeout=30s get vmi synthetic-vm -n synthetic-ns -o jsonpath={.status.phase}') printf 'Running';;
  ('--request-timeout=30s get pod virt-launcher-synthetic -n synthetic-ns') ;;
  (*) printf '%s\n' "$*" >> "${MOCK_DIR}/unexpected"; exit 97;;
esac
true
EOF
  cat > "${MOCK_BIN}/watch/virtctl" <<'EOF'
#!/usr/bin/env bash
# Mock virtctl: the watch loop never runs virtctl (no capture, no VM stop).
set -euo pipefail; shopt -s inherit_errexit
printf 'virtctl %s\n' "$*" >> "${MOCK_DIR}/calls"
printf '%s\n' "$*" >> "${MOCK_DIR}/unexpected"
exit 97
EOF
  cat > "${MOCK_BIN}/arm/oc" <<'EOF'
#!/usr/bin/env bash
# Mock oc: only the pvpanic event watch is expected, and it ends at once (after MOCK_EVENT_WATCH_DELAY seconds, if set), so
# the watcher stops before it arms. It records its parent, the event watch's timeout(1), for the sleep stand-in. Anything else
# fails.
set -euo pipefail; shopt -s inherit_errexit
typeset eventWatch='--request-timeout=60s get events -n synthetic-ns --watch-only'
eventWatch+=' --field-selector reason=Panicked,involvedObject.name=synthetic-vm -o name'
printf 'oc %s\n' "$*" >> "${MOCK_DIR}/calls"
[[ "$*" == "${eventWatch}" ]] || { printf '%s\n' "$*" >> "${MOCK_DIR}/unexpected"; exit 97; }
printf '%s\n' "${PPID}" > "${MOCK_DIR}/event-watch-pid"
"${REAL_SLEEP}" "${MOCK_EVENT_WATCH_DELAY:-0}"
true
EOF
  cat > "${MOCK_BIN}/arm/sleep" <<'EOF'
#!/usr/bin/env bash
# sleep stand-in of the arming tests: Arm's 1 s pause (`sleep 1`) returns once the event watch has started and its process
# (the PID the oc stand-in records, taken and removed here so that the next run waits for its own) is gone, each within
# 30 s, so the watcher's `kill -0` then finds it exited however slowly the stand-in ran. Any other sleep is the real one.
set -euo pipefail; shopt -s inherit_errexit
[[ "$*" == 1 ]] || exec "${REAL_SLEEP}" "$@"
typeset -i tries=0
while [[ ! -s "${MOCK_DIR}/event-watch-pid" ]] && ((tries++ < 300)); do "${REAL_SLEEP}" 0.1; done
[[ -s "${MOCK_DIR}/event-watch-pid" ]] || exit 0
typeset pid=''; pid="$(<"${MOCK_DIR}/event-watch-pid")"
rm -f "${MOCK_DIR}/event-watch-pid"
tries=0
while kill -0 "${pid}" 2>/dev/null && ((tries++ < 300)); do "${REAL_SLEEP}" 0.1; done
true
EOF
  cat > "${MOCK_BIN}/real/oc" <<'EOF'
#!/usr/bin/env bash
# Mock oc for the shipped watcher and the real bridge: answers the bridge's guest-ping on the synthetic target with an empty QMP
# return (or, with MOCK_PING_TRANSPORT=fail, refuses it as a transport error), and ends the pvpanic event watch at once, so the
# watcher stops before it arms. Anything else fails.
set -euo pipefail; shopt -s inherit_errexit
typeset eventWatch='--request-timeout=60s get events -n synthetic-ns --watch-only'
eventWatch+=' --field-selector reason=Panicked,involvedObject.name=synthetic-vm -o name'
printf 'oc %s\n' "$*" >> "${MOCK_DIR}/calls"
case "$*" in
  ("${eventWatch}") printf '%s\n' "${PPID}" > "${MOCK_DIR}/event-watch-pid"; "${REAL_SLEEP}" "${MOCK_EVENT_WATCH_DELAY:-0}";;
  (*' -- virsh qemu-agent-command --timeout 10 synthetic-ns_synthetic-vm {"execute": "guest-ping"}')
    [[ "${MOCK_PING_TRANSPORT:-ok}" != fail ]] || { echo 'error: synthetic transport failure' >&2; exit 1; }
    printf '{"return": {}}\n';;
  (*) printf '%s\n' "$*" >> "${MOCK_DIR}/unexpected"; exit 97;;
esac
true
EOF
  cat > "${MOCK_BIN}/arm/virtctl" <<'EOF'
#!/usr/bin/env bash
# Mock virtctl: nothing is expected before the watcher arms.
set -euo pipefail; shopt -s inherit_errexit
printf 'virtctl %s\n' "$*" >> "${MOCK_DIR}/calls"
printf '%s\n' "$*" >> "${MOCK_DIR}/unexpected"
exit 97
EOF
  cp "${MOCK_BIN}/arm/virtctl" "${MOCK_BIN}/real/virtctl"
  cp "${MOCK_BIN}/arm/sleep" "${MOCK_BIN}/real/sleep"
  cat > "${MOCK_DIR}/preflight-stand-in.sh" <<'EOF'
#!/usr/bin/env bash
# Stand-in for preflight-rhov.sh in watcher copies: preflight must not run in the tests that use it, so running it is recorded as
# unexpected.
printf 'preflight-rhov.sh %s\n' "$*" >> "${MOCK_DIR}/calls"
printf 'preflight-rhov.sh %s\n' "$*" >> "${MOCK_DIR}/unexpected"
exit 97
EOF
  cat > "${MOCK_DIR}/preflight-records.sh" <<'EOF'
#!/usr/bin/env bash
# Stand-in for preflight-rhov.sh run by a standalone watcher: records its arguments, the BSOD_DET__GUEST_FS__CTR_IMG it
# inherited and any legacy image variable, then writes synthetic v2 metadata for --out and --run-id whose recoveryImage is
# MOCK_RECORDED_IMAGE, else --guestfs-image, else that variable, else SYNTHETIC_IMAGE (as preflight resolves it, with its
# default made synthetic), and whose outputDirIdentity is that of --out, as preflight records it.
set -euo pipefail; shopt -s inherit_errexit
typeset out='' metadata='' run='' image=''
printf 'preflight-rhov.sh %s\n' "$*" >> "${MOCK_DIR}/calls"
printf 'preflight-image %s\n' "${BSOD_DET__GUEST_FS__CTR_IMG-<unset>}" >> "${MOCK_DIR}/calls"
printf 'preflight-legacy %s %s\n' "${BSOD_DET__RECOVERY__IMAGE-<unset>}" "${BSOD_DET__GUESTFS__NTFS_IMAGE-<unset>}" \
  >> "${MOCK_DIR}/calls"
while (($#)); do
  case "${1}" in
    (--out) out="${2}";;
    (--metadata) metadata="${2}";;
    (--run-id) run="${2}";;
    (--guestfs-image) image="${2}";;
  esac
  shift 2
done
image="${MOCK_RECORDED_IMAGE:-${image:-${BSOD_DET__GUEST_FS__CTR_IMG:-${SYNTHETIC_IMAGE}}}}"
jq -n --arg outputDir "$(realpath -m "${out}")" --arg run "${run}" --arg image "${image}" \
  --arg dirId "$(stat -L -c '%d:%i' -- "${out}")" '{schema: 2, runId: $run,
  outputDir: $outputDir, outputDirIdentity: $dirId, namespace: "synthetic-ns", vm: "synthetic-vm", launcherPod: "virt-launcher-synthetic",
  domain: "synthetic-ns_synthetic-vm", node: "synthetic-node", guestPvc: "synthetic-pvc", diskTarget: "vda",
  memoryDumpPvc: "synthetic-memdump-pvc", recoveryImage: $image, recoveryImageContract: "bash+guestfish-v2"}' > "${metadata}"
EOF
  chmod +x "${MOCK_BIN}/timeout" "${MOCK_BIN}/python3" "${MOCK_BIN}/recovery/oc" "${MOCK_BIN}/recovery/virtctl" \
    "${MOCK_BIN}/export/oc" "${MOCK_BIN}/export/virtctl" "${MOCK_BIN}/watch/oc" "${MOCK_BIN}/watch/virtctl" \
    "${MOCK_DIR}/host/extract--guest-os--crash-info.sh" \
    "${MOCK_BIN}/arm/bridge" "${MOCK_BIN}/arm/python3" "${MOCK_BIN}/arm/oc" "${MOCK_BIN}/arm/virtctl" "${MOCK_BIN}/real/oc" \
    "${MOCK_BIN}/real/virtctl" "${MOCK_BIN}/arm/sleep" "${MOCK_BIN}/real/sleep" "${MOCK_DIR}/preflight-records.sh"
  true
}

# MakeFakeClock PATH: writes the fake clock that the driver sources at top level. Once unset, SECONDS is a plain variable that only
# the fake sleep moves; each sleep is logged to MOCK_DIR/clock and also recorded in MOCK_DIR/calls as `sleep SECONDS`, so that the
# tests see where a pause falls between the mocked commands.
MakeFakeClock() {
  cat > "${1:?}" <<'EOF'
unset SECONDS; typeset -i SECONDS=0
function sleep () {
    typeset fakeSeconds="${1:-}"
    [[ "${fakeSeconds}" =~ ^[1-9][0-9]*$ ]] || { echo "fake sleep: unexpected duration '${fakeSeconds}'" >&2; exit 98; }
    SECONDS=$((SECONDS + fakeSeconds))
    echo "sleep ${fakeSeconds} now=${SECONDS}" >> "${MOCK_DIR}/clock"
    echo "sleep ${fakeSeconds}" >> "${MOCK_DIR}/calls"
    true
}
EOF
  true
}

# MakeDriver PATH: writes the script that runs one watcher function against the mocks.
MakeDriver() {
  cat > "${1:?}" <<'EOF'
#!/usr/bin/env bash
# driver.sh MOCK_SET FUNCTION ARG...: runs the watcher's FUNCTION once with the mocks of MOCK_BIN/MOCK_SET first on PATH, the
# synthetic run below and the fake clock (the real one, and real pauses, with MOCK_REAL_CLOCK set), and writes
# `status=EXIT_STATUS end=TIME` to MOCK_DIR/result.
set -euo pipefail; shopt -s inherit_errexit
typeset mockSet="${1:?}"; (($#)) && shift
typeset tool=''
source "${WATCHER_FUNCTIONS}"
declare -F "${1:?}" >/dev/null
export PATH="${MOCK_BIN}/${mockSet}:${MOCK_BIN}:${PATH}"
for tool in oc virtctl; do
    [[ "$(command -v "${tool}")" == "${MOCK_BIN}/${mockSet}/${tool}" ]] || { echo "driver: ${tool} is not the mock" >&2; exit 96; }
done
[[ "$(command -v python3)" == "${MOCK_BIN}/python3" && "$(command -v timeout)" == "${MOCK_BIN}/timeout" ]] ||
    { echo 'driver: python3 or timeout is not the mock' >&2; exit 96; }
scriptDir="${MOCK_DIR}/host"
cfgArr[ns]=synthetic-ns; cfgArr[vm]=synthetic-vm
metaArr[launcherPod]=virt-launcher-synthetic; metaArr[guestPvc]=synthetic-pvc; metaArr[memoryDumpPvc]=synthetic-memdump-pvc
metaArr[recoveryImage]="${SYNTHETIC_IMAGE}"
runId=synthetic-run; outDir="${MOCK_DIR}/out"; metadataFile="${outDir}/recovery-metadata.json"
runDir="${MOCK_DIR}/rundir"; mkdir -p "${runDir}"
stageErrors="${outDir}/stage-errors.jsonl"; pipelineLog="${outDir}/watcher.log"
mkdir -p "${outDir}"; : > "${stageErrors}"; : > "${pipelineLog}"
metaArr[outputDirIdentity]="$(stat -L -c '%d:%i' -- "${outDir}")"
: > "${MOCK_DIR}/calls"; : > "${MOCK_DIR}/clock"; : > "${MOCK_DIR}/timeout-calls"
# Stand-ins for the evidence capture and dump monitor that precede the stop (not under test here), recorded in MOCK_DIR/calls.
function CaptureCrashEvidence () { printf 'CaptureCrashEvidence %s\n' "$*" >> "${MOCK_DIR}/calls"; true; }
function WaitForDumpMonitor () { printf 'WaitForDumpMonitor\n' >> "${MOCK_DIR}/calls"; true; }
# Fake clock (see MakeFakeClock): only the fake sleep moves SECONDS.
[[ -n "${MOCK_REAL_CLOCK:-}" ]] || source "${FAKE_CLOCK}"
trap 'printf "status=%s end=%s\n" "$?" "${SECONDS}" > "${MOCK_DIR}/result"' EXIT
"$@"
true
EOF
  true
}

# RunResponse EXTRACT_STATUS FUNCTION ARG...: runs the watcher function with the stop and recovery mocks and that extractor exit
# status; extractArchive (default complete), extractSleep (default 0), extractTerm (default: none) and recoveryTimeout (default:
# the watcher's own) select the mock extractor's archive, its delay, whether it ignores TERM and BSOD_DET__TIMEOUT__RECOVERY.
# stopSeconds and extractSeconds (default 0 each) are the fake seconds the VM stop request and the bounded extractor call are
# taken to last, so the extraction starts at fake second stopSeconds (in a real run the watcher's clock is well past 0 then).
# These commands run in other processes, which cannot move the watcher's clock, so a thin layer over the real RunTimed adds
# the seconds to the fake clock when each call returns, whatever its status, and logs `stop|extract +SECONDS now=TIME` to
# MOCK_DIR/clock (0 changes neither). With realClock set, the driver runs on the real clock instead (stopSeconds and
# extractSeconds then stay unset). Its output is printed so that a failing test shows the watcher log.
RunResponse() {
  typeset extractStatus="${1:?}"; (($#)) && shift
  typeset -a envArr=(MOCK_EXTRACT_STATUS="${extractStatus}" MOCK_EXTRACT_ARCHIVE="${extractArchive:-complete}"
    MOCK_EXTRACT_SLEEP="${extractSleep:-0}" MOCK_EXTRACT_TERM="${extractTerm:-}" MOCK_STOP_SECONDS="${stopSeconds:-0}"
    MOCK_EXTRACT_SECONDS="${extractSeconds:-0}" MOCK_EXTRACT_REPLACE="${extractReplace:-}" WATCHER_BASE_FUNCTIONS="${WATCHER_FUNCTIONS}"
    WATCHER_FUNCTIONS="${BATS_TMPDIR}/response-functions.sh")
  [[ -z "${recoveryTimeout:-}" ]] || envArr+=(BSOD_DET__TIMEOUT__RECOVERY="${recoveryTimeout}")
  [[ -z "${realClock:-}" ]] || envArr+=(MOCK_REAL_CLOCK=1)
  cat > "${BATS_TMPDIR}/response-functions.sh" <<'EOF'
# The watcher's functions, then the duration layer of RunResponse.
source "${WATCHER_BASE_FUNCTIONS:?}"
eval "Original$(declare -f RunTimed)"
function RunTimed () {
    typeset -i runStatus=0
    OriginalRunTimed "$@" || runStatus=$?
    case "${2:-} ${3:-}" in
      ('virtctl stop') AddFakeSeconds stop "${MOCK_STOP_SECONDS}";;
      ("${scriptDir}/extract--guest-os--crash-info.sh --metadata") AddFakeSeconds extract "${MOCK_EXTRACT_SECONDS}";;
    esac
    return "${runStatus}"
}
function AddFakeSeconds () {
    typeset name="${1:?}"; typeset -i seconds="${2:?}"
    ((seconds)) || return 0
    SECONDS=$((SECONDS + seconds)); echo "${name} +${seconds} now=${SECONDS}" >> "${MOCK_DIR}/clock"
}
EOF
  rm -f "${MOCK_DIR}/result" "${MOCK_DIR}/unexpected"
  run env "${envArr[@]}" bash "${driver}" recovery "$@"
  printf '%s\n' "${output}"
  true
}

# RunExport DOWNLOAD_STATUS TARGET: runs DownloadMemoryDump TARGET with the export mocks and that download exit status; its output
# is printed so that a failing test shows it.
RunExport() {
  typeset downloadStatus="${1:?}"; (($#)) && shift
  rm -f "${MOCK_DIR}/result" "${MOCK_DIR}/unexpected" "${MOCK_DIR}/export-create.json" "${MOCK_DIR}/export-delete.json"
  run env MOCK_DOWNLOAD_STATUS="${downloadStatus}" bash "${driver}" export DownloadMemoryDump "${1:?}"
  printf '%s\n' "${output}"
  true
}

# RunWatch DECISION_DELAY STOP_DELAY: runs Watch once with the watch mocks, BSOD_DET__TIMEOUT__ARMED 60 (deadline at fake second
# 60), --interval 5 and --miss 2: every bridge ping misses, so the second miss, at fake second 5, asks for the crash decision,
# which prints a capture decision. The decision is taken to last DECISION_DELAY fake seconds and the event-watch stop that
# follows it STOP_DELAY; nothing sleeps. A thin layer over the real StopEventWatch moves the fake clock when it returns. The
# decision runs in a command substitution, whose subshell cannot move the watcher's clock: the layer over the real RunTimed
# writes its duration to MOCK_DIR/elapsed, and a DEBUG trap traced into WatchOnce and Watch only (builtins only) adds it to the
# fake clock before Watch's next command, right after the decision returns. Watch's next phase and crash state go to
# MOCK_DIR/watch-result; its output is printed so that a failing test shows it.
RunWatch() {
  typeset decisionDelay="${1:?}" stopDelay="${2:?}"
  cat > "${BATS_TMPDIR}/watch-functions.sh" <<'EOF'
# The watcher's functions, then the watch-test settings and duration layer of RunWatch.
source "${WATCHER_BASE_FUNCTIONS:?}"
bridgeScript="${MOCK_DIR}/host/bridge--host-guest.py"
cfgArr[armedTimeout]=60; cfgArr[interval]=5; cfgArr[miss]=2
metaArr[domain]=synthetic-ns_synthetic-vm; pvpanicFile="${MOCK_DIR}/rundir/pvpanic.current"
eval "Original$(declare -f RunTimed)"
eval "Original$(declare -f StopEventWatch)"
function RunTimed () {
    OriginalRunTimed "$@" || return
    [[ " $* " != *' decision '* ]] || printf '%s\n' "${MOCK_DECISION_DELAY}" > "${MOCK_DIR}/elapsed"
}
function ApplyElapsed () {
    typeset -i elapsed=0
    read -r elapsed < "${MOCK_DIR}/elapsed"; : > "${MOCK_DIR}/elapsed"
    SECONDS=$((SECONDS + elapsed)); echo "decision +${elapsed} now=${SECONDS}" >> "${MOCK_DIR}/clock"
}
trap '[[ ! -s "${MOCK_DIR}/elapsed" ]] || ApplyElapsed' DEBUG
function StopEventWatch () {
    OriginalStopEventWatch
    SECONDS=$((SECONDS + MOCK_STOP_DELAY)); echo "StopEventWatch +${MOCK_STOP_DELAY} now=${SECONDS}" >> "${MOCK_DIR}/clock"
    echo StopEventWatch >> "${MOCK_DIR}/calls"
}
function WatchOnce () {
    typeset nextPhase='' crashState=''
    Watch nextPhase crashState
    printf 'phase=%s state=%s\n' "${nextPhase}" "${crashState}" > "${MOCK_DIR}/watch-result"
}
declare -ft WatchOnce Watch
EOF
  rm -f "${MOCK_DIR}/result" "${MOCK_DIR}/unexpected" "${MOCK_DIR}/watch-result" "${MOCK_DIR}/elapsed"
  run env WATCHER_BASE_FUNCTIONS="${WATCHER_FUNCTIONS}" WATCHER_FUNCTIONS="${BATS_TMPDIR}/watch-functions.sh" \
    MOCK_DECISION='{"decision":"capture"}' MOCK_DECISION_DELAY="${decisionDelay}" MOCK_STOP_DELAY="${stopDelay}" \
    bash "${driver}" watch WatchOnce
  printf '%s\n' "${output}"
  true
}

# AssertWatchResult PHASE STATE DECISION_DELAY STOP_DELAY: Watch (run by RunWatch with those durations) ended with that next phase
#   and crash state, after exactly one crash decision and one event-watch stop, in that order on the fake clock (the second
#   missed ping at 5, then each duration), and with no virtctl call or other unexpected command. Only an expired watch logs
#   that its capture decision came after the deadline.
AssertWatchResult() {
  typeset -i decided=$((5 + ${3:?})); typeset -i stopped=$((decided + ${4:?}))
  [ "${status}" -eq 0 ]
  [ "$(<"${MOCK_DIR}/clock")" = "sleep 5 now=5"$'\n'"decision +${3} now=${decided}"$'\n'"StopEventWatch +${4} now=${stopped}" ]
  [ "$(<"${MOCK_DIR}/result")" = "status=0 end=${stopped}" ]
  [ "$(<"${MOCK_DIR}/watch-result")" = "phase=${1:?} state=${2?}" ]
  typeset lateLine='capture decision completed after the armed deadline (domstate=paused); no response'
  if [[ "${1}" == expired ]]; then [[ "${output}" == *"${lateLine}"* ]]; else [[ "${output}" != *"${lateLine}"* ]]; fi
  [ "$(grep -c ' decision ' "${MOCK_DIR}/calls")" -eq 1 ]
  [ "$(grep -cx StopEventWatch "${MOCK_DIR}/calls")" -eq 1 ]
  [ "$(grep -c '^virtctl ' "${MOCK_DIR}/calls" || true)" -eq 0 ]
  [ ! -e "${MOCK_DIR}/unexpected" ]
  true
}

# RunCli [VAR=VALUE...] COMMAND ARG...: runs the command with those variables and the mocks first on PATH, so that a command the
# watcher script ran would be recorded (see AssertNoMockCalls) instead of reaching a real client; its output is printed so that
# a failing test shows it.
RunCli() {
  run env PATH="${MOCK_BIN}/recovery:${MOCK_BIN}:${PATH}" "$@"
  printf '%s\n' "${output}"
  true
}

# AssertNoMockCalls: no mocked command (oc, virtctl, python3 or timeout) was run.
AssertNoMockCalls() {
  [ ! -e "${MOCK_DIR}/calls" ]
  [ ! -e "${MOCK_DIR}/timeout-calls" ]
  [ ! -e "${MOCK_DIR}/unexpected" ]
  true
}

# MakeWatcherCopy DIR [bridge]: copies the watcher into DIR next to a preflight-rhov.sh stand-in that must not run and, with
# `bridge`, an inert file at the bridge's sibling path (the python3 mock never runs it, so only its presence matters).
MakeWatcherCopy() {
  typeset dir="${1:?}"; (($#)) && shift
  mkdir -p "${dir}"; cp "${REPO_ROOT}/src/scripts/host/bsod-watcher.sh" "${dir}/"
  cp "${MOCK_DIR}/preflight-stand-in.sh" "${dir}/preflight-rhov.sh"; chmod +x "${dir}/preflight-rhov.sh"
  [[ "${1:-}" != bridge ]] || printf '# Inert stand-in: only the presence of this file matters.\n' > "${dir}/bridge--host-guest.py"
  true
}

# RunArm DIR PING_STATUS [VAR=VALUE...]: runs DIR/bsod-watcher.sh on synthetic preflight metadata with the arming mocks first on
# PATH, no inherited BSOD_DET__ setting besides the given ones, and the bridge stand-in exiting with PING_STATUS. The run
# directory exists, empty, as preflight leaves it. metaImage, metaContract, metaDirId and metaGuestPvc replace the metadata's
# recoveryImage (default SYNTHETIC_IMAGE), recoveryImageContract (bash+guestfish-v2), outputDirIdentity (default: the run
# directory's) and guestPvc (synthetic-pvc), and metaDrop names a field to leave out; armArgArr holds extra watcher
# arguments. A passing ping is followed by the event watch, which the mock ends at once, so the watcher always stops
# before it arms. Its output is printed so that a failing test shows it.
RunArm() {
  typeset dir="${1:?}"; (($#)) && shift
  typeset pingStatus="${1:?}"; (($#)) && shift
  typeset outDir="${BATS_TMPDIR}/evidence/synthetic-run"
  rm -rf "${MOCK_DIR}/calls" "${MOCK_DIR}/timeout-calls" "${MOCK_DIR}/unexpected" "${MOCK_DIR}/bridge-env" \
    "${MOCK_DIR}/event-watch-pid" "${outDir}"
  mkdir -p -m 0700 "${outDir}"
  jq -n --arg outputDir "$(realpath -m "${outDir}")" --arg image "${metaImage-${SYNTHETIC_IMAGE}}" \
    --arg contract "${metaContract:-bash+guestfish-v2}" --arg dirId "${metaDirId-$(stat -L -c '%d:%i' -- "${outDir}")}" \
    --arg guestPvc "${metaGuestPvc-synthetic-pvc}" '{schema: 2, runId: "synthetic-run", outputDir: $outputDir,
    outputDirIdentity: $dirId, namespace: "synthetic-ns", vm: "synthetic-vm", launcherPod: "virt-launcher-synthetic",
    domain: "synthetic-ns_synthetic-vm", node: "synthetic-node", guestPvc: $guestPvc, diskTarget: "vda", memoryDumpPvc: "synthetic-memdump-pvc",
    recoveryImage: $image, recoveryImageContract: $contract} | del(.[$ARGS.positional[]])' \
    --args ${metaDrop:+"${metaDrop}"} > "${BATS_TMPDIR}/metadata.json"
  unset "${!BSOD_DET__@}"
  run env PATH="${MOCK_BIN}/arm:${MOCK_BIN}:${PATH}" TMPDIR="${BATS_TMPDIR}" MOCK_PING_STATUS="${pingStatus}" \
    BSOD_DET__TIMEOUT__ARMED=60 "$@" bash "${dir}/bsod-watcher.sh" --ns synthetic-ns --vm synthetic-vm --out "${outDir}" \
    --metadata "${BATS_TMPDIR}/metadata.json" --run-id synthetic-run --ready-file "${outDir}/watcher-ready" \
    "${armArgArr[@]}"
  printf '%s\n' "${output}"
  true
}

# AssertStoppedBeforeArming STAGE_ERROR [mocked|real]: the watcher exited 1 with that one preflight stage error, published no
# readiness (no --ready-file) and ran no unexpected command. With the mocked python3 (the default), the evidence summary writer
# ran last; with the real one, it wrote the evidence summary.
AssertStoppedBeforeArming() {
  [ "${status}" -eq 1 ]
  [ ! -e "${BATS_TMPDIR}/evidence/synthetic-run/watcher-ready" ]
  [ ! -e "${MOCK_DIR}/unexpected" ]
  [ "$(jq -sc 'map([.stage, .error])' "${BATS_TMPDIR}/evidence/synthetic-run/stage-errors.jsonl")" = "[[\"preflight\",\"${1:?}\"]]" ]
  if [[ "${2:-mocked}" == real ]]; then
    [ -s "${BATS_TMPDIR}/evidence/synthetic-run/evidence-summary.json" ]
  else
    [ "$(tail -n 1 "${MOCK_DIR}/calls" | cut -d ' ' -f 3)" = write-summary ]
  fi
  true
}

# AssertBridgePing DIR: the watcher pinged exactly once, as `python3 DIR/bridge--host-guest.py ping` within the 15 s bound, and
# the bridge got only its target variables BSOD_DET__NS, BSOD_DET__VM__NAME and BSOD_DET__POD__NAME.
AssertBridgePing() {
  typeset dir="${1:?}"; (($#)) && shift
  typeset pingCall="python3 ${dir}/bridge--host-guest.py ping"
  [ "$(grep ' ping$' "${MOCK_DIR}/timeout-calls")" = "--signal=TERM --kill-after=5 15 ${pingCall}" ]
  [ "$(grep -e '^bridge ' -e '^python3 .* ping$' "${MOCK_DIR}/calls")" = "${pingCall}"$'\n''bridge ping' ]
  [ "$(<"${MOCK_DIR}/bridge-env")" = \
    'BSOD_DET__NS=synthetic-ns BSOD_DET__POD__NAME=virt-launcher-synthetic BSOD_DET__VM__NAME=synthetic-vm' ]
  true
}

@test 'watcher response: the VM is stopped right after the dump monitor, with no event-log probe or wait' {
  RunResponse 0 CrashResponse paused
  [ "${status}" -eq 0 ]
  [ ! -e "${MOCK_DIR}/unexpected" ]
  # The only pause is the 10 s stabilization wait after the extraction: no event-log wait (formerly up to 600 s of probes into the
  # virt-launcher pod) comes between the dump monitor and the stop.
  [ "$(<"${MOCK_DIR}/result")" = 'status=0 end=10' ]
  [ "$(<"${MOCK_DIR}/clock")" = 'sleep 10 now=10' ]
  [ "$(head -n 3 "${MOCK_DIR}/calls")" = "$(printf '%s\n' 'CaptureCrashEvidence paused' WaitForDumpMonitor \
    'virtctl stop synthetic-vm -n synthetic-ns')" ]
  [ "$(cat "${MOCK_DIR}/calls" "${MOCK_DIR}/timeout-calls" | grep -c -i -e powershell -e evtx)" -eq 0 ]
  # The rest is StopVMAndRecover (see the recovery tests), which ends with the evidence summary.
  [ "$(tail -n 1 "${MOCK_DIR}/calls" | cut -d ' ' -f 1-3)" = "python3 ${MOCK_DIR}/host/reliability.py write-summary" ]
  [ ! -s "${MOCK_DIR}/out/stage-errors.jsonl" ]
  grep -q 'corroborated crash/freeze detected (domstate=paused)$' "${MOCK_DIR}/out/watcher.log"
}

@test 'watcher memory export: the dump downloads through --port-forward and only the export the run created is deleted' {
  typeset target="${MOCK_DIR}/out/.vm-memory.elf.tmp" downloadStatus=''
  typeset exportPath='/apis/export.kubevirt.io/v1beta1/namespaces/synthetic-ns/virtualmachineexports/bsod-memdump-synthetic-run'
  typeset downloadCall="virtctl vmexport download bsod-memdump-synthetic-run -n synthetic-ns --output ${target}"
  downloadCall+=' --format gzip --port-forward --insecure --keep-vme'
  for downloadStatus in 0 1; do
    echo "case: download exit status ${downloadStatus}"
    RunExport "${downloadStatus}" "${target}"
    [ "${status}" -eq "${downloadStatus}" ]
    [ ! -e "${MOCK_DIR}/unexpected" ]
    # In order: the run creates its own export of the memory-dump PVC, waits until it is Ready, downloads it once through the API
    # server (--port-forward) instead of the export Route, and then, whatever the download's outcome, deletes that export by name
    # with its UID as precondition. No other export on the PVC is listed or deleted. (Pauses of the progress loop are left out:
    # their number depends on when the background download ends.)
    [ "$(grep -v '^sleep ' "${MOCK_DIR}/calls")" = "$(printf '%s\n' 'oc --request-timeout=30s create -f - -o jsonpath={.metadata.uid}' \
      'oc --request-timeout=30s get virtualmachineexport bsod-memdump-synthetic-run -n synthetic-ns -o jsonpath={.status.phase}' \
      "${downloadCall}" "oc --request-timeout=30s delete -f - --raw ${exportPath}")" ]
    jq -e '. == {apiVersion: "export.kubevirt.io/v1beta1", kind: "VirtualMachineExport",
      metadata: {name: "bsod-memdump-synthetic-run", namespace: "synthetic-ns"},
      spec: {source: {apiGroup: "", kind: "PersistentVolumeClaim", name: "synthetic-memdump-pvc"}, ttlDuration: "12h"}}' \
      "${MOCK_DIR}/export-create.json" >/dev/null
    jq -e '. == {kind: "DeleteOptions", apiVersion: "v1", propagationPolicy: "Background", preconditions: {uid: "synthetic-uid"}}' \
      "${MOCK_DIR}/export-delete.json" >/dev/null
    grep -q '^deleted VirtualMachineExport bsod-memdump-synthetic-run (uid synthetic-uid)$' "${MOCK_DIR}/out/watcher.log"
    if ((downloadStatus == 0)); then
      [ ! -s "${MOCK_DIR}/out/stage-errors.jsonl" ]
      [ "$(<"${target}")" = 'synthetic dump' ]
    else
      [ "$(jq -sc 'map([.stage, .error])' "${MOCK_DIR}/out/stage-errors.jsonl")" = '[["memory","virtctl vmexport download failed"]]' ]
    fi
  done
}

@test 'watcher recovery: the evidence summary follows a successful extraction after the 10 s stabilization pause' {
  RunResponse 0 StopVMAndRecover
  [ "${status}" -eq 0 ]
  [ ! -e "${MOCK_DIR}/unexpected" ]
  # Ready at the first probe, so the only pause is the 10 s stabilization wait after the extraction.
  [ "$(<"${MOCK_DIR}/result")" = 'status=0 end=10' ]
  [ "$(<"${MOCK_DIR}/clock")" = 'sleep 10 now=10' ]
  [ "$(head -n 1 "${MOCK_DIR}/calls")" = 'virtctl stop synthetic-vm -n synthetic-ns' ]
  [ "$(grep -c '^oc ' "${MOCK_DIR}/calls")" -eq 3 ]
  # The extractor gets the run metadata within its 3600 s default bound; the archive it wrote passes the read-only check;
  # after the pause, the summary writer runs with the summary contract arguments.
  typeset archive="${MOCK_DIR}/out/guest-fs--crash-info--sda3.tgz"
  typeset -a summaryArgArr=(--out "${MOCK_DIR}/out" --stage-errors "${MOCK_DIR}/out/stage-errors.jsonl" --mode natural-rhov
    --vm synthetic-vm --namespace synthetic-ns --run-id synthetic-run --filename evidence-summary.json)
  [ "$(tail -n 4 "${MOCK_DIR}/calls")" = "$(printf '%s\n' "extract --metadata ${MOCK_DIR}/out/recovery-metadata.json" \
    "python3 ${MOCK_DIR}/host/reliability.py validate-artifact --type archive --path ${archive}" \
    'sleep 10' "python3 ${MOCK_DIR}/host/reliability.py write-summary ${summaryArgArr[*]}")" ]
  typeset extractCall="--signal=TERM --kill-after=5 3600 ${MOCK_DIR}/host/extract--guest-os--crash-info.sh"
  extractCall+=" --metadata ${MOCK_DIR}/out/recovery-metadata.json"
  grep -qxF -- "${extractCall}" "${MOCK_DIR}/timeout-calls"
  [ "$(grep -c -- '^--signal=TERM --kill-after=5 900 python3 ' "${MOCK_DIR}/timeout-calls")" -eq 2 ]
  [ ! -s "${MOCK_DIR}/out/stage-errors.jsonl" ]
  grep -q 'guest PVC synthetic-pvc Bound; starting the offline extraction$' "${MOCK_DIR}/out/watcher.log"
  grep -q 'extraction archive guest-fs--crash-info--sda3.tgz is complete$' "${MOCK_DIR}/out/watcher.log"
  grep -q 'waiting for recovery artifacts to stabilize\.\.\.$' "${MOCK_DIR}/out/watcher.log"
  # The extractor gets exactly the guestfs image preflight probed and recorded.
  [ "$(<"${MOCK_DIR}/extract-image")" = "${SYNTHETIC_IMAGE}" ]
}

@test 'watcher recovery: the extractor runs the recorded guestfs image, not another one from the environment' {
  # PrepareRun refuses a different BSOD_DET__GUEST_FS__CTR_IMG before arming (see the arming tests); this shows that the
  # extraction itself takes the recorded image even so.
  rm -f "${MOCK_DIR}/result" "${MOCK_DIR}/unexpected" "${MOCK_DIR}/extract-image"
  run env MOCK_EXTRACT_STATUS=0 MOCK_EXTRACT_ARCHIVE=complete MOCK_EXTRACT_SLEEP=0 \
    BSOD_DET__GUEST_FS__CTR_IMG="registry.test/other@sha256:$(printf '6%.0s' {1..64})" bash "${driver}" recovery StopVMAndRecover
  printf '%s\n' "${output}"
  [ "${status}" -eq 0 ]; [ ! -e "${MOCK_DIR}/unexpected" ]
  [ "$(<"${MOCK_DIR}/extract-image")" = "${SYNTHETIC_IMAGE}" ]
}

@test 'watcher recovery: the extractor gets the verified run directory identity, and a replaced run directory gets no extraction' {
  typeset approvedId='' message=''
  # The identity PrepareRun verified (set by the driver from the run directory it creates) reaches the extractor.
  RunResponse 0 StopVMAndRecover
  [ "${status}" -eq 0 ]; [ ! -e "${MOCK_DIR}/unexpected" ]
  [ "$(<"${MOCK_DIR}/extract-run-dir-id")" = "$(stat -L -c '%d:%i' -- "${MOCK_DIR}/out")" ]
  # The run directory replaced at its path before the stop (as when its mount went away or was replaced): the VM is still
  #   stopped, but the extractor never runs, and the watcher exits 1 without a stage error, the summary or the extraction
  #   line in the directory now at that path; the approved directory keeps what it held.
  rm -rf "${MOCK_DIR}/result" "${MOCK_DIR}/unexpected" "${MOCK_DIR}/extract-run-dir-id" "${MOCK_DIR}/out.approved"
  function ReplaceThenRecover () {
      mv -T -- "${outDir}" "${outDir}.approved"; mkdir -m 0700 -- "${outDir}"; StopVMAndRecover
  }
  export -f ReplaceThenRecover
  run env MOCK_EXTRACT_STATUS=0 MOCK_EXTRACT_ARCHIVE=complete MOCK_EXTRACT_SLEEP=0 bash "${driver}" recovery ReplaceThenRecover
  printf '%s\n' "${output}"
  approvedId="$(stat -L -c '%d:%i' -- "${MOCK_DIR}/out.approved")"
  message="bsod-watcher: ERROR: run directory ${MOCK_DIR}/out is not the directory preflight approved before the offline"
  message+=" extraction (identity $(stat -L -c '%d:%i' -- "${MOCK_DIR}/out"), approved ${approvedId}): the extraction does"
  message+=' not run and the watcher writes nothing more there'
  grep -qxF -- "${message}" <<<"${output}"
  grep -q '^status=1 ' "${MOCK_DIR}/result"; [ ! -e "${MOCK_DIR}/unexpected" ]
  [ "$(head -n 1 "${MOCK_DIR}/calls")" = 'virtctl stop synthetic-vm -n synthetic-ns' ]
  [ "$(grep -c -e '^extract ' -e ' reliability\.py ' "${MOCK_DIR}/calls")" -eq 0 ]; [ ! -e "${MOCK_DIR}/extract-run-dir-id" ]
  [ ! -e "${MOCK_DIR}/out/stage-errors.jsonl" ]; [ ! -e "${MOCK_DIR}/out/evidence-summary.json" ]
  if grep -q 'starting the offline extraction' "${MOCK_DIR}/out/watcher.log" 2>/dev/null; then false; fi
  [ -d "${MOCK_DIR}/out" ]; [ -z "$(ls -A "${MOCK_DIR}/out" | grep -v '^watcher\.log$')" ]
  [ -e "${MOCK_DIR}/out.approved/stage-errors.jsonl" ]; [ ! -s "${MOCK_DIR}/out.approved/stage-errors.jsonl" ]
}

@test 'watcher recovery: a run directory replaced during the extraction gets neither the archive check nor the summary' {
  typeset message=''
  rm -rf "${MOCK_DIR}/result" "${MOCK_DIR}/unexpected" "${MOCK_DIR}/out.approved"
  # The mock extractor writes a complete archive into the approved directory, then the path reaches an empty one.
  extractReplace=1 RunResponse 0 StopVMAndRecover
  message="bsod-watcher: ERROR: run directory ${MOCK_DIR}/out is not the directory preflight approved after the offline"
  message+=" extraction (identity $(stat -L -c '%d:%i' -- "${MOCK_DIR}/out"), approved"
  message+=" $(stat -L -c '%d:%i' -- "${MOCK_DIR}/out.approved")): its result (status 0) is neither checked nor recorded there"
  grep -qxF -- "${message}" <<<"${output}"
  grep -q '^status=1 ' "${MOCK_DIR}/result"; [ ! -e "${MOCK_DIR}/unexpected" ]
  [ "$(grep -c '^extract ' "${MOCK_DIR}/calls")" -eq 1 ]
  [ "$(grep -c ' reliability\.py ' "${MOCK_DIR}/calls")" -eq 0 ]
  [ -d "${MOCK_DIR}/out" ]; [ -z "$(ls -A "${MOCK_DIR}/out")" ]
  [ -f "${MOCK_DIR}/out.approved/guest-fs--crash-info--sda3.tgz" ]
}

@test 'watcher recovery: accepted legacy image settings are dropped at startup, so the extractor sees only the recorded image' {
  rm -f "${MOCK_DIR}/result" "${MOCK_DIR}/unexpected" "${MOCK_DIR}/extract-image" "${MOCK_DIR}/extract-legacy"
  # ValidateConfig (with the run directory as --out) and then StopVMAndRecover, in one watcher shell.
  function ValidateThenRecover () { cfgArr[out]="${outDir}"; ValidateConfig; StopVMAndRecover; }
  export -f ValidateThenRecover
  run env MOCK_EXTRACT_STATUS=0 MOCK_EXTRACT_ARCHIVE=complete MOCK_EXTRACT_SLEEP=0 BSOD_DET__TIMEOUT__ARMED=60 \
    BSOD_DET__GUEST_FS__CTR_IMG="${SYNTHETIC_IMAGE}" BSOD_DET__RECOVERY__IMAGE="${SYNTHETIC_IMAGE}" \
    BSOD_DET__GUESTFS__NTFS_IMAGE="${SYNTHETIC_IMAGE}" bash "${driver}" recovery ValidateThenRecover
  printf '%s\n' "${output}"
  grep -q '^status=0 ' "${MOCK_DIR}/result"
  [ "$(grep -c '^bsod-watcher: WARN: BSOD_DET__\(RECOVERY__IMAGE\|GUESTFS__NTFS_IMAGE\) is deprecated' <<<"${output}")" -eq 2 ]
  [ "$(<"${MOCK_DIR}/extract-image")" = "${SYNTHETIC_IMAGE}" ]
  [ "$(<"${MOCK_DIR}/extract-legacy")" = '<unset> <unset>' ]
  [ ! -e "${MOCK_DIR}/unexpected" ]
}

# AssertRecoveryStopped STATUS: the watcher exited with STATUS 1 after one extractor call and no unexpected command, still
# wrote the evidence summary, which therefore cannot report success, and recorded one stage error, of stage `recovery`, whose
# text goes to recoveryError.
AssertRecoveryStopped() {
  typeset -g recoveryError=''
  [ "${1:?}" -eq 1 ]
  [ ! -e "${MOCK_DIR}/unexpected" ]
  grep -q '^status=1 end=[0-9]*$' "${MOCK_DIR}/result"
  [ "$(grep -c '^extract ' "${MOCK_DIR}/calls")" -eq 1 ]
  [ "$(tail -n 1 "${MOCK_DIR}/calls" | cut -d ' ' -f 1-3)" = "python3 ${MOCK_DIR}/host/reliability.py write-summary" ]
  [ "$(jq -sc 'map(.stage)' "${MOCK_DIR}/out/stage-errors.jsonl")" = '["recovery"]' ]
  recoveryError="$(jq -r .error "${MOCK_DIR}/out/stage-errors.jsonl")"
}

# AssertRecoveryFailed STATUS MESSAGE [SECONDS [START]]: as AssertRecoveryStopped, with MESSAGE as the error and without the
# stabilization pause, its only fake time being the START (default 0) the stop request took and the SECONDS (default 0) the
# extractor call took (RunResponse stopSeconds and extractSeconds).
AssertRecoveryFailed() {
  typeset -i took="${3:-0}" start="${4:-0}"
  typeset clock=''
  ((! start)) || clock="stop +${start} now=${start}"
  ((! took)) || clock+="${clock:+$'\n'}extract +${took} now=$((start + took))"
  AssertRecoveryStopped "${1:?}"
  [ "${recoveryError}" = "${2:?}" ]
  [ "$(<"${MOCK_DIR}/result")" = "status=1 end=$((start + took))" ]
  if [[ -n "${clock}" ]]; then [ "$(<"${MOCK_DIR}/clock")" = "${clock}" ]; else [ ! -s "${MOCK_DIR}/clock" ]; fi
}

@test 'watcher recovery: a failed extractor skips the pause, records its status, not a timeout, and still gets the evidence summary' {
  RunResponse 1 StopVMAndRecover
  AssertRecoveryFailed "${status}" 'offline extraction failed with status 1 after 0s (see watcher.log)'
  [ "$(grep -c '^python3 ' "${MOCK_DIR}/calls")" -eq 1 ]
  # The extractor's own output is in the watcher.log the stage error points to.
  grep -q '^mock extractor: exiting with status 1$' "${MOCK_DIR}/out/watcher.log"
}

@test 'watcher recovery: only status 124 or 137 once BSOD_DET__TIMEOUT__RECOVERY has elapsed notes that the deadline may have expired' {
  # Each mock extractor exits at once with the status, and its call is taken to last the given fake seconds, after a stop
  # request that took the given start seconds, under the default 3600 s bound (no real timeout fires). Status 1 or 3 gets
  # no deadline note, not even once the bound has elapsed; 124 (as from the extractor's own 900 s archive check) and 137
  # (killed for another reason) before the bound did not come from it, also when the extraction starts late on the
  # watcher's clock. 124 or 137 at or after the bound, the statuses RunTimed returns there, only get the note that the
  # deadline may have expired: these synthetic ones show that the watcher cannot tell them from a real deadline (see the
  # next test).
  typeset item='' caseStatus='' caseSeconds='' caseStart='' message=''
  typeset deadlineText='3600s BSOD_DET__TIMEOUT__RECOVERY deadline'
  typeset -a caseArr=(
    '1|0|0|offline extraction failed with status 1 after 0s (see watcher.log)'
    '1|3600|0|offline extraction failed with status 1 after 3600s (see watcher.log)'
    '3|120|0|offline extraction failed with status 3 after 120s (see watcher.log)'
    "124|900|0|offline extraction failed with status 124 after 900s, before the ${deadlineText} (see watcher.log)"
    "124|900|5000|offline extraction failed with status 124 after 900s, before the ${deadlineText} (see watcher.log)"
    "124|3599|0|offline extraction failed with status 124 after 3599s, before the ${deadlineText} (see watcher.log)"
    "137|60|0|offline extraction failed with status 137 after 60s, before the ${deadlineText} (see watcher.log)"
    "124|3600|0|offline extraction failed with status 124 after 3600s; the ${deadlineText} may have expired (see watcher.log)"
    "137|3605|5000|offline extraction failed with status 137 after 3605s; the ${deadlineText} may have expired (see watcher.log)"
  )
  for item in "${caseArr[@]}"; do
    IFS='|' read -r caseStatus caseSeconds caseStart message <<<"${item}"
    echo "case: status ${caseStatus} after ${caseSeconds} s, started at ${caseStart} s"
    stopSeconds="${caseStart}" extractSeconds="${caseSeconds}" RunResponse "${caseStatus}" StopVMAndRecover
    AssertRecoveryFailed "${status}" "${message}" "${caseSeconds}" "${caseStart}"
    grep -q "^mock extractor: exiting with status ${caseStatus}\$" "${MOCK_DIR}/out/watcher.log"
    grep -qF -- "ERROR [recovery]: ${message}" "${MOCK_DIR}/out/watcher.log"
  done
}

@test 'watcher recovery: on the real clock, a real BSOD_DET__TIMEOUT__RECOVERY deadline gets the note and other failures do not' {
  # No fake time: the watcher's own SECONDS measurement and the real timeout(1). A mock extractor that outlasts a 1 s bound
  # gets TERM (status 124) or, ignoring TERM, KILL 5 s later (137); whole seconds measured on the real clock are more than
  # the real time minus 1, so they reach the bound (1 s, or 6 s with the grace). One that exits at once with its own 124
  # (as from its archive check) or with 1, under the default 3600 s bound, gets no deadline note.
  typeset item='' caseTerm='' caseExit='' caseTimeout='' caseSleep='' caseStatus='' caseNote='' pattern=''
  typeset -i started=0 minimum=0
  typeset -a caseArr=(
    'exit|0|1|30|124|1|; the 1s BSOD_DET__TIMEOUT__RECOVERY deadline may have expired'
    'ignore|0|1|30|137|6|; the 1s BSOD_DET__TIMEOUT__RECOVERY deadline may have expired'
    'exit|124||0|124|0|, before the 3600s BSOD_DET__TIMEOUT__RECOVERY deadline'
    'exit|1||0|1|0|'
  )
  for item in "${caseArr[@]}"; do
    IFS='|' read -r caseTerm caseExit caseTimeout caseSleep caseStatus minimum caseNote <<<"${item}"
    echo "case: extractor exit ${caseExit}, TERM ${caseTerm}, bound ${caseTimeout:-3600} s, sleep ${caseSleep} s"
    started=SECONDS
    realClock=1 recoveryTimeout="${caseTimeout}" extractSleep="${caseSleep}" extractTerm="${caseTerm}" \
      RunResponse "${caseExit}" StopVMAndRecover
    AssertRecoveryStopped "${status}"
    pattern="^offline extraction failed with status ${caseStatus} after ([0-9]+)s${caseNote} \(see watcher\.log\)$"
    [[ "${recoveryError}" =~ ${pattern} ]]
    # At least the bound (with the grace) when it was reached, at most the real time of the run, never the extractor's 30 s.
    ((BASH_REMATCH[1] >= minimum && BASH_REMATCH[1] <= SECONDS - started + 1))
    [ "$((SECONDS - started))" -lt 15 ]
    [ ! -s "${MOCK_DIR}/clock" ]
    [ "$(grep -c '^python3 ' "${MOCK_DIR}/calls")" -eq 1 ]
    grep -qF -- "--signal=TERM --kill-after=5 ${caseTimeout:-3600} ${MOCK_DIR}/host/extract--guest-os--crash-info.sh" \
      "${MOCK_DIR}/timeout-calls"
    if ((caseSleep)); then
      [ "$(grep -c '^mock extractor: exiting' "${MOCK_DIR}/out/watcher.log" || true)" -eq 0 ]
    else
      grep -q "^mock extractor: exiting with status ${caseExit}\$" "${MOCK_DIR}/out/watcher.log"
    fi
  done
}

@test 'watcher recovery: success without one complete new archive is a failure, and the rejected file is kept' {
  typeset archive="${MOCK_DIR}/out/guest-fs--crash-info--sda3.tgz" item='' message=''
  typeset -a caseArr=(
    'none|offline extraction wrote 0 new guest-fs--crash-info archives, expected 1'
    'two|offline extraction wrote 2 new guest-fs--crash-info archives, expected 1'
    'partial|extraction archive guest-fs--crash-info--sda3.tgz failed the read-only check (status 1): '
    'corrupt|extraction archive guest-fs--crash-info--sda3.tgz failed the read-only check (status 1): '
    'stale|offline extraction wrote 0 new guest-fs--crash-info archives, expected 1'
  )
  for item in "${caseArr[@]}"; do
    echo "case: ${item%%|*}"
    rm -f "${MOCK_DIR}/out"/guest-fs--crash-info--*.tgz
    extractArchive="${item%%|*}"
    if [[ "${extractArchive}" == stale ]]; then
      # A complete archive left by an earlier extraction does not count for this one, which writes none.
      extractArchive=complete RunResponse 0 StopVMAndRecover
      touch -d '1 hour ago' "${archive}"
      extractArchive=none
    fi
    RunResponse 0 StopVMAndRecover
    message="${item#*|}"
    if [[ "${message}" == *': ' ]]; then
      [ "${status}" -eq 1 ]
      [ "$(jq -sc 'map(.stage)' "${MOCK_DIR}/out/stage-errors.jsonl")" = '["recovery"]' ]
      jq -e --arg m "${message}" '.error | startswith($m) and contains("archive[")' \
        "${MOCK_DIR}/out/stage-errors.jsonl" >/dev/null
      [ ! -e "${MOCK_DIR}/unexpected" ]; [ ! -s "${MOCK_DIR}/clock" ]
    else
      AssertRecoveryFailed "${status}" "${message}"
    fi
    # Nothing the extractor or an earlier run wrote is deleted.
    if [[ "${item%%|*}" != none ]]; then [ -s "${archive}" ]; fi
  done
}

@test 'watcher watch: a capture decision completed before the armed deadline starts the response' {
  RunWatch 0 0
  AssertWatchResult respond paused 0 0
  # Decided at fake second 5 and done at 59, the last second before the deadline: still a response.
  RunWatch 54 0
  AssertWatchResult respond paused 54 0
}

@test 'watcher watch: a capture decision completed at or after the armed deadline expires the watch without a response' {
  typeset -i delay=0
  # The crash decision itself ends at the deadline (60) or after it (65), though the crash was seen before it.
  for delay in 55 60; do
    RunWatch "${delay}" 0
    AssertWatchResult expired '' "${delay}" 0
  done
  # The decision ends in time (fake second 5), but stopping the event watch reaches the deadline: no response either, because the
  # deadline is checked after that step, right before the response.
  for delay in 55 60; do
    RunWatch 0 "${delay}"
    AssertWatchResult expired '' 0 "${delay}"
  done
}

@test 'watcher CLI: --help prints the usage, accepts --no-restart and leaves unrelated file.0x files alone' {
  # An exit-time scan for guestfish caches (file.0x*) would reach either sentinel: one directly under /tmp, where TMPDIR points too
  # (--help itself exits before the watcher creates any temporary directory), and one in the source tree of the watcher copy (see
  # setup), which a scan relative to the script would cover.
  typeset -a sentinelArr=()
  sentinelDir="$(mktemp -d /tmp/bsod-watcher-sentinel.XXXXXX)"
  sentinelArr=("${sentinelDir}/file.0x-unrelated" "${BATS_TMPDIR}/app/src/x/file.0x-unrelated")
  mkdir -p "${sentinelArr[1]%/*}"
  printf 'keep this unrelated file\n' | tee "${sentinelArr[@]}" >/dev/null
  RunCli TMPDIR="${sentinelDir}" bash "${appWatcher}" --no-restart --help
  [ "${status}" -eq 0 ]
  [ "$(grep -c '^usage: bsod-watcher\.sh --ns NS --vm VM --out EVIDENCE_MOUNT_OR_RUN_DIR ' <<<"${output}")" -eq 1 ]
  grep -q '^bsod-watcher: WARN: --no-restart is deprecated and has no effect' <<<"${output}"
  [ "$(<"${sentinelArr[0]}")" = 'keep this unrelated file' ]
  [ "$(<"${sentinelArr[1]}")" = 'keep this unrelated file' ]
  AssertNoMockCalls
}

@test 'watcher CLI: an unknown argument fails with status 1' {
  typeset arg=''
  for arg in --no-such-option --intentional; do
    RunCli bash "${appWatcher}" "${arg}"
    [ "${status}" -eq 1 ]
    grep -qxF "bsod-watcher: ERROR: unknown argument: ${arg}" <<<"${output}"
    AssertNoMockCalls
  done
}

@test 'watcher startup: a timeout or count of more than 9 digits stops the watcher before preflight' {
  # 2^64 passes a digits-only check but wraps to 0 in Bash arithmetic, which would end the watch at once; checked as text.
  typeset dir="${BATS_TMPDIR}/bounds/src/scripts/host" value=''
  MakeWatcherCopy "${dir}" bridge
  for value in 18446744073709551616 1000000000; do
    rm -rf "${MOCK_DIR}/calls" "${MOCK_DIR}/timeout-calls" "${MOCK_DIR}/unexpected"
    unset "${!BSOD_DET__@}"
    run env PATH="${MOCK_BIN}/arm:${MOCK_BIN}:${PATH}" TMPDIR="${BATS_TMPDIR}" BSOD_DET__TIMEOUT__ARMED="${value}" \
      bash "${dir}/bsod-watcher.sh" --ns synthetic-ns --vm synthetic-vm --out "${BATS_TMPDIR}/evidence"
    printf '%s\n' "${output}"
    [ "${status}" -eq 1 ]
    grep -qxF 'bsod-watcher: ERROR: all timeout/count values must be positive integers of at most 9 digits' <<<"${output}"
    AssertNoMockCalls
    [ ! -e "${BATS_TMPDIR}/evidence" ]
  done
  # Nine digits pass ValidateConfig: the watcher goes on to its preflight, here the stand-in that must not run.
  rm -rf "${MOCK_DIR}/calls" "${MOCK_DIR}/timeout-calls" "${MOCK_DIR}/unexpected"
  mkdir "${BATS_TMPDIR}/evidence"
  run env PATH="${MOCK_BIN}/arm:${MOCK_BIN}:${PATH}" TMPDIR="${BATS_TMPDIR}" BSOD_DET__TIMEOUT__ARMED=999999999 \
    bash "${dir}/bsod-watcher.sh" --ns synthetic-ns --vm synthetic-vm --out "${BATS_TMPDIR}/evidence"
  printf '%s\n' "${output}"
  if grep -qF 'must be positive integers' <<<"${output}"; then false; fi
  grep -q '^preflight-rhov\.sh ' "${MOCK_DIR}/calls"
}

@test 'watcher startup: without bridge--host-guest.py next to it, the watcher stops with a clear error before preflight' {
  typeset dir="${BATS_TMPDIR}/no-bridge/src/scripts/host"
  typeset missingError="bsod-watcher: ERROR: required helper missing: ${dir}/bridge--host-guest.py"
  missingError+=' (the watcher reaches the guest only through it)'
  MakeWatcherCopy "${dir}"
  rm -rf "${MOCK_DIR}/calls" "${MOCK_DIR}/timeout-calls" "${MOCK_DIR}/unexpected"
  # Normal startup, which would run preflight-rhov.sh into a new run directory under --out.
  unset "${!BSOD_DET__@}"
  run env PATH="${MOCK_BIN}/arm:${MOCK_BIN}:${PATH}" TMPDIR="${BATS_TMPDIR}" BSOD_DET__TIMEOUT__ARMED=60 \
    bash "${dir}/bsod-watcher.sh" --ns synthetic-ns --vm synthetic-vm --out "${BATS_TMPDIR}/evidence"
  printf '%s\n' "${output}"
  [ "${status}" -eq 1 ]
  grep -qxF "${missingError}" <<<"${output}"
  # Nothing ran (no preflight, oc, virtctl, python3 or timeout(1)) and no run directory was created.
  AssertNoMockCalls
  [ ! -e "${BATS_TMPDIR}/evidence" ]
  # --help still works without the bridge.
  RunCli bash "${dir}/bsod-watcher.sh" --help
  [ "${status}" -eq 0 ]
  [ "$(grep -c '^usage: bsod-watcher\.sh ' <<<"${output}")" -eq 1 ]
  AssertNoMockCalls
}

@test 'watcher arming: the ping runs the sibling bridge--host-guest.py with BSOD_DET__NS, BSOD_DET__VM__NAME and BSOD_DET__POD__NAME' {
  typeset dir="${BATS_TMPDIR}/bridge/src/scripts/host"
  MakeWatcherCopy "${dir}" bridge
  RunArm "${dir}" 0
  # The ping passed; the event watch, which the mock ends at once, then stops the watcher before it arms.
  AssertStoppedBeforeArming 'event watcher exited before arming'
  AssertBridgePing "${dir}"
  [ "$(grep -c '^oc --request-timeout=60s get events ' "${MOCK_DIR}/calls")" -eq 1 ]
}

@test 'watcher arming: the recorded guestfs image must be pinned, current and the only one given, or the watcher stops first' {
  typeset dir="${BATS_TMPDIR}/image/src/scripts/host" outDir="${BATS_TMPDIR}/evidence/synthetic-run" item='' message=''
  typeset other=''; other="registry.test/other@sha256:$(printf '7%.0s' {1..64})"
  typeset fresh='start a fresh run, whose preflight-rhov.sh probes and records the guestfs image in a new run directory (bsod-runner.sh, or bsod-watcher.sh without --metadata)'
  typeset probeHint='it named only the image preflight probed, never the one the offline extraction ran'
  MakeWatcherCopy "${dir}" bridge
  # <metadata field=value, metaDrop=field, BSOD_DET__ variable=value or --option=value>|<error after "bsod-watcher: ERROR: ">
  typeset -a caseArr=(
    # Metadata that does not record the extraction image cannot arm the run: refused, never upgraded or completed.
    "metaContract=bash+guestfish-v1|preflight metadata ${BATS_TMPDIR}/metadata.json has recoveryImageContract bash+guestfish-v1, not bash+guestfish-v2: its recoveryImage is only an image an earlier preflight probed, not the one validated for the offline extraction, so it cannot arm this run; ${fresh}"
    "metaDrop=recoveryImageContract|missing or invalid \`.recoveryImageContract\` in preflight metadata ${BATS_TMPDIR}/metadata.json: it was not written by a preflight that records the guestfs image of the offline extraction (recoveryImageContract bash+guestfish-v2), so it cannot arm this run; ${fresh}"
    "metaImage=|missing or invalid \`.recoveryImage\` in preflight metadata ${BATS_TMPDIR}/metadata.json"
    "metaDrop=recoveryImage|missing or invalid \`.recoveryImage\` in preflight metadata ${BATS_TMPDIR}/metadata.json"
    "metaImage=registry.test/guestfs:synthetic|preflight metadata .recoveryImage is not digest-pinned: registry.test/guestfs:synthetic"
    "BSOD_DET__GUEST_FS__CTR_IMG=${other}|BSOD_DET__GUEST_FS__CTR_IMG ${other} differs from the guestfs image preflight probed: ${SYNTHETIC_IMAGE}"
    "--guestfs-image=${other}|--guestfs-image ${other} differs from the guestfs image preflight probed: ${SYNTHETIC_IMAGE}"
    # A legacy setting alone is never taken for the image, not even when it names the recorded one.
    "--recovery-image=${SYNTHETIC_IMAGE}|--recovery-image is deprecated and no longer selects an image (${probeHint}), so it is not used as the guestfs image: ${SYNTHETIC_IMAGE}; give the digest-pinned image to probe and to extract with as --guestfs-image or BSOD_DET__GUEST_FS__CTR_IMG, or drop --recovery-image (the image is then the one recorded in --metadata, or the pinned default for a new preflight)"
    "BSOD_DET__RECOVERY__IMAGE=${other}|BSOD_DET__RECOVERY__IMAGE is deprecated and no longer selects an image (${probeHint})"
    "BSOD_DET__GUESTFS__NTFS_IMAGE=${other}|BSOD_DET__GUESTFS__NTFS_IMAGE is deprecated and no longer selects an image (the offline extraction no longer reads it)"
    "BSOD_DET__GUEST_FS__CTR_IMG=registry.test/guestfs:latest|the guestfs image must be digest-pinned (IMAGE[:TAG]@sha256:<64 hex digits>): registry.test/guestfs:latest"
    "--guestfs-image=registry.test/guestfs:latest|the guestfs image must be digest-pinned (IMAGE[:TAG]@sha256:<64 hex digits>): registry.test/guestfs:latest"
  )
  for item in "${caseArr[@]}"; do
    echo "case: ${item%%|*}"
    message="${item#*|}"; item="${item%%|*}"
    armArgArr=()
    case "${item}" in
      (metaContract=*) metaContract="${item#*=}" RunArm "${dir}" 0;;
      (metaImage=*) metaImage="${item#*=}" RunArm "${dir}" 0;;
      (metaDrop=*) metaDrop="${item#*=}" RunArm "${dir}" 0;;
      (--*=*) armArgArr=("${item%%=*}" "${item#*=}"); RunArm "${dir}" 0;;
      (*) RunArm "${dir}" 0 "${item}";;
    esac
    [ "${status}" -eq 1 ]
    grep -qF "bsod-watcher: ERROR: ${message}" <<<"${output}"
    # Stopped while reading the run: no ping, event watch or other mocked call, no run file written in the run directory
    #   preflight left, and the metadata is left as it was.
    [ ! -e "${MOCK_DIR}/calls" ]; [ ! -e "${MOCK_DIR}/unexpected" ]; [ -d "${outDir}" ]; [ -z "$(ls -A "${outDir}")" ]
  done
  # Refused v1 or contract-less metadata is neither upgraded nor completed in place: the same contract (or none), the same
  #   image and nothing else.
  metaContract=bash+guestfish-v1 RunArm "${dir}" 0
  [ "${status}" -eq 1 ]
  [ "$(jq -c '[.recoveryImageContract, .recoveryImage, length]' "${BATS_TMPDIR}/metadata.json")" = \
    "$(jq -nc --arg image "${SYNTHETIC_IMAGE}" '["bash+guestfish-v1", $image, 14]')" ]
  metaDrop=recoveryImageContract RunArm "${dir}" 0
  [ "${status}" -eq 1 ]
  [ "$(jq -c '[.recoveryImageContract, .recoveryImage, length]' "${BATS_TMPDIR}/metadata.json")" = \
    "$(jq -nc --arg image "${SYNTHETIC_IMAGE}" '[null, $image, 13]')" ]
  # The given image once, or a legacy setting next to the same given image (with a warning), is accepted: the watcher goes
  #   on to ping and the event watch. An empty legacy setting counts as unset.
  for item in "BSOD_DET__GUEST_FS__CTR_IMG=${SYNTHETIC_IMAGE}" "--guestfs-image=${SYNTHETIC_IMAGE}" \
      "--recovery-image=${SYNTHETIC_IMAGE} --guestfs-image=${SYNTHETIC_IMAGE}" \
      "BSOD_DET__RECOVERY__IMAGE=${SYNTHETIC_IMAGE} BSOD_DET__GUEST_FS__CTR_IMG=${SYNTHETIC_IMAGE}" \
      "BSOD_DET__GUESTFS__NTFS_IMAGE=${SYNTHETIC_IMAGE} --guestfs-image=${SYNTHETIC_IMAGE}" BSOD_DET__GUESTFS__NTFS_IMAGE=; do
    echo "case: ${item}"
    typeset -a envArr=() wordArr=()
    armArgArr=()
    read -ra wordArr <<<"${item}"
    for message in "${wordArr[@]}"; do
      if [[ "${message}" == --* ]]; then armArgArr+=("${message%%=*}" "${message#*=}"); else envArr+=("${message}"); fi
    done
    RunArm "${dir}" 0 "${envArr[@]}"
    AssertStoppedBeforeArming 'event watcher exited before arming'
    if [[ "${item}" == *RECOVERY__IMAGE=?* || "${item}" == *--recovery-image* || "${item}" == *NTFS_IMAGE=?* ]]; then
      [ "$(grep -c '^bsod-watcher: WARN: .* is deprecated and no longer selects an image; it names the same image as --guestfs-image or BSOD_DET__GUEST_FS__CTR_IMG, so it is accepted; drop it' <<<"${output}")" -eq 1 ]
    else
      [[ "${output}" != *'is deprecated'* ]]
    fi
  done
  armArgArr=()
}

@test 'watcher arming: metadata without the approved run directory identity, or for another directory, stops the watcher first' {
  typeset dir="${BATS_TMPDIR}/identity/src/scripts/host" outDir="${BATS_TMPDIR}/evidence/synthetic-run" item='' message=''
  typeset realOut=''
  MakeWatcherCopy "${dir}" bridge
  # <metaDrop=field or metaDirId=value>|<error after "bsod-watcher: ERROR: "> (RUN_DIR_ID stands for the run directory's)
  typeset -a caseArr=(
    "metaDrop=outputDirIdentity|missing or invalid \`.outputDirIdentity\` in preflight metadata ${BATS_TMPDIR}/metadata.json: it was not written by a preflight that records the identity of the run directory it approved, so it cannot arm this run; start a fresh run, whose preflight-rhov.sh records it (bsod-runner.sh, or bsod-watcher.sh without --metadata)"
    "metaDirId=|missing or invalid \`.outputDirIdentity\` in preflight metadata ${BATS_TMPDIR}/metadata.json"
    'metaDirId=run-directory|preflight metadata .outputDirIdentity is not <device>:<inode>: run-directory'
    'metaDirId=1:2|is not the directory preflight approved when the watcher read its metadata (identity RUN_DIR_ID, approved 1:2): nothing is written there and the watcher does not arm'
  )
  for item in "${caseArr[@]}"; do
    echo "case: ${item%%|*}"
    message="${item#*|}"; item="${item%%|*}"
    armArgArr=()
    case "${item}" in
      (metaDrop=*) metaDrop="${item#*=}" RunArm "${dir}" 0;;
      (metaDirId=*) metaDirId="${item#*=}" RunArm "${dir}" 0;;
    esac
    realOut="$(realpath -m "${outDir}")"
    message="${message//RUN_DIR_ID/$(stat -L -c '%d:%i' -- "${outDir}")}"
    [[ "${item}" != metaDirId=1:2 ]] || message="run directory ${realOut} ${message}"
    [ "${status}" -eq 1 ]
    grep -qF "bsod-watcher: ERROR: ${message}" <<<"${output}"
    # Stopped while reading the run: no ping, event watch or other mocked call and no run file in the run directory.
    [ ! -e "${MOCK_DIR}/calls" ]; [ ! -e "${MOCK_DIR}/unexpected" ]; [ -d "${outDir}" ]; [ -z "$(ls -A "${outDir}")" ]
  done
  # The metadata of a run directory that was moved away, with an empty directory now at its path, is refused likewise.
  armArgArr=()
  rm -rf "${BATS_TMPDIR}/approved-run"; mkdir -m 0700 "${BATS_TMPDIR}/approved-run"
  metaDirId="$(stat -L -c '%d:%i' -- "${BATS_TMPDIR}/approved-run")" RunArm "${dir}" 0
  [ "${status}" -eq 1 ]
  grep -qF "is not the directory preflight approved when the watcher read its metadata (identity $(stat -L -c '%d:%i' -- "${outDir}"), approved $(stat -L -c '%d:%i' -- "${BATS_TMPDIR}/approved-run")): nothing is written there and the watcher does not arm" <<<"${output}"
  [ ! -e "${MOCK_DIR}/calls" ]; [ -d "${outDir}" ]; [ -z "$(ls -A "${outDir}")" ]
}

@test 'watcher arming: metadata without a valid guest PVC stops the watcher before arming, so the VM is never stopped' {
  typeset dir="${BATS_TMPDIR}/guest-pvc/src/scripts/host" outDir="${BATS_TMPDIR}/evidence/synthetic-run" item=''
  typeset message="missing or invalid \`.guestPvc\` in preflight metadata ${BATS_TMPDIR}/metadata.json: the offline extraction needs the guest PVC, so this run cannot arm"
  MakeWatcherCopy "${dir}" bridge
  # Left out, empty, or not one line: the offline extraction could not name its PVC, so nothing runs (no ping, event
  #   watch, VM stop or run file) instead of the watcher stopping the VM and failing afterwards.
  for item in drop empty two-lines; do
    echo "case: ${item}"
    armArgArr=()
    case "${item}" in
      (drop) metaDrop=guestPvc RunArm "${dir}" 0;;
      (empty) metaGuestPvc='' RunArm "${dir}" 0;;
      (two-lines) metaGuestPvc=$'synthetic-pvc\nother-pvc' RunArm "${dir}" 0;;
    esac
    [ "${status}" -eq 1 ]
    grep -qF "bsod-watcher: ERROR: ${message}" <<<"${output}"
    [ ! -e "${MOCK_DIR}/calls" ]; [ ! -e "${MOCK_DIR}/unexpected" ]; [ -d "${outDir}" ]; [ -z "$(ls -A "${outDir}")" ]
  done
  # The recorded guest PVC (the RunArm default) arms as before: the watcher reaches its ping and event watch.
  RunArm "${dir}" 0
  AssertStoppedBeforeArming 'event watcher exited before arming'
}

@test 'watcher arming: a guest PVC name preflight-rhov.sh would refuse stops the watcher before arming; names it accepts still arm' {
  typeset dir="${BATS_TMPDIR}/guest-pvc-name/src/scripts/host" outDir="${BATS_TMPDIR}/evidence/synthetic-run" name='' pattern=''
  typeset long=''; long="a$(printf 'b%.0s' {1..68})c"
  MakeWatcherCopy "${dir}" bridge
  # The name rule is preflight's ValidName, read from preflight-rhov.sh itself: the watcher's guard uses that exact pattern, and
  #   each case below is classified by it, so the watcher refuses the names preflight refuses and adds no length or other rule.
  pattern="$(sed -nE 's/^ *\[\[ "\$\{value\}" =~ (.+) \]\] \|\| Die "\$\{label\} .* is not a valid Kubernetes DNS label"$/\1/p' \
    "${REPO_ROOT}/src/scripts/host/preflight-rhov.sh")"
  [ "${pattern}" = '^[a-z0-9]([-a-z0-9]*[a-z0-9])?$' ]
  [ "$(grep -cF "[[ \"\${metaArr[guestPvc]}\" =~ ${pattern} ]] ||" "${REPO_ROOT}/src/scripts/host/bsod-watcher.sh")" -eq 1 ]
  # Benign malformed names, as in hand-written metadata: nothing runs (no ping, event watch, VM stop or run file) and no
  #   readiness is published, instead of the watcher stopping the VM and failing at the guest PVC probe afterwards. The
  #   message shows the name shell-quoted, so the tab arrives escaped.
  for name in Bad_Name Synthetic-PVC -synthetic synthetic- synthetic.pvc 'synthetic pvc' synthetic/pvc $'synthetic\tpvc'; do
    echo "refused: ${name}"
    [[ ! "${name}" =~ ${pattern} ]]
    armArgArr=()
    metaGuestPvc="${name}" RunArm "${dir}" 0
    [ "${status}" -eq 1 ]
    grep -qxF "bsod-watcher: ERROR: invalid \`.guestPvc\` in preflight metadata ${BATS_TMPDIR}/metadata.json: guest-PVC ${name@Q} is not a valid Kubernetes DNS label (as preflight-rhov.sh requires), so this run cannot arm" <<<"${output}"
    [ ! -e "${MOCK_DIR}/calls" ]; [ ! -e "${MOCK_DIR}/timeout-calls" ]; [ ! -e "${MOCK_DIR}/unexpected" ]
    [ -d "${outDir}" ]; [ -z "$(ls -A "${outDir}")" ]
  done
  # Names preflight accepts, one of them longer than 63 characters (preflight sets no length limit), arm as before: the watcher
  #   reaches its ping and event watch.
  for name in synthetic-pvc a 0 pvc-0-a "${long}"; do
    echo "accepted: ${name}"
    [[ "${name}" =~ ${pattern} ]]
    armArgArr=()
    metaGuestPvc="${name}" RunArm "${dir}" 0
    AssertStoppedBeforeArming 'event watcher exited before arming'
  done
}

@test 'watcher startup: legacy, unpinned or conflicting image settings stop a standalone watcher before preflight' {
  typeset dir="${BATS_TMPDIR}/standalone/src/scripts/host" item='' other=''
  other="registry.test/other@sha256:$(printf '8%.0s' {1..64})"
  MakeWatcherCopy "${dir}" bridge
  # <NAME=value...> [-- watcher arguments]|<error after "bsod-watcher: ERROR: ">
  typeset -a caseArr=(
    "BSOD_DET__RECOVERY__IMAGE=${other}|BSOD_DET__RECOVERY__IMAGE is deprecated and no longer selects an image"
    "BSOD_DET__GUESTFS__NTFS_IMAGE=${other}|BSOD_DET__GUESTFS__NTFS_IMAGE is deprecated and no longer selects an image"
    "BSOD_DET__TIMEOUT__ARMED=60 -- --recovery-image ${other}|--recovery-image is deprecated and no longer selects an image"
    "BSOD_DET__GUEST_FS__CTR_IMG=${SYNTHETIC_IMAGE} -- --recovery-image ${other}|--recovery-image ${other} differs from the guestfs image ${SYNTHETIC_IMAGE} (--guestfs-image or BSOD_DET__GUEST_FS__CTR_IMG)"
    "BSOD_DET__RECOVERY__IMAGE=${other} -- --guestfs-image ${SYNTHETIC_IMAGE}|BSOD_DET__RECOVERY__IMAGE ${other} differs from the guestfs image ${SYNTHETIC_IMAGE}"
    'BSOD_DET__GUEST_FS__CTR_IMG=registry.test/guestfs|the guestfs image must be digest-pinned'
    "BSOD_DET__GUEST_FS__CTR_IMG=${SYNTHETIC_IMAGE} -- --guestfs-image ${other}|--guestfs-image ${other} differs from BSOD_DET__GUEST_FS__CTR_IMG ${SYNTHETIC_IMAGE}"
  )
  typeset -a envArr=() argArr=()
  for item in "${caseArr[@]}"; do
    echo "case: ${item%%|*}"
    read -ra envArr <<<"${item%%|*}"; argArr=()
    if [[ " ${envArr[*]} " == *' -- '* ]]; then
      argArr=("${envArr[@]:2}"); envArr=("${envArr[0]}")
    fi
    rm -rf "${MOCK_DIR}/calls" "${MOCK_DIR}/timeout-calls" "${MOCK_DIR}/unexpected" "${BATS_TMPDIR}/evidence"
    unset "${!BSOD_DET__@}"
    # Without --metadata the watcher would create a run directory under --out and run preflight (a stand-in that must not run).
    run env PATH="${MOCK_BIN}/arm:${MOCK_BIN}:${PATH}" TMPDIR="${BATS_TMPDIR}" BSOD_DET__TIMEOUT__ARMED=60 "${envArr[@]}" \
      bash "${dir}/bsod-watcher.sh" --ns synthetic-ns --vm synthetic-vm --out "${BATS_TMPDIR}/evidence" "${argArr[@]}"
    printf '%s\n' "${output}"
    [ "${status}" -eq 1 ]
    grep -qF "bsod-watcher: ERROR: ${item#*|}" <<<"${output}"
    AssertNoMockCalls
    [ ! -e "${BATS_TMPDIR}/evidence" ]
  done
}

@test 'watcher startup: a standalone watcher hands its guestfs image to its own preflight and arms only on the recorded one' {
  typeset dir="${BATS_TMPDIR}/own-preflight/src/scripts/host" item='' other=''
  other="registry.test/other@sha256:$(printf '9%.0s' {1..64})"
  MakeWatcherCopy "${dir}" bridge
  cp "${MOCK_DIR}/preflight-records.sh" "${dir}/preflight-rhov.sh"
  # <how the image is given>|<forwarded --guestfs-image (none: no option)>|<image preflight inherits>. `legacy` adds the
  #   deprecated --recovery-image and BSOD_DET__RECOVERY__IMAGE with the same image to `both`: accepted, but neither reaches
  #   preflight.
  for item in "flag|${SYNTHETIC_IMAGE}|<unset>" "env|none|${SYNTHETIC_IMAGE}" "both|${SYNTHETIC_IMAGE}|${SYNTHETIC_IMAGE}" \
      "legacy|${SYNTHETIC_IMAGE}|${SYNTHETIC_IMAGE}"; do
    echo "case: ${item}"
    rm -rf "${MOCK_DIR}/calls" "${MOCK_DIR}/timeout-calls" "${MOCK_DIR}/unexpected" "${BATS_TMPDIR}/evidence"
    mkdir "${BATS_TMPDIR}/evidence"
    typeset -a envArr=() argArr=()
    [[ "${item%%|*}" == env ]] || argArr=(--guestfs-image "${SYNTHETIC_IMAGE}")
    [[ "${item%%|*}" == flag ]] || envArr=(BSOD_DET__GUEST_FS__CTR_IMG="${SYNTHETIC_IMAGE}")
    if [[ "${item%%|*}" == legacy ]]; then
      argArr+=(--recovery-image "${SYNTHETIC_IMAGE}"); envArr+=(BSOD_DET__RECOVERY__IMAGE="${SYNTHETIC_IMAGE}")
    fi
    unset "${!BSOD_DET__@}"
    run env PATH="${MOCK_BIN}/arm:${MOCK_BIN}:${PATH}" TMPDIR="${BATS_TMPDIR}" MOCK_PING_STATUS=0 BSOD_DET__TIMEOUT__ARMED=60 \
      "${envArr[@]}" bash "${dir}/bsod-watcher.sh" --ns synthetic-ns --vm synthetic-vm --out "${BATS_TMPDIR}/evidence" \
      --run-id synthetic-run "${argArr[@]}"
    printf '%s\n' "${output}"
    # Preflight ran once with the image as given, and the watcher accepted what it recorded: it pinged and started the event
    #   watch, which the mock ends at once, so it stops just before arming.
    [ "$(grep -c '^preflight-rhov\.sh ' "${MOCK_DIR}/calls")" -eq 1 ]
    if grep -q -- '--recovery-image' "${MOCK_DIR}/calls"; then false; fi
    grep -qxF 'preflight-legacy <unset> <unset>' "${MOCK_DIR}/calls"
    [ "$(grep -c '^bsod-watcher: WARN: .* is deprecated' <<<"${output}")" -eq "$([[ "${item%%|*}" == legacy ]] && echo 2 || echo 0)" ]
    item="${item#*|}"
    if [[ "${item%%|*}" == none ]]; then
      if grep -q -- '--guestfs-image' "${MOCK_DIR}/calls"; then false; fi
    else
      grep -qF -- "--guestfs-image ${item%%|*}" <<<"$(grep '^preflight-rhov\.sh ' "${MOCK_DIR}/calls")"
    fi
    grep -qxF "preflight-image ${item#*|}" "${MOCK_DIR}/calls"
    [ "$(jq -r .recoveryImage "${BATS_TMPDIR}/evidence/synthetic-run/recovery-metadata.json")" = "${SYNTHETIC_IMAGE}" ]
    AssertStoppedBeforeArming 'event watcher exited before arming'
  done
  # A recorded image other than the one given stops the watcher before its first ping.
  rm -rf "${MOCK_DIR}/calls" "${MOCK_DIR}/timeout-calls" "${MOCK_DIR}/unexpected" "${BATS_TMPDIR}/evidence"
  mkdir "${BATS_TMPDIR}/evidence"
  unset "${!BSOD_DET__@}"
  run env PATH="${MOCK_BIN}/arm:${MOCK_BIN}:${PATH}" TMPDIR="${BATS_TMPDIR}" MOCK_PING_STATUS=0 BSOD_DET__TIMEOUT__ARMED=60 \
    MOCK_RECORDED_IMAGE="${other}" \
    bash "${dir}/bsod-watcher.sh" --ns synthetic-ns --vm synthetic-vm --out "${BATS_TMPDIR}/evidence" --run-id synthetic-run \
    --guestfs-image "${SYNTHETIC_IMAGE}"
  printf '%s\n' "${output}"
  [ "${status}" -eq 1 ]
  grep -qF "bsod-watcher: ERROR: --guestfs-image ${SYNTHETIC_IMAGE} differs from the guestfs image preflight probed: ${other}" <<<"${output}"
  if grep -E '^bridge |get events' "${MOCK_DIR}/calls"; then false; fi
  [ ! -e "${MOCK_DIR}/unexpected" ]; [ ! -e "${BATS_TMPDIR}/evidence/synthetic-run/watcher-ready" ]
}

@test 'watcher arming: an event-watch stand-in that ends after the 1 s pause still stops the watcher before it arms' {
  # The arming tests do not depend on how fast the event-watch stand-in exits: their sleep stand-in holds Arm's 1 s pause
  # until the event watch is gone, here 2 s after it started.
  typeset dir="${BATS_TMPDIR}/slow-watch/src/scripts/host"
  MakeWatcherCopy "${dir}" bridge
  RunArm "${dir}" 0 MOCK_EVENT_WATCH_DELAY=2
  AssertStoppedBeforeArming 'event watcher exited before arming'
  [ "$(grep -c '^oc --request-timeout=60s get events ' "${MOCK_DIR}/calls")" -eq 1 ]
}

@test 'watcher arming: a failed bridge--host-guest.py ping stops the watcher before the event watch' {
  typeset dir="${BATS_TMPDIR}/bridge-fails/src/scripts/host"
  MakeWatcherCopy "${dir}" bridge
  RunArm "${dir}" 1
  AssertStoppedBeforeArming 'bridge--host-guest.py ping failed before arming'
  AssertBridgePing "${dir}"
  [ "$(grep -c '^oc ' "${MOCK_DIR}/calls")" -eq 0 ]
}

@test 'watcher arming: the shipped watcher pings through the real bridge--host-guest.py next to it' {
  # The watcher runs where it is shipped, with the real python3 and timeout(1); only `oc` and `virtctl` are mocks, and the mock
  # `oc` answers the bridge's ping, so neither a cluster nor a guest is reached. The bridge must be shipped next to the watcher;
  # the missing-bridge startup error is covered on a watcher copy above.
  typeset hostDir="${REPO_ROOT}/src/scripts/host"
  typeset pingCall='oc -n synthetic-ns exec virt-launcher-synthetic -c compute -- virsh qemu-agent-command --timeout 10'
  pingCall+=' synthetic-ns_synthetic-vm {"execute": "guest-ping"}'
  typeset -i hadBytecode=0
  [ -r "${hostDir}/bridge--host-guest.py" ]
  [[ ! -e "${hostDir}/__pycache__" ]] || hadBytecode=1
  # env(1) applies the later PATH, which leaves out the arming mocks and the timeout(1) shim.
  RunArm "${hostDir}" 0 PATH="${MOCK_BIN}/real:${PATH}"
  AssertStoppedBeforeArming 'event watcher exited before arming' real
  [ "$(grep 'qemu-agent-command' "${MOCK_DIR}/calls")" = "${pingCall}" ]
  [ "$(grep -c '^oc --request-timeout=60s get events ' "${MOCK_DIR}/calls")" -eq 1 ]
  # Running the bridge leaves no bytecode next to the shipped scripts.
  ((hadBytecode)) || [ ! -e "${hostDir}/__pycache__" ]
}

@test 'watcher arming: a transport failure of the real bridge stops the shipped watcher before the event watch' {
  # As above, but the mock `oc` refuses the bridge's guest-ping as a transport error: the watcher records the arming failure,
  # writes the evidence summary and never starts the pvpanic event watch.
  typeset hostDir="${REPO_ROOT}/src/scripts/host"
  typeset pingCall='oc -n synthetic-ns exec virt-launcher-synthetic -c compute -- virsh qemu-agent-command --timeout 10'
  pingCall+=' synthetic-ns_synthetic-vm {"execute": "guest-ping"}'
  [ -r "${hostDir}/bridge--host-guest.py" ]
  RunArm "${hostDir}" 0 PATH="${MOCK_BIN}/real:${PATH}" MOCK_PING_TRANSPORT=fail
  AssertStoppedBeforeArming 'bridge--host-guest.py ping failed before arming' real
  [ "$(grep 'qemu-agent-command' "${MOCK_DIR}/calls")" = "${pingCall}" ]
  [ "$(grep -c ' get events ' "${MOCK_DIR}/calls" || true)" -eq 0 ]
}
