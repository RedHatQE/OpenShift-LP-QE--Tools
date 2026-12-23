#!/usr/bin/env bats

load test-helper

setup() {
  setup_temp
  hostDir="$REPO_ROOT/src/scripts/host"
  reliability="$hostDir/reliability.py"
  fixtures="$REPO_ROOT/test/fixtures"
  REAL_PYTHON="$(command -v python3)"
  # Agent commands bridge--host-guest.py sends during preflight (MakePreflightMocks); extra RunPreflight settings.
  AGENT_LOG="$BATS_TMPDIR/agent.log"
  preflightEnvArr=()
  mkdir -p "$BATS_TMPDIR/mockbin"
}

teardown() { teardown_temp; }

MakePythonAndFindmntMocks() {
  cat > "$BATS_TMPDIR/mockbin/python3" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == -c && "${2:-}" == 'import Evtx.Evtx' ]]; then exit 0; fi
exec "$REAL_PYTHON" "$@"
EOF
  # Reports the filesystem that contains the evidence directory, as `findmnt -J -b -T` does. In the run-output queries
  #   (`-o TARGET,MAJ:MIN`) for the path RUN_MOUNT_PATH (the run directory, or the evidence directory before the run
  #   directory is created), RUN_MOUNT_TARGET and RUN_MOUNT_DEVICE replace the target and MAJ:MIN, as for another
  #   filesystem mounted there, or for the root filesystem once the evidence mount went away.
  cat > "$BATS_TMPDIR/mockbin/findmnt" <<'EOF'
#!/usr/bin/env bash
[[ -z "${FINDMNT_LOG:-}" ]] || printf '%s\n' "$*" >> "$FINDMNT_LOG"
target="${MOUNT_TARGET:-$EVIDENCE_ROOT}" device=0:99 path='' columns='' previous=''
for argument in "$@"; do
  [[ "$previous" != -T ]] || path="$argument"; [[ "$previous" != -o ]] || columns="$argument"; previous="$argument"
done
if [[ -n "${RUN_MOUNT_PATH:-}" && "$path" == "$RUN_MOUNT_PATH" && "$columns" == TARGET,MAJ:MIN ]]; then
  target="$RUN_MOUNT_TARGET" device="$RUN_MOUNT_DEVICE"
fi
jq -n --arg target "$target" --arg source "${MOUNT_SOURCE:-server:/evidence}" --arg fstype "${MOUNT_FSTYPE:-xfs}" \
  --arg device "$device" --argjson avail "${MOUNT_AVAIL:-214748364800}" \
  '{filesystems:[{target:$target,source:$source,fstype:$fstype,"maj:min":$device,avail:$avail}]}'
EOF
  chmod +x "$BATS_TMPDIR/mockbin/python3" "$BATS_TMPDIR/mockbin/findmnt"
}

# Default validator JSON accepted by the guest jq checks.
PREFLIGHT_OK_JSON='{"script":"validate-crash-settings.ps1","action":"validated","ok":true,"matchesRecommended":true,"current":{"AutoReboot":0},"pageFile":{"configured":"C:\\pagefile.sys 2048 4096","adequate":true}}'

# MakePreflightMocks: inert stand-ins for every external command preflight runs. The cluster `oc` (oc-cluster) answers
#   preflight's own calls from the fixtures and exits 92 for anything else. Preflight reaches the guest only through
#   the real bridge--host-guest.py, whose agent commands (-n NS exec POD -c compute -- virsh qemu-agent-command ...)
#   the dispatching `oc` logs to AGENT_LOG and answers inertly: only the agent ping, file uploads and preflight's three
#   fixed read-only guest commands (validator run, path check, dump inventory) get a reply; any other agent command,
#   and every curl, virsh or kubectl call, is recorded in ${OC_LOG}.blocked and refused.
MakePreflightMocks() {
  MakePythonAndFindmntMocks
  mkdir -p "$BATS_TMPDIR/guest"
  : > "$BATS_TMPDIR/guest/validate-crash-settings.ps1"
  cat > "$BATS_TMPDIR/mockbin/virtctl" <<'EOF'
#!/usr/bin/env bash
[[ -z "${VIRTCTL_LOG:-}" ]] || printf '%s\n' "$*" >> "$VIRTCTL_LOG"
[[ "$*" == *'memory-dump get --help'* || "$*" == *'memory-dump download --help'* ]] && exit 0
exit 90
EOF
  cat > "$BATS_TMPDIR/mockbin/oc-cluster" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == --request-timeout=* ]] && shift
printf '%s\n' "$*" >> "$OC_LOG"
if [[ "${HANG_VM_GET:-0}" == 1 && "$1 $2" == 'get vm' ]]; then sleep 1; exit 1; fi
case "$1 $2" in
  'get vm') cat "${VM_JSON:-$FIXTURE_DIR/vm-manual.json}" ;;
  'get vmi') cat "${VMI_JSON:-$FIXTURE_DIR/vmi-running.json}" ;;
  'get pod')
    if [[ "$*" == *'kubevirt.io/vm='* ]]; then cat "$FIXTURE_DIR/pods-running.json"
    else printf '%s' "${PROBE_PHASE:-Succeeded}"
    fi ;;
  'get pvc')
    if [[ "$3" == fixture-memory ]]; then
      # MEMORY_PVC_JSON: the memory-dump PVC (default: the Bound fixture). While that file does not exist the PVC is not
      # found; `apply -f` below then creates it.
      memoryPvc="${MEMORY_PVC_JSON:-$FIXTURE_DIR/pvc-memory-dump.json}"
      if [[ ! -e "$memoryPvc" ]]; then
        [[ "$*" == *--ignore-not-found* ]] || { echo 'Error from server (NotFound): persistentvolumeclaims "fixture-memory" not found' >&2; exit 1; }
      elif [[ "$*" == *'jsonpath={.status.phase}'* ]]; then jq -j .status.phase "$memoryPvc"
      else cat "$memoryPvc"
      fi
    elif [[ "$3" == fixture-evidence-pvc ]]; then cat "$FIXTURE_DIR/pvc-evidence.json"
    else cat "$FIXTURE_DIR/pvc-rootdisk.json"
    fi ;;
  'get storageclass') cat "$FIXTURE_DIR/storageclass.json" ;;
  'get volumesnapshotclass') cat "$FIXTURE_DIR/volumesnapshotclass.json" ;;
  'auth can-i')
    # CAN_I_DENY: answer "no" (exit 1, as oc does) to the access check whose arguments contain it. CAN_I_ERROR: fail that
    # check without an answer, as oc does when the API request fails. CAN_I_REPLY_TO: print CAN_I_REPLY to that check and
    # exit with CAN_I_REPLY_STATUS.
    if [[ -n "${CAN_I_DENY:-}" && "$*" == *"$CAN_I_DENY"* ]]; then echo no; exit 1; fi
    if [[ -n "${CAN_I_ERROR:-}" && "$*" == *"$CAN_I_ERROR"* ]]; then
      echo 'error: You must be logged in to the server (Unauthorized)' >&2; exit 1
    fi
    if [[ -n "${CAN_I_REPLY_TO:-}" && "$*" == *"$CAN_I_REPLY_TO"* ]]; then
      printf '%s\n' "$CAN_I_REPLY"; exit "$CAN_I_REPLY_STATUS"
    fi
    echo yes ;;
  'exec -n') cat "$FIXTURE_DIR/domain-rootdisk.fixture" ;;
  'apply -f')
    applied="$(cat)"; printf '%s\n' "$applied" >> "$APPLY_LOG"
    # A memory-dump PVC created while MEMORY_PVC_JSON does not exist binds at once, with the requested size as its
    # capacity unless MEMORY_PVC_PROVISIONED gives another.
    if [[ -n "${MEMORY_PVC_JSON:-}" && ! -e "$MEMORY_PVC_JSON" ]] &&
       jq -e '.kind == "PersistentVolumeClaim" and .metadata.name == "fixture-memory"' <<<"$applied" > /dev/null; then
      jq --arg capacity "${MEMORY_PVC_PROVISIONED:-}" \
        '.status = {phase: "Bound", capacity: {storage: (if $capacity == "" then .spec.resources.requests.storage else $capacity end)}}' \
        <<<"$applied" > "$MEMORY_PVC_JSON"
    fi ;;
  'delete pod') exit 0 ;;
  *)
    if [[ "$1" == api-resources ]]; then echo volumesnapshots.snapshot.storage.k8s.io
    else echo "unexpected oc: $*" >&2; exit 92
    fi ;;
esac
EOF
  cat > "$BATS_TMPDIR/mockbin/oc" <<'EOF'
#!/usr/bin/env bash
if [[ "$1 $3 $5 $6 $7 $8 $9" != '-n exec -c compute -- virsh qemu-agent-command' ]]; then exec "${0%/*}/oc-cluster" "$@"; fi
printf '%s\n' "$*" >> "${AGENT_LOG}"
typeset qmp="${!#}" arguments='' out=''
case "$(jq -r .execute <<<"${qmp}")" in
  (guest-ping) echo '{"return":{}}';;
  (guest-file-open) echo '{"return":1000}';;
  # A write acknowledges exactly the bytes of its chunk, as the agent does (the bridge refuses anything else).
  (guest-file-write) printf '{"return":{"count":%d,"eof":false}}\n' "$(jq -r '.arguments."buf-b64"' <<<"${qmp}" | base64 -d | wc -c)";;
  (guest-file-close) echo '{"return":{}}';;
  (guest-exec)
    arguments="$(jq -c .arguments <<<"${qmp}")"
    case "${arguments}" in
      (*'"-File"'*) echo validator;;
      (*dumpParent=*) echo paths;;
      (*MEMORY.DMP*) echo inventory;;
      (*) printf 'agent %s\n' "${arguments}" >> "${OC_LOG}.blocked"; echo 'unexpected guest command' >&2; exit 93;;
    esac > "${AGENT_LOG}.last"
    echo '{"return":{"pid":4242}}';;
  (guest-exec-status)
    case "$(<"${AGENT_LOG}.last")" in
      (validator)
        if [[ -n "${PSFILE_EXIT:-}" ]]; then
          # A guest execution policy that blocks the script: PowerShell's error on stderr and its exit code, no output.
          jq -cn --argjson code "${PSFILE_EXIT}" --arg err "$(printf '%s' 'validate-crash-settings.ps1 cannot be loaded because running scripts is disabled on this system.' | base64 -w0)" \
            '{return:{exited:true,exitcode:$code,"err-data":$err}}'
          exit 0
        fi
        out="${CFG_JSON:-${PREFLIGHT_OK_JSON}}";;
      (paths) out='{"windows":true,"dumpParent":true}';;
      (inventory) out='[]';;
    esac
    jq -cn --arg out "$(printf '%s' "${out}" | base64 -w0)" '{return:{exited:true,exitcode:0,"out-data":$out}}';;
  (*) printf 'agent %s\n' "${qmp}" >> "${OC_LOG}.blocked"; echo "unexpected agent command: ${qmp}" >&2; exit 93;;
esac
EOF
  typeset tool=''
  for tool in curl virsh kubectl; do
    printf '#!/usr/bin/env bash\necho "blocked: %s $*" >> "${OC_LOG}.blocked"\nexit 97\n' "${tool}" > "$BATS_TMPDIR/mockbin/${tool}"
  done
  chmod +x "$BATS_TMPDIR/mockbin/"{virtctl,oc-cluster,oc,curl,virsh,kubectl}
}

# AssertPassiveGuestCalls: preflight reached the guest only through bridge--host-guest.py, on the launcher Pod (compute
#   container) and <ns>_<vm> domain it exports: the agent ping, the validator and crash-control.json upload, the
#   validator run under the guest's own execution policy, and the fixed read-only path and dump-inventory checks, with
#   nothing refused by the mocks.
AssertPassiveGuestCalls() {
  typeset agentCall='^-n fixture-ns exec virt-launcher-fixture-vm-current -c compute -- '
  agentCall+='virsh qemu-agent-command --timeout [0-9]+ fixture-ns_fixture-vm \{"execute": "guest-'
  [ ! -e "${OC_LOG}.blocked" ]
  [ "$(grep -cvE "${agentCall}" "${AGENT_LOG}" || true)" -eq 0 ]
  grep -qF -- '--timeout 10 fixture-ns_fixture-vm {"execute": "guest-ping"}' "${AGENT_LOG}"
  grep -qF '"path": "C:\\Windows\\Temp\\validate-crash-settings.ps1", "mode": "wb"' "${AGENT_LOG}"
  grep -qF '"path": "C:\\Windows\\Temp\\crash-control.json", "mode": "wb"' "${AGENT_LOG}"
  grep -qF '"arg": ["-NoProfile", "-File", "C:\\Windows\\Temp\\validate-crash-settings.ps1", "-dataFile", "C:\\Windows\\Temp\\crash-control.json"]' "${AGENT_LOG}"
  [ "$(grep -ci 'executionpolicy' "${AGENT_LOG}" || true)" -eq 0 ]
  # Exactly the three fixed guest commands; the mock refuses any other.
  [ "$(grep -c '"execute": "guest-exec"' "${AGENT_LOG}")" -eq 3 ]
  grep -q 'dumpParent=' "${AGENT_LOG}"; grep -q 'MEMORY.DMP' "${AGENT_LOG}"
}

# Isolated app tree for name-based discovery: the real preflight-rhov.sh, reliability.py and bridge--host-guest.py are
# linked in, every other input is an inert placeholder, so cases do not depend on which files the checkout has.
MakePreflightTree() {
  local srcRoot="$BATS_TMPDIR/app/src" item
  mkdir -p "$srcRoot/scripts/guest" "$srcRoot/scripts/host" "$srcRoot/data"
  ln -s "$hostDir/preflight-rhov.sh" "$srcRoot/scripts/host/preflight-rhov.sh"
  ln -s "$reliability" "$srcRoot/scripts/host/reliability.py"
  ln -s "$hostDir/bridge--host-guest.py" "$srcRoot/scripts/host/bridge--host-guest.py"
  for item in extract--guest-os--crash-info.sh collect-host-signals.sh; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "$srcRoot/scripts/host/$item"; chmod +x "$srcRoot/scripts/host/$item"
  done
  : > "$srcRoot/scripts/guest/validate-crash-settings.ps1"
  echo '{}' > "$srcRoot/data/crash-control.json"
  preflightBin="$srcRoot/scripts/host/preflight-rhov.sh"
}

# A synthetic explicit guestfs image (tag plus digest) that RunPreflight passes as --guestfs-image by default.
FIXTURE_IMAGE='registry.test/recovery:latest@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'

# Optional inputs: preflightBin (default: in-tree script), validatorOverride (unset: the inert fixture;
# empty: discover by name), configureDumpsOverride, preflightOut (default: a pre-created
# $EVIDENCE_ROOT/<run ID>, as bsod-runner.sh and bsod-watcher.sh create it), minFreeGiB,
# guestFsImageFlag (default: FIXTURE_IMAGE; empty: no --guestfs-image flag), guestFsImageEnv
# (BSOD_DET__GUEST_FS__CTR_IMG), preflightRunId (default: fixture-run-001), preflightEnvArr (extra NAME=value
# settings) and preflightExtraArr (extra arguments). Preflight runs in a cleared environment (no cluster credentials)
# with the MakePreflightMocks stand-ins first on PATH, so every guest call goes through the real bridge to the inert
# agent replies.
RunPreflight() {
  local runId="${preflightRunId:-fixture-run-001}"
  local -a imageArgArr=(--guestfs-image "${guestFsImageFlag-$FIXTURE_IMAGE}")
  [[ -n "${guestFsImageFlag-$FIXTURE_IMAGE}" ]] || imageArgArr=()
  local out="${preflightOut:-$EVIDENCE_ROOT/$runId}"
  [[ -n "${preflightOut:-}" ]] || mkdir -p "$out"
  run env -i PATH="$BATS_TMPDIR/mockbin:$PATH" HOME="$BATS_TMPDIR" TMPDIR="$BATS_TMPDIR" KUBECONFIG=/dev/null \
    REAL_PYTHON="$REAL_PYTHON" EVIDENCE_ROOT="$EVIDENCE_ROOT" FIXTURE_DIR="$fixtures" OC_LOG="$OC_LOG" \
    AGENT_LOG="$AGENT_LOG" CFG_JSON="${CFG_JSON:-}" PREFLIGHT_OK_JSON="$PREFLIGHT_OK_JSON" \
    PROBE_PHASE="${PROBE_PHASE:-}" HANG_VM_GET="${HANG_VM_GET:-0}" \
    MOUNT_TARGET="${MOUNT_TARGET:-}" MOUNT_SOURCE="${MOUNT_SOURCE:-}" MOUNT_FSTYPE="${MOUNT_FSTYPE:-}" \
    MOUNT_AVAIL="${MOUNT_AVAIL:-}" FINDMNT_LOG="$BATS_TMPDIR/findmnt.log" VIRTCTL_LOG="$BATS_TMPDIR/virtctl.log" \
    APPLY_LOG="$BATS_TMPDIR/apply.log" CAN_I_DENY="${CAN_I_DENY:-}" CAN_I_ERROR="${CAN_I_ERROR:-}" \
    CAN_I_REPLY_TO="${CAN_I_REPLY_TO:-}" CAN_I_REPLY="${CAN_I_REPLY:-}" CAN_I_REPLY_STATUS="${CAN_I_REPLY_STATUS:-0}" \
    BSOD_DET__VALIDATE__CRASH_SETTINGS="${validatorOverride-$BATS_TMPDIR/guest/validate-crash-settings.ps1}" \
    BSOD_DET__CONFIGURE__DUMPS="${configureDumpsOverride:-}" BSOD_DET__EVIDENCE__MIN_FREE_GIB="${minFreeGiB:-}" \
    BSOD_DET__GUEST_FS__CTR_IMG="${guestFsImageEnv:-}" "${preflightEnvArr[@]}" \
    bash "${preflightBin:-$hostDir/preflight-rhov.sh}" --ns fixture-ns --vm fixture-vm --out "$out" \
      --metadata "$out/recovery-metadata.json" --run-id "$runId" \
      --evidence-mount "$EVIDENCE_ROOT" --evidence-volume-kind pvc --evidence-storage-id fixture-evidence-pvc \
      --snap-class fixture-snapshot-class \
      "${imageArgArr[@]}" --memory-dump-pvc fixture-memory "${preflightExtraArr[@]}"
}

@test 'preflight proves mount identity, recovery probe, validator, and disk-to-PVC mapping' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"; MakePreflightMocks; preflightExtraArr=()
  RunPreflight
  [ "$status" -eq 0 ]
  metadata="$EVIDENCE_ROOT/fixture-run-001/recovery-metadata.json"
  [ "$(jq -r .guestPvc "$metadata")" = fixture-rootdisk ]
  [ "$(jq -r .diskName "$metadata")" = rootdisk ]
  [ "$(jq -r .diskTarget "$metadata")" = vda ]
  [ "$(jq -r .memoryDumpPvc "$metadata")" = fixture-memory ]
  [ "$(jq -r .evidenceMount.id "$metadata")" = fixture-evidence-pvc ]
  [ "$(jq -r .runId "$metadata")" = fixture-run-001 ]
  [ "$(jq -r .outputDir "$metadata")" = "$(realpath "$EVIDENCE_ROOT/fixture-run-001")" ]
  # The run directory it approved, by device and inode: what the watcher and the extractor check before writing there.
  [ "$(jq -r .outputDirIdentity "$metadata")" = "$(stat -L -c '%d:%i' -- "$EVIDENCE_ROOT/fixture-run-001")" ]
  [ "$(jq -r .namespace "$metadata")" = fixture-ns ]
  [ "$(jq -r .vm "$metadata")" = fixture-vm ]
  [ "$(jq -r .launcherPod "$metadata")" = virt-launcher-fixture-vm-current ]
  [ "$(jq -r .domain "$metadata")" = fixture-ns_fixture-vm ]
  [ "$(jq -r .recoveryImage "$metadata")" = "$FIXTURE_IMAGE" ]
  [ "$(jq -r .recoveryImageContract "$metadata")" = 'bash+guestfish-v2' ]
  [ "$(jq -r 'has("artifacts")' "$metadata")" = false ]
  # The probe Pod satisfies the restricted Pod Security profile.
  jq -se 'map(select(.kind == "Pod")) | length == 1 and (.[0].spec.automountServiceAccountToken == false) and
    (.[0].spec.containers[0].securityContext | .runAsNonRoot == true and .seccompProfile.type == "RuntimeDefault" and
     .allowPrivilegeEscalation == false and .readOnlyRootFilesystem == true and .capabilities.drop == ["ALL"])' "$BATS_TMPDIR/apply.log"
  AssertPassiveGuestCalls
}

@test 'preflight refuses unknown options and an unsupported BSOD_DET__GUEST_AGENT__BIN before any call' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"; MakePreflightMocks
  # Not created in advance, so a refusal must leave the evidence root untouched.
  preflightOut="$EVIDENCE_ROOT/fixture-run-001"
  typeset item='' message=''
  # <argument>|<NAME=value>|<error after "preflight-rhov: ERROR: ">
  typeset -a caseArr=(
    '--require-trigger||[args] unknown argument: --require-trigger'
    "|BSOD_DET__GUEST_AGENT__BIN=$hostDir/bridge--host-guest.py|[args] BSOD_DET__GUEST_AGENT__BIN is not supported"
    '--bogus||[args] unknown argument: --bogus'
  )
  for item in "${caseArr[@]}"; do
    preflightExtraArr=(); preflightEnvArr=()
    [ -z "${item%%|*}" ] || preflightExtraArr=("${item%%|*}")
    item="${item#*|}"; message="${item#*|}"
    [ -z "${item%%|*}" ] || preflightEnvArr=("${item%%|*}")
    RunPreflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"preflight-rhov: ERROR: $message"* ]]
    # Refused while the arguments are read: no tool, cluster, guest or file system call and nothing created.
    [ ! -e "$OC_LOG" ]; [ ! -e "$AGENT_LOG" ]; [ ! -e "$BATS_TMPDIR/virtctl.log" ]; [ ! -e "$BATS_TMPDIR/findmnt.log" ]
    [ ! -e "$preflightOut" ]; [ ! -e "${OC_LOG}.blocked" ]
  done
  # An empty BSOD_DET__GUEST_AGENT__BIN counts as unset: the passive run passes, through the bridge only.
  preflightExtraArr=(); preflightEnvArr=(BSOD_DET__GUEST_AGENT__BIN=)
  RunPreflight
  [ "$status" -eq 0 ]
  AssertPassiveGuestCalls
}

@test 'guest validator is read-only: no download, staging, registry write or reboot code' {
  typeset validator="$REPO_ROOT/src/scripts/guest/validate-crash-settings.ps1"
  [ -r "$validator" ]
  [ ! -e "$REPO_ROOT/src/scripts/guest/configure-dumps.ps1" ]
  # PowerShell names are case-insensitive, so the guard is too.
  typeset pattern='sysinternals|HttpWebRequest|WebClient|Invoke-WebRequest|Invoke-RestMethod|'
  pattern+='Start-BitsTransfer|Expand-Archive|Set-Item|New-Item|Remove-Item|Copy-Item|Move-Item|Rename-Item|'
  pattern+='Set-Content|Add-Content|Out-File|Set-CimInstance|Invoke-CimMethod|Set-WmiInstance|Invoke-WmiMethod|'
  pattern+='fsutil|reg add|\.SetValue\(|Restart-Computer|Stop-Computer|shutdown|Start-Process|Invoke-Expression|msiexec'
  [ "$(grep -ciE "$pattern" "$validator" || true)" -eq 0 ]
}

@test 'source contracts: shipped scripts contain no crash tool, crash command or removed guest helper' {
  typeset scrDir="$REPO_ROOT/src/scripts"
  [ ! -e "$hostDir/guest-agent.py" ]
  typeset -a shippedArr=("$scrDir/bsod-pipeline/bsod-runner.sh" "$hostDir/preflight-rhov.sh" "$hostDir/bsod-watcher.sh"
    "$hostDir/bridge--host-guest.py" "$hostDir/reliability.py" "$scrDir/guest/validate-crash-settings.ps1")
  [ "$(cat "${shippedArr[@]}" | grep -ciE 'notmyfault|exec-crash|guest-agent\.py|intentional-rhov' || true)" -eq 0 ]
  # The runner sends no guest command of its own; the watcher and preflight reach the guest through the bridge.
  [ "$(grep -ci 'powershell' "$scrDir/bsod-pipeline/bsod-runner.sh" || true)" -eq 0 ]
}

@test 'preflight rejects ephemeral evidence storage, bad validator JSON, wrong disk, and failed probe' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"; MakePreflightMocks; preflightExtraArr=()
  rm "$EVIDENCE_ROOT/.bsod-storage-identity"
  MOUNT_FSTYPE=tmpfs; RunPreflight
  [ "$status" -ne 0 ]; [[ "$output" == *'ephemeral evidence filesystem is forbidden: tmpfs'* ]]
  rm -rf "$EVIDENCE_ROOT/fixture-run-001"; unset MOUNT_FSTYPE
  echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"
  CFG_JSON='{"script":"validate-crash-settings.ps1","action":"validated","ok":true,"matchesRecommended":true,"current":{"AutoReboot":0},"pageFile":{"adequate":null}}'
  RunPreflight
  [ "$status" -ne 0 ]; [[ "$output" == *'guest crash settings do not match the golden image'* ]]
  rm -rf "$EVIDENCE_ROOT/fixture-run-001"; unset CFG_JSON
  preflightExtraArr=(--disk-target vdb); RunPreflight
  [ "$status" -ne 0 ]; [[ "$output" == *'does not map uniquely'* ]]
  rm -rf "$EVIDENCE_ROOT/fixture-run-001" "$AGENT_LOG"; preflightExtraArr=(); PROBE_PHASE=Failed; RunPreflight
  [ "$status" -ne 0 ]; [[ "$output" == *'[recovery-image] recovery-image capability probe failed (bash, guestfish and archive tools contract)'* ]]
  # A failed probe stops preflight before the guest and the metadata, so no watcher can be armed for the run; the probe
  #   Pod is deleted.
  [ ! -e "$AGENT_LOG" ]; [ ! -e "$EVIDENCE_ROOT/fixture-run-001/recovery-metadata.json" ]
  grep -qE '^delete pod bsod-probe-[a-z0-9-]+ -n fixture-ns --ignore-not-found' "$OC_LOG"
}

@test 'preflight accepts a plain evidence directory on a larger filesystem' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; MakePreflightMocks; preflightExtraArr=()
  # No identity marker: the evidence directory is checked through the filesystem that contains it.
  # The mount target must be a distinct mount (not /) — evidence on root filesystem is rejected.
  MOUNT_TARGET=/mnt/evidence; RunPreflight
  [ "$status" -eq 0 ]
  grep -qx -- "-J -b -T $(realpath "$EVIDENCE_ROOT") -o TARGET,SOURCE,FSTYPE,MAJ:MIN,AVAIL" "$BATS_TMPDIR/findmnt.log"
  metadata="$EVIDENCE_ROOT/fixture-run-001/recovery-metadata.json"
  jq -e '.evidenceMount == {target:"/mnt/evidence",source:"server:/evidence",fsType:"xfs",device:"0:99",kind:"pvc",id:"fixture-evidence-pvc"}' "$metadata"
  # Evidence on root filesystem (/) must be rejected without test-mode marker.
  rm -rf "$EVIDENCE_ROOT/fixture-run-001" "$OC_LOG" "$BATS_TMPDIR/findmnt.log"; MOUNT_TARGET=/; RunPreflight
  [ "$status" -ne 0 ]; [[ "$output" == *'root filesystem'* ]]
}

@test 'preflight enforces the evidence free-space floor and validates its override first' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; MakePreflightMocks; preflightExtraArr=()
  MOUNT_AVAIL=$((19 * 1024 * 1024 * 1024)); RunPreflight
  [ "$status" -ne 0 ]; [[ "$output" == *'insufficient free space at evidence root'* ]]
  [[ "$output" == *"need >= $((20 * 1024 * 1024 * 1024)) bytes"* ]]
  [ ! -e "$OC_LOG" ]
  rm -rf "$EVIDENCE_ROOT/fixture-run-001"; minFreeGiB=19; RunPreflight
  [ "$status" -eq 0 ]
  rm -rf "$EVIDENCE_ROOT/fixture-run-001"; MOUNT_AVAIL=0; minFreeGiB=0; RunPreflight
  [ "$status" -eq 0 ]
  rm -rf "$EVIDENCE_ROOT/fixture-run-001" "$OC_LOG"; MOUNT_AVAIL=null; RunPreflight
  [ "$status" -ne 0 ]; [[ "$output" == *'findmnt did not report free space'* ]]
  unset MOUNT_AVAIL
  for minFreeGiB in '1 + 1' 020 1000000; do
    rm -rf "$EVIDENCE_ROOT/fixture-run-001" "$OC_LOG" "$BATS_TMPDIR/findmnt.log"; RunPreflight
    [ "$status" -ne 0 ]; [[ "$output" == *'[config] BSOD_DET__EVIDENCE__MIN_FREE_GIB'*'must be a whole number of GiB (0-999999)'* ]]
    [ ! -e "$OC_LOG" ]; [ ! -e "$BATS_TMPDIR/findmnt.log" ]
  done
}

# The running fixture VMI requests 16Gi, so the memory-dump PVC must hold at least 1.5 x 16Gi = 24Gi = 25769803776 bytes.
MEMORY_DUMP_MIN_BYTES=25769803776

# ServeMemoryPvcCapacity JSON: write the Bound memory-dump PVC fixture with .status.capacity set to JSON (null: no
#   capacity) to $BATS_TMPDIR/memory-pvc.json and make RunPreflight serve it (sets preflightEnvArr).
ServeMemoryPvcCapacity() {
  jq --argjson capacity "${1:?}" 'if $capacity == null then del(.status.capacity) else .status.capacity = $capacity end' \
    "$fixtures/pvc-memory-dump.json" > "$BATS_TMPDIR/memory-pvc.json"
  preflightEnvArr=(MEMORY_PVC_JSON="$BATS_TMPDIR/memory-pvc.json")
}

# ResetPreflightRun [PATH...]: remove the previous run's directory, logs and applied documents, and any PATH given.
ResetPreflightRun() {
  rm -rf "$EVIDENCE_ROOT/fixture-run-001" "$OC_LOG" "$AGENT_LOG" "$BATS_TMPDIR/apply.log" "$@"
}

# AssertStoppedInStorage: preflight stopped before the rbac phase, the probe Pod and the guest, and wrote no metadata.
#   One && chain, so the result holds also where errexit is off (e.g. `AssertStoppedInStorage || ...`).
AssertStoppedInStorage() {
  [ "$status" -ne 0 ] && [ "$(grep -c '^auth can-i' "$OC_LOG" || true)" -eq 0 ] && [ ! -e "$AGENT_LOG" ] &&
    [ ! -e "$EVIDENCE_ROOT/fixture-run-001/recovery-metadata.json" ]
}

# AssertNoPvcChange: in this run preflight applied no PVC, and its only other writes were `apply -f -` (the probe Pod)
#   and Pod deletions: no PVC was created, resized, replaced or deleted (a PVC write is caught wherever its verb stands in
#   the call; `auth can-i` access checks only read). One && chain, as AssertStoppedInStorage.
AssertNoPvcChange() {
  { [ ! -e "$BATS_TMPDIR/apply.log" ] || jq -se 'all(.kind != "PersistentVolumeClaim")' "$BATS_TMPDIR/apply.log" > /dev/null; } &&
    [ "$(grep -E '^(apply|create|delete|patch|replace|edit|label|annotate|set|scale) ' "$OC_LOG" |
      grep -cvE '^(apply -f -|delete pod .*)$' || true)" -eq 0 ] &&
    [ "$(grep -v '^auth can-i ' "$OC_LOG" |
      grep -cE '(^| )(create|delete|patch|replace|edit|label|annotate|set|scale) (pvc|persistentvolumeclaims?)( |/|$)' || true)" -eq 0 ]
}

@test 'QuantityBytes reads every Kubernetes quantity form exactly, rounding down, and refuses what it cannot read exactly' {
  # The function exactly as preflight-rhov.sh defines it.
  eval "$(sed -n '/^function QuantityBytes () {/,/^}/p' "$hostDir/preflight-rhov.sh")"
  declare -F QuantityBytes
  typeset item='' bytes=''
  # <quantity>=<bytes>: each suffix, fractions, exponents with either sign, and rounding down (checked against exact
  # rational arithmetic).
  for item in 0=0 5.=5 1Ki=1024 1Mi=1048576 1Gi=1073741824 1Ti=1099511627776 1Pi=1125899906842624 \
      7Ei=8070450532247928832 7.999Ei=9222219115350168961 1.5Gi=1610612736 .5Gi=536870912 0.0234375Ti=25769803776 \
      1k=1000 1M=1000000 1G=1000000000 1T=1000000000000 1P=1000000000000000 1E=1000000000000000000 \
      25769803776000000u=25769803776 1500000000n=1 1500m=1 999m=0 2.4e10=24000000000 24E9=24000000000 \
      257698037760e-1=25769803776 257698037759e-1=25769803775 1e0003=1000 1e-30=0 9e18=9000000000000000000 \
      24.0000000000000000000Gi=25769803776; do
    bytes="$(QuantityBytes "${item%=*}")" || { echo "${item%=*}: refused" >&2; false; }
    [ "$bytes" = "${item##*=}" ] || { echo "${item%=*}: $bytes" >&2; false; }
  done
  # Not a Kubernetes quantity, or valid but beyond exact 64-bit reading (2^63 bytes or more, more than 18 digits, a
  # fraction of more than 18 digits before a binary suffix, an exponent of more than 4 digits).
  for item in '' Gi . + 24Gii '24 Gi' -1 24gi 24K 24KB 1e 1e+ 1.2.3 8Ei 1e19 10E 9223372036854775807 \
      0.0000000000000000001Ki 1e12345 1e-12345 0e12345; do
    if bytes="$(QuantityBytes "$item")"; then echo "'$item' accepted as $bytes" >&2; false; fi
    [ -z "$bytes" ]
  done
}

@test 'QuantityBytes with up rounds only a remaining fraction of a byte up, and reads and refuses the same values' {
  # The function exactly as preflight-rhov.sh defines it; preflight reads the VMI memory with `up`, the capacity without.
  eval "$(sed -n '/^function QuantityBytes () {/,/^}/p' "$hostDir/preflight-rhov.sh")"
  declare -F QuantityBytes
  typeset item='' bytes=''
  # <quantity>=<bytes rounded down>=<bytes rounded up>: whole byte counts are the same both ways; a fraction (decimal,
  #   binary or below one byte) adds one byte with `up` only.
  for item in 0=0=0 5.=5=5 1Gi=1073741824=1073741824 1.5Gi=1610612736=1610612736 2G=2000000000=2000000000 \
      2.4e10=24000000000=24000000000 24.0000000000000000000Gi=25769803776=25769803776 \
      2000000000500m=2000000000=2000000001 257698037759e-1=25769803775=25769803776 1500m=1=2 999m=0=1 1m=0=1 \
      1e-30=0=1 0.1Ki=102=103 7.999Ei=9222219115350168961=9222219115350168962; do
    bytes="$(QuantityBytes "${item%%=*}")" || { echo "${item%%=*}: refused" >&2; false; }
    [ "$bytes" = "$(cut -d= -f2 <<<"$item")" ] || { echo "${item%%=*} down: $bytes" >&2; false; }
    bytes="$(QuantityBytes "${item%%=*}" up)" || { echo "${item%%=*} up: refused" >&2; false; }
    [ "$bytes" = "${item##*=}" ] || { echo "${item%%=*} up: $bytes" >&2; false; }
  done
  # The same values are refused either way, and a rounding mode other than down or up is refused.
  for item in '' Gi -1 24K 8Ei 1e19 9223372036854775807 0.0000000000000000001Ki 1e12345; do
    if bytes="$(QuantityBytes "$item" up)"; then echo "'$item' accepted as $bytes" >&2; false; fi
    [ -z "$bytes" ]
  done
  if bytes="$(QuantityBytes 2G nearest)"; then echo "rounding mode 'nearest' accepted as $bytes" >&2; false; fi
  [ -z "$bytes" ]
}

@test 'preflight checks the memory-dump PVC capacity against 1.5 x VM memory in every Kubernetes quantity form' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"; MakePreflightMocks; preflightExtraArr=()
  typeset capacity='' item='' message='' required="the required ${MEMORY_DUMP_MIN_BYTES} bytes"
  # At or above the minimum: equal in plain bytes and binary, fraction, milli and negative-exponent forms; above it in
  # decimal, exponent and binary forms. The evidence PVC fixture reports no capacity and still passes: only the
  # memory-dump PVC is checked.
  for capacity in 24Gi 25769803776 0.0234375Ti +25769803776000m 257698037760e-1 26G 2.6e10 32Gi; do
    ResetPreflightRun; ServeMemoryPvcCapacity "$(jq -cn --arg storage "$capacity" '{storage: $storage}')"; RunPreflight
    [ "$status" -eq 0 ] || { echo "capacity $capacity: status $status" >&2; false; }
    [ -s "$EVIDENCE_ROOT/fixture-run-001/recovery-metadata.json" ]; AssertNoPvcChange
  done
  # Missing, unreadable or below the minimum: refused in the storage phase; the existing PVC is not resized, replaced or
  # deleted.
  # <.status.capacity JSON>|<error after "preflight-rhov: ERROR: [storage] memory-dump PVC fixture-memory ">
  typeset -a caseArr=(
    "{\"storage\":\"25769803775\"}|capacity 25769803775 (25769803775 bytes) is below ${required}"
    "{\"storage\":\"16Gi\"}|capacity 16Gi (17179869184 bytes) is below ${required}"
    # Decimal G is 10^9: 25G is below 24Gi, though a 1024-based reading (25 x 2^30) would pass it.
    "{\"storage\":\"25G\"}|capacity 25G (25000000000 bytes) is below ${required}"
    "{\"storage\":\"25.7e9\"}|capacity 25.7e9 (25700000000 bytes) is below ${required}"
    "{\"storage\":\"24575.999Mi\"}|capacity 24575.999Mi (25769802727 bytes) is below ${required}"
    # A negative exponent divides; a fraction of a byte is rounded down, never up to the minimum.
    "{\"storage\":\"257698037750e-1\"}|capacity 257698037750e-1 (25769803775 bytes) is below ${required}"
    "{\"storage\":\"25769803775999m\"}|capacity 25769803775999m (25769803775 bytes) is below ${required}"
    "{\"storage\":\"0\"}|capacity 0 (0 bytes) is below ${required}"
  )
  for item in null '{}' '{"storage":25769803776}' '{"storage":null}'; do
    caseArr+=("${item}|reports no .status.capacity.storage string, so it cannot be checked against ${required}")
  done
  # Not a Kubernetes quantity, negative, or beyond exact 64-bit reading (2^63 bytes, 19 digits).
  for capacity in '' 24Gii '24 Gi' -32Gi 32GB lots 8Ei 1234567890123456789; do
    message="capacity '${capacity}' is not a Kubernetes quantity preflight can read exactly (64-bit), so it cannot be"
    caseArr+=("$(jq -cn --arg storage "$capacity" '{storage: $storage}')|${message} checked against ${required}")
  done
  for item in "${caseArr[@]}"; do
    ResetPreflightRun; ServeMemoryPvcCapacity "${item%%|*}"; RunPreflight
    AssertStoppedInStorage || { echo "case $item: not stopped in the storage phase (status $status)" >&2; false; }
    # xtrace shows the message in single quotes, so its own single quotes appear as '\''.
    message="$(printf '%s' "${item#*|}" | sed "s/'/'\\\\''/g")"
    [[ "$output" == *"preflight-rhov: ERROR: [storage] memory-dump PVC fixture-memory ${message}"* ]] ||
      { echo "case $item: unexpected output" >&2; false; }
    AssertNoPvcChange
  done
}

# KubeVirt refuses a memory dump to a claim with ReadOnlyMany among its access modes, so preflight stops on such an
#   existing memory-dump PVC (or on access modes it cannot read) in the storage phase, before RBAC, the probe Pod and the
#   guest, and changes no PVC. ReadWriteOnce and ReadWriteMany claims, alone or together, and the fixture without access
#   modes (as KubeVirt checks only for ReadOnlyMany) pass.
@test 'preflight refuses a memory-dump PVC whose access modes include ReadOnlyMany' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"; MakePreflightMocks; preflightExtraArr=()
  typeset modes='' message=''
  for modes in '["ReadWriteOnce"]' '["ReadWriteMany"]' '["ReadWriteOnce","ReadWriteMany"]' null; do
    ResetPreflightRun
    jq --argjson modes "$modes" 'if $modes == null then . else .spec.accessModes = $modes end' \
      "$fixtures/pvc-memory-dump.json" > "$BATS_TMPDIR/memory-pvc.json"
    preflightEnvArr=(MEMORY_PVC_JSON="$BATS_TMPDIR/memory-pvc.json"); RunPreflight
    [ "$status" -eq 0 ] || { echo "access modes $modes: status $status" >&2; false; }
    [ -s "$EVIDENCE_ROOT/fixture-run-001/recovery-metadata.json" ]; AssertNoPvcChange
  done
  for modes in '["ReadOnlyMany"]' '["ReadWriteOnce","ReadOnlyMany"]' '"ReadWriteOnce"' '[1]'; do
    ResetPreflightRun
    jq --argjson modes "$modes" '.spec.accessModes = $modes' "$fixtures/pvc-memory-dump.json" > "$BATS_TMPDIR/memory-pvc.json"
    preflightEnvArr=(MEMORY_PVC_JSON="$BATS_TMPDIR/memory-pvc.json"); RunPreflight
    AssertStoppedInStorage || { echo "access modes $modes: not stopped in the storage phase (status $status)" >&2; false; }
    message="memory-dump PVC fixture-memory access modes $(jq -c . <<<"$modes") include ReadOnlyMany or are not a list"
    [[ "$output" == *"preflight-rhov: ERROR: [storage] ${message} of names; KubeVirt refuses a memory dump to a ReadOnlyMany claim"* ]] ||
      { echo "access modes $modes: unexpected output" >&2; false; }
    AssertNoPvcChange
  done
}

@test 'preflight creates a missing memory-dump PVC at 1.5 x VM memory and checks the capacity it reports' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"; MakePreflightMocks; preflightExtraArr=()
  typeset newPvc="$BATS_TMPDIR/memory-new.json" vmiJson="$BATS_TMPDIR/vmi.json" preflight="$hostDir/preflight-rhov.sh"
  # Not found: created with a valid request of ceil(1.5 x 16Gi) = 24Gi, bound and checked (capacity 24Gi).
  preflightEnvArr=(MEMORY_PVC_JSON="$newPvc"); RunPreflight
  [ "$status" -eq 0 ]
  jq -se '[.[] | select(.kind == "PersistentVolumeClaim")] == [{apiVersion:"v1",kind:"PersistentVolumeClaim",
    metadata:{name:"fixture-memory",namespace:"fixture-ns"},spec:{accessModes:["ReadWriteOnce"],
    storageClassName:"fixture-storage-class",resources:{requests:{storage:"24Gi"}},volumeMode:"Filesystem"}}]' "$BATS_TMPDIR/apply.log"
  grep -qx 'get pvc fixture-memory -n fixture-ns -o jsonpath={.status.phase}' "$OC_LOG"
  # A 1000Mi VMI needs 1572864000 bytes: the request is rounded up to 1.5Gi (1610612736 bytes), never below the minimum.
  jq '.spec.domain.resources.requests.memory = "1000Mi"' "$fixtures/vmi-running.json" > "$vmiJson"
  ResetPreflightRun "$newPvc"; preflightEnvArr=(MEMORY_PVC_JSON="$newPvc" VMI_JSON="$vmiJson"); RunPreflight
  [ "$status" -eq 0 ]
  [ "$(jq -sr '.[] | select(.kind == "PersistentVolumeClaim") | .spec.resources.requests.storage' "$BATS_TMPDIR/apply.log")" = 1.5Gi ]
  # numfmt writes the locale's decimal point (3,0Gi under a comma-decimal locale, not a quantity), so preflight runs
  # every numfmt call in the C locale.
  [ "$(grep -o 'numfmt --' "$preflight" | wc -l)" -gt 0 ]
  [ "$(grep -o 'numfmt --' "$preflight" | wc -l)" -eq "$(grep -o 'LC_ALL=C numfmt --' "$preflight" | wc -l)" ]
  # Provisioned below the minimum (23Gi for 24Gi): refused before RBAC; the new PVC is left as it is, not deleted or
  # replaced, and no second PVC is applied.
  ResetPreflightRun "$newPvc"; preflightEnvArr=(MEMORY_PVC_JSON="$newPvc" MEMORY_PVC_PROVISIONED=23Gi); RunPreflight
  AssertStoppedInStorage
  [[ "$output" == *"preflight-rhov: ERROR: [storage] memory-dump PVC fixture-memory capacity 23Gi (24696061952 bytes) is below the required ${MEMORY_DUMP_MIN_BYTES} bytes; preflight does not resize or replace it: expand it or use a larger PVC"* ]]
  [ -s "$newPvc" ]; [ "$(jq -s '[.[] | select(.kind == "PersistentVolumeClaim")] | length' "$BATS_TMPDIR/apply.log")" -eq 1 ]
  [ "$(grep -cE '^(delete|patch|replace) (pvc|persistentvolumeclaim)' "$OC_LOG" || true)" -eq 0 ]
}

@test 'preflight refuses VM memory that gives no usable memory-dump minimum before touching the memory-dump PVC' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"; MakePreflightMocks; preflightExtraArr=()
  typeset memory='' vmiJson="$BATS_TMPDIR/vmi.json"
  # Zero, a positive memory below one byte (no whole byte, although it rounds up to one for the minimum), and values for
  # which 3 x memory + 1 would pass 2^63 - 1 (refused before that arithmetic): 6Ei, 4Ei and 3074457345618258.61k
  # (3074457345618258610 bytes, just above the limit of 3074457345618258602). 8Ei, 2^63 bytes, is not even read (see the
  # malformed requests below).
  for memory in 0 1m 999m .5 1e-30 6Ei 4Ei 3074457345618258.61k; do
    ResetPreflightRun "$BATS_TMPDIR/memory-new.json"
    jq --arg memory "$memory" '.spec.domain.resources.requests.memory = $memory' "$fixtures/vmi-running.json" > "$vmiJson"
    preflightEnvArr=(VMI_JSON="$vmiJson" MEMORY_PVC_JSON="$BATS_TMPDIR/memory-new.json"); RunPreflight
    AssertStoppedInStorage
    [[ "$output" == *"preflight-rhov: ERROR: [storage] VM memory $memory (read as "*" bytes) is zero or too large to derive the memory-dump PVC minimum"* ]]
    # Zero and the memories below one byte are read as no whole byte.
    case "$memory" in (0|1m|999m|.5|1e-30) [[ "$output" == *"VM memory $memory (read as 0 bytes)"* ]];; esac
    [ ! -e "$BATS_TMPDIR/apply.log" ]; [ ! -e "$BATS_TMPDIR/memory-new.json" ]
    [ "$(grep -c '^get pvc fixture-memory' "$OC_LOG" || true)" -eq 0 ]
  done
}

@test 'preflight takes the memory-dump minimum from the running VMI, not the VM template' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"; MakePreflightMocks; preflightExtraArr=()
  typeset vmJson="$BATS_TMPDIR/vm.json" vmiJson="$BATS_TMPDIR/vmi.json" item='' capacity=''
  typeset below="capacity 23Gi (24696061952 bytes) is below the required ${MEMORY_DUMP_MIN_BYTES} bytes"
  # The template was lowered to 8Gi but the running VMI still has 16Gi (an edit that waits for a restart): the minimum
  # stays 24Gi, so a 23Gi PVC is refused although 1.5 x 8Gi = 12Gi would pass it.
  jq '.spec.template.spec.domain.resources.requests.memory = "8Gi"' "$fixtures/vm-manual.json" > "$vmJson"
  ResetPreflightRun; ServeMemoryPvcCapacity '{"storage":"23Gi"}'; preflightEnvArr+=(VM_JSON="$vmJson"); RunPreflight
  AssertStoppedInStorage
  [[ "$output" == *"preflight-rhov: ERROR: [storage] memory-dump PVC fixture-memory ${below}"* ]]
  # A VMI with only .spec.domain.memory.guest (16Gi), the template still at 8Gi: the VMI value gives the minimum (24Gi
  # passes, 23Gi does not).
  jq '.spec.domain = {memory: {guest: "16Gi"}}' "$fixtures/vmi-running.json" > "$vmiJson"
  ResetPreflightRun; ServeMemoryPvcCapacity '{"storage":"24Gi"}'; preflightEnvArr+=(VM_JSON="$vmJson" VMI_JSON="$vmiJson")
  RunPreflight
  [ "$status" -eq 0 ]; [ -s "$EVIDENCE_ROOT/fixture-run-001/recovery-metadata.json" ]; AssertNoPvcChange
  ResetPreflightRun; ServeMemoryPvcCapacity '{"storage":"23Gi"}'; preflightEnvArr+=(VM_JSON="$vmJson" VMI_JSON="$vmiJson")
  RunPreflight
  AssertStoppedInStorage
  [[ "$output" == *"preflight-rhov: ERROR: [storage] memory-dump PVC fixture-memory ${below}"* ]]
  # The VMI memory is a Kubernetes quantity like the capacity: a decimal 2G (or 2e9) is 2000000000 bytes, so the minimum is
  # 3000000000 bytes, which a 3G claim meets and 2999999999 bytes do not; a binary 2Gi needs 3221225472 bytes. An odd
  # byte count rounds 1.5 x up: 1000000001 bytes need 1500000002. A fractional memory is rounded up first, so it never
  # understates the minimum: 2000000000500m (2000000000.5 bytes) needs 3000000002, not the 3000000000 of its whole bytes.
  # The capacity is still rounded down: 3000000000500m counts as 3000000000 bytes, 2999999999999m as 2999999999. The
  # memory just below the largest whose minimum is computed (3 x memory + 1 below 2^63; plain digits stop at 18) gets it
  # without wrapping: 3074457345618258.6k is 3074457345618258600 bytes.
  # <request>|<capacity>|<required bytes, empty when the claim passes>
  for item in '2G|3G|' '2e9|3G|' '2G|2999999999|3000000000' '2Gi|3G|3221225472' '2Gi|3Gi|' \
      '1000000001|1500000001|1500000002' '1000000001|1500000002|' \
      '2000000000500m|3000000000|3000000002' '2000000000500m|3000000001|3000000002' '2000000000500m|3000000002|' \
      '2G|3000000000500m|' '2G|2999999999999m|3000000000' '3074457345618258.6k|24Gi|4611686018427387900'; do
    jq --arg memory "${item%%|*}" '.spec.domain.resources.requests.memory = $memory' "$fixtures/vmi-running.json" > "$vmiJson"
    capacity="${item#*|}"; capacity="${capacity%%|*}"
    ResetPreflightRun; ServeMemoryPvcCapacity "$(jq -nc --arg capacity "$capacity" '{storage: $capacity}')"
    preflightEnvArr+=(VMI_JSON="$vmiJson"); RunPreflight
    if [[ -z "${item##*|}" ]]; then
      [ "$status" -eq 0 ] || { echo "case $item: refused (status $status)" >&2; false; }
      [ -s "$EVIDENCE_ROOT/fixture-run-001/recovery-metadata.json" ]; AssertNoPvcChange
    else
      AssertStoppedInStorage || { echo "case $item: not stopped in the storage phase (status $status)" >&2; false; }
      [[ "$output" == *"memory-dump PVC fixture-memory capacity ${capacity} ("*" bytes) is below the required ${item##*|} bytes"* ]] ||
        { echo "case $item: unexpected output" >&2; false; }
    fi
  done
  # A VMI without either field: refused before the memory-dump PVC is read, even though the template names 16Gi.
  jq 'del(.spec.domain)' "$fixtures/vmi-running.json" > "$vmiJson"
  ResetPreflightRun; preflightEnvArr=(VMI_JSON="$vmiJson"); RunPreflight
  AssertStoppedInStorage
  [[ "$output" == *'preflight-rhov: ERROR: [storage] cannot determine VM memory from the running VMI (need .spec.domain.resources.requests.memory or .spec.domain.memory.guest)'* ]]
  [ "$(grep -c '^get pvc fixture-memory' "$OC_LOG" || true)" -eq 0 ]; AssertNoPvcChange
  # A malformed VMI memory request is refused the same way (no fallback to .spec.domain.memory.guest or the template):
  # <request JSON>|<error after "preflight-rhov: ERROR: [storage] ">
  for item in '"lots"|cannot parse VM memory value: lots' '"16Gix"|cannot parse VM memory value: 16Gix' \
      '{"value":"16Gi"}|cannot parse VM memory value: {' '""|cannot determine VM memory from the running VMI' \
      '"8Ei"|cannot parse VM memory value: 8Ei (not a Kubernetes quantity preflight can read exactly)'; do
    jq --argjson memory "${item%%|*}" '.spec.domain.resources.requests.memory = $memory | .spec.domain.memory.guest = "16Gi"' \
      "$fixtures/vmi-running.json" > "$vmiJson"
    ResetPreflightRun; preflightEnvArr=(VMI_JSON="$vmiJson"); RunPreflight
    AssertStoppedInStorage || { echo "case $item: not stopped in the storage phase (status $status)" >&2; false; }
    [[ "$output" == *"preflight-rhov: ERROR: [storage] ${item#*|}"* ]] || { echo "case $item: unexpected output" >&2; false; }
    [ "$(grep -c '^get pvc fixture-memory' "$OC_LOG" || true)" -eq 0 ]; AssertNoPvcChange
  done
}

# AssertProbedAndRecorded IMAGE: preflight passed, its probe Pod ran exactly IMAGE and the metadata records IMAGE as the
#   run's guestfs image (contract bash+guestfish-v2), next to the fields the runner and bsod-watcher.sh read.
AssertProbedAndRecorded() {
  [ "$status" -eq 0 ]
  jq -e --arg image "${1:?}" '.recoveryImage == $image and .recoveryImageContract == "bash+guestfish-v2" and
    .launcherPod == "virt-launcher-fixture-vm-current" and .domain == "fixture-ns_fixture-vm"' \
    "$preflightOut/recovery-metadata.json"
  [ "$(jq -sc '[.[] | select(.kind == "Pod") | .spec.containers[].image]' "$BATS_TMPDIR/apply.log")" = \
    "$(jq -nc --arg image "$1" '[$image]')" ]
}

@test 'preflight probes and records one digest-pinned guestfs image: the pinned default or one explicit image' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"; MakePreflightMocks; preflightExtraArr=()
  # Not created in advance, so a refusal must leave the evidence root untouched.
  preflightOut="$EVIDENCE_ROOT/fixture-run-001"
  local digest='' defaultImage='' value='' item=''
  digest="sha256:$(printf 'b%.0s' {1..64})"
  defaultImage="$(jq -r .image "$DATA_DIR/guestfs-image.json")"
  [ "$defaultImage" = 'quay.io/kubevirt/libguestfs-tools@sha256:409132560f8effdad2640c8cb978ac0441351d7d402638873bc550dd87c270b3' ]
  # An invalid image, as --guestfs-image or as BSOD_DET__GUEST_FS__CTR_IMG, stops preflight in its config phase before any
  #   external call or file change.
  for value in 'registry.test/guestfs:latest' 'registry.test/guestfs' "registry.test/guestfs@${digest:0:70}" \
    "registry.test/guestfs@${digest}0" "registry.test/guestfs@sha512:${digest#sha256:}${digest#sha256:}" \
    "registry.test/a b@${digest}" "/registry.test/guestfs@${digest}"; do
    for item in flag env; do
      guestFsImageFlag="$value"; guestFsImageEnv=''
      [ "$item" = flag ] || { guestFsImageFlag=''; guestFsImageEnv="$value"; }
      RunPreflight
      [ "$status" -ne 0 ]
      [[ "$output" == *"[config] --guestfs-image or BSOD_DET__GUEST_FS__CTR_IMG must be digest-pinned as IMAGE[:TAG]@sha256:<64 hex digits>, or both unset for the pinned default, got: ${value}"* ]]
      [ ! -e "$OC_LOG" ]; [ ! -e "$BATS_TMPDIR/virtctl.log" ]; [ ! -e "$BATS_TMPDIR/findmnt.log" ]
      [ ! -e "$AGENT_LOG" ]; [ ! -e "$preflightOut" ]
    done
  done
  # Two different images are refused there too: the probe and the offline extraction use one.
  guestFsImageFlag="registry.test/guestfs@${digest}"; guestFsImageEnv="$FIXTURE_IMAGE"; RunPreflight
  [ "$status" -ne 0 ]
  [[ "$output" == *"[config] --guestfs-image registry.test/guestfs@${digest} differs from BSOD_DET__GUEST_FS__CTR_IMG ${FIXTURE_IMAGE}"* ]]
  [ ! -e "$OC_LOG" ]; [ ! -e "$preflightOut" ]
  # Empty legacy settings count as unset; then neither the flag nor BSOD_DET__GUEST_FS__CTR_IMG means the pinned default,
  #   with a run ID in the runner's format.
  preflightEnvArr=(BSOD_DET__RECOVERY__IMAGE= BSOD_DET__GUESTFS__NTFS_IMAGE=); guestFsImageFlag=''; guestFsImageEnv=''
  preflightRunId=20261208T101500Z-watch-4242-17; preflightOut="$EVIDENCE_ROOT/$preflightRunId"; RunPreflight
  AssertProbedAndRecorded "$defaultImage"
  [ "$(jq -r .runId "$preflightOut/recovery-metadata.json")" = "$preflightRunId" ]
  [[ "$output" != *'is deprecated'* ]]
  preflightEnvArr=(); preflightRunId=''; preflightOut="$EVIDENCE_ROOT/fixture-run-001"
  # BSOD_DET__GUEST_FS__CTR_IMG alone, the flag alone (tag plus digest) and both with the same value: that one image.
  for item in env flag both; do
    rm -rf "$preflightOut" "$OC_LOG"; : > "$BATS_TMPDIR/apply.log"
    value="registry.test/guestfs:${item}@${digest}"
    case "$item" in
      (env) guestFsImageFlag=''; guestFsImageEnv="$value";;
      (flag) guestFsImageFlag="$value"; guestFsImageEnv='';;
      (both) guestFsImageFlag="$value"; guestFsImageEnv="$value";;
    esac
    RunPreflight
    AssertProbedAndRecorded "$value"
  done
}

@test 'preflight never takes a legacy image setting for the guestfs image: refused alone or next to another, accepted next to the same' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"; MakePreflightMocks; preflightExtraArr=()
  preflightOut="$EVIDENCE_ROOT/fixture-run-001"
  local digest='' defaultImage='' legacy='' item='' name='' hint=''
  digest="sha256:$(printf 'b%.0s' {1..64})"; legacy="registry.test/recovery@${digest}"
  defaultImage="$(jq -r .image "$DATA_DIR/guestfs-image.json")"
  local probeHint='it named only the image preflight probed, never the one the offline extraction ran'
  # <legacy setting: --recovery-image=value or NAME=value>|<its hint>
  local -a caseArr=(
    "--recovery-image=${legacy}|${probeHint}"
    "BSOD_DET__RECOVERY__IMAGE=${legacy}|${probeHint}"
    "BSOD_DET__GUESTFS__NTFS_IMAGE=${legacy}|the offline extraction no longer reads it"
    # The pinned default itself, alone, is not taken for the image either.
    "--recovery-image=${defaultImage}|${probeHint}"
  )
  for item in "${caseArr[@]}"; do
    hint="${item#*|}"; item="${item%%|*}"; name="${item%%=*}"
    preflightEnvArr=(); preflightExtraArr=()
    if [[ "$item" == --* ]]; then preflightExtraArr=("$name" "${item#*=}"); else preflightEnvArr=("$item"); fi
    # Alone: a migration error in the config phase, before any tool, cluster, guest or file change.
    guestFsImageFlag=''; guestFsImageEnv=''; rm -f "$OC_LOG"; RunPreflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"preflight-rhov: ERROR: [config] ${name} is deprecated and no longer selects an image (${hint}), so it is not used as the guestfs image, got: ${item#*=}; give the digest-pinned image to probe and to extract with as --guestfs-image or BSOD_DET__GUEST_FS__CTR_IMG, or drop ${name} for the pinned default"* ]]
    [ ! -e "$OC_LOG" ]; [ ! -e "$BATS_TMPDIR/virtctl.log" ]; [ ! -e "$BATS_TMPDIR/findmnt.log" ]; [ ! -e "$AGENT_LOG" ]
    [ ! -e "$preflightOut" ]
    # Next to another image, given as the flag or as the variable: an explicit conflict, also before any call.
    for guestFsImageEnv in '' "$FIXTURE_IMAGE"; do
      guestFsImageFlag="$FIXTURE_IMAGE"; [ -z "$guestFsImageEnv" ] || guestFsImageFlag=''
      RunPreflight
      [ "$status" -ne 0 ]
      [[ "$output" == *"preflight-rhov: ERROR: [config] ${name} ${item#*=} differs from the guestfs image ${FIXTURE_IMAGE} (--guestfs-image or BSOD_DET__GUEST_FS__CTR_IMG): ${name} is deprecated and no longer selects an image (${hint}), and the probe and the offline extraction use one image; drop ${name}"* ]]
      [ ! -e "$OC_LOG" ]; [ ! -e "$preflightOut" ]
    done
  done
  # Next to the same image, given as the flag or as the variable: accepted with a warning, and that one image is probed and
  #   recorded.
  for item in --recovery-image BSOD_DET__RECOVERY__IMAGE BSOD_DET__GUESTFS__NTFS_IMAGE; do
    for name in flag env; do
      rm -rf "$preflightOut" "$OC_LOG"; : > "$BATS_TMPDIR/apply.log"
      preflightEnvArr=(); preflightExtraArr=()
      if [[ "$item" == --* ]]; then preflightExtraArr=("$item" "$FIXTURE_IMAGE"); else preflightEnvArr=("$item=$FIXTURE_IMAGE"); fi
      guestFsImageFlag="$FIXTURE_IMAGE"; guestFsImageEnv=''
      [ "$name" = flag ] || { guestFsImageFlag=''; guestFsImageEnv="$FIXTURE_IMAGE"; }
      RunPreflight
      AssertProbedAndRecorded "$FIXTURE_IMAGE"
      [[ "$output" == *"preflight-rhov: WARN: ${item} is deprecated and no longer selects an image; it names the same image as --guestfs-image or BSOD_DET__GUEST_FS__CTR_IMG, so it is accepted; drop it"* ]]
    done
  done
  preflightEnvArr=(); preflightExtraArr=()
}

@test 'preflight finds the pinned default guestfs image by name and refuses a missing or unpinned one before the cluster' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"; MakePreflightMocks; MakePreflightTree
  preflightExtraArr=(); guestFsImageFlag=''; preflightOut="$EVIDENCE_ROOT/fixture-run-001"
  local srcRoot="$BATS_TMPDIR/app/src" image='' item='' message=''
  image="registry.test/tree-default@sha256:$(printf '9%.0s' {1..64})"
  # <file content (none: absent)>|<error after "[local-inputs] ">
  local -a caseArr=(
    'none|required file not found under guest/host/bsod-pipeline/data: guestfs-image.json'
    'not json|cannot read the default guestfs image from'
    '{}|cannot read the default guestfs image from'
    '{"image": "registry.test/tree-default:latest"}|is not digest-pinned: registry.test/tree-default:latest'
  )
  for item in "${caseArr[@]}"; do
    rm -f "$srcRoot/data/guestfs-image.json" "$OC_LOG"
    [ "${item%%|*}" = none ] || printf '%s\n' "${item%%|*}" > "$srcRoot/data/guestfs-image.json"
    RunPreflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"preflight-rhov: ERROR: [local-inputs] "*"${item#*|}"* ]]
    [ ! -e "$OC_LOG" ]; [ ! -e "$AGENT_LOG" ]; [ ! -e "$preflightOut" ]
  done
  # Found by name in any searched directory, like the other inputs; its image is probed and recorded.
  rm -f "$srcRoot/data/guestfs-image.json"
  jq -n --arg image "$image" '{image: $image}' > "$srcRoot/scripts/guest/guestfs-image.json"
  : > "$BATS_TMPDIR/apply.log"; RunPreflight
  AssertProbedAndRecorded "$image"
}

@test 'preflight validates run output placement before creating it' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"; MakePreflightMocks; preflightExtraArr=()
  preflightOut="$BATS_TMPDIR/elsewhere/fixture-run-001"; RunPreflight
  [ "$status" -ne 0 ]; [[ "$output" == *'run output must be one unique direct child'* ]]
  [ ! -e "$BATS_TMPDIR/elsewhere" ]
  preflightOut="$EVIDENCE_ROOT/other-run-001"; RunPreflight
  [ "$status" -ne 0 ]; [[ "$output" == *'run output basename must equal the run ID'* ]]
  [ ! -e "$EVIDENCE_ROOT/other-run-001" ]; [ ! -e "$OC_LOG" ]
  # A valid run directory that does not exist yet is created private.
  preflightOut="$EVIDENCE_ROOT/fixture-run-001"; RunPreflight
  [ "$status" -eq 0 ]; [ "$(stat -c %a "$EVIDENCE_ROOT/fixture-run-001")" = 700 ]
}

@test 'preflight records the run directory identity only when the directory is on the validated evidence filesystem' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"; MakePreflightMocks; preflightExtraArr=()
  # A stat stand-in reports another device for the evidence root, as if the run directory were another filesystem
  #   mounted below it; every other call runs the real stat.
  local realStat=''; realStat="$(command -v stat)"
  cat > "$BATS_TMPDIR/mockbin/stat" <<SEOF
#!/usr/bin/env bash
if [[ -n "\${STAT_OTHER_DEVICE:-}" && "\${!#}" == "\${STAT_OTHER_DEVICE}" && " \$* " == *' -c %d '* ]]; then echo 999999; exit 0; fi
exec '$realStat' "\$@"
SEOF
  chmod +x "$BATS_TMPDIR/mockbin/stat"
  preflightEnvArr=(STAT_OTHER_DEVICE="$(realpath "$EVIDENCE_ROOT")")
  RunPreflight
  [ "$status" -ne 0 ]
  [[ "$output" == *"[run-output] run output $(realpath "$EVIDENCE_ROOT")/fixture-run-001 is not on the validated evidence filesystem (identity $(stat -L -c '%d:%i' -- "$EVIDENCE_ROOT/fixture-run-001"), evidence device 999999)"* ]]
  # Stopped before the cluster: no oc call and no metadata.
  [ ! -e "$OC_LOG" ]; [ ! -e "$EVIDENCE_ROOT/fixture-run-001/recovery-metadata.json" ]
  # On the evidence root's own device, the identity is recorded.
  ResetPreflightRun; preflightEnvArr=(); RunPreflight
  [ "$status" -eq 0 ]
  [ "$(jq -r .outputDirIdentity "$EVIDENCE_ROOT/fixture-run-001/recovery-metadata.json")" = \
    "$(stat -L -c '%d:%i' -- "$EVIDENCE_ROOT/fixture-run-001")" ]
}

# AssertRunOutputUntouched DIR: preflight stopped in the run-output phase without changing DIR (still mode 0755, still
#   holding only what the test put there, no durability probe file), before any cluster call and without metadata.
AssertRunOutputUntouched() {
  [ "$(stat -c %a "${1:?}")" = 755 ]
  [ -z "$(find "$1" -mindepth 1 -maxdepth 1 -name '.write-probe.*' -print -quit)" ]
  [ ! -e "$OC_LOG" ]; [ ! -e "$1/recovery-metadata.json" ]
}

@test 'preflight checks the run output against the validated evidence directory before changing or writing into it' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"; MakePreflightMocks; preflightExtraArr=()
  local runDir="$EVIDENCE_ROOT/fixture-run-001" realStat=''; realStat="$(command -v stat)"
  preflightOut="$runDir"
  # Not empty: refused before the mode change and the probe file.
  mkdir -m 0755 "$runDir"; echo 'not this run' > "$runDir/other-file"
  RunPreflight
  [ "$status" -ne 0 ]; [[ "$output" == *"[run-output] run output is not empty: $(realpath "$runDir")"* ]]
  AssertRunOutputUntouched "$runDir"; [ "$(<"$runDir/other-file")" = 'not this run' ]
  # On another device than the one recorded for the evidence directory while it was validated (a stat stand-in reports
  #   another device for the evidence directory): refused before the mode change and the probe file.
  ResetPreflightRun; mkdir -m 0755 "$runDir"
  cat > "$BATS_TMPDIR/mockbin/stat" <<SEOF
#!/usr/bin/env bash
if [[ -n "\${STAT_OTHER_DEVICE:-}" && "\${!#}" == "\${STAT_OTHER_DEVICE}" && " \$* " == *' -c %d '* ]]; then echo 999999; exit 0; fi
exec '$realStat' "\$@"
SEOF
  chmod +x "$BATS_TMPDIR/mockbin/stat"
  preflightEnvArr=(STAT_OTHER_DEVICE="$(realpath "$EVIDENCE_ROOT")"); RunPreflight
  [ "$status" -ne 0 ]; [[ "$output" == *"[run-output] run output $(realpath "$runDir") is not on the validated evidence filesystem"* ]]
  AssertRunOutputUntouched "$runDir"
  rm "$BATS_TMPDIR/mockbin/stat"; preflightEnvArr=()
  # Without the identity marker, findmnt must report for the run directory the evidence mount validated before
  #   (/mnt/evidence, 0:99): the root filesystem (as once the evidence mount went away) and another filesystem mounted at
  #   the run directory are refused before the mode change and the probe file.
  rm "$EVIDENCE_ROOT/.bsod-storage-identity"
  local found=''
  for found in '/|0:1' "$(realpath "$runDir")|0:77"; do
    ResetPreflightRun "$BATS_TMPDIR/findmnt.log"; mkdir -m 0755 "$runDir"
    preflightEnvArr=(MOUNT_TARGET=/mnt/evidence RUN_MOUNT_PATH="$(realpath "$runDir")" RUN_MOUNT_TARGET="${found%|*}"
      RUN_MOUNT_DEVICE="${found#*|}")
    RunPreflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"[run-output] run output $(realpath "$runDir") is not on the validated evidence mount /mnt/evidence (0:99) (findmnt reports ${found%|*} (${found#*|}))"* ]]
    AssertRunOutputUntouched "$runDir"
    grep -qx -- "-J -b -T $(realpath "$runDir") -o TARGET,MAJ:MIN" "$BATS_TMPDIR/findmnt.log"
  done
  # A missing run directory: the evidence directory itself must still be on the validated mount, or the run directory is
  #   not created (no cluster call); on it, the run directory is created (mode 0700) and then checked like an existing one.
  local evidenceReal=''; evidenceReal="$(realpath "$EVIDENCE_ROOT")"
  ResetPreflightRun "$BATS_TMPDIR/findmnt.log"
  preflightEnvArr=(MOUNT_TARGET=/mnt/evidence RUN_MOUNT_PATH="$evidenceReal" RUN_MOUNT_TARGET=/ RUN_MOUNT_DEVICE=0:1)
  RunPreflight
  [ "$status" -ne 0 ]
  [[ "$output" == *"[run-output] evidence directory $evidenceReal is not on the validated evidence mount /mnt/evidence (0:99) (findmnt reports / (0:1))"* ]]
  [ ! -e "$runDir" ]; [ ! -e "$OC_LOG" ]
  grep -qx -- "-J -b -T $evidenceReal -o TARGET,MAJ:MIN" "$BATS_TMPDIR/findmnt.log"
  ResetPreflightRun "$BATS_TMPDIR/findmnt.log"; preflightEnvArr=(MOUNT_TARGET=/mnt/evidence); RunPreflight
  [ "$status" -eq 0 ]; [ "$(stat -c %a "$runDir")" = 700 ]
  [ "$(grep -E -- '-o TARGET,MAJ:MIN$' "$BATS_TMPDIR/findmnt.log")" = "$(printf '%s\n' \
    "-J -b -T $evidenceReal -o TARGET,MAJ:MIN" "-J -b -T $(realpath "$runDir") -o TARGET,MAJ:MIN")" ]
  # On the validated mount: accepted, set to 0700, and its identity recorded.
  ResetPreflightRun "$BATS_TMPDIR/findmnt.log"; mkdir -m 0755 "$runDir"
  preflightEnvArr=(MOUNT_TARGET=/mnt/evidence RUN_MOUNT_PATH="$(realpath "$runDir")" RUN_MOUNT_TARGET=/mnt/evidence RUN_MOUNT_DEVICE=0:99)
  RunPreflight
  [ "$status" -eq 0 ]; [ "$(stat -c %a "$runDir")" = 700 ]
  [ "$(jq -r .outputDirIdentity "$runDir/recovery-metadata.json")" = "$(stat -L -c '%d:%i' -- "$runDir")" ]
  # Test mode (identity marker): no findmnt call at all, and a missing run directory is still created (mode 0700), but
  #   only while the evidence directory is still on the device recorded for it: a stat stand-in that reports another
  #   device from its second device query on (as if the evidence mount went away after its validation) stops preflight
  #   before the run directory is created.
  echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"
  ResetPreflightRun "$BATS_TMPDIR/findmnt.log"
  cat > "$BATS_TMPDIR/mockbin/stat" <<SEOF
#!/usr/bin/env bash
if [[ "\${!#}" == "\${STAT_CHANGED_DEVICE:-}" && " \$* " == *' -c %d '* ]]; then
  if [[ -e "\${STAT_CHANGED_DEVICE}.queried" ]]; then echo 999999; exit 0; fi
  : > "\${STAT_CHANGED_DEVICE}.queried"
fi
exec '$realStat' "\$@"
SEOF
  chmod +x "$BATS_TMPDIR/mockbin/stat"
  preflightEnvArr=(STAT_CHANGED_DEVICE="$(realpath "$EVIDENCE_ROOT")"); RunPreflight
  [ "$status" -ne 0 ]
  [[ "$output" == *"[run-output] evidence directory $(realpath "$EVIDENCE_ROOT") is no longer on the device validated before ($(stat -c %d "$EVIDENCE_ROOT")); the run output is not created"* ]]
  [ ! -e "$runDir" ]; [ ! -e "$OC_LOG" ]
  rm -f "$BATS_TMPDIR/mockbin/stat" "$(realpath "$EVIDENCE_ROOT").queried"
  ResetPreflightRun "$BATS_TMPDIR/findmnt.log"; preflightEnvArr=(); RunPreflight
  [ "$status" -eq 0 ]; [ "$(stat -c %a "$runDir")" = 700 ]; [ ! -e "$BATS_TMPDIR/findmnt.log" ]
  [ "$(jq -r .outputDirIdentity "$runDir/recovery-metadata.json")" = "$(stat -L -c '%d:%i' -- "$runDir")" ]
}

@test 'preflight refuses a run output replaced while its durability probe ran, before the cluster' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"; MakePreflightMocks; preflightExtraArr=()
  local runDir="$EVIDENCE_ROOT/fixture-run-001" realSync=''; realSync="$(command -v sync)"
  # A sync stand-in replaces the run directory at its path once the probe file is synced.
  cat > "$BATS_TMPDIR/mockbin/sync" <<SEOF
#!/usr/bin/env bash
'$realSync' "\$@" || exit
if [[ -n "\${REPLACE_RUN_DIR:-}" && "\${1:-}" == "\${REPLACE_RUN_DIR}"/.write-probe.* ]]; then
  mv -T -- "\${REPLACE_RUN_DIR}" "\${REPLACE_RUN_DIR}.checked"; mkdir -m 0700 -- "\${REPLACE_RUN_DIR}"
fi
SEOF
  chmod +x "$BATS_TMPDIR/mockbin/sync"
  preflightEnvArr=(REPLACE_RUN_DIR="$(realpath "$runDir")"); RunPreflight
  [ "$status" -ne 0 ]
  [[ "$output" == *"[run-output] run output $(realpath "$runDir") is no longer the directory preflight checked (identity $(stat -L -c '%d:%i' -- "$runDir.checked")); start a fresh run"* ]]
  [ ! -e "$OC_LOG" ]; [ ! -e "$runDir/recovery-metadata.json" ]; [ ! -e "$runDir.checked/recovery-metadata.json" ]
}

@test 'preflight probe: the pinned image runs a tiny archive round trip in the restricted Pod, without a guest disk' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"; MakePreflightMocks; preflightExtraArr=()
  RunPreflight
  [ "$status" -eq 0 ]
  local pod='' script='' bin="$BATS_TMPDIR/probe-bin" tool=''
  local -a commandArr=()
  pod="$(jq -sc 'map(select(.kind == "Pod")) | select(length == 1) | .[0]' "$BATS_TMPDIR/apply.log")"
  # One container of the pinned image, unchanged restricted security context; the only volume is a 1 MiB scratch
  #   emptyDir at /tmp (no PVC, so no guest disk), and the script gets that path as $1.
  # Nothing else in the spec (no host namespace, host path, service account or other volume), and it is never restarted.
  jq -e '(.spec | keys) == ["automountServiceAccountToken","containers","restartPolicy","volumes"] and
    .spec.restartPolicy == "Never" and
    (.spec.containers[0] | keys) == ["command","image","name","securityContext","volumeMounts"]' <<<"$pod" > /dev/null
  jq -e --arg image "$FIXTURE_IMAGE" '(.spec.containers | length == 1) and .spec.containers[0].image == $image and
    .spec.volumes == [{name:"scratch",emptyDir:{sizeLimit:"1Mi"}}] and
    .spec.containers[0].volumeMounts == [{name:"scratch",mountPath:"/tmp"}] and
    .spec.automountServiceAccountToken == false and
    .spec.containers[0].securityContext == {allowPrivilegeEscalation:false,readOnlyRootFilesystem:true,runAsNonRoot:true,
      seccompProfile:{type:"RuntimeDefault"},capabilities:{drop:["ALL"]}} and
    (.spec.containers[0].command | length == 7 and .[0:4] == ["/bin/bash","-o","pipefail","-ceu"] and
      .[5:] == ["bsod-probe","/tmp"])' <<<"$pod" > /dev/null
  script="$(jq -r '.spec.containers[0].command[4]' <<<"$pod")"
  # The bash and guestfish checks come first, unchanged.
  [ "$(head -n 1 <<<"$script")" = 'command -v guestfish; command -v bash; guestfish --version' ]
  # The exact command the Pod runs, run here offline with a guestfish stand-in and a temporary scratch directory instead of
  #   /tmp: with this host's tools it passes and leaves only the round-tripped synthetic file.
  mapfile -d '' -t commandArr < <(jq -j '.spec.containers[0].command[0:6][] | . + "\u0000"' <<<"$pod")
  [ "${#commandArr[@]}" -eq 6 ]
  mkdir -p "$bin" "$BATS_TMPDIR/scratch"
  printf '#!/bin/sh\necho "guestfish 1.50.0 (stand-in)"\n' > "$bin/guestfish"; chmod +x "$bin/guestfish"
  run env -i PATH="$bin:/usr/bin:/bin" "${commandArr[@]}" "$BATS_TMPDIR/scratch"
  [ "$status" -eq 0 ]
  [ "$(find "$BATS_TMPDIR/scratch" -type f | sort)" = "$(printf '%s\n' "$BATS_TMPDIR/scratch/bsod-probe/stage/sub/probe.txt" \
    "$BATS_TMPDIR/scratch/bsod-probe/unpacked")" ]
  [ "$(<"$BATS_TMPDIR/scratch/bsod-probe/stage/sub/probe.txt")" = bsod-probe ]
  [ "$(<"$BATS_TMPDIR/scratch/bsod-probe/unpacked")" = bsod-probe ]
  # Working bash and guestfish but no usable archive tooling fails: no tar, then a tar that cannot compress.
  mkdir "$BATS_TMPDIR/probe-notar"
  for tool in bash mkdir mv test; do ln -s "$(type -P "$tool")" "$BATS_TMPDIR/probe-notar/$tool"; done
  cp "$bin/guestfish" "$BATS_TMPDIR/probe-notar/"
  run env -i PATH="$BATS_TMPDIR/probe-notar" "${commandArr[@]}" "$BATS_TMPDIR/scratch-notar"
  [ "$status" -ne 0 ]; [ ! -e "$BATS_TMPDIR/scratch-notar" ]
  printf '#!/bin/sh\ncase "$1" in (*z*) echo "tar: compression unavailable (stand-in)" >&2; exit 2;; esac\nexec %s "$@"\n' \
    "$(type -P tar)" > "$bin/tar"
  chmod +x "$bin/tar"
  run env -i PATH="$bin:/usr/bin:/bin" "${commandArr[@]}" "$BATS_TMPDIR/scratch-nozip"
  [ "$status" -ne 0 ]
  # A tar that writes the archive but then exits non-zero fails too, as the extractor fails on it.
  printf '#!/bin/sh\n%s "$@" || exit\ncase "$1" in (zc*) exit 3;; esac\n' "$(type -P tar)" > "$bin/tar"
  run env -i PATH="$bin:/usr/bin:/bin" "${commandArr[@]}" "$BATS_TMPDIR/scratch-status"
  [ "$status" -ne 0 ]; [ "$(<"$BATS_TMPDIR/scratch-status/bsod-probe/unpacked")" = bsod-probe ]
}

@test 'preflight rejects missing guest validation inputs' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"; MakePreflightMocks; preflightExtraArr=()
  rm -f "$BATS_TMPDIR/guest/validate-crash-settings.ps1"
  RunPreflight
  [ "$status" -ne 0 ]
  [[ "$output" == *'guest validation inputs are missing'* ]]
}

@test 'preflight finds its inputs by name and never falls back to configure-dumps.ps1' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"; MakePreflightMocks; MakePreflightTree
  preflightExtraArr=(); validatorOverride=''
  local srcRoot="$BATS_TMPDIR/app/src"
  # Inputs are found in any searched directory, not only their usual ones.
  mkdir "$srcRoot/scripts/bsod-pipeline"
  mv "$srcRoot/scripts/guest/validate-crash-settings.ps1" "$srcRoot/scripts/bsod-pipeline/"
  mv "$srcRoot/data/crash-control.json" "$srcRoot/scripts/guest/"
  RunPreflight
  [ "$status" -eq 0 ]
  # The traced bridge call names the files found; the bridge uploads them under their fixed guest names.
  local psfileRe='bridge--host-guest\.py psfile [^ ]*/src/scripts/bsod-pipeline/validate-crash-settings\.ps1 '
  psfileRe+='--companion [^ ]*/src/scripts/guest/crash-control\.json '
  grep -qE "$psfileRe" <<< "$output"
  AssertPassiveGuestCalls
  # Without the companion validator (PR #8) preflight stops before the cluster or the guest is contacted.
  rm -rf "$EVIDENCE_ROOT/fixture-run-001" "$OC_LOG" "$AGENT_LOG"
  mv "$srcRoot/scripts/bsod-pipeline/validate-crash-settings.ps1" "$srcRoot/scripts/guest/configure-dumps.ps1"
  RunPreflight
  [ "$status" -ne 0 ]; [[ "$output" == *'required file not found under guest/host/bsod-pipeline/data: validate-crash-settings.ps1'* ]]
  [ ! -e "$OC_LOG" ]; [ ! -e "$AGENT_LOG" ]
  configureDumpsOverride="$srcRoot/scripts/guest/configure-dumps.ps1"; RunPreflight
  [ "$status" -ne 0 ]; [[ "$output" == *'the guest validator must be validate-crash-settings.ps1'* ]]
  [ ! -e "$OC_LOG" ]; [ ! -e "$AGENT_LOG" ]
  run bash "$preflightBin" --help
  [ "$status" -eq 0 ]; [[ "$output" == *'usage: preflight-rhov.sh '* ]]
  unset configureDumpsOverride; : > "$srcRoot/scripts/guest/validate-crash-settings.ps1"
  : > "$srcRoot/scripts/host/validate-crash-settings.ps1"; RunPreflight
  [ "$status" -ne 0 ]; [[ "$output" == *'ambiguous file name present in more than one directory: validate-crash-settings.ps1'* ]]
}

@test 'preflight requires the helpers it and the watcher run' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"; MakePreflightMocks; MakePreflightTree
  preflightExtraArr=()
  local hostTree="$BATS_TMPDIR/app/src/scripts/host"
  chmod -x "$hostTree/extract--guest-os--crash-info.sh"; RunPreflight
  [ "$status" -ne 0 ]; [[ "$output" == *"watcher helper is missing or not executable: $hostTree/extract--guest-os--crash-info.sh"* ]]
  chmod +x "$hostTree/extract--guest-os--crash-info.sh"; rm "$hostTree/collect-host-signals.sh"; RunPreflight
  [ "$status" -ne 0 ]; [[ "$output" == *"watcher helper is missing or not executable: $hostTree/collect-host-signals.sh"* ]]
  printf '#!/usr/bin/env bash\nexit 0\n' > "$hostTree/collect-host-signals.sh"; chmod +x "$hostTree/collect-host-signals.sh"
  mv "$hostTree/reliability.py" "$BATS_TMPDIR/app/src/scripts/guest/"; RunPreflight
  [ "$status" -ne 0 ]; [[ "$output" == *"watcher helper is missing or not readable: $hostTree/reliability.py"* ]]
  [ ! -e "$OC_LOG" ]
}

@test 'preflight checks the pods/portforward subresource that vmexport download --port-forward needs' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"; MakePreflightMocks; preflightExtraArr=()
  local check='auth can-i create pods --subresource=portforward -n fixture-ns'
  # Allowed: the subresource form is checked in the VM namespace, before the probe Pod and the guest.
  RunPreflight
  [ "$status" -eq 0 ]
  [ "$(grep -cxF "$check" "$OC_LOG")" -eq 1 ]
  if grep -F 'pods/portforward' "$OC_LOG"; then false; fi
  [ "$(grep -nxF "$check" "$OC_LOG" | cut -d: -f1)" -lt "$(grep -n '^apply -f' "$OC_LOG" | head -1 | cut -d: -f1)" ]
  # Denied: preflight stops in the rbac phase, naming the subresource and namespace; no probe Pod, no guest call.
  rm -rf "$EVIDENCE_ROOT/fixture-run-001" "$OC_LOG" "$BATS_TMPDIR/apply.log" "$AGENT_LOG"
  CAN_I_DENY='--subresource=portforward'; RunPreflight
  [ "$status" -ne 0 ]
  [[ "$output" == *'[rbac] RBAC denies '*create*' on the pods/portforward subresource in namespace fixture-ns (needed by virtctl vmexport download --port-forward)'* ]]
  grep -qxF "$check" "$OC_LOG"
  if grep -E '^(apply -f|get pod bsod-probe-)' "$OC_LOG"; then false; fi
  [ ! -e "$BATS_TMPDIR/apply.log" ]; [ ! -e "$AGENT_LOG" ]
  # It still comes first: no VirtualMachineExport check runs after its denial.
  if grep -F virtualmachineexports "$OC_LOG"; then false; fi
}

# The resource and purpose of preflight's VirtualMachineExport access checks.
VME_RESOURCE='virtualmachineexports.export.kubevirt.io'
VME_PURPOSE='(needed by bsod-watcher.sh for the memory-dump VirtualMachineExport)'

# ResetRbacRun: forget the previous preflight run's output, calls and settings of the access-check stand-in.
ResetRbacRun() {
  rm -rf "$EVIDENCE_ROOT/fixture-run-001" "$OC_LOG" "$BATS_TMPDIR/apply.log" "$AGENT_LOG"
  CAN_I_DENY=''; CAN_I_ERROR=''; CAN_I_REPLY_TO=''; CAN_I_REPLY=''; CAN_I_REPLY_STATUS=0
}

# AssertStoppedInRbac VERB: preflight failed at the VERB access check on VirtualMachineExports in fixture-ns, its last
#   cluster call, after the unchanged port-forward check; no probe Pod, no guest call and no metadata.
AssertStoppedInRbac() {
  [ "$status" -ne 0 ]
  grep -qxF 'auth can-i create pods --subresource=portforward -n fixture-ns' "$OC_LOG"
  [ "$(tail -n 1 "$OC_LOG")" = "auth can-i ${1:?} $VME_RESOURCE -n fixture-ns" ]
  if grep -E '^(apply -f|get pod bsod-probe-)' "$OC_LOG"; then false; fi
  [ ! -e "$BATS_TMPDIR/apply.log" ]; [ ! -e "$AGENT_LOG" ]
  [ ! -e "$EVIDENCE_ROOT/fixture-run-001/recovery-metadata.json" ]
}

@test 'preflight checks get, list, create and delete on VirtualMachineExports in the VM namespace after the port-forward check' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"; MakePreflightMocks; preflightExtraArr=()
  local portForward='auth can-i create pods --subresource=portforward -n fixture-ns'
  RunPreflight
  [ "$status" -eq 0 ]
  # Exactly the four verbs bsod-watcher.sh uses, once each and in the VM namespace; no other verb on that resource.
  [ "$(grep -F "$VME_RESOURCE" "$OC_LOG")" = "$(printf "auth can-i %s $VME_RESOURCE -n fixture-ns\n" get list create delete)" ]
  # The port-forward check is unchanged and still first; the export checks follow it, before the other permissions and
  #   the probe Pod.
  [ "$(grep -cxF "$portForward" "$OC_LOG")" -eq 1 ]
  [ "$(grep -nxF "$portForward" "$OC_LOG" | cut -d: -f1)" -lt "$(grep -nF "can-i get $VME_RESOURCE" "$OC_LOG" | cut -d: -f1)" ]
  [ "$(grep -nF "can-i delete $VME_RESOURCE" "$OC_LOG" | cut -d: -f1)" -lt \
    "$(grep -nxF 'auth can-i get virtualmachines.kubevirt.io -n fixture-ns' "$OC_LOG" | cut -d: -f1)" ]
  [ "$(grep -nF "can-i delete $VME_RESOURCE" "$OC_LOG" | cut -d: -f1)" -lt "$(grep -n '^apply -f' "$OC_LOG" | head -1 | cut -d: -f1)" ]
  # Self access reviews only: no export is created, read or deleted, and no role or binding is touched.
  if grep -v '^auth can-i ' "$OC_LOG" | grep -iE 'virtualmachineexport|vmexport|export\.kubevirt\.io|role|policy'; then false; fi
  [ "$(jq -sc '[.[].kind] | unique' "$BATS_TMPDIR/apply.log")" = '["Pod"]' ]
  if grep -i vmexport "$BATS_TMPDIR/virtctl.log"; then false; fi
  AssertPassiveGuestCalls
}

@test 'preflight stops in the rbac phase when any VirtualMachineExport verb is denied' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"; MakePreflightMocks; preflightExtraArr=()
  local verb=''
  for verb in get list create delete; do
    ResetRbacRun
    CAN_I_DENY="can-i $verb $VME_RESOURCE"; RunPreflight
    # The message names the verb, the resource and the namespace.
    [[ "$output" == *"preflight-rhov: ERROR: [rbac] RBAC denies $verb on $VME_RESOURCE in namespace fixture-ns $VME_PURPOSE"* ]]
    AssertStoppedInRbac "$verb"
  done
  # A denial with a reason, as oc prints it, is a denial too.
  ResetRbacRun
  CAN_I_REPLY_TO="can-i delete $VME_RESOURCE" CAN_I_REPLY='no - RBAC: synthetic reason' CAN_I_REPLY_STATUS=1; RunPreflight
  [[ "$output" == *"[rbac] RBAC denies delete on $VME_RESOURCE in namespace fixture-ns $VME_PURPOSE"* ]]
  AssertStoppedInRbac delete
}

@test 'preflight fails closed when a VirtualMachineExport access check gets no yes or no answer' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"; MakePreflightMocks; preflightExtraArr=()
  local verb=''
  # An API error (no answer, exit 1): a failed check rather than a denial, with oc's own error kept on stderr.
  for verb in get list create delete; do
    ResetRbacRun
    CAN_I_ERROR="can-i $verb $VME_RESOURCE"; RunPreflight
    [[ "$output" == *"preflight-rhov: ERROR: [rbac] cannot check $verb on $VME_RESOURCE in namespace fixture-ns: oc auth can-i exited 1 without a plain yes or no (answer: <none>) $VME_PURPOSE; the run stops rather than assume access"* ]]
    [[ "$output" == *'error: You must be logged in to the server (Unauthorized)'* ]]
    [[ "$output" != *'RBAC denies'* ]]
    AssertStoppedInRbac "$verb"
  done
  # Anything but exactly `yes` with exit status 0 is not permission: <exit status>|<output>|<answer in the message>.
  local item='' reply=''
  local -a caseArr=('0|maybe|maybe' '1|yes|yes' '0|yes |yes ' $'0|yes\nextra|yes\nextra' '0|yesterday|yesterday' '0||<none>')
  for item in "${caseArr[@]}"; do
    reply="${item#*|}"
    ResetRbacRun
    CAN_I_REPLY_TO="can-i create $VME_RESOURCE" CAN_I_REPLY="${reply%%|*}" CAN_I_REPLY_STATUS="${item%%|*}"; RunPreflight
    [[ "$output" == *"[rbac] cannot check create on $VME_RESOURCE in namespace fixture-ns: oc auth can-i exited ${item%%|*} without a plain yes or no"* ]]
    [[ "$output" != *'RBAC denies'* ]]
    AssertStoppedInRbac create
  done
}

@test 'source contracts: preflight checks exactly the VirtualMachineExport verbs bsod-watcher.sh uses' {
  typeset watcher="$hostDir/bsod-watcher.sh" preflight="$hostDir/preflight-rhov.sh"
  # The watcher lists the namespace's exports right before it creates its own (read-only, bounded), creates its export with
  #   `oc create`, polls it with `oc get` and removes it with a raw DELETE of its path; virtctl only downloads it and keeps it
  #   (--keep-vme).
  [ "$(grep -c 'kind:"VirtualMachineExport"' "$watcher")" -eq 1 ]
  [ "$(grep -cF 'RunTimed 30 oc --request-timeout=30s get virtualmachineexports.export.kubevirt.io -n "${cfgArr[ns]}" -o json' "$watcher")" -eq 1 ]
  [ "$(grep -cF "oc --request-timeout=30s create -f - -o jsonpath='{.metadata.uid}'" "$watcher")" -eq 1 ]
  [ "$(grep -cF 'oc --request-timeout=30s get virtualmachineexport "${exportName}" -n "${cfgArr[ns]}"' "$watcher")" -eq 1 ]
  [ "$(grep -cF 'oc --request-timeout=30s delete -f - --raw "/apis/export.kubevirt.io/v1beta1/namespaces/${cfgArr[ns]}/virtualmachineexports/${createdExport}"' "$watcher")" -eq 1 ]
  # No other oc call names an export, by any of its names (no watch, patch, apply or replace), and the only virtctl export
  #   command downloads it and keeps it.
  [ "$(grep -cE '\boc .*(virtualmachineexports?|vmexports?|export\.kubevirt\.io)' "$watcher")" -eq 3 ]
  [ "$(grep -cE '^ *virtctl vmexport ' "$watcher")" -eq 1 ]
  [ "$(grep -cE '^ *virtctl vmexport download .* --keep-vme' "$watcher")" -eq 1 ]
  # Preflight checks get, list, create and delete on that resource and nothing else on it.
  [ "$(grep -cxF 'for verb in get list create delete; do' "$preflight")" -eq 1 ]
  [ "$(grep -c 'virtualmachineexports\.export\.kubevirt\.io' "$preflight")" -eq 1 ]
  grep -qF "    RequireAccess \"\${verb}\" virtualmachineexports.export.kubevirt.io '" "$preflight"
  # Each check is bounded by the API request timeout the other access checks use.
  grep -qxF '    answer="$(oc --request-timeout=30s auth can-i "${verb}" "${resource}" -n "${cfgArr[ns]}")" || es=$?' "$preflight"
}

@test 'source contracts: one digest-pinned image form everywhere, and no registry lookup or retired recovery image' {
  local re='^[A-Za-z0-9][A-Za-z0-9._/:-]*@sha256:[0-9a-fA-F]{64}$' runner="$REPO_ROOT/src/scripts/bsod-pipeline/bsod-runner.sh"
  grep -qxF "typeset guestFsImageRe='${re}'" "$runner"
  grep -qxF "typeset guestFsImageRe='${re}'" "$hostDir/preflight-rhov.sh"
  grep -qxF "typeset -r guestFsImageRe='${re}'" "$hostDir/bsod-watcher.sh"
  grep -qxF "typeset ctrImgRe='${re}'" "$hostDir/extract--guest-os--crash-info.sh"
  grep -qxF "DIGEST_PINNED_RE = re.compile(r'${re:1:${#re}-2}')" "$REPO_ROOT/test/Pytest/fixtures/BSODdet.py"
  [[ "$(jq -r .image "$DATA_DIR/guestfs-image.json")" =~ $re ]]
  # Nothing queries a registry or names the former default recovery image any more.
  [ "$(cat "$runner" "$hostDir/preflight-rhov.sh" "$hostDir/bsod-watcher.sh" "$hostDir/extract--guest-os--crash-info.sh" |
    grep -ciE 'skopeo|oadp-vmfr|docker://' || true)" -eq 0 ]
}

@test 'preflight remote-command failure is actionable and bounded' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log" HANG_VM_GET=1
  mkdir "$EVIDENCE_ROOT"; echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"; MakePreflightMocks; preflightExtraArr=()
  start=$SECONDS; RunPreflight; elapsed=$((SECONDS-start))
  [ "$status" -ne 0 ]; [ "$elapsed" -lt 10 ]
  [[ "$output" == *'cannot read VirtualMachine'* ]]
}

MakeRecoveryMocks() {
  MakePythonAndFindmntMocks
  export MOCK_ROOT="$BATS_TMPDIR/helper-mock"
  "$REAL_PYTHON" -B - "$REPO_ROOT/test/test_recovery.py" "$MOCK_ROOT" <<'EOF'
import importlib.util
from pathlib import Path
import sys

spec = importlib.util.spec_from_file_location('recovery_fixture', sys.argv[1])
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)
root = Path(sys.argv[2])
(root / 'helper-bin').mkdir(parents=True)
(root / 'helper-fs').mkdir()
data = bytearray(4096)
data[:8] = b'ElfFile\x00'
(root / 'fixture.evtx').write_bytes(data)
(root / 'oc.py').write_text(fixture.mockOC)
for name, body in (('mkdir', fixture.helperMkdir), ('guestfish', fixture.helperGuestfish), ('mv', fixture.helperMv)):
    fixture.WriteStandIn(root / 'helper-bin' / name, body)
EOF
  cat > "$BATS_TMPDIR/mockbin/oc" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == --request-timeout=* ]] && shift
printf '%s\n' "$*" >> "$OC_LOG"
if [ "${1:-}" = -n ]; then shift 2; fi
if [[ "${1:-}" == cp ]]; then
  target="$3"
  mkdir -p "$(dirname "$target")"
  "$REAL_PYTHON" -c 'import struct,sys; d=bytearray(4096); d[:8]=b"ElfFile\x00"; struct.pack_into("<I",d,0x78,len(d)); open(sys.argv[1],"wb").write(d)' "$target"
  exit 0
fi
case "$1" in
  create) echo "unexpected oc: $*" >&2; exit 94 ;;
  apply) cat >/dev/null ;;
  wait) exit 0 ;;
  get)
    # Handle -o name Pod/... --ignore-not-found (pre-existing helper check)
    if [[ "$2" == -o && "$3" == name ]]; then
      # Pod not found: return empty (--ignore-not-found makes oc exit 0 with no output)
      exit 0
    fi
    case "$2" in
      volumesnapshot) printf true ;;
      pvc) printf Bound ;;
      pod) printf Running ;;
      vm/*) printf '{"status":{"printableStatus":"Stopped"}}' ;;
      *) exit 91 ;;
    esac ;;
  exec)
    all="$*"
    if [[ "$all" == *'set-program virt-sh'* || "$all" == *'bash -o pipefail -O inherit_errexit -euxc'* || "$all" == *'test -d '* || "$all" == *'tar zc '* ]]; then
      exec "$REAL_PYTHON" -B "$MOCK_ROOT/oc.py" "$@"
    fi
    if [[ "$all" == *'guestfish --ro -a /dev/vda run : list-filesystems'* ]]; then [[ "${MISSING_GUESTFISH:-0}" == 0 ]] || exit 1; printf '/dev/sda3: ntfs\n'; exit 0; fi
    if [[ "$all" == *guestfish* && "$all" == *'download /Windows/'* ]]; then exit 0; fi
    if [[ "$all" == *'/bin/bash -ceu'* ]]; then [[ "${MISSING_GUESTFISH:-0}" == 0 ]]; exit; fi
    if [[ "$all" == *' stat '* ]]; then printf 'size: 96\nmtime: 200\n'; exit 0; fi
    if [[ "$all" == *' ls /Windows/Minidump'* ]]; then exit 0; fi
    if [[ "$all" == *'download /Windows/MEMORY.DMP'* ]]; then
      "$REAL_PYTHON" -c 'import os,struct,sys; d=bytearray(8192); d[:8]=b"PAGEDU64"; struct.pack_into("<I",d,0x38,int(os.environ.get("DUMP_CODE","10"),0)); sys.stdout.buffer.write(d)'; exit 0
    fi
    if [[ "$all" == *'download /Windows/System32/winevt/Logs/System.evtx'* ]]; then
      "$REAL_PYTHON" -c 'import struct,sys; d=bytearray(4096); d[:8]=b"ElfFile\x00"; struct.pack_into("<I",d,0x78,4096); sys.stdout.buffer.write(d)'; exit 0
    fi
    if [[ "$all" == *'download /Windows/System32/winevt/Logs/Application.evtx'* ]]; then exit 1; fi
    exit 92 ;;
  delete) exit 0 ;;
  *) exit 93 ;;
esac
EOF
  chmod +x "$BATS_TMPDIR/mockbin/oc"
  # The extractor uses `virtctl guestfs` to create the helper Pod. Provide a mock that creates
  # a marker file (simulating Pod creation) and waits on stdin, as the real virtctl does. The shared mock `oc` (the
  # mockOC of test_recovery.py, as $MOCK_ROOT/oc.py) refuses every exec in the helper while that marker is missing.
  cat > "$BATS_TMPDIR/mockbin/virtctl" <<'VEOF'
#!/usr/bin/env bash
# Mock virtctl: only handle `guestfs` subcommand used by the extractor.
if [[ "$1" == -n && "$3" == guestfs ]]; then
  : > "$MOCK_ROOT/helper-pod"
  # Read stdin until EOF (extractor closes it when done).
  cat >/dev/null
  exit 0
fi
exit 90
VEOF
  chmod +x "$BATS_TMPDIR/mockbin/virtctl"
}

WriteRecoveryMetadata() {
  local runId=fixture-recovery-001 out="$EVIDENCE_ROOT/fixture-recovery-001"
  mkdir -p "$out"
  echo fixture-evidence-pvc > "$EVIDENCE_ROOT/.bsod-storage-identity"
  jq -n --arg run "$runId" --arg out "$out" --arg target "$EVIDENCE_ROOT" --arg dirId "$(stat -L -c '%d:%i' -- "$out")" \
    '{schema:2,runId:$run,outputDir:$out,outputDirIdentity:$dirId,namespace:"fixture-ns",vm:"fixture-vm",guestPvc:"fixture-rootdisk",
      snapshotClass:"fixture-snapshot-class",storageClass:"fixture-storage-class",storageSize:"32Gi",volumeMode:"Block",
      recoveryImage:"registry.test/guestfs:fixture@sha256:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
      recoveryImageContract:"bash+guestfish-v2",armedEpoch:100,preCrashInventory:[],
      evidenceMount:{target:$target,source:"server:/evidence",fsType:"xfs",device:"0:99",kind:"pvc",id:"fixture-evidence-pvc"}}' > "$BATS_TMPDIR/metadata.json"
}

# RunRecovery: run the extractor with only these variables (`env -i`), so an image or stand-in setting exported in the
#   caller's shell (BSOD_DET__RECOVERY__IMAGE for a real deployment, SCENARIO, ...) cannot change the run.
RunRecovery() {
  run env -i PATH="$BATS_TMPDIR/mockbin:$PATH" HOME="$BATS_TMPDIR" TMPDIR="$BATS_TMPDIR" KUBECONFIG=/dev/null \
    REAL_PYTHON="$REAL_PYTHON" EVIDENCE_ROOT="$EVIDENCE_ROOT" MOCK_ROOT="$MOCK_ROOT" \
    BSOD_DET__GUEST_FS__CTR_IMG='registry.test/guestfs:fixture@sha256:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff' \
    OC_LOG="$OC_LOG" \
    MISSING_GUESTFISH="${MISSING_GUESTFISH:-0}" DUMP_CODE="${DUMP_CODE:-10}" MOUNT_SOURCE="${MOUNT_SOURCE:-}" \
    bash "$hostDir/extract--guest-os--crash-info.sh" --metadata "$BATS_TMPDIR/metadata.json"
}

# WriteWatcherSummary: write the evidence summary of the recovery output with bsod-watcher.sh's own WriteSummary function.
#   The watcher does not run: its settings and functions are sourced without its traps and its call of Main, and only
#   WriteSummary is called, on this run's output directory and target, after the empty stage-error file the watcher creates
#   first. WriteSummary calls the summary helper (the real reliability.py write-summary) with the watcher's own mode and
#   file name. Sets $status, $output and $summary. The extractor itself writes no summary (its call is commented out, see
#   the host README): this summary is what reports a missing or invalid artifact of the run.
WriteWatcherSummary() {
  local out="$EVIDENCE_ROOT/fixture-recovery-001" functions="$BATS_TMPDIR/watcher-functions.sh"
  [ "$(grep -c '^trap Cleanup EXIT$' "$hostDir/bsod-watcher.sh")" -eq 1 ]
  sed '/^trap Cleanup EXIT$/,$d' "$hostDir/bsod-watcher.sh" > "$functions"
  : > "$out/stage-errors.jsonl"
  summary="$out/evidence-summary.json"
  run env PATH="${REAL_PYTHON%/*}:$PATH" KUBECONFIG=/dev/null bash -c '
    source "$1"
    scriptDir="$2"; outDir="$3"; stageErrors="$3/stage-errors.jsonl"; runId=fixture-recovery-001
    cfgArr[vm]=fixture-vm; cfgArr[ns]=fixture-ns
    WriteSummary' watcher-summary "$functions" "$hostDir" "$out"
  # The summary the watcher writes is the documented natural-rhov one (host and app READMEs).
  [ "$(jq -r .mode "$summary")" = natural-rhov ]
}

# AssertExtractorWroteNoSummary: the extractor run left no summary or stage-error file in the run directory.
AssertExtractorWroteNoSummary() {
  local out="$EVIDENCE_ROOT/fixture-recovery-001"
  [ ! -e "$out/extraction-summary.json" ] && [ ! -e "$out/evidence-summary.json" ] && [ ! -e "$out/stage-errors.jsonl" ]
}

WriteElfMemoryFixture() {
  "$REAL_PYTHON" -c 'import struct,sys; d=bytearray(124); d[:16]=b"\x7fELF\x02\x01\x01"+bytes(9); struct.pack_into("<H",d,0x10,4); struct.pack_into("<Q",d,0x20,64); struct.pack_into("<H",d,0x34,64); struct.pack_into("<HH",d,0x36,56,1); struct.pack_into("<IIQ",d,64,1,0,120); struct.pack_into("<Q",d,96,4); d[120:]=b"CORE"; open(sys.argv[1],"wb").write(d)' "$1"
}

@test 'recovery reports missing memory when standalone output lacks watcher capture' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; MakeRecoveryMocks; WriteRecoveryMetadata; RunRecovery
  # A successful extraction does not establish that the run is complete: the extractor checks no memory artifact and
  # writes no summary, only the partition archive.
  [ "$status" -eq 0 ]; AssertExtractorWroteNoSummary
  [ -s "$EVIDENCE_ROOT/fixture-recovery-001/guest-fs--crash-info--sda3.tgz" ]
  [ ! -e "$EVIDENCE_ROOT/fixture-recovery-001/vm-memory.elf" ]; [ ! -e "$EVIDENCE_ROOT/fixture-recovery-001/vm-memory.elf.tar.gz" ]
  # The evidence summary of that output (the watcher's WriteSummary alone) reports the memory capture missing and the run
  # not ok.
  WriteWatcherSummary
  [ "$status" -eq 1 ]
  [ "$(jq -r .ok "$summary")" = false ]
  jq -e '.missingRequiredArtifactTypes | index("memory") != null' "$summary"
}

@test 'recovery validates existing memory and leaves watcher screenshot absent' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; MakeRecoveryMocks; WriteRecoveryMetadata
  WriteElfMemoryFixture "$EVIDENCE_ROOT/fixture-recovery-001/vm-memory.elf"
  cp "$EVIDENCE_ROOT/fixture-recovery-001/vm-memory.elf" "$BATS_TMPDIR/vm-memory.elf.before"
  RunRecovery
  # The extractor leaves the existing memory capture as it is, adds no screenshot (a watcher capture) and writes no
  # summary.
  [ "$status" -eq 0 ]; AssertExtractorWroteNoSummary
  cmp "$BATS_TMPDIR/vm-memory.elf.before" "$EVIDENCE_ROOT/fixture-recovery-001/vm-memory.elf"
  [ ! -e "$EVIDENCE_ROOT/fixture-recovery-001/bsod-screenshot.png" ]
  # The evidence summary (the watcher's WriteSummary alone) validates the existing memory (a valid ELF core, not missing)
  # and reports the absent screenshot as missing, so the run is not ok without the watcher's own capture.
  WriteWatcherSummary
  [ "$status" -eq 1 ]; [ "$(jq -r .ok "$summary")" = false ]
  [ "$(jq -c '[.artifacts[] | select(.path == "vm-memory.elf") | [.type, .format]]' "$summary")" = '[["memory","elf"]]' ]
  jq -e '(.invalidArtifacts | map(.path) | index("vm-memory.elf")) == null' "$summary"
  jq -e '(.missingRequiredArtifactTypes | index("memory")) == null and (.missingRequiredArtifactTypes | index("screenshot")) != null' \
    "$summary"
  [ "$(grep -c '^-n fixture-ns exec .*guestfish --ro -a /dev/vda run : list-filesystems' "$OC_LOG")" -eq 1 ]
  # The extractor uses virtctl guestfs → libguestfs-tools-<pvc> Pods, not guest-fs--ntfs-- Pods.
  grep -q '^-n fixture-ns wait pod/libguestfs-tools-fixture-rootdisk --for=condition=Ready --timeout=180s$' "$OC_LOG"
  [ "$(grep -c -- --request-timeout "$OC_LOG" || true)" -eq 0 ]
  # Cleanup uses a single blocking delete (--wait=true), not separate delete + wait --for=delete.
  [ "$(grep -c '^-n fixture-ns delete pod/libguestfs-tools-fixture-rootdisk --ignore-not-found --timeout=60s --wait=true$' "$OC_LOG")" -eq 1 ]
  [ "$(grep -cE '(^| )delete (pvc|volumesnapshot)( |/)' "$OC_LOG" || true)" -eq 0 ]
}

@test 'recovery reaches archive creation with existing output' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; MakeRecoveryMocks; WriteRecoveryMetadata
  printf stale > "$EVIDENCE_ROOT/fixture-recovery-001/MEMORY.DMP"; RunRecovery
  # Existing output is neither rejected nor rewritten; the extractor exits 0 after writing the archive (it writes no
  # summary, so nothing else can fail the run here).
  [ "$status" -eq 0 ]; [[ "$output" != *'Pre-existing extraction artifact rejected'* ]]; AssertExtractorWroteNoSummary
  # The extractor uses virtctl guestfs (not apply -f -) and writes partition-specific archives.
  archive="$(ls "$EVIDENCE_ROOT/fixture-recovery-001/guest-fs--crash-info--"*.tgz 2>/dev/null | head -1)"
  [ -s "$archive" ]
  [ "$(<"$EVIDENCE_ROOT/fixture-recovery-001/MEMORY.DMP")" = stale ]
  tar tzf "$archive" | grep -q 'Windows/System32/winevt/Logs/System.evtx'
  grep -q '^-n fixture-ns delete pod/' "$OC_LOG"
}

@test 'recovery tests ignore image and stand-in settings exported in the caller shell' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; MakeRecoveryMocks; WriteRecoveryMetadata
  # A deprecated image setting that names another image would stop the extractor before recovery, and the stand-in
  #   settings would make the shared mock fail; none of them reaches the run.
  export BSOD_DET__RECOVERY__IMAGE="registry.test/guestfs:other@sha256:$(printf 'a%.0s' {1..64})"
  export BSOD_DET__GUESTFS__NTFS_IMAGE="$BSOD_DET__RECOVERY__IMAGE" SCENARIO=api-error MOCK_DELETE_STATUS=25
  RunRecovery
  [ "$status" -eq 0 ]
  [ -s "$EVIDENCE_ROOT/fixture-recovery-001/guest-fs--crash-info--sda3.tgz" ]
  [ "$(grep -c '^-n fixture-ns delete pod/libguestfs-tools-fixture-rootdisk --ignore-not-found --timeout=60s --wait=true$' "$OC_LOG")" -eq 1 ]
}

@test 'recovery handles unavailable guestfish without requiring storage metadata' {
  export EVIDENCE_ROOT="$BATS_TMPDIR/evidence" OC_LOG="$BATS_TMPDIR/oc.log"
  mkdir "$EVIDENCE_ROOT"; MakeRecoveryMocks; WriteRecoveryMetadata
  rm -rf "$EVIDENCE_ROOT/fixture-recovery-001"; WriteRecoveryMetadata; rm "$EVIDENCE_ROOT/.bsod-storage-identity"
  jq 'del(.evidenceMount)' "$BATS_TMPDIR/metadata.json" > "$BATS_TMPDIR/metadata.tmp"
  mv "$BATS_TMPDIR/metadata.tmp" "$BATS_TMPDIR/metadata.json"
  WriteElfMemoryFixture "$EVIDENCE_ROOT/fixture-recovery-001/vm-memory.elf"; RunRecovery
  # No evidence-mount metadata and no identity marker: the extractor does not check them and still writes the archive.
  [ "$status" -eq 0 ]
  [ -s "$EVIDENCE_ROOT/fixture-recovery-001/guest-fs--crash-info--sda3.tgz" ]
  rm -rf "$EVIDENCE_ROOT/fixture-recovery-001" "$OC_LOG"; WriteRecoveryMetadata; MISSING_GUESTFISH=1; RunRecovery
  # guestfish fails the partition discovery: the extractor fails with its status (the mock's 1), probes, copies and
  # archives nothing, deletes its helper and writes no stage error or summary.
  [ "$status" -eq 1 ]; AssertExtractorWroteNoSummary
  [ "$(grep -c 'guestfish --ro -a /dev/vda run : list-filesystems' "$OC_LOG")" -eq 1 ]
  [ "$(grep -cE 'set-program virt-sh|bash -o pipefail|test -d |tar zc ' "$OC_LOG" || true)" -eq 0 ]
  [ -z "$(find "$EVIDENCE_ROOT/fixture-recovery-001" -name 'guest-fs--crash-info--*' -print -quit)" ]
  [ "$(grep -c '^-n fixture-ns delete pod/libguestfs-tools-fixture-rootdisk --ignore-not-found --timeout=60s --wait=true$' "$OC_LOG")" -eq 1 ]
  # The evidence summary (the watcher's WriteSummary alone) fails the run: the extraction archive is missing.
  WriteWatcherSummary
  [ "$status" -eq 1 ]; [ "$(jq -r .ok "$summary")" = false ]
  jq -e '.missingRequiredArtifactTypes | index("archive") != null' "$summary"
}

# bridge--host-guest.py on its own (run by bsod-watcher.sh and preflight-rhov.sh). Reachable: only an inert, logging
#   `oc` stand-in that answers agent commands with the inline replies below, and virsh/virtctl/kubectl/curl
#   stubs that exit 97. Anything else is recorded and refused.
MakeBridgeMocks() {
  typeset -g bridgeLog="${BATS_TMPDIR}/bridge-oc.log" blockedLog="${BATS_TMPDIR}/blocked.log"
  cat > "${BATS_TMPDIR}/mockbin/oc" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${BRIDGE_OC_LOG:?}"
# Agent command: -n NS exec POD -c compute -- virsh qemu-agent-command --timeout S DOMAIN QMP.
if [[ "$#" -ne 13 || "$1 $3 $5 $6 $7 $8 $9 ${10}" != '-n exec -c compute -- virsh qemu-agent-command --timeout' ]]; then
  printf 'oc %s\n' "$*" >> "${BLOCKED_LOG:?}"; echo "unexpected oc: $*" >&2; exit 92
fi
[[ "${BRIDGE_REPLY:-}" != fail ]] || { echo 'error: fixture transport refused' >&2; exit 1; }
case "$(jq -r .execute <<<"${13}")" in
  (guest-ping) echo '{"return":{}}';;
  (guest-exec) echo '{"return":{"pid":4242}}';;
  (guest-exec-status) echo '{"return":{"exited":true,"exitcode":3,"out-data":"Zml4dHVyZSBzdGRvdXQK","err-data":"Zml4dHVyZSBzdGRlcnIK"}}';;
  (*) printf 'agent %s\n' "${13}" >> "${BLOCKED_LOG:?}"; echo "unexpected agent command: ${13}" >&2; exit 93;;
esac
EOF
  typeset tool=''
  for tool in virsh virtctl kubectl curl; do
    printf '#!/usr/bin/env bash\nprintf "%%s %%s\\n" %s "$*" >> "${BLOCKED_LOG:?}"\nexit 97\n' "${tool}" > "${BATS_TMPDIR}/mockbin/${tool}"
  done
  chmod +x "${BATS_TMPDIR}/mockbin/"{oc,virsh,virtctl,kubectl,curl}
}

RunBridgeEnv() {
  # Never fall through to a real `oc`; `env -i` passes only these variables and the leading NAME=VALUE arguments.
  [[ -x "${BATS_TMPDIR}/mockbin/oc" ]] || { echo 'bridge oc stand-in missing; refusing to run' >&2; return 1; }
  run env -i PATH="${BATS_TMPDIR}/mockbin:${PATH}" HOME="${BATS_TMPDIR}" TMPDIR="${BATS_TMPDIR}" KUBECONFIG=/dev/null \
    BRIDGE_OC_LOG="${bridgeLog}" BLOCKED_LOG="${blockedLog}" BRIDGE_REPLY="${BRIDGE_REPLY:-}" "$@"
}

RunBridge() { RunBridgeEnv "${bridgeEnvArr[@]}" "${hostDir}/bridge--host-guest.py" "$@"; }

@test 'bridge--host-guest help, usage errors and unknown or unsupported commands exit before reading a target or calling oc' {
  MakeBridgeMocks; bridgeEnvArr=()
  RunBridge
  [ "${status}" -eq 2 ]; [[ "${output}" == *'bridge--host-guest.py psfile <local.ps1>'* ]]
  RunBridge --help
  [ "${status}" -eq 0 ]; [[ "${output}" == *'BSOD_DET__NAMESPACE'* && "${output}" != *exec-crash* ]]
  typeset subCmd=''
  for subCmd in exec-crash get exec-nowait bogus; do
    RunBridge "${subCmd}" fixture-a fixture-b
    [ "${status}" -eq 2 ]; [ "${output}" = "Unknown cmd: ${subCmd}" ]
  done
  RunBridge put local-only
  [ "${status}" -eq 2 ]; [ "${output}" = 'The `put` requires a local path and a guest path.' ]
  [ ! -e "${bridgeLog}" ]; [ ! -e "${blockedLog}" ]
}

@test 'bridge--host-guest refuses a missing, malformed or inconsistent target with one line before any oc call' {
  MakeBridgeMocks
  typeset -a targetArr=(BSOD_DET__NS=fixture-ns BSOD_DET__VM__NAME=fixture-vm BSOD_DET__POD__NAME=virt-launcher-fixture-vm-abcde)
  typeset overlay=''
  for overlay in BSOD_DET__POD__NAME= BSOD_DET__POD__NAME=--kubeconfig=fixture BSOD_DET__NAMESPACE=other-ns \
      BSOD_DET__DOMAIN__NAME=other-ns_fixture-vm; do
    bridgeEnvArr=("${targetArr[@]}" "${overlay}")
    RunBridge ping
    [ "${status}" -eq 1 ]; [ "${#lines[@]}" -eq 1 ]; [[ "${output}" == 'bridge--host-guest: '* && "${output}" != *Traceback* ]]
  done
  bridgeEnvArr=(BSOD_DET__NS=fixture-ns BSOD_DET__VM__NAME=fixture-vm)
  RunBridge exec fixture.exe
  [ "${status}" -eq 1 ]; [ "${output}" = 'bridge--host-guest: BSOD_DET__POD__NAME is not set.' ]
  [ ! -e "${bridgeLog}" ]; [ ! -e "${blockedLog}" ]
}

@test 'bridge--host-guest ping, exec and a transport failure reach only the oc stand-in for the compute container of <ns>_<vm>' {
  MakeBridgeMocks
  bridgeEnvArr=(BSOD_DET__NS=fixture-ns BSOD_DET__VM__NAME=fixture-vm BSOD_DET__POD__NAME=virt-launcher-fixture-vm-abcde)
  typeset agentCall='-n fixture-ns exec virt-launcher-fixture-vm-abcde -c compute -- virsh qemu-agent-command --timeout'
  RunBridge ping
  [ "${status}" -eq 0 ]; [ "${output}" = '{}' ]
  [ "$(<"${bridgeLog}")" = "${agentCall} 10 fixture-ns_fixture-vm {\"execute\": \"guest-ping\"}" ]
  rm -f "${bridgeLog}"
  RunBridge exec fixture.exe /fixture-arg
  [ "${status}" -eq 3 ]; [[ "${output}" == *'fixture stdout'* && "${output}" == *'fixture stderr'* ]]
  [ "$(grep -c -F -- "${agentCall} 300 fixture-ns_fixture-vm " "${bridgeLog}")" -eq 2 ]; [ "$(wc -l < "${bridgeLog}")" -eq 2 ]
  BRIDGE_REPLY=fail RunBridge ping
  [ "${status}" -eq 1 ]; [ "${output}" = 'bridge--host-guest: The `virsh` failed (timeout=10): error: fixture transport refused' ]
  [ ! -e "${blockedLog}" ]
}

# RunStubPassivePreflight [VAR=value...]: preflight from the isolated MakePreflightTree app, in a cleared environment
#   with the MakePreflightMocks stand-ins first on PATH. An inherited BSOD_DET__NS for another namespace must not
#   redirect the bridge.
RunStubPassivePreflight() {
  run env -i PATH="${BATS_TMPDIR}/mockbin:${PATH}" HOME="${BATS_TMPDIR}" TMPDIR="${BATS_TMPDIR}" KUBECONFIG=/dev/null \
    REAL_PYTHON="${REAL_PYTHON}" EVIDENCE_ROOT="${EVIDENCE_ROOT}" FIXTURE_DIR="${fixtures}" OC_LOG="${OC_LOG}" AGENT_LOG="${AGENT_LOG}" \
    PREFLIGHT_OK_JSON="${PREFLIGHT_OK_JSON}" APPLY_LOG="${BATS_TMPDIR}/apply.log" BSOD_DET__NS=other-ns "$@" \
    bash "${preflightBin}" --ns fixture-ns --vm fixture-vm --out "${EVIDENCE_ROOT}/fixture-run-001" \
      --metadata "${EVIDENCE_ROOT}/fixture-run-001/recovery-metadata.json" --run-id fixture-run-001 \
      --evidence-mount "${EVIDENCE_ROOT}" --evidence-volume-kind pvc --evidence-storage-id fixture-evidence-pvc \
      --snap-class fixture-snapshot-class --guestfs-image registry.test/recovery@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
      --memory-dump-pvc fixture-memory
}

@test 'preflight finds bridge--host-guest by name and sends every guest call through it' {
  export EVIDENCE_ROOT="${BATS_TMPDIR}/evidence" OC_LOG="${BATS_TMPDIR}/oc.log"
  mkdir -p "${EVIDENCE_ROOT}/fixture-run-001"; echo fixture-evidence-pvc > "${EVIDENCE_ROOT}/.bsod-storage-identity"
  MakePreflightMocks
  MakePreflightTree
  RunStubPassivePreflight
  [ "${status}" -eq 0 ]
  AssertPassiveGuestCalls
  [ "$(jq -c .preCrashInventory "${EVIDENCE_ROOT}/fixture-run-001/recovery-metadata.json")" = '[]' ]

  # Without the bridge preflight stops while its local inputs are checked, before any guest call.
  rm -rf "${EVIDENCE_ROOT}/fixture-run-001"; mkdir "${EVIDENCE_ROOT}/fixture-run-001"; : > "${AGENT_LOG}"
  rm "${BATS_TMPDIR}/app/src/scripts/host/bridge--host-guest.py"
  RunStubPassivePreflight
  [ "${status}" -ne 0 ]
  [[ "${output}" == *'required file not found under guest/host/bsod-pipeline/data: bridge--host-guest.py'* ]]
  [ ! -s "${AGENT_LOG}" ]
}

@test 'a preflight whose validator a guest execution policy blocks fails without a retry or metadata' {
  export EVIDENCE_ROOT="${BATS_TMPDIR}/evidence" OC_LOG="${BATS_TMPDIR}/oc.log"
  mkdir -p "${EVIDENCE_ROOT}/fixture-run-001"; echo fixture-evidence-pvc > "${EVIDENCE_ROOT}/.bsod-storage-identity"
  MakePreflightMocks
  MakePreflightTree
  RunStubPassivePreflight PSFILE_EXIT=1
  [ "${status}" -ne 0 ]
  [[ "${output}" == *'guest crash-setting validation failed (passive run: the guest execution policy applies, nothing is bypassed; a refusal shows above)'* ]]
  [[ "${output}" == *'running scripts is disabled on this system'* ]]
  # The validator ran once through the bridge with no execution-policy override; nothing was retried or checked after it.
  [ "$(grep -c '"-File"' "${AGENT_LOG}")" -eq 1 ]; [ "$(grep -ci 'executionpolicy' "${AGENT_LOG}" || true)" -eq 0 ]
  [ ! -e "${OC_LOG}.blocked" ]
  [ "$(grep -c 'dumpParent=\|MEMORY.DMP' "${AGENT_LOG}" || true)" -eq 0 ]
  [ ! -e "${EVIDENCE_ROOT}/fixture-run-001/recovery-metadata.json" ]
}

@test 'source contracts: bsod-watcher.sh captures evidence to files and hands recovery to the extractor by metadata' {
  typeset watcher="$hostDir/bsod-watcher.sh"
  # No capture streams through stdout: the screenshot and the memory dump download go to files in the run directory.
  [ "$(grep -c '/dev/stdout' "$watcher" || true)" -eq 0 ]
  grep -qE 'virtctl vnc screenshot .* --file=' "$watcher"
  grep -qE 'virtctl memory-dump get .* --claim-name=' "$watcher"
  grep -qE 'virtctl vmexport download .* --output ' "$watcher"
  # The offline extractor gets only the preflight metadata, within the extraction bound.
  # shellcheck disable=SC2016 # The watcher's ${...} text is matched literally, so single quotes are intended.
  grep -qxF -- "$(printf '%s' '    RunTimed "${cfgArr[recoveryTimeout]}" "${recoveryBin}" --metadata' \
    ' "${metadataFile}" >>"${pipelineLog}" 2>&1 ||')" "$watcher"
}
