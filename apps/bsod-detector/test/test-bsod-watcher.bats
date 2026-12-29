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
# The dump write progress tests run the watcher's own capture-time sampler, its stop at the handoff and the post-capture quiet
# window before the stop, with a mocked `oc` and a stand-in that runs the real reliability.py progress-step on scripted write
# counters; one of them stops the sampler on the real clock.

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
# in MOCK_DIR/unexpected and fails. MOCK_BIN holds the shared timeout(1) shim, summary writer and progress-step stand-in;
# MOCK_BIN/recovery holds the `oc` and `virtctl` of the stop and recovery, MOCK_BIN/dump those of the dump progress tests (in
# front of the recovery ones), MOCK_BIN/export those of the memory dump export, MOCK_BIN/watch those of the watch
# loop, MOCK_BIN/arm the bridge stand-in and the `python3`, `oc` and `virtctl` of the arming tests, and MOCK_BIN/real the `oc`
# and `virtctl` of the shipped watcher's arming test. Only the driver, RunCli and RunArm put them first on PATH; the driver points the watcher's script directory at
# MOCK_DIR/host for the extractor and reliability.py.
MakeMocks() {
  mkdir -p "${MOCK_BIN}/recovery" "${MOCK_BIN}/dump" "${MOCK_BIN}/export" "${MOCK_BIN}/watch" "${MOCK_BIN}/arm" "${MOCK_BIN}/real" \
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
# reliability.py (linked into MOCK_DIR/host), and a dump progress step the progress-step stand-in. For the watch loop, the
# bridge ping (MOCK_DIR/host/bridge--host-guest.py, never created) always misses and the crash decision prints MOCK_DECISION.
# Anything else is unexpected.
set -euo pipefail; shopt -s inherit_errexit
printf 'python3 %s\n' "$*" >> "${MOCK_DIR}/calls"
[[ "$#" -ne 2 || "${1} ${2}" != "${MOCK_DIR}/host/bridge--host-guest.py ping" ]] || exit 1
[[ "${1:-}" == "${MOCK_DIR}/host/reliability.py" ]] || { printf '%s\n' "$*" >> "${MOCK_DIR}/unexpected"; exit 97; }
case "${2:-} ${3:-} ${4:-} ${5:-}" in
  ('write-summary '*) ;;
  ("validate-artifact --type archive --path") exec "${REAL_PYTHON}" -B "$@";;
  ('progress-step --device vda --state') exec "${MOCK_BIN}/progress-step" "$@";;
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
  cp "${MOCK_BIN}/recovery/virtctl" "${MOCK_BIN}/dump/virtctl"
  cat > "${MOCK_BIN}/dump/oc" <<'EOF'
#!/usr/bin/env bash
# Mock oc of the dump progress tests: the domstats read in the launcher pod prints statistics of vda (the progress-step stand-in
# sets the write counter). The next line of MOCK_DIR/domstats-script (popped in order; without it every read succeeds) can make
# it fail (`fail`) or, `hold`, create MOCK_DIR/held-domstats and wait (at most 20 s) until MOCK_DIR/handoff exists. The launcher
# pod phase is MOCK_POD_PHASE (default Running). Both are recorded in MOCK_DIR/calls; anything else goes to the stop and
# recovery mock.
set -euo pipefail; shopt -s inherit_errexit
typeset line=''
typeset -i tries=0
case "$*" in
  ('--request-timeout='*'s exec -n synthetic-ns virt-launcher-synthetic -- virsh domstats --block synthetic-ns_synthetic-vm')
    printf 'oc %s\n' "$*" >> "${MOCK_DIR}/calls"
    if [[ -s "${MOCK_DIR}/domstats-script" ]]; then
      line="$(head -n 1 "${MOCK_DIR}/domstats-script")"; sed -i 1d "${MOCK_DIR}/domstats-script"
    fi
    [[ "${line}" != fail ]] || { echo 'error: synthetic domstats failure' >&2; exit 1; }
    if [[ "${line}" == hold ]]; then
      : > "${MOCK_DIR}/held-domstats"
      while [[ ! -e "${MOCK_DIR}/handoff" ]] && ((tries++ < 400)); do "${REAL_SLEEP}" 0.05; done
    fi
    printf 'block.count=1\nblock.0.name=vda\nblock.0.wr.bytes=0\n';;
  ('--request-timeout='*'s get pod virt-launcher-synthetic -n synthetic-ns -o jsonpath={.status.phase}')
    printf 'oc %s\n' "$*" >> "${MOCK_DIR}/calls"; printf '%s' "${MOCK_POD_PHASE:-Running}";;
  (*) exec "${MOCK_BIN}/recovery/oc" "$@";;
esac
true
EOF
  cat > "${MOCK_BIN}/progress-step" <<'EOF'
#!/usr/bin/env bash
# progress-step stand-in, run by the python3 mock for `python3 <reliability.py> progress-step --device vda --state FILE
# --idle-samples N`: it requires the domstats of vda on STDIN, takes the next line of the script MOCK_DIR/samples-<FILE name>
# (once the script is used up, its last counter repeats) and runs the real reliability.py progress-step on it: a number is the
# write counter of vda, `unavailable` gives statistics without vda. A second word on the line acts on that step: `hold` first
# creates MOCK_DIR/held-<FILE name> and waits (at most 20 s) until MOCK_DIR/handoff exists; `stop` sends TERM to MOCK_STOP_PID
# once the step has run; `+N` writes N to MOCK_DIR/sample-seconds, the fake seconds the layer of RunDump takes the whole sample
# to have lasted. Each step is recorded in MOCK_DIR/calls as `progress-step <FILE name> <counter> <status> <reason>`;
# MOCK_DIR/done-<FILE name> is created once the script's last line has run. Output and exit status are reliability.py's.
set -euo pipefail; shopt -s inherit_errexit
typeset reliability="${1:?}" state="${6:?}" name='' script='' line='' value='' action='' domstats='' result=''
typeset -i stepStatus=0 tries=0 isLast=0
name="${state##*/}"; script="${MOCK_DIR}/samples-${name}"
[[ "$(cat)" == *'block.0.name=vda'* ]] ||
  { printf 'progress-step %s: no domstats of vda on STDIN\n' "${name}" >> "${MOCK_DIR}/unexpected"; exit 97; }
if [[ -s "${script}" ]]; then
  line="$(head -n 1 "${script}")"; sed -i 1d "${script}"; printf '%s\n' "${line%% *}" > "${MOCK_DIR}/last-${name}"
  [[ -s "${script}" ]] || isLast=1
elif [[ -s "${MOCK_DIR}/last-${name}" ]]; then
  line="$(<"${MOCK_DIR}/last-${name}")"
else
  printf 'progress-step %s: no script\n' "${name}" >> "${MOCK_DIR}/unexpected"; exit 97
fi
read -r value action <<<"${line}"
if [[ "${action}" == hold ]]; then
  : > "${MOCK_DIR}/held-${name}"
  while [[ ! -e "${MOCK_DIR}/handoff" ]] && ((tries++ < 400)); do "${REAL_SLEEP}" 0.05; done
fi
if [[ "${value}" == unavailable ]]; then domstats=$'block.count=0\n'
else printf -v domstats 'block.count=1\nblock.0.name=vda\nblock.0.wr.bytes=%s\n' "${value}"; fi
result="$(printf '%s' "${domstats}" | "${REAL_PYTHON}" -B "${reliability}" "${@:2}")" || stepStatus=$?
printf 'progress-step %s %s %s\n' "${name}" "${value}" "$(jq -r '"\(.status) \(.reason)"' <<<"${result}")" >> "${MOCK_DIR}/calls"
[[ "${action}" != stop ]] || kill -TERM "${MOCK_STOP_PID:?}"
[[ "${action}" != +* ]] || printf '%s\n' "${action#+}" > "${MOCK_DIR}/sample-seconds"
((! isLast)) || : > "${MOCK_DIR}/done-${name}"
printf '%s\n' "${result}"
exit "${stepStatus}"
EOF
  cat > "${MOCK_BIN}/export/oc" <<'EOF'
#!/usr/bin/env bash
# Mock oc: lists the VirtualMachineExports of the namespace as JSON (the file MOCK_VME_LIST; with a non-zero
# MOCK_VME_LIST_STATUS it still prints that file, then the error MOCK_VME_LIST_ERROR, and exits with that status), creates the
# run's export (the submitted object
# kept in MOCK_DIR/export-create.json and a UID printed), reports it Ready and accepts the raw DELETE of exactly that export
# (its DeleteOptions are kept in MOCK_DIR/export-delete.json); anything else, such as deleting or changing other exports, fails.
set -euo pipefail; shopt -s inherit_errexit
typeset exportPath='/apis/export.kubevirt.io/v1beta1/namespaces/synthetic-ns/virtualmachineexports/bsod-memdump-synthetic-run'
printf 'oc %s\n' "$*" >> "${MOCK_DIR}/calls"
case "$*" in
  ('--request-timeout=30s get virtualmachineexports.export.kubevirt.io -n synthetic-ns -o json')
    cat "${MOCK_VME_LIST:?}"
    if [[ "${MOCK_VME_LIST_STATUS:-0}" != 0 ]]; then
      printf '%s\n' "${MOCK_VME_LIST_ERROR:-error: synthetic list failure}" >&2; exit "${MOCK_VME_LIST_STATUS}"
    fi;;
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
eventWatch+=' --field-selector reason=GuestPanicked,involvedObject.name=synthetic-vm -o name'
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
eventWatch+=' --field-selector reason=GuestPanicked,involvedObject.name=synthetic-vm -o name'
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
    "${MOCK_BIN}/dump/oc" "${MOCK_BIN}/dump/virtctl" "${MOCK_BIN}/progress-step" \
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
# Stand-ins for the evidence capture and dump monitor that precede the stop (not under test here), recorded in MOCK_DIR/calls;
# the dump progress tests (MOCK_DUMP_MONITOR set) keep the watcher's own.
if [[ -z "${MOCK_DUMP_MONITOR:-}" ]]; then
    function CaptureCrashEvidence () { printf 'CaptureCrashEvidence %s\n' "$*" >> "${MOCK_DIR}/calls"; true; }
    function WaitForDumpMonitor () { printf 'WaitForDumpMonitor\n' >> "${MOCK_DIR}/calls"; true; }
fi
# Fake clock (see MakeFakeClock): only the fake sleep moves SECONDS.
[[ -n "${MOCK_REAL_CLOCK:-}" ]] || source "${FAKE_CLOCK}"
trap 'printf "status=%s end=%s\n" "$?" "${SECONDS}" > "${MOCK_DIR}/result"' EXIT
# MOCK_XTRACE set: the function runs with xtrace on, as in the watcher (set -x), and the trace goes to standard error.
[[ -z "${MOCK_XTRACE:-}" ]] || set -x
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

# RunExport DOWNLOAD_STATUS TARGET: runs DownloadMemoryDump TARGET with the export mocks and that download exit status;
# vmeList (default: an empty list) names the file the VirtualMachineExport list prints, vmeListStatus (default 0) the list's
# exit status and vmeListError the error it prints when that is not 0; xtrace set runs the function with xtrace on. Its output
# (the trace included) is printed so that a failing test shows it.
RunExport() {
  typeset downloadStatus="${1:?}"; (($#)) && shift
  rm -f "${MOCK_DIR}/result" "${MOCK_DIR}/unexpected" "${MOCK_DIR}/export-create.json" "${MOCK_DIR}/export-delete.json"
  [[ -s "${MOCK_DIR}/vme-empty.json" ]] || printf '%s\n' '{"apiVersion":"v1","kind":"List","items":[],"metadata":{}}' > "${MOCK_DIR}/vme-empty.json"
  run env MOCK_DOWNLOAD_STATUS="${downloadStatus}" MOCK_VME_LIST="${vmeList:-${MOCK_DIR}/vme-empty.json}" \
    MOCK_VME_LIST_STATUS="${vmeListStatus:-0}" MOCK_VME_LIST_ERROR="${vmeListError:-error: synthetic list failure}" \
    MOCK_XTRACE="${xtrace:-}" bash "${driver}" export DownloadMemoryDump "${1:?}"
  printf '%s\n' "${output}"
  true
}

# RunDump [VAR=VALUE...] FUNCTION ARG...: runs the watcher's FUNCTION through DumpRun (below) with the given variables, the dump
# progress mocks first on PATH (the stop and recovery mocks behind them), a complete extraction and the watcher's own capture and
# dump monitor functions. The layer sets --interval 5 (MOCK_INTERVAL), --idle-samples 3 and --quiesce-wait 900
# (MOCK_QUIESCE_WAIT), and replaces the capture steps around the dump monitor: the domain XML, the screenshot and the host
# signals pass at once, and the memory export lasts until the capture's sampler has run its whole script, holds a sample (in
# the progress-step stand-in or the oc mock) or has exited (polled every 0.05 real seconds, at most 30 s). With MOCK_CAPTURE=stub, CaptureCrashEvidence itself is only recorded,
# so no sampler runs. A layer over StopProgressMonitor creates MOCK_DIR/handoff once it has sent the sampler TERM (so that the
# stop request reaches a sample held at the handoff before that sample is released) and then records in MOCK_DIR/calls whether
# the sampler is still running once the watcher's StopProgressMonitor has returned. The scripts MOCK_DIR/samples-dump-progress.json
# (the capture's sampler) and MOCK_DIR/samples-dump-confirm.json (the post-capture window) hold the write counters (see the
# progress-step stand-in). Its output is printed so that a failing test shows it.
RunDump() {
  typeset -a envArr=()
  while [[ "${1:-}" == *=* ]]; do envArr+=("${1}"); shift; done
  cat > "${BATS_TMPDIR}/dump-functions.sh" <<'EOF'
# The watcher's functions, then the dump progress settings and stand-ins of RunDump.
source "${WATCHER_BASE_FUNCTIONS:?}"
metaArr[domain]=synthetic-ns_synthetic-vm; metaArr[diskTarget]=vda
progressFile="${MOCK_DIR}/rundir/dump-progress.json"; confirmFile="${MOCK_DIR}/rundir/dump-confirm.json"
cfgArr[interval]="${MOCK_INTERVAL:-5}"; cfgArr[idleSamples]=3; cfgArr[quiesceWait]="${MOCK_QUIESCE_WAIT:-900}"
function CaptureDomainXml () { printf 'synthetic domain\n' > "${outDir}/domain-bsod.xml"; }
function CaptureScreenshot () { echo CaptureScreenshot >> "${MOCK_DIR}/calls"; }
function CaptureMemory () {
    typeset -i tries=0
    echo 'CaptureMemory start' >> "${MOCK_DIR}/calls"
    while [[ ! -e "${MOCK_DIR}/done-dump-progress.json" && ! -e "${MOCK_DIR}/held-dump-progress.json" &&
        ! -e "${MOCK_DIR}/held-domstats" ]] && kill -0 "${progressPid:-0}" 2>/dev/null && ((tries++ < 600)); do
        "${REAL_SLEEP}" 0.05
    done
    echo 'CaptureMemory end' >> "${MOCK_DIR}/calls"
}
function CaptureHostSignals () { echo CaptureHostSignals >> "${MOCK_DIR}/calls"; }
if [[ "${MOCK_CAPTURE:-}" == stub ]]; then
    function CaptureCrashEvidence () { printf 'CaptureCrashEvidence %s\n' "$*" >> "${MOCK_DIR}/calls"; }
fi
# A sample whose step wrote MOCK_DIR/sample-seconds is taken to have lasted that many fake seconds: they are added to the
#   clock once ProgressSample returns (logged to MOCK_DIR/clock as `sample +N now=TIME`).
eval "Original$(declare -f ProgressSample)"
function ProgressSample () {
    typeset -i sampleStatus=0 sampleSeconds=0
    OriginalProgressSample "$@" || sampleStatus=$?
    if [[ -s "${MOCK_DIR}/sample-seconds" ]]; then
        read -r sampleSeconds < "${MOCK_DIR}/sample-seconds"; rm -f "${MOCK_DIR}/sample-seconds"
        SECONDS=$((SECONDS + sampleSeconds)); echo "sample +${sampleSeconds} now=${SECONDS}" >> "${MOCK_DIR}/clock"
    fi
    return "${sampleStatus}"
}
eval "Original$(declare -f StopProgressMonitor)"
function StopProgressMonitor () {
    typeset samplerPid="${progressPid}"
    [[ -z "${samplerPid}" ]] || kill -TERM "${samplerPid}" 2>/dev/null || true
    : > "${MOCK_DIR}/handoff"
    OriginalStopProgressMonitor "$@"
    [[ -z "${samplerPid}" ]] ||
        printf 'sampler stopped (running: %s)\n' "$(kill -0 "${samplerPid}" 2>/dev/null && echo yes || echo no)" >> "${MOCK_DIR}/calls"
}
# DumpRun FUNCTION ARG...: runs FUNCTION with MOCK_STOP_PID set to this process (see `stop` in the progress-step stand-in) and,
# on the fake clock, the sampler's pauses (each in a subshell of the background sampler, never this process) kept off it: each
# is recorded in MOCK_DIR/calls as `sampler pause SECONDS` and lasts 0.05 real seconds.
function DumpRun () {
    export MOCK_STOP_PID="$$"
    if declare -F sleep >/dev/null; then
        eval "Fake$(declare -f sleep)"
        function sleep () {
            if ((BASHPID != $$)); then echo "sampler pause $*" >> "${MOCK_DIR}/calls"; "${REAL_SLEEP}" 0.05; return 0; fi
            Fakesleep "$@"
        }
    fi
    "$@"
}
EOF
  # Like the watcher's own fresh runDir, no state file of an earlier run is left.
  rm -f "${MOCK_DIR}/result" "${MOCK_DIR}/unexpected" "${MOCK_DIR}/handoff" "${MOCK_DIR}"/held-* "${MOCK_DIR}"/done-* \
    "${MOCK_DIR}"/last-* "${MOCK_DIR}/sample-seconds" "${MOCK_DIR}/rundir/dump-progress.json" "${MOCK_DIR}/rundir/dump-confirm.json"
  run env MOCK_DUMP_MONITOR=1 MOCK_EXTRACT_STATUS=0 MOCK_EXTRACT_ARCHIVE=complete MOCK_EXTRACT_SLEEP=0 \
    WATCHER_BASE_FUNCTIONS="${WATCHER_FUNCTIONS}" WATCHER_FUNCTIONS="${BATS_TMPDIR}/dump-functions.sh" "${envArr[@]}" \
    bash "${driver}" dump DumpRun "$@"
  printf '%s\n' "${output}"
  true
}

# Samples NAME: the steps of the sampler whose state file is NAME, in order, as `<counter> <status> <reason>` lines.
Samples() {
  grep "^progress-step ${1:?} " "${MOCK_DIR}/calls" | cut -d ' ' -f 3- || true
}

# CallLine first|last PATTERN: the number of the first or last line of MOCK_DIR/calls that matches the extended regular expression
# PATTERN, 0 when none does.
CallLine() {
  typeset which="${1:?}" pattern="${2:?}" numbers=''
  numbers="$(grep -n -E -- "${pattern}" "${MOCK_DIR}/calls" | cut -d : -f 1 || true)"
  if [[ -z "${numbers}" ]]; then echo 0
  elif [[ "${which}" == first ]]; then head -n 1 <<<"${numbers}"
  else tail -n 1 <<<"${numbers}"; fi
}

# StageErrors: the recorded stage errors of the run, as a JSON list of [stage, error] pairs.
StageErrors() {
  jq -sc 'map([.stage, .error])' "${MOCK_DIR}/out/stage-errors.jsonl"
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

@test 'watcher dump progress: early quiet during the capture is only logged, and the sampler keeps sampling the writes that resume' {
  # The baseline, three idle samples (complete: the sampler of before returned here), then writes that resume, until a stop
  #   request reaches the sampler (run here in the foreground) after its last step.
  printf '%s\n' 100 100 100 100 200 '300 stop' > "${MOCK_DIR}/samples-dump-progress.json"
  # shellcheck disable=SC2154 # progressFile is the watcher's own, set by the layer of RunDump.
  function SampleDuringCapture () { ProgressSample "${progressFile}" 'capture baseline' || true; MonitorDumpProgress; }
  export -f SampleDuringCapture
  RunDump SampleDuringCapture
  [ "${status}" -eq 0 ]; [ ! -e "${MOCK_DIR}/unexpected" ]
  [ "$(Samples dump-progress.json)" = "$(printf '%s\n' '100 waiting baseline-recorded' '100 waiting no-progress-observed' \
    '100 waiting no-progress-observed' '100 complete pre-quiescent-at-baseline' '200 waiting write-progress' \
    '300 waiting write-progress')" ]
  # One pause of --interval after each of the sampler's own samples but the last, after which the stop request ends it; none
  #   moves the watcher's clock.
  [ "$(grep '^sampler pause ' "${MOCK_DIR}/calls" | uniq -c | sed 's/^ *//')" = '4 sampler pause 5' ]
  [ "$(<"${MOCK_DIR}/result")" = 'status=0 end=0' ]
  grep -qF 'dump progress: complete (pre-quiescent-at-baseline, writes=100) [during capture, informational only]' "${MOCK_DIR}/out/watcher.log"
  grep -qF 'dump progress: waiting (write-progress, writes=300) [during capture, informational only]' "${MOCK_DIR}/out/watcher.log"
  [ "$(grep -c -i confirmed "${MOCK_DIR}/out/watcher.log" || true)" -eq 0 ]
  [ ! -s "${MOCK_DIR}/out/stage-errors.jsonl" ]
}

@test 'watcher dump progress: early quiet and writes resumed during the memory export need a fresh post-capture window before the stop' {
  typeset -i captureEnd=0 samplerStopped=0 lastCapture=0 firstWindow=0 lastWindow=0 stop=0
  # During the memory export: early quiet, then resumed writes (the last counter repeats until the handoff).
  printf '%s\n' 100 100 100 100 200 300 > "${MOCK_DIR}/samples-dump-progress.json"
  # After it: a fresh baseline, an idle sample, write progress that starts the count again, then three idle samples.
  printf '%s\n' 300 300 400 400 400 400 > "${MOCK_DIR}/samples-dump-confirm.json"
  RunDump CrashResponse paused
  [ "${status}" -eq 0 ]; [ ! -e "${MOCK_DIR}/unexpected" ]
  [ "$(Samples dump-progress.json | head -n 6)" = "$(printf '%s\n' '100 waiting baseline-recorded' \
    '100 waiting no-progress-observed' '100 waiting no-progress-observed' '100 complete pre-quiescent-at-baseline' \
    '200 waiting write-progress' '300 waiting write-progress')" ]
  [ "$(Samples dump-progress.json | tail -n +7 | grep -c -v '^300 ' || true)" -eq 0 ]
  [ "$(Samples dump-confirm.json)" = "$(printf '%s\n' '300 waiting baseline-recorded' '300 waiting no-progress-observed' \
    '400 waiting write-progress' '400 waiting quiescing' '400 waiting quiescing' '400 complete progress-then-quiescence')" ]
  # In order: the capture ends, the sampler is stopped and gone, only then does the window take its first sample, and the VM
  #   stop follows the window's last sample.
  captureEnd="$(CallLine first '^CaptureMemory end$')"; samplerStopped="$(CallLine first '^sampler stopped \(running: no\)$')"
  lastCapture="$(CallLine last '^progress-step dump-progress\.json ')"
  firstWindow="$(CallLine first '^progress-step dump-confirm\.json ')"; lastWindow="$(CallLine last '^progress-step dump-confirm\.json ')"
  stop="$(CallLine first '^virtctl stop ')"
  ((captureEnd > 0 && captureEnd < samplerStopped && lastCapture < samplerStopped && samplerStopped < firstWindow))
  ((lastWindow < stop))
  # The window's pauses follow the 60 s VNC wait, at the --interval cadence; then the 10 s stabilization pause after the stop.
  [ "$(<"${MOCK_DIR}/clock")" = "$(printf '%s\n' 'sleep 60 now=60' 'sleep 5 now=65' 'sleep 5 now=70' 'sleep 5 now=75' \
    'sleep 5 now=80' 'sleep 5 now=85' 'sleep 10 now=95')" ]
  [ "$(<"${MOCK_DIR}/result")" = 'status=0 end=95' ]
  [ ! -s "${MOCK_DIR}/out/stage-errors.jsonl" ]
  grep -qF 'dump progress: complete (pre-quiescent-at-baseline, writes=100) [during capture, informational only]' "${MOCK_DIR}/out/watcher.log"
  grep -qF 'dump progress: post-capture window confirmed (3 consecutive idle samples); requesting the VM stop next' "${MOCK_DIR}/out/watcher.log"
  [ "$(grep -c 'not confirmed' "${MOCK_DIR}/out/watcher.log" || true)" -eq 0 ]
}

@test 'watcher dump progress: after a short capture, neither the sample in flight at the handoff nor the capture state counts in the window' {
  typeset scenario='' expected=''
  typeset -i held=0 samplerStopped=0 firstWindow=0 lastWindow=0 stop=0
  # The capture ends while the sampler's third sample is in flight, held until the stop request has reached the sampler: in its
  #   evaluation (which then finishes, in the sampler's own state) or in its domstats read (whose evaluation is then skipped).
  #   Had the capture's idle samples or the one in flight counted, the window would have ended after one or two samples.
  for scenario in evaluation read; do
    echo "case: ${scenario} in flight"
    rm -f "${MOCK_DIR}/domstats-script"
    if [[ "${scenario}" == evaluation ]]; then
      printf '%s\n' 100 100 '100 hold' > "${MOCK_DIR}/samples-dump-progress.json"
      expected="$(printf '%s\n' '100 waiting baseline-recorded' '100 waiting no-progress-observed' '100 waiting no-progress-observed')"
    else
      printf '%s\n' ok ok hold > "${MOCK_DIR}/domstats-script"
      printf '%s\n' 100 100 100 > "${MOCK_DIR}/samples-dump-progress.json"
      expected="$(printf '%s\n' '100 waiting baseline-recorded' '100 waiting no-progress-observed')"
    fi
    printf '%s\n' 100 100 100 100 > "${MOCK_DIR}/samples-dump-confirm.json"
    RunDump CrashResponse paused
    [ "${status}" -eq 0 ]; [ ! -e "${MOCK_DIR}/unexpected" ]
    # The sampler takes no further sample; three domstats reads happened during the capture either way.
    [ "$(Samples dump-progress.json)" = "${expected}" ]
    [ "$(grep -c ' virsh domstats ' <(sed -n "1,$(CallLine first '^sampler stopped ')p" "${MOCK_DIR}/calls"))" -eq 3 ]
    [ "$(Samples dump-confirm.json)" = "$(printf '%s\n' '100 waiting baseline-recorded' '100 waiting no-progress-observed' \
      '100 waiting no-progress-observed' '100 complete pre-quiescent-at-baseline')" ]
    [ "$(jq -c '[.samples, .idleSamples]' "${MOCK_DIR}/rundir/dump-confirm.json")" = '[4,3]' ]
    held="$(CallLine last '^progress-step dump-progress\.json ')"
    samplerStopped="$(CallLine first '^sampler stopped \(running: no\)$')"
    firstWindow="$(CallLine first '^progress-step dump-confirm\.json ')"; lastWindow="$(CallLine last '^progress-step dump-confirm\.json ')"
    stop="$(CallLine first '^virtctl stop ')"
    # Only the window's own reads follow the sampler's stop.
    ((held > 0 && held < samplerStopped && samplerStopped < firstWindow && lastWindow < stop))
    [ "$(grep -c ' virsh domstats ' <(sed -n "${samplerStopped},\$p" "${MOCK_DIR}/calls"))" -eq 4 ]
    [ "$(<"${MOCK_DIR}/clock")" = "$(printf '%s\n' 'sleep 60 now=60' 'sleep 5 now=65' 'sleep 5 now=70' 'sleep 5 now=75' \
      'sleep 10 now=85')" ]
    [ ! -s "${MOCK_DIR}/out/stage-errors.jsonl" ]
  done
}

@test 'watcher dump progress: write progress, an unavailable sample and a regressed counter each start the post-capture window again' {
  printf '%s\n' 100 100 150 150 150 unavailable 150 150 140 140 140 140 140 > "${MOCK_DIR}/samples-dump-confirm.json"
  RunDump MOCK_CAPTURE=stub CrashResponse paused
  [ "${status}" -eq 0 ]; [ ! -e "${MOCK_DIR}/unexpected" ]
  # Without the reset, the sample after `unavailable` would have been the third idle one (complete), and the counter after the
  #   regression would have counted as idle.
  [ "$(Samples dump-confirm.json)" = "$(printf '%s\n' '100 waiting baseline-recorded' '100 waiting no-progress-observed' \
    '150 waiting write-progress' '150 waiting quiescing' '150 waiting quiescing' 'unavailable failure statistics-unavailable' \
    '150 waiting baseline-recorded' '150 waiting no-progress-observed' '140 failure write-counter-regressed' \
    '140 waiting baseline-recorded' '140 waiting no-progress-observed' '140 waiting no-progress-observed' \
    '140 complete pre-quiescent-at-baseline')" ]
  [ "$(grep -c 'virsh domstats transient failure (1/5); the post-capture window starts again$' "${MOCK_DIR}/out/watcher.log")" -eq 2 ]
  [ -z "$(Samples dump-progress.json)" ]
  (($(CallLine last '^progress-step dump-confirm\.json ') < $(CallLine first '^virtctl stop ')))
  [ "$(grep -c '^sleep 5 now=' "${MOCK_DIR}/clock")" -eq 12 ]; [ "$(tail -n 1 "${MOCK_DIR}/clock")" = 'sleep 10 now=70' ]
  [ ! -s "${MOCK_DIR}/out/stage-errors.jsonl" ]
}

@test 'watcher dump progress: a window sample that completes at or after the --quiesce-wait deadline never confirms the window' {
  typeset scenario=''
  # Samples at 0, 5, 10 and 15 s of a 16 s window; the fourth would complete it. On time, it confirms the window; taken to
  #   last one second more, it completes at the deadline and does not count, so the stop is best effort.
  for scenario in on-time late; do
    echo "case: ${scenario}"
    if [[ "${scenario}" == on-time ]]; then
      printf '%s\n' 100 100 100 100 > "${MOCK_DIR}/samples-dump-confirm.json"
    else
      printf '%s\n' 100 100 100 '100 +1' > "${MOCK_DIR}/samples-dump-confirm.json"
    fi
    RunDump MOCK_CAPTURE=stub MOCK_QUIESCE_WAIT=16 CrashResponse paused
    [ "${status}" -eq 0 ]; [ ! -e "${MOCK_DIR}/unexpected" ]
    [ "$(Samples dump-confirm.json | tail -n 1)" = '100 complete pre-quiescent-at-baseline' ]
    # The fourth sample's domstats read and evaluation get the one second left.
    [ "$(grep ' virsh domstats ' "${MOCK_DIR}/timeout-calls" | cut -d ' ' -f 3)" = "$(printf '%s\n' 16 11 6 1)" ]
    [ "$(grep ' progress-step ' "${MOCK_DIR}/timeout-calls" | cut -d ' ' -f 3)" = "$(printf '%s\n' 16 11 6 1)" ]
    (($(CallLine last '^progress-step dump-confirm\.json ') < $(CallLine first '^virtctl stop ')))
    if [[ "${scenario}" == on-time ]]; then
      [ ! -s "${MOCK_DIR}/out/stage-errors.jsonl" ]
      grep -qF 'dump progress: post-capture window confirmed (3 consecutive idle samples)' "${MOCK_DIR}/out/watcher.log"
      [ "$(<"${MOCK_DIR}/clock")" = "$(printf '%s\n' 'sleep 5 now=5' 'sleep 5 now=10' 'sleep 5 now=15' 'sleep 10 now=25')" ]
    else
      [ "$(StageErrors)" = '[["dump-completion","no window of 3 consecutive idle samples within 16s after the evidence capture"],["dump-completion","dump write quiescence after the evidence capture is not confirmed; the VM is stopped best effort"]]' ]
      grep -qF 'dump progress: the last sample of the post-capture window completed at or after its deadline and does not count' "${MOCK_DIR}/out/watcher.log"
      [ "$(grep -c 'window confirmed' "${MOCK_DIR}/out/watcher.log" || true)" -eq 0 ]
      [ "$(<"${MOCK_DIR}/clock")" = "$(printf '%s\n' 'sleep 5 now=5' 'sleep 5 now=10' 'sleep 5 now=15' 'sample +1 now=16' \
        'sleep 10 now=26')" ]
    fi
  done
}

@test 'watcher dump progress: the capture sampler requests are bounded by --quiesce-wait, so one in flight at the handoff ends by the deadline' {
  typeset -i reads=0 steps=0
  # A 12 s window: the capture baseline keeps its own 30 s and 20 s bounds (a failed baseline still stops the watcher before
  #   the VM stop), each sampler request during the capture gets at most 12 s, and the window gets the time left.
  printf '%s\n' 100 100 100 > "${MOCK_DIR}/samples-dump-progress.json"
  printf '%s\n' 100 100 100 > "${MOCK_DIR}/samples-dump-confirm.json"
  RunDump MOCK_QUIESCE_WAIT=12 CrashResponse paused
  [ "${status}" -eq 0 ]; [ ! -e "${MOCK_DIR}/unexpected" ]
  reads="$(grep -c ' virsh domstats ' "${MOCK_DIR}/timeout-calls")"; ((reads >= 6))
  [ "$(grep ' virsh domstats ' "${MOCK_DIR}/timeout-calls" | head -n 1 | cut -d ' ' -f 3,5)" = '30 --request-timeout=30s' ]
  [ "$(grep ' virsh domstats ' "${MOCK_DIR}/timeout-calls" | sed -n "2,$((reads - 3))p" | cut -d ' ' -f 3,5 | sort -u)" = \
    '12 --request-timeout=12s' ]
  [ "$(grep ' virsh domstats ' "${MOCK_DIR}/timeout-calls" | tail -n 3 | cut -d ' ' -f 3)" = "$(printf '%s\n' 12 7 2)" ]
  steps="$(grep -c ' progress-step ' "${MOCK_DIR}/timeout-calls")"; ((steps >= 6))
  [ "$(grep ' progress-step ' "${MOCK_DIR}/timeout-calls" | head -n 1 | cut -d ' ' -f 3)" = 20 ]
  [ "$(grep ' progress-step ' "${MOCK_DIR}/timeout-calls" | sed -n "2,$((steps - 3))p" | cut -d ' ' -f 3 | sort -u)" = 12 ]
  # No window of three idle samples fits in 12 s at a 5 s cadence: unconfirmed, and the VM is still stopped.
  [ "$(StageErrors)" = '[["dump-completion","no window of 3 consecutive idle samples within 12s after the evidence capture"],["dump-completion","dump write quiescence after the evidence capture is not confirmed; the VM is stopped best effort"]]' ]
  (($(CallLine first '^sampler stopped \(running: no\)$') < $(CallLine first '^progress-step dump-confirm\.json ')))
  (($(CallLine last '^progress-step dump-confirm\.json ') < $(CallLine first '^virtctl stop ')))
}

@test 'watcher dump progress: a window not complete by --quiesce-wait is unconfirmed, its requests and pauses get only the time left, and the VM is still stopped' {
  typeset scenario='' expected=''
  for scenario in writes quiet; do
    echo "case: ${scenario}"
    if [[ "${scenario}" == writes ]]; then
      printf '%s\n' 100 200 300 > "${MOCK_DIR}/samples-dump-confirm.json"
      expected='write progress did not quiesce within 12s after the evidence capture'
    else
      printf '%s\n' 100 100 100 > "${MOCK_DIR}/samples-dump-confirm.json"
      expected='no window of 3 consecutive idle samples within 12s after the evidence capture'
    fi
    RunDump MOCK_CAPTURE=stub MOCK_QUIESCE_WAIT=12 CrashResponse paused
    [ "${status}" -eq 0 ]; [ ! -e "${MOCK_DIR}/unexpected" ]
    [ "$(Samples dump-confirm.json | wc -l)" -eq 3 ]
    # Samples at 0, 5 and 10 s of the 12 s: each domstats read and evaluation within the time left (30 s and 20 s caps), and the
    #   last pause cut to the deadline.
    [ "$(grep ' virsh domstats ' "${MOCK_DIR}/timeout-calls" | cut -d ' ' -f 3,5)" = \
      "$(printf '%s\n' '12 --request-timeout=12s' '7 --request-timeout=7s' '2 --request-timeout=2s')" ]
    [ "$(grep ' progress-step ' "${MOCK_DIR}/timeout-calls" | cut -d ' ' -f 3)" = "$(printf '%s\n' 12 7 2)" ]
    [ "$(<"${MOCK_DIR}/clock")" = "$(printf '%s\n' 'sleep 5 now=5' 'sleep 5 now=10' 'sleep 2 now=12' 'sleep 10 now=22')" ]
    # Unconfirmed: the reason and the best-effort stop are recorded, and the stop and recovery still follow.
    [ "$(StageErrors)" = "$(jq -cn --arg reason "${expected}" '[["dump-completion", $reason], ["dump-completion",
      "dump write quiescence after the evidence capture is not confirmed; the VM is stopped best effort"]]')" ]
    grep -qF 'WARN: dump write quiescence after the evidence capture is not confirmed — stopping the VM best effort' "${MOCK_DIR}/out/watcher.log"
    [ "$(grep -c 'window confirmed' "${MOCK_DIR}/out/watcher.log" || true)" -eq 0 ]
    (($(CallLine last '^progress-step dump-confirm\.json ') < $(CallLine first '^virtctl stop ')))
    [ "$(tail -n 1 "${MOCK_DIR}/calls" | cut -d ' ' -f 1-3)" = "python3 ${MOCK_DIR}/host/reliability.py write-summary" ]
  done
}

@test 'watcher dump progress: failed disk statistics leave the window unconfirmed and the VM is stopped best effort' {
  typeset podPhase='' podCall='--signal=TERM --kill-after=5 30 oc --request-timeout=30s get pod virt-launcher-synthetic'
  typeset unconfirmed='["dump-completion","dump write quiescence after the evidence capture is not confirmed; the VM is stopped best effort"]'
  podCall+=' -n synthetic-ns -o jsonpath={.status.phase}'
  # After the capture: five failed domstats reads in a row, then the launcher pod phase (within the time left) tells an expected
  #   end from a failure.
  for podPhase in Running Failed; do
    echo "case: launcher pod ${podPhase}"
    printf '%s\n' fail fail fail fail fail > "${MOCK_DIR}/domstats-script"
    RunDump MOCK_CAPTURE=stub MOCK_POD_PHASE="${podPhase}" CrashResponse paused
    [ "${status}" -eq 0 ]; [ ! -e "${MOCK_DIR}/unexpected" ]
    [ "$(grep -c ' virsh domstats ' "${MOCK_DIR}/calls")" -eq 5 ]; [ -z "$(Samples dump-confirm.json)" ]
    [ "$(grep -c 'the post-capture window starts again$' "${MOCK_DIR}/out/watcher.log")" -eq 4 ]
    [ "$(grep -c -- '-o jsonpath={.status.phase}$' "${MOCK_DIR}/timeout-calls")" -eq 1 ]; grep -qxF -- "${podCall}" "${MOCK_DIR}/timeout-calls"
    if [[ "${podPhase}" == Running ]]; then
      [ "$(StageErrors)" = "[[\"dump-completion\",\"disk statistics or progress evaluation failed/timed out after the evidence capture\"],${unconfirmed}]" ]
    else
      [ "$(StageErrors)" = "[${unconfirmed}]" ]
      grep -qF 'dump progress: virt-launcher pod is Failed — post-capture window skipped (expected)' "${MOCK_DIR}/out/watcher.log"
    fi
    (($(CallLine first 'get pod virt-launcher-synthetic -n synthetic-ns') < $(CallLine first '^virtctl stop ')))
    [ "$(<"${MOCK_DIR}/clock")" = "$(printf '%s\n' 'sleep 5 now=5' 'sleep 5 now=10' 'sleep 5 now=15' 'sleep 5 now=20' \
      'sleep 10 now=30')" ]
  done
}

@test 'watcher dump progress: disk statistics that fail only during the capture are logged, and the post-capture window still decides' {
  # The sampler stops after five unavailable samples during the capture: logged only, like early quiet; the window then
  #   takes a fresh baseline and three idle samples, and the stop follows without a stage error.
  printf '%s\n' 100 unavailable unavailable unavailable unavailable unavailable > "${MOCK_DIR}/samples-dump-progress.json"
  printf '%s\n' 100 100 100 100 > "${MOCK_DIR}/samples-dump-confirm.json"
  RunDump CrashResponse paused
  [ "${status}" -eq 0 ]; [ ! -e "${MOCK_DIR}/unexpected" ]
  [ "$(Samples dump-progress.json | uniq -c | sed 's/^ *//')" = "$(printf '%s\n' '1 100 waiting baseline-recorded' \
    '5 unavailable failure statistics-unavailable')" ]
  grep -qF 'WARN: dump progress: disk statistics unavailable for 5 samples in a row during the evidence capture; sampling stops until the post-capture window' \
    "${MOCK_DIR}/out/watcher.log"
  # No pod phase read during the capture: the window alone tells a terminated pod from a failure.
  [ "$(grep -c 'get pod virt-launcher-synthetic -n synthetic-ns' "${MOCK_DIR}/calls" || true)" -eq 0 ]
  [ "$(Samples dump-confirm.json)" = "$(printf '%s\n' '100 waiting baseline-recorded' '100 waiting no-progress-observed' \
    '100 waiting no-progress-observed' '100 complete pre-quiescent-at-baseline')" ]
  (($(CallLine first '^sampler stopped \(running: no\)$') < $(CallLine first '^progress-step dump-confirm\.json ')))
  (($(CallLine last '^progress-step dump-confirm\.json ') < $(CallLine first '^virtctl stop ')))
  [ ! -s "${MOCK_DIR}/out/stage-errors.jsonl" ]
  [ "$(<"${MOCK_DIR}/clock")" = "$(printf '%s\n' 'sleep 60 now=60' 'sleep 5 now=65' 'sleep 5 now=70' 'sleep 5 now=75' \
    'sleep 10 now=85')" ]
}

@test 'watcher dump progress: on the real clock, cleanup ends the sampler during its pause and leaves no process or state behind' {
  [[ -r "/proc/$$/task/$$/children" ]] || skip 'the kernel does not list child processes in /proc/<pid>/task/<tid>/children'
  printf '%s\n' 100 100 > "${MOCK_DIR}/samples-dump-progress.json"
  # The sampler takes its first sample after the baseline and then pauses for the whole --interval of 600 s (a real sleep).
  # PauseChild PID: prints the child of PID that runs sleep, if any (status 1 when there is none).
  function PauseChild () {
      typeset child='' comm=''
      for child in $(<"/proc/${1:?}/task/${1}/children"); do
          comm="$(<"/proc/${child}/comm")" || continue
          [[ "${comm}" != sleep ]] || { echo "${child}"; return 0; }
      done
      return 1
  }
  # shellcheck disable=SC2154 # progressPid is the watcher's own, set by StartDumpMonitor.
  function CancelDuringCapture () {
      typeset samplerPid='' pausePid='' samplerState=gone pauseState=none
      typeset -i tries=0 started=0
      StartDumpMonitor
      samplerPid="${progressPid}"
      until pausePid="$(PauseChild "${samplerPid}")" || ((tries++ >= 600)); do "${REAL_SLEEP}" 0.05; done
      started="${SECONDS}"
      Cleanup
      ! kill -0 "${samplerPid}" 2>/dev/null || samplerState=running
      if [[ -n "${pausePid}" ]]; then pauseState=gone; ! kill -0 "${pausePid}" 2>/dev/null || pauseState=running; fi
      printf 'cancel seconds=%s sampler=%s pause=%s progressPid=%s\n' "$((SECONDS - started))" "${samplerState}" "${pauseState}" \
          "${progressPid:-none}" >> "${MOCK_DIR}/calls"
  }
  export -f PauseChild CancelDuringCapture
  RunDump MOCK_REAL_CLOCK=1 MOCK_INTERVAL=600 CancelDuringCapture
  [ "${status}" -eq 0 ]; [ ! -e "${MOCK_DIR}/unexpected" ]
  [ "$(Samples dump-progress.json)" = "$(printf '%s\n' '100 waiting baseline-recorded' '100 waiting no-progress-observed')" ]
  [[ "$(grep '^cancel ' "${MOCK_DIR}/calls")" =~ ^cancel\ seconds=([0-9]+)\ sampler=gone\ pause=gone\ progressPid=none$ ]]
  ((BASH_REMATCH[1] < 30))
  # The private run directory, with the sampler's state, is gone too.
  [ ! -e "${MOCK_DIR}/rundir" ]
}

@test 'watcher memory export: the dump downloads through --port-forward and only the export the run created is deleted' {
  typeset target="${MOCK_DIR}/out/.vm-memory.elf.tmp" downloadStatus=''
  typeset exportPath='/apis/export.kubevirt.io/v1beta1/namespaces/synthetic-ns/virtualmachineexports/bsod-memdump-synthetic-run'
  typeset downloadCall="virtctl vmexport download bsod-memdump-synthetic-run -n synthetic-ns --output ${target}"
  typeset listCall='oc --request-timeout=30s get virtualmachineexports.export.kubevirt.io -n synthetic-ns -o json'
  downloadCall+=' --format gzip --port-forward --insecure --keep-vme'
  for downloadStatus in 0 1; do
    echo "case: download exit status ${downloadStatus}"
    RunExport "${downloadStatus}" "${target}"
    [ "${status}" -eq "${downloadStatus}" ]
    [ ! -e "${MOCK_DIR}/unexpected" ]
    # In order: the run lists the namespace's exports (read-only; none exports the PVC), right then creates its own export of the
    # memory-dump PVC, waits until it is Ready, downloads it once through the API server (--port-forward) instead of the export
    # Route, and then, whatever the download's outcome, deletes that export by name with its UID as precondition. No other
    # export is deleted. (Pauses of the progress loop are left out: their number depends on when the background download ends.)
    [ "$(grep -v '^sleep ' "${MOCK_DIR}/calls")" = "$(printf '%s\n' "${listCall}" \
      'oc --request-timeout=30s create -f - -o jsonpath={.metadata.uid}' \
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
    # The list is bounded by timeout(1) as well as by its request timeout.
    grep -qxF -- "--signal=TERM --kill-after=5 30 ${listCall}" "${MOCK_DIR}/timeout-calls"
  done
}

# VmeItem NAME APIGROUP KIND SOURCE [EXTRA]: one VirtualMachineExport list item as JSON; APIGROUP `-` leaves the field out,
#   `null` makes it null and an empty APIGROUP is the empty string; EXTRA is a jq object merged into the item (status,
#   metadata additions).
VmeItem() {
  jq -cn --arg name "${1:?}" --arg group "${2?}" --arg kind "${3:?}" --arg source "${4:?}" --argjson extra "${5:-{\}}" '
    {apiVersion: "export.kubevirt.io/v1beta1", kind: "VirtualMachineExport", metadata: {name: $name, namespace: "synthetic-ns"},
     spec: {source: ({kind: $kind, name: $source} + (if $group == "-" then {} elif $group == "null" then {apiGroup: null}
       else {apiGroup: $group} end)), ttlDuration: "2h"}} * $extra'
}

# WriteVmeList FILE ITEM...: the List document `oc get virtualmachineexports -o json` prints, with the given items; an empty
#   ITEM (a VmeItem that failed) fails the test.
WriteVmeList() {
  typeset file="${1:?}" item=''; (($#)) && shift
  for item in "$@"; do [[ -n "${item}" ]] || return 1; done
  printf '%s\n' "$@" | jq -s '{apiVersion: "v1", kind: "List", items: ., metadata: {resourceVersion: ""}}' > "${file}"
  [ "$(jq '.items | length' "${file}")" -eq "$#" ]
}

@test 'watcher memory export: another export of the memory-dump PVC, terminating or manual, stops the export step with nothing created or deleted' {
  typeset target="${MOCK_DIR}/out/.vm-memory.elf.tmp" message=''
  typeset listCall='oc --request-timeout=30s get virtualmachineexports.export.kubevirt.io -n synthetic-ns -o json'
  # The core group in each of its forms (empty, left out, null), a terminating export, a manually created one without labels
  #   or status, and exports that do not block: another PVC, a VirtualMachine source of the same name, a PersistentVolumeClaim
  #   kind of another group and a kind in other case.
  vmeList="${MOCK_DIR}/vme-conflicts.json"
  WriteVmeList "${vmeList}" \
    "$(VmeItem other-tool-export '' PersistentVolumeClaim synthetic-memdump-pvc '{"status":{"phase":"Ready"}}')" \
    "$(VmeItem not-mine-1 '' PersistentVolumeClaim another-pvc '{"status":{"phase":"Ready"}}')" \
    "$(VmeItem group-left-out - PersistentVolumeClaim synthetic-memdump-pvc '{"status":{"phase":"Pending"}}')" \
    "$(VmeItem vm-source kubevirt.io VirtualMachine synthetic-memdump-pvc)" \
    "$(VmeItem leaving null PersistentVolumeClaim synthetic-memdump-pvc '{"metadata":{"deletionTimestamp":"2026-01-01T00:00:00Z"},"status":{"phase":"Terminated"}}')" \
    "$(VmeItem other-group example.com PersistentVolumeClaim synthetic-memdump-pvc)" \
    "$(VmeItem other-case '' persistentvolumeclaim synthetic-memdump-pvc)" \
    "$(VmeItem by-hand '' PersistentVolumeClaim synthetic-memdump-pvc)"
  RunExport 0 "${target}"
  [ "${status}" -eq 1 ]; [ ! -e "${MOCK_DIR}/unexpected" ]
  # Only the read-only list ran: no create, wait, download or delete; no file was written to the target.
  [ "$(<"${MOCK_DIR}/calls")" = "${listCall}" ]
  [ ! -e "${MOCK_DIR}/export-create.json" ]; [ ! -e "${MOCK_DIR}/export-delete.json" ]; [ ! -e "${target}" ]
  message='memory-dump PVC synthetic-memdump-pvc is already exported in namespace synthetic-ns by VirtualMachineExport'
  message+=' other-tool-export (phase Ready), group-left-out (phase Pending), leaving (phase Terminated, terminating),'
  message+=' by-hand (phase unknown); this run creates no export of it and changes or deletes none of them: check whether'
  message+=' each is still needed (one marked terminating is already being removed)'
  [ "$(jq -sc 'map([.stage, .error])' "${MOCK_DIR}/out/stage-errors.jsonl")" = "$(jq -cn --arg m "${message}" '[["memory", $m]]')" ]
  grep -qF "ERROR [memory]: ${message}" "${MOCK_DIR}/out/watcher.log"
  # One blocker alone stops it too, whatever it is.
  WriteVmeList "${vmeList}" "$(VmeItem by-hand - PersistentVolumeClaim synthetic-memdump-pvc)"
  RunExport 0 "${target}"
  [ "${status}" -eq 1 ]; [ "$(<"${MOCK_DIR}/calls")" = "${listCall}" ]; [ ! -e "${MOCK_DIR}/export-create.json" ]
  grep -qF 'by VirtualMachineExport by-hand (phase unknown); this run creates no export' "${MOCK_DIR}/out/stage-errors.jsonl"
}

@test 'watcher memory export: exports of other sources, and no export at all, let the run create its own export' {
  typeset target="${MOCK_DIR}/out/.vm-memory.elf.tmp"
  typeset listCall='oc --request-timeout=30s get virtualmachineexports.export.kubevirt.io -n synthetic-ns -o json'
  typeset createCall='oc --request-timeout=30s create -f - -o jsonpath={.metadata.uid}' scenario=''
  vmeList="${MOCK_DIR}/vme-others.json"
  for scenario in others empty; do
    echo "case: ${scenario}"
    if [[ "${scenario}" == others ]]; then
      WriteVmeList "${vmeList}" "$(VmeItem not-mine-1 '' PersistentVolumeClaim another-pvc)" \
        "$(VmeItem vm-source kubevirt.io VirtualMachine synthetic-memdump-pvc)" \
        "$(VmeItem other-group example.com PersistentVolumeClaim synthetic-memdump-pvc)" \
        "$(VmeItem other-case '' persistentvolumeclaim synthetic-memdump-pvc)" \
        "$(VmeItem prefix '' PersistentVolumeClaim synthetic-memdump-pvc-2)"
    else
      WriteVmeList "${vmeList}"
    fi
    RunExport 0 "${target}"
    [ "${status}" -eq 0 ]; [ ! -e "${MOCK_DIR}/unexpected" ]; [ ! -s "${MOCK_DIR}/out/stage-errors.jsonl" ]
    # The list is the call right before the create, and the export goes on as before.
    [ "$(grep -v '^sleep ' "${MOCK_DIR}/calls" | head -n 2)" = "$(printf '%s\n' "${listCall}" "${createCall}")" ]
    [ -e "${MOCK_DIR}/export-create.json" ]; [ -e "${MOCK_DIR}/export-delete.json" ]; [ "$(<"${target}")" = 'synthetic dump' ]
  done
}

@test 'watcher memory export: lists shaped as the API returns them are read, and the list never reaches the trace' {
  typeset target="${MOCK_DIR}/out/.vm-memory.elf.tmp" marker='synthetic-annotation-marker' extra='' scenario='' trace=''
  typeset listCall='oc --request-timeout=30s get virtualmachineexports.export.kubevirt.io -n synthetic-ns -o json'
  typeset createCall='oc --request-timeout=30s create -f - -o jsonpath={.metadata.uid}' message=''
  typeset -a itemArr=()
  # Server-set fields as a list returns them (uid, resourceVersion, generation, timestamps, labels, annotations with the
  #   marker, finalizers, managedFields, a token Secret reference, status conditions and links), on exports of other
  #   sources in the v1beta1 and v1alpha1 versions.
  extra="$(jq -cn --arg marker "${marker}" '{metadata: {uid: "00000000-0000-4000-8000-000000000001", resourceVersion: "12345",
    generation: 1, creationTimestamp: "2026-01-01T00:00:00Z", labels: {"app.kubernetes.io/name": "synthetic"},
    annotations: {"synthetic.example/note": $marker}, finalizers: ["export-finalizer"],
    managedFields: [{manager: "synthetic-manager", operation: "Update", apiVersion: "export.kubevirt.io/v1beta1",
      fieldsType: "FieldsV1", fieldsV1: {"f:spec": {}}}]},
    spec: {tokenSecretRef: "synthetic-token-secret"},
    status: {phase: "Ready", serviceName: "virt-export-synthetic", tokenSecretRef: "synthetic-token-secret",
      conditions: [{type: "Ready", status: "True", reason: "PodReady"}],
      links: {internal: {cert: $marker, volumes: [{name: "synthetic", formats: [{format: "raw",
        url: "https://virt-export-synthetic.synthetic-ns.svc/volumes/synthetic/disk.img"}]}]}}}}')"
  itemArr=("$(VmeItem other-pvc '' PersistentVolumeClaim another-pvc "${extra}")"
    "$(VmeItem vm-source kubevirt.io VirtualMachine synthetic-memdump-pvc "$(jq -c '. * {apiVersion: "export.kubevirt.io/v1alpha1"}' <<<"${extra}")")")
  vmeList="${MOCK_DIR}/vme-api.json"
  for scenario in List VirtualMachineExportList blocked; do
    echo "case: ${scenario}"
    if [[ "${scenario}" == VirtualMachineExportList ]]; then
      # The typed list the API serves (raw), with its resourceVersion.
      printf '%s\n' "${itemArr[@]}" | jq -s '{apiVersion: "export.kubevirt.io/v1beta1", kind: "VirtualMachineExportList",
        items: ., metadata: {resourceVersion: "987"}}' > "${vmeList}"
    elif [[ "${scenario}" == List ]]; then
      WriteVmeList "${vmeList}" "${itemArr[@]}"
    else
      WriteVmeList "${vmeList}" "${itemArr[@]}" "$(VmeItem in-use '' PersistentVolumeClaim synthetic-memdump-pvc "${extra}")"
    fi
    grep -qF "${marker}" "${vmeList}"
    xtrace=1 RunExport 0 "${target}"
    [ ! -e "${MOCK_DIR}/unexpected" ]
    # The watcher's own trace is on around the check, but nothing of the list is in it (neither the marker nor
    #   managedFields): the check runs untraced in its own subshell and leaves the caller's trace on.
    [[ "${output}" != *"${marker}"* && "${output}" != *managedFields* && "${output}" != *synthetic-token-secret* ]]
    [[ "${output}" == *'+ CheckExportConflicts synthetic-memdump-pvc'* ]]
    ! grep -qF "${marker}" "${MOCK_DIR}/out/watcher.log" "${MOCK_DIR}/out/stage-errors.jsonl"
    trace="${output#*+ CheckExportConflicts synthetic-memdump-pvc}"
    if [[ "${scenario}" == blocked ]]; then
      [ "${status}" -eq 1 ]; [ "$(<"${MOCK_DIR}/calls")" = "${listCall}" ]
      [ ! -e "${MOCK_DIR}/export-create.json" ]; [ ! -e "${MOCK_DIR}/export-delete.json" ]
      message='memory-dump PVC synthetic-memdump-pvc is already exported in namespace synthetic-ns by VirtualMachineExport'
      message+=' in-use (phase Ready); this run creates no export of it and changes or deletes none of them: check whether'
      message+=' each is still needed (one marked terminating is already being removed)'
      [ "$(jq -sc 'map([.stage, .error])' "${MOCK_DIR}/out/stage-errors.jsonl")" = "$(jq -cn --arg m "${message}" '[["memory", $m]]')" ]
      [[ "${trace}" == *'+ return 1'* ]]
    else
      [ "${status}" -eq 0 ]; [ ! -s "${MOCK_DIR}/out/stage-errors.jsonl" ]
      [ "$(grep -v '^sleep ' "${MOCK_DIR}/calls" | head -n 2)" = "$(printf '%s\n' "${listCall}" "${createCall}")" ]
      [ -e "${MOCK_DIR}/export-delete.json" ]; [ "$(<"${target}")" = 'synthetic dump' ]
      [[ "${trace}" == *'+ createdExport=bsod-memdump-synthetic-run'* ]]
    fi
  done
}

@test 'watcher memory export: a list that fails or cannot be interpreted stops the export step, never read as empty' {
  typeset target="${MOCK_DIR}/out/.vm-memory.elf.tmp" item='' scenario='' expected=''
  typeset listCall='oc --request-timeout=30s get virtualmachineexports.export.kubevirt.io -n synthetic-ns -o json'
  typeset interpret='the VirtualMachineExport list of namespace synthetic-ns could not be interpreted (not one complete JSON'
  interpret+=' List of VirtualMachineExports, each with a name and a source; see watcher.log), so another export of memory-dump'
  interpret+=' PVC synthetic-memdump-pvc cannot be ruled out; no export was created'
  # The lookup itself fails: denied (oc's status 1), timed out (timeout's 124) or killed after the grace (137). Each gets its
  #   own message with that status, also when the failed lookup printed a list that would have passed (an empty one here).
  typeset -a lookupArr=('1|Error from server (Forbidden): virtualmachineexports.export.kubevirt.io is forbidden: synthetic denial'
    '124|error: synthetic lookup timed out' '137|error: synthetic lookup killed')
  for item in "${lookupArr[@]}"; do
    echo "case: lookup ${item}"
    vmeListStatus="${item%%|*}" vmeListError="${item#*|}" RunExport 0 "${target}"
    [ "${status}" -eq 1 ]; [ ! -e "${MOCK_DIR}/unexpected" ]; [ "$(<"${MOCK_DIR}/calls")" = "${listCall}" ]
    [ ! -e "${MOCK_DIR}/export-create.json" ]; [ ! -e "${MOCK_DIR}/export-delete.json" ]
    expected="cannot list the VirtualMachineExports of namespace synthetic-ns (status ${item%%|*}, see watcher.log), so another"
    expected+=' export of memory-dump PVC synthetic-memdump-pvc cannot be ruled out; no export was created'
    [ "$(jq -sc 'map([.stage, .error])' "${MOCK_DIR}/out/stage-errors.jsonl")" = "$(jq -cn --arg m "${expected}" '[["memory", $m]]')" ]
    grep -qxF "${item#*|}" "${MOCK_DIR}/out/watcher.log"
  done
  # Output it cannot interpret: not JSON, empty, two documents, no items list, an item without a name or a source, and a
  #   source whose fields have the wrong types; one unreadable item among blockers is refused the same way. Also not a
  #   complete List of VirtualMachineExports: no kind or another kind (an API Status), a continue token or remaining items
  #   (a partial list), unreadable list metadata, and an item of another kind.
  vmeList="${MOCK_DIR}/vme-bad.json"
  typeset -a badArr=('not json' '' '{"kind":"List","items":[]} {"kind":"List","items":[]}' '{"kind":"List"}'
    '{"kind":"List","items":{}}'
    '{"kind":"List","items":[{"spec":{"source":{"apiGroup":"","kind":"PersistentVolumeClaim","name":"x"}}}]}'
    '{"kind":"List","items":[{"metadata":{"name":"x"},"spec":{}}]}'
    '{"kind":"List","items":[{"metadata":{"name":"x"},"spec":{"source":{"apiGroup":1,"kind":"PersistentVolumeClaim","name":"x"}}}]}'
    '{"kind":"List","items":[{"metadata":{"name":"x"},"spec":{"source":{"apiGroup":"","kind":"PersistentVolumeClaim","name":7}}}]}'
    '{"items":[]}' '{"kind":"Status","status":"Failure","items":[]}'
    '{"kind":"List","items":[],"metadata":{"continue":"synthetic-token","remainingItemCount":3}}'
    '{"kind":"List","items":[],"metadata":{"remainingItemCount":2}}' '{"kind":"List","items":[],"metadata":"synthetic"}'
    "{\"kind\":\"List\",\"items\":[$(VmeItem pod '' PersistentVolumeClaim another-pvc '{"kind":"Pod"}')]}"
    "{\"kind\":\"List\",\"items\":[$(VmeItem blocker '' PersistentVolumeClaim synthetic-memdump-pvc),{\"metadata\":{\"name\":\"y\"}}]}")
  # The last two cases really are valid JSON: an item of kind Pod, and one blocker with one unreadable item.
  [ "$(jq -c '[.items[].kind]' <<<"${badArr[-2]}")" = '["Pod"]' ]
  [ "$(jq -c '[.items[].metadata.name]' <<<"${badArr[-1]}")" = '["blocker","y"]' ]
  for item in "${badArr[@]}"; do
    echo "case: ${item:0:60}"
    printf '%s' "${item}" > "${vmeList}"
    RunExport 0 "${target}"
    [ "${status}" -eq 1 ]; [ ! -e "${MOCK_DIR}/unexpected" ]
    [ "$(<"${MOCK_DIR}/calls")" = "${listCall}" ]; [ ! -e "${MOCK_DIR}/export-create.json" ]; [ ! -e "${MOCK_DIR}/export-delete.json" ]
    [ "$(jq -sc 'map([.stage, .error])' "${MOCK_DIR}/out/stage-errors.jsonl")" = "$(jq -cn --arg m "${interpret}" '[["memory", $m]]')" ]
    # jq's own reason (worded by the jq version) is in watcher.log, as the message says.
    grep -Eq '^(jq: )?(error|parse error)' "${MOCK_DIR}/out/watcher.log"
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

@test 'watcher cleanup: a refused run directory keeps its files, while the run's own export and private files are still removed' {
  typeset exportPath='/apis/export.kubevirt.io/v1beta1/namespaces/synthetic-ns/virtualmachineexports/bsod-memdump-synthetic-run'
  # The run directory replaced at its path, then refused by the identity check before the extraction: the EXIT cleanup
  #   (here installed as the watcher installs it, around the real CheckRunDirIdentity) deletes the export this run created
  #   and its private directory, but removes no file from the directory now at that path, even one named like the
  #   watcher's temporary domain XML; the approved directory, which the path no longer reaches, is not reached either.
  # shellcheck disable=SC2034,SC2154 # createdExport and createdExportUid are the watcher's own; the EXIT trap sets cleanupStatus.
  function RefuseThenCleanUp () {
      createdExport=bsod-memdump-synthetic-run; createdExportUid=synthetic-uid
      printf 'approved\n' > "${outDir}/.domain-bsod.xml.tmp"
      mv -T -- "${outDir}" "${outDir}.approved"; mkdir -m 0700 -- "${outDir}"
      printf 'not this run\n' > "${outDir}/.domain-bsod.xml.tmp"
      trap 'cleanupStatus=$?; Cleanup; printf "status=%s end=%s\n" "${cleanupStatus}" "${SECONDS}" > "${MOCK_DIR}/result"' EXIT
      CheckRunDirIdentity 'before the offline extraction' 'the extraction does not run and the watcher writes nothing more there'
  }
  export -f RefuseThenCleanUp
  rm -f "${MOCK_DIR}/result" "${MOCK_DIR}/unexpected" "${MOCK_DIR}/export-delete.json"
  run bash "${driver}" export RefuseThenCleanUp
  printf '%s\n' "${output}"
  [ "${status}" -eq 1 ]; [ "$(<"${MOCK_DIR}/result")" = 'status=1 end=0' ]; [ ! -e "${MOCK_DIR}/unexpected" ]
  [[ "${output}" == *"bsod-watcher: ERROR: run directory ${MOCK_DIR}/out is not the directory preflight approved before the offline extraction"* ]]
  [ "$(<"${MOCK_DIR}/out/.domain-bsod.xml.tmp")" = 'not this run' ]
  [ "$(<"${MOCK_DIR}/out.approved/.domain-bsod.xml.tmp")" = approved ]
  [ "$(grep -c "^oc --request-timeout=30s delete -f - --raw ${exportPath}$" "${MOCK_DIR}/calls")" -eq 1 ]
  jq -e '.preconditions == {uid: "synthetic-uid"}' "${MOCK_DIR}/export-delete.json" > /dev/null
  [ ! -e "${MOCK_DIR}/rundir" ]
  # The approved run directory still at its path: its temporary domain XML is removed, and nothing else in it.
  rm -rf "${MOCK_DIR}/out" "${MOCK_DIR}/out.approved" "${MOCK_DIR}/result"
  function CleanUpApproved () {
      printf 'this run\n' > "${outDir}/.domain-bsod.xml.tmp"; printf 'evidence\n' > "${outDir}/domain-bsod.xml"; Cleanup
  }
  export -f CleanUpApproved
  run bash "${driver}" export CleanUpApproved
  printf '%s\n' "${output}"
  [ "${status}" -eq 0 ]; [ ! -e "${MOCK_DIR}/out/.domain-bsod.xml.tmp" ]; [ "$(<"${MOCK_DIR}/out/domain-bsod.xml")" = evidence ]
  # Before the identity is known (no metadata read yet), nothing is removed from the directory at that path.
  rm -rf "${MOCK_DIR}/out" "${MOCK_DIR}/result"
  # shellcheck disable=SC2034,SC2154 # metaArr is the watcher's own.
  function CleanUpUnknown () {
      metaArr[outputDirIdentity]=''; printf 'unknown\n' > "${outDir}/.domain-bsod.xml.tmp"; Cleanup
  }
  export -f CleanUpUnknown
  run bash "${driver}" export CleanUpUnknown
  printf '%s\n' "${output}"
  [ "${status}" -eq 0 ]; [ "$(<"${MOCK_DIR}/out/.domain-bsod.xml.tmp")" = unknown ]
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
