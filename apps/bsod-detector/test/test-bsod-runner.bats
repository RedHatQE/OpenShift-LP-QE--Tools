#!/usr/bin/env bats
# Offline tests for src/scripts/bsod-pipeline/bsod-runner.sh. Every cluster, guest and virtctl command is a local mock, a
# registry tool (skopeo) is a tripwire that fails any call, runs use a cleared environment (no in-cluster or kubeconfig
# credentials) and stdin is not a terminal unless a test drives a pseudo-terminal. No VM is crashed and no cluster, guest
# or registry is contacted.
# test/run-tests.sh runs it with the other suites; to run it alone:
#   bats apps/bsod-detector/test/test-bsod-runner.bats

load test-helper

setup() {
  setup_temp
  runner="$REPO_ROOT/src/scripts/bsod-pipeline/bsod-runner.sh"
  fixtures="$REPO_ROOT/test/fixtures"
  REAL_PYTHON="$(command -v python3)"
  mockBin="$BATS_TMPDIR/mockbin"
  callLog="$BATS_TMPDIR/calls.log"
  evidenceRoot="$BATS_TMPDIR/evidence"
  runStdin=/dev/null
  # The pinned default guestfs image preflight falls back to, and a synthetic digest-pinned override.
  guestFsDefault="$(jq -r .image "$REPO_ROOT/src/data/guestfs-image.json")"
  guestFsOverride="registry.test/guestfs:override@sha256:$(printf 'c%.0s' {1..64})"
  mkdir -p "$mockBin" "$evidenceRoot"
  : > "$callLog"
  runEnvArr=()
  MakeMocks
}

teardown() { teardown_temp; }

# External commands used by the runner and the base helpers. Unexpected calls fail loudly.
MakeMocks() {
  cat > "$mockBin/oc" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == --request-timeout=* ]]; then shift; else printf 'oc-no-request-timeout %s\n' "$*" >> "$CALL_LOG"; fi
printf 'oc %s\n' "$*" >> "$CALL_LOG"
[[ "${1:-}" == -n ]] && shift 2
case "$1 ${2:-}" in
  'get vm') cat "${VM_JSON:-$FIXTURE_DIR/vm-manual.json}" ;;
  'get vm/'*) [[ -z "${VM_STATUS_EXIT:-}" ]] || exit "$VM_STATUS_EXIT"; printf '%s' "${VM_STATUS:-Stopped}" ;;
  'get vmi') cat "${VMI_JSON:-$FIXTURE_DIR/vmi-running.json}" ;;
  # VMI_HANG hangs only the runner's pre-crash copy (get vmi/<vm>), not the identity read before it.
  'get vmi/'*) [[ -z "${VMI_HANG:-}" ]] || exec sleep 60; cat "${VMI_JSON:-$FIXTURE_DIR/vmi-running.json}" ;;
  'get pod')
    if [[ "$*" == *'kubevirt.io/vm='* ]]; then cat "$FIXTURE_DIR/pods-running.json"
    elif [[ "${*: -2}" == '-o json' ]]; then
      # One Pod by name (the runner's identity gate): the PodList item of that name, else NotFound.
      jq -e --arg name "$3" '.items[] | select(.metadata.name == $name)' "${PODS_JSON:-$FIXTURE_DIR/pods-running.json}" ||
        { echo "Error from server (NotFound): pods \"$3\" not found" >&2; exit 1; }
    else printf '%s' "${PROBE_PHASE:-Succeeded}"; fi ;;
  'get pvc')
    case "$3" in
      fixture-memory) cat "$FIXTURE_DIR/pvc-memory-dump.json" ;;
      fixture-evidence-pvc) cat "$FIXTURE_DIR/pvc-evidence.json" ;;
      *) cat "$FIXTURE_DIR/pvc-rootdisk.json" ;;
    esac ;;
  'get storageclass') cat "$FIXTURE_DIR/storageclass.json" ;;
  'get volumesnapshotclass') cat "$FIXTURE_DIR/volumesnapshotclass.json" ;;
  'get events') exec sleep 30 ;;
  'auth can-i') echo yes ;;
  'api-resources '*) echo volumesnapshots.snapshot.storage.k8s.io ;;
  'apply -f') cat >> "$CALL_LOG.apply" ;;
  'delete pod') exit 0 ;;
  'exec '*)
    if [[ "$*" == *'bash -o pipefail -xc'* ]]; then
      # The inline script reads the domain as $1, after an empty $0 placeholder.
      printf 'oc-patch-tail %q %q\n' "${@: -2:1}" "${@: -1}" >> "$CALL_LOG"
      exit "${PATCH_STATUS:-0}"
    fi
    if [[ "$*" == *'virsh dumpxml'* ]]; then
      [[ -z "${DUMPXML_STATUS:-}" ]] || { echo partial; exit "$DUMPXML_STATUS"; }
      cat "$FIXTURE_DIR/domain-rootdisk.fixture"; exit 0
    fi
    # bridge--host-guest.py agent commands from the real preflight-rhov.sh and bsod-watcher.sh: inert replies to the
    # agent ping, file uploads and preflight's three fixed read-only guest commands (validator run, path check, dump
    # inventory); any other agent command is refused below.
    if [[ "$*" == *' -c compute -- virsh qemu-agent-command --timeout '[0-9]*' {"execute": "guest-'* ]]; then
      qmp="${!#}"; out=''
      case "$(jq -r .execute <<< "$qmp")" in
        guest-ping) echo '{"return":{}}'; exit 0 ;;
        guest-file-open) echo '{"return":1000}'; exit 0 ;;
        # A write acknowledges exactly the bytes of its chunk, as the agent does (the bridge refuses anything else).
        guest-file-write) printf '{"return":{"count":%d,"eof":false}}\n' "$(jq -r '.arguments."buf-b64"' <<< "$qmp" | base64 -d | wc -c)"; exit 0 ;;
        guest-file-close) echo '{"return":{}}'; exit 0 ;;
        guest-exec)
          case "$(jq -c .arguments <<< "$qmp")" in
            *'"-File"'*) echo validator ;;
            *dumpParent=*) echo paths ;;
            *MEMORY.DMP*) echo inventory ;;
            *) echo refused ;;
          esac > "$CALL_LOG.last-exec"
          if [[ "$(<"$CALL_LOG.last-exec")" != refused ]]; then echo '{"return":{"pid":4242}}'; exit 0; fi ;;
        guest-exec-status)
          case "$(<"$CALL_LOG.last-exec")" in
            validator)
              out='{"script":"validate-crash-settings.ps1","action":"validated","ok":true,"matchesRecommended":true,'
              out+='"current":{"AutoReboot":0},"pageFile":{"configured":"C:\\pagefile.sys 2048 4096","adequate":true}}' ;;
            paths) out='{"windows":true,"dumpParent":true}' ;;
            inventory) out='[]' ;;
          esac
          if [[ -n "$out" ]]; then
            jq -cn --arg out "$(printf '%s' "$out" | base64 -w0)" '{return:{exited:true,exitcode:0,"out-data":$out}}'
            exit 0
          fi ;;
      esac
    fi
    printf 'unexpected oc %s\n' "$*" >> "$CALL_LOG"; echo "unexpected oc: $*" >&2; exit 92 ;;
  *) printf 'unexpected oc %s\n' "$*" >> "$CALL_LOG"; echo "unexpected oc: $*" >&2; exit 92 ;;
esac
EOF
  cat > "$mockBin/virtctl" <<'EOF'
#!/usr/bin/env bash
printf 'virtctl %s\n' "$*" >> "$CALL_LOG"
[[ "$*" == 'memory-dump get --help' || "$*" == 'memory-dump download --help' ]] && exit 0
echo "unexpected virtctl: $*" >&2; exit 93
EOF
  # Tripwire: nothing may query a registry any more. It shadows any installed skopeo, records the call and fails.
  cat > "$mockBin/skopeo" <<'EOF'
#!/usr/bin/env bash
printf 'skopeo %s\n' "$*" >> "$CALL_LOG"
exit 97
EOF
  # Preflight downloads the guest agent installer only when the guest agent does not answer; no download is made here.
  cat > "$mockBin/curl" <<'EOF'
#!/usr/bin/env bash
printf 'blocked curl %s\n' "$*" >> "$CALL_LOG"
exit 97
EOF
  # Every python3 call runs the real interpreter; the two module probes earlier preflights ran are answered here.
  cat > "$mockBin/python3" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == -c && ( "${2:-}" == 'import Evtx.Evtx' || "${2:-}" == 'import volatility3' ) ]]; then exit 0; fi
exec "$REAL_PYTHON" "$@"
EOF
  chmod +x "$mockBin/oc" "$mockBin/virtctl" "$mockBin/skopeo" "$mockBin/curl" "$mockBin/python3"
}

# Copies the runner into an isolated app tree whose host helpers are recording stubs.
MakeStubTree() {
  stubRunner="$BATS_TMPDIR/app/src/scripts/bsod-pipeline/bsod-runner.sh"
  typeset stubHost="$BATS_TMPDIR/app/src/scripts/host"
  mkdir -p "${stubRunner%/*}" "$stubHost"
  cp "$runner" "$stubRunner"
  cat > "$stubHost/preflight-rhov.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
trap 'printf "preflight TERM\n" >> "$CALL_LOG"; exit 143' TERM
printf 'preflight %s\n' "$*" >> "$CALL_LOG"
printf 'preflight-image %s\n' "${BSOD_DET__GUEST_FS__CTR_IMG-<unset>}" >> "$CALL_LOG"
printf 'preflight-legacy %s %s\n' "${BSOD_DET__RECOVERY__IMAGE-<unset>}" "${BSOD_DET__GUESTFS__NTFS_IMAGE-<unset>}" >> "$CALL_LOG"
metadata=''; run=''
while (($#)); do
  case "$1" in
    --metadata) metadata="$2"; shift 2 ;;
    --run-id) run="$2"; shift 2 ;;
    *) shift 2 ;;
  esac
done
sleep "${PREFLIGHT_SLEEP:-0}"
status="${PREFLIGHT_STATUS:-0}"
((status == 0)) || exit "$status"
if [[ -n "${METADATA_RAW:-}" ]]; then printf '%s\n' "$METADATA_RAW" > "$metadata"; exit 0; fi
jq -n --arg run "$run" '{runId:$run,launcherPod:"virt-launcher-fixture-vm-current",domain:"fixture-ns_fixture-vm"}' > "$metadata"
EOF
  cat > "$stubHost/bsod-watcher.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'watcher %s\n' "$*" >> "$CALL_LOG"
printf 'watcher-env armedTimeout=%s\n' "${BSOD_DET__TIMEOUT__ARMED-<unset>}" >> "$CALL_LOG"
printf 'watcher-target pod=%s domain=%s\n' "${BSOD_DET__POD__NAME-<unset>}" "${BSOD_DET__DOMAIN__NAME-<unset>}" \
  >> "$CALL_LOG"
printf 'watcher-image %s\n' "${BSOD_DET__GUEST_FS__CTR_IMG-<unset>}" >> "$CALL_LOG"
printf 'watcher-legacy %s %s\n' "${BSOD_DET__RECOVERY__IMAGE-<unset>}" "${BSOD_DET__GUESTFS__NTFS_IMAGE-<unset>}" >> "$CALL_LOG"
sleepPid=''
trap '[[ -z "$sleepPid" ]] || kill "$sleepPid"; printf "watcher TERM\n" >> "$CALL_LOG"; exit 143' TERM
function Pause () { sleep "$1" & sleepPid=$!; wait "$sleepPid"; sleepPid=''; }
out=''; run=''; ready=''
while (($#)); do
  case "$1" in
    --out) out="$2"; shift 2 ;;
    --run-id) run="$2"; shift 2 ;;
    --ready-file) ready="$2"; shift 2 ;;
    *) shift 2 ;;
  esac
done
case "${WATCHER_MODE:-crash}" in
  exit-early) exit 3 ;;
  exit-zero) exit 0 ;;
  stale-ready) printf '%s\n' "other-run" > "$ready"; Pause 30; exit 9 ;;
esac
printf '%s\n' "$run" > "$ready.tmp"; mv -f "$ready.tmp" "$ready"
printf 'watcher ready\n' >> "$CALL_LOG"
if [[ "${WATCHER_MODE:-crash}" == hold ]]; then Pause 30; exit 9; fi
jq -n --argjson ok "${SUMMARY_OK:-true}" --arg run "${SUMMARY_RUN:-$run}" '{ok:$ok,runId:$run}' > "$out/evidence-summary.json"
exit "${WATCHER_EXIT:-0}"
EOF
  chmod +x "$stubHost/preflight-rhov.sh" "$stubHost/bsod-watcher.sh"
}

# SetRunnerEnv: the cleared runner environment (mocks first on PATH, no cluster credentials) plus runEnvArr.
SetRunnerEnv() {
  runnerEnvArr=(PATH="$mockBin:$PATH" HOME="$BATS_TMPDIR" TMPDIR="$BATS_TMPDIR" KUBECONFIG="$BATS_TMPDIR/no-kubeconfig"
    REAL_PYTHON="$REAL_PYTHON" CALL_LOG="$callLog" FIXTURE_DIR="$fixtures"
    EVIDENCE_ROOT="$evidenceRoot" BSOD_DET__NAMESPACE=fixture-ns BSOD_DET__VM__NAME=fixture-vm
    BSOD_DET__EVIDENCE__DIR="$evidenceRoot" "${runEnvArr[@]}")
}

# RunRunner <runnerPath> [args...]: run with stdin from runStdin (default /dev/null, never a terminal).
RunRunner() {
  typeset runnerPath="$1"; shift
  SetRunnerEnv
  run env -i "${runnerEnvArr[@]}" bash "$runnerPath" "$@" 0< "$runStdin"
}

# StartRunner <runnerPath> [args...]: start in the background and set runnerPid. A plain `&` job would ignore SIGINT,
# so python3 restores the default SIGINT disposition before it executes the runner.
StartRunner() {
  SetRunnerEnv
  "$REAL_PYTHON" -I -c 'import os, signal, sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execvp(sys.argv[1], sys.argv[1:])' \
    env -i "${runnerEnvArr[@]}" bash "$@" 0< /dev/null 1> "$BATS_TMPDIR/runner.out" 2>&1 &
  runnerPid=$!
}

# WaitForCall <ERE>: wait up to 20 seconds for a matching call-log line.
WaitForCall() {
  for _ in {1..200}; do grep -qE -- "$1" "$callLog" && return 0; sleep 0.1; done
  grep -E -- "$1" "$callLog"
}

# RunOnTerminal <answers> <runnerPath> [args...]: run on a pseudo-terminal that receives the typed answers.
RunOnTerminal() {
  typeset answers="$1"; shift
  [ -f "$BATS_TMPDIR/pty-driver.py" ] || cat > "$BATS_TMPDIR/pty-driver.py" <<'EOF'
import os, pty, select, signal, sys, time
answers, argv = sys.argv[1].encode(), sys.argv[2:]
pid, fd = pty.fork()
if pid == 0:
    os.execvp(argv[0], argv)
os.write(fd, answers)
out, deadline = bytearray(), time.monotonic() + 60
while time.monotonic() < deadline:
    if select.select([fd], [], [], 1)[0]:
        try:
            data = os.read(fd, 65536)
        except OSError:
            break
        if not data:
            break
        out += data
else:
    os.kill(pid, signal.SIGKILL)
sys.stdout.write(out.decode('utf-8', 'replace'))
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
EOF
  SetRunnerEnv
  run "$REAL_PYTHON" -I "$BATS_TMPDIR/pty-driver.py" "$answers" env -i "${runnerEnvArr[@]}" bash "$@"
}

# ResetRun: forget the previous run's directories and calls (keeps any storage identity marker).
ResetRun() {
  rm -rf "${evidenceRoot:?}"/*/
  : > "$callLog"
}

# RunId: the single run directory the runner created.
RunId() {
  typeset -a runDirArr=("$evidenceRoot"/*/)
  [ "${#runDirArr[@]}" -eq 1 ]
  [ -d "${runDirArr[0]}" ]
  basename "${runDirArr[0]}"
}

LineOf() { grep -nF -- "$1" "$callLog" | head -1 | cut -d: -f1; }

# RefuteCall <ERE>: fails when a call-log line matches, printing it; a bare `! grep` never fails a Bats test.
RefuteCall() {
  if grep -E -- "$1" "$callLog" 1>&2; then return 1; fi
  true
}

# AssertNoSideEffects: no helper, cluster or guest call and nothing created under the evidence root
# (the storage identity marker a test writes itself is allowed).
AssertNoSideEffects() {
  [ ! -s "$callLog" ]
  [ -z "$(find "$evidenceRoot" -mindepth 1 ! -name .bsod-storage-identity -print -quit)" ]
}

@test 'argument validation rejects unknown or ambiguous invocations before any helper or cluster call' {
  MakeStubTree
  typeset -a caseArr=(
    '--mode needs a value::--mode'
    "unsupported mode 'bogus' (supported: watch)::--mode bogus"
    "unsupported mode 'intentional' (supported: watch)::--mode intentional"
    "unsupported mode 'intentional'::--mode intentional 0x01"
    "unsupported mode 'intentional'::--mode watch --mode intentional"
    'unexpected argument: 0x01 (this script takes no positional arguments)::0x01'
    'unexpected argument: 0x01::--mode watch 0x01'
    'unknown option: --force::--force --mode watch'
  )
  typeset item='' message=''
  typeset -a argArr=()
  for item in "${caseArr[@]}"; do
    message="${item%%::*}"
    read -ra argArr <<< "${item#*::}"
    RunRunner "$stubRunner" "${argArr[@]}"
    [ "$status" -eq 2 ]
    [[ "$output" == *"$message"* ]]
    [[ "$output" == *'Usage:'* ]]
    AssertNoSideEffects
  done
}

@test 'help prints usage and exits zero without side effects' {
  MakeStubTree
  RunRunner "$stubRunner" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *'bsod-runner.sh [--mode watch]'* ]]
  AssertNoSideEffects
}

@test 'unsupported settings are refused before any check or call; empty ones count as unset' {
  MakeStubTree
  typeset item=''
  # Refused even with --mode watch and an otherwise valid environment.
  for item in BSOD_DET__CONFIRM_TARGET=fixture-vm "BSOD_DET__GUEST_AGENT__BIN=$mockBin/no-such-helper"; do
    ResetRun
    runEnvArr=("$item")
    RunRunner "$stubRunner" --mode watch
    [ "$status" -eq 1 ]
    [[ "$output" == *"${item%%=*} is not supported by this script; unset it"* ]]
    AssertNoSideEffects
  done
  # Refused before the target is even checked.
  ResetRun
  runEnvArr=(BSOD_DET__CONFIRM_TARGET=fixture-vm BSOD_DET__VM__NAME=)
  RunRunner "$stubRunner"
  [ "$status" -eq 1 ]; [[ "$output" == *'BSOD_DET__CONFIRM_TARGET is not supported by this script'* ]]
  AssertNoSideEffects
  # Set but empty: ignored like any other empty setting, and the run watches as usual.
  ResetRun
  runEnvArr=(BSOD_DET__CONFIRM_TARGET= BSOD_DET__GUEST_AGENT__BIN=)
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 0 ]; [[ "$(RunId)" == *-watch-* ]]
}

@test 'without --mode the runner watches passively and reads nothing from piped input' {
  MakeStubTree
  runStdin="$BATS_TMPDIR/answers"
  printf 'unexpected answer\n60\n' > "$runStdin"
  RunRunner "$stubRunner"
  [ "$status" -eq 0 ]
  [[ "$output" != *'Mode ('* ]]
  [[ "$output" == *'watching passively; nothing is injected.'*'within 3600s (BSOD_DET__ARMED__TIMEOUT).'* ]]
  [[ "$(RunId)" == *-watch-* ]]
  grep -qxF 'watcher-env armedTimeout=3600' "$callLog"
}

@test 'target identity is required before any cluster call' {
  MakeStubTree
  typeset target=''
  for target in BSOD_DET__VM__NAME= BSOD_DET__NAMESPACE=; do
    runEnvArr=("$target")
    RunRunner "$stubRunner" --mode watch
    [ "$status" -eq 1 ]; [[ "$output" == *'BSOD_DET__VM__NAME and BSOD_DET__NAMESPACE must identify'* ]]
    AssertNoSideEffects
  done
}

@test 'timeouts are validated before any cluster call' {
  MakeStubTree
  runEnvArr=(BSOD_DET__ARMED__TIMEOUT=60 BSOD_DET__READY__TIMEOUT=0)
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 1 ]; [[ "$output" == *'must be positive integers'* ]]
  AssertNoSideEffects

  runEnvArr=(BSOD_DET__ARMED__TIMEOUT=60 BSOD_DET__PREFLIGHT__TIMEOUT=abc)
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 1 ]; [[ "$output" == *'must be positive integers'* ]]
  AssertNoSideEffects

  runEnvArr=(BSOD_DET__ARMED__TIMEOUT=1h)
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 1 ]; [[ "$output" == *'BSOD_DET__ARMED__TIMEOUT must be a positive integer'* ]]
  AssertNoSideEffects

  # Checked as text before any arithmetic: 2^64 passes a digits-only check but wraps to 0 in Bash, so more than 9 digits
  #   are refused for each timeout, before preflight; 9 digits are accepted.
  typeset item=''
  for item in BSOD_DET__READY__TIMEOUT=18446744073709551616 BSOD_DET__PREFLIGHT__TIMEOUT=1000000000; do
    runEnvArr=(BSOD_DET__ARMED__TIMEOUT=60 "$item")
    RunRunner "$stubRunner" --mode watch
    [ "$status" -eq 1 ]
    [[ "$output" == *'BSOD_DET__READY__TIMEOUT and BSOD_DET__PREFLIGHT__TIMEOUT must be positive integers of at most 9 digits (seconds)'* ]]
    AssertNoSideEffects
  done
  for item in 18446744073709551616 1000000000; do
    runEnvArr=(BSOD_DET__ARMED__TIMEOUT="$item")
    RunRunner "$stubRunner" --mode watch
    [ "$status" -eq 1 ]
    [[ "$output" == *'BSOD_DET__ARMED__TIMEOUT must be a positive integer of at most 9 digits (seconds)'* ]]
    AssertNoSideEffects
  done
  runEnvArr=(BSOD_DET__ARMED__TIMEOUT=999999999 BSOD_DET__READY__TIMEOUT=999999999 BSOD_DET__PREFLIGHT__TIMEOUT=999999999)
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 0 ]; grep -qxF 'watcher-env armedTimeout=999999999' "$callLog"
}

# A relative evidence directory whose name starts with `-` is used as a path: the runner anchors it to the current
#   directory, so mkdir and the helpers never read it as an option.
@test 'a relative evidence directory starting with - is passed to mkdir and the helpers as a path' {
  MakeStubTree
  mkdir "$BATS_TMPDIR/-evidence"
  cd "$BATS_TMPDIR"
  runEnvArr=(BSOD_DET__ARMED__TIMEOUT=60 BSOD_DET__EVIDENCE__DIR=-evidence)
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 0 ]
  typeset -a runDirArr=("$BATS_TMPDIR"/-evidence/*/)
  [ "${#runDirArr[@]}" -eq 1 ]
  typeset runId="${runDirArr[0]%/}"; runId="${runId##*/}"
  grep -qF "preflight --ns fixture-ns --vm fixture-vm --out ./-evidence/${runId} " "$callLog"
  grep -qF " --evidence-mount ./-evidence " "$callLog"
  grep -qF "watcher --ns fixture-ns --vm fixture-vm --out ./-evidence/${runId} " "$callLog"
}

@test 'names and evidence settings are validated before the run directory or any call' {
  MakeStubTree
  ln -s "$evidenceRoot" "$BATS_TMPDIR/evidence-link"
  typeset item='' message=''
  typeset -a caseArr=(
    "BSOD_DET__VM__NAME=Fixture_VM|as Kubernetes DNS labels (got: 'fixture-ns/Fixture_VM')"
    'BSOD_DET__NAMESPACE=../fixture-ns|must identify the disposable RHOV test VM as Kubernetes DNS labels'
    "BSOD_DET__SNAPSHOT__CLASS=Fixture_Class|must be Kubernetes DNS labels (got: 'Fixture_Class', 'fixture-vm-memdump')"
    'BSOD_DET__MEMORY__DUMP_PVC=memdump/../x|BSOD_DET__SNAPSHOT__CLASS and BSOD_DET__MEMORY__DUMP_PVC must be'
    "BSOD_EVIDENCE_VOLUME_KIND=bogus|BSOD_EVIDENCE_VOLUME_KIND must be pvc, network or csi"
    "BSOD_DET__EVIDENCE__STORAGE_ID=-unstable|a stable storage ID (got: 'pvc', '-unstable')"
    "BSOD_DET__EVIDENCE__DIR=$BATS_TMPDIR/missing|evidence mount must be an existing non-symlink directory"
    "BSOD_DET__EVIDENCE__DIR=$BATS_TMPDIR/evidence-link|evidence mount must be an existing non-symlink directory"
    "BSOD_DET__EVIDENCE__DIR=$BATS_TMPDIR/evidence-link//|evidence mount must be an existing non-symlink directory"
  )
  for item in "${caseArr[@]}"; do
    message="${item#*|}"
    runEnvArr=(BSOD_DET__ARMED__TIMEOUT=60 "${item%%|*}")
    RunRunner "$stubRunner" --mode watch
    [ "$status" -eq 1 ]
    [[ "$output" == *"$message"* ]]
    AssertNoSideEffects
  done
  [ ! -e "$BATS_TMPDIR/missing" ]
}

@test 'a watch run passes only passive arguments to its helpers, looks nothing up and injects nothing' {
  MakeStubTree
  runEnvArr=(BSOD_DET__TIMEOUT__ARMED=3600)
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 0 ]
  [[ "$output" == *'watching passively; nothing is injected.'*'evidence verified in'* ]]
  [[ "$output" == *'VM fixture-ns/fixture-vm left Stopped.'* ]]
  typeset runId=''; runId="$(RunId)"
  typeset outDir="$evidenceRoot/$runId"
  [[ "$runId" == *-watch-* ]]
  [ "$(stat -c %a "$outDir")" = 700 ]
  typeset commonArgs="--ns fixture-ns --vm fixture-vm --out $outDir --metadata $outDir/recovery-metadata.json"
  commonArgs+=" --run-id $runId --evidence-mount $evidenceRoot --evidence-volume-kind pvc"
  commonArgs+=" --evidence-storage-id shared-bsod-evidence --snap-class ocs-storagecluster-rbdplugin-snapclass"
  commonArgs+=" --memory-dump-pvc fixture-vm-memdump"
  # Preflight and the watcher receive exactly these arguments, nothing more: no image argument, since preflight falls back
  #   to the pinned default itself, and no registry is queried.
  grep -qxF "preflight $commonArgs" "$callLog"
  grep -qxF "watcher $commonArgs --ready-file $outDir/watcher-ready" "$callLog"
  grep -qxF 'preflight-image <unset>' "$callLog"; grep -qxF 'watcher-image <unset>' "$callLog"
  grep -qxF 'watcher-env armedTimeout=3600' "$callLog"
  # The watcher inherits the launcher Pod and domain preflight recorded, once the identity gate verified them: the VM,
  #   its VMI and the named launcher Pod are read before the domain patch.
  grep -qxF 'watcher-target pod=virt-launcher-fixture-vm-current domain=fixture-ns_fixture-vm' "$callLog"
  grep -qxF "oc-patch-tail '' fixture-ns_fixture-vm" "$callLog"
  [ -s "$outDir/pre-bsod-domain.xml" ]; [ -s "$outDir/vmi-spec.json" ]
  [ "$(LineOf 'preflight ')" -lt "$(LineOf 'oc -n fixture-ns get vm fixture-vm -o json')" ]
  [ "$(LineOf 'oc -n fixture-ns get vm fixture-vm -o json')" -lt "$(LineOf 'oc -n fixture-ns get vmi fixture-vm -o json')" ]
  [ "$(LineOf 'oc -n fixture-ns get vmi fixture-vm -o json')" -lt \
    "$(LineOf 'oc -n fixture-ns get pod virt-launcher-fixture-vm-current -o json')" ]
  [ "$(LineOf 'oc -n fixture-ns get pod virt-launcher-fixture-vm-current -o json')" -lt "$(LineOf 'bash -o pipefail -xc')" ]
  [ "$(LineOf 'bash -o pipefail -xc')" -lt "$(LineOf 'watcher ')" ]
  grep -qxF 'oc -n fixture-ns get vm/fixture-vm -o jsonpath={.status.printableStatus}' "$callLog"
  # The runner sends no guest command of its own: its only cluster calls are the three identity reads, the domain patch,
  #   the two pre-crash copies and the final VM status.
  [ "$(grep -c '^oc ' "$callLog")" -eq 7 ]
  RefuteCall '^virtctl |^oc .*(delete|patch|start|stop)|^oc-no-request-timeout |^unexpected |^skopeo '
}

@test 'a watch run leaves a pinned BSOD_DET__GUEST_FS__CTR_IMG to its helpers unchanged and tolerates a failed domain patch' {
  MakeStubTree
  runEnvArr=(BSOD_DET__ARMED__TIMEOUT=120 PATCH_STATUS=1 BSOD_DET__GUEST_FS__CTR_IMG="$guestFsOverride"
    BSOD_DET__EVIDENCE__DIR="$evidenceRoot//")
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 0 ]
  [[ "$output" == *'watching passively; nothing is injected.'*'within 120s (BSOD_DET__ARMED__TIMEOUT).'* ]]
  [[ "$output" == *'evidence verified in'*'VM fixture-ns/fixture-vm left Stopped.'* ]]
  typeset runId=''; runId="$(RunId)"
  [[ "$runId" == *-watch-* ]]
  # Both helpers see the one override; neither gets an image argument, and nothing is looked up.
  grep -qxF "preflight-image $guestFsOverride" "$callLog"; grep -qxF "watcher-image $guestFsOverride" "$callLog"
  RefuteCall '--recovery-image'
  grep -q "^watcher .* --ready-file $evidenceRoot/$runId/watcher-ready\$" "$callLog"
  grep -qF -- "--out $evidenceRoot/$runId --metadata $evidenceRoot/$runId/recovery-metadata.json" "$callLog"
  grep -qF -- "--evidence-mount $evidenceRoot --evidence-volume-kind" "$callLog"
  grep -qxF 'watcher-env armedTimeout=120' "$callLog"
  grep -qxF "oc-patch-tail '' fixture-ns_fixture-vm" "$callLog"
  # The runner's own trace carries no image digest; the helpers get the full reference.
  [[ "$output" != *"${guestFsOverride#*@sha256:}"* ]]
  RefuteCall '^virtctl |^oc-no-request-timeout |^skopeo |^unexpected '
}

# AssertNoDigestTraced <digest>: no xtrace line of the runner carries the digest (error and warning messages may).
AssertNoDigestTraced() {
  if grep -F -- "${1:?}" <<< "$output" | grep -E '^\++ '; then return 1; fi
  true
}

@test 'legacy image settings never select the image: refused alone or next to another image, before any check or call' {
  MakeStubTree
  typeset item='' name='' value='' other=''
  other="registry.test/other@sha256:$(printf 'd%.0s' {1..64})"
  typeset -A hintArr=(
    [BSOD_DET__RECOVERY__IMAGE]='it named only the image preflight probed, never the one the offline extraction ran'
    [BSOD_DET__GUESTFS__NTFS_IMAGE]='the offline extraction no longer reads it'
  )
  # Alone: even a digest-pinned value, or the pinned default itself, is not taken for the guestfs image.
  for item in "BSOD_DET__RECOVERY__IMAGE=$guestFsOverride" 'BSOD_DET__RECOVERY__IMAGE=quay.io/konveyor/oadp-vmfr-access:latest' \
      "BSOD_DET__RECOVERY__IMAGE=$guestFsDefault" "BSOD_DET__GUESTFS__NTFS_IMAGE=$guestFsOverride"; do
    ResetRun
    name="${item%%=*}" value="${item#*=}"
    # Refused before the target is checked.
    runEnvArr=("$item" BSOD_DET__VM__NAME=)
    RunRunner "$stubRunner" --mode watch
    [ "$status" -eq 1 ]
    [[ "$output" == *"$name is deprecated and no longer selects an image (${hintArr[$name]}), so it is not used as the guestfs image (got: '$value'); set BSOD_DET__GUEST_FS__CTR_IMG to the digest-pinned image preflight is to probe and the offline extraction to run, or unset $name for the pinned default"* ]]
    AssertNoSideEffects
    AssertNoDigestTraced "$(printf 'c%.0s' {1..64})"
  done
  # Next to a different BSOD_DET__GUEST_FS__CTR_IMG: an explicit conflict, also before the target is checked.
  for name in BSOD_DET__RECOVERY__IMAGE BSOD_DET__GUESTFS__NTFS_IMAGE; do
    ResetRun
    runEnvArr=("$name=$other" BSOD_DET__GUEST_FS__CTR_IMG="$guestFsOverride" BSOD_DET__VM__NAME=)
    RunRunner "$stubRunner" --mode watch
    [ "$status" -eq 1 ]
    [[ "$output" == *"$name ('$other') differs from BSOD_DET__GUEST_FS__CTR_IMG ('$guestFsOverride'): $name is deprecated and no longer selects an image (${hintArr[$name]}), and one image serves the probe and the offline extraction; unset $name"* ]]
    AssertNoSideEffects
    AssertNoDigestTraced "$(printf 'c%.0s' {1..64})"; AssertNoDigestTraced "$(printf 'd%.0s' {1..64})"
  done
  # An unpinned BSOD_DET__GUEST_FS__CTR_IMG is refused first, even when the legacy value names it.
  ResetRun
  runEnvArr=(BSOD_DET__RECOVERY__IMAGE=registry.test/guestfs:latest BSOD_DET__GUEST_FS__CTR_IMG=registry.test/guestfs:latest)
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 1 ]; [[ "$output" == *'BSOD_DET__GUEST_FS__CTR_IMG must be digest-pinned'* ]]
  AssertNoSideEffects
}

@test 'a legacy image setting next to the same BSOD_DET__GUEST_FS__CTR_IMG is accepted with a warning and dropped' {
  MakeStubTree
  typeset name=''
  for name in BSOD_DET__RECOVERY__IMAGE BSOD_DET__GUESTFS__NTFS_IMAGE; do
    ResetRun
    runEnvArr=(BSOD_DET__ARMED__TIMEOUT=60 "$name=$guestFsOverride" BSOD_DET__GUEST_FS__CTR_IMG="$guestFsOverride")
    RunRunner "$stubRunner" --mode watch
    [ "$status" -eq 0 ]; [[ "$output" == *'evidence verified in'* ]]
    [ "$(grep -cxF "bsod-runner: WARN: $name is deprecated and no longer selects an image; it names the same image as BSOD_DET__GUEST_FS__CTR_IMG, so it is accepted; unset it" <<< "$output")" -eq 1 ]
    # Both helpers get exactly the one image under its current name, and neither legacy name.
    grep -qxF "preflight-image $guestFsOverride" "$callLog"; grep -qxF "watcher-image $guestFsOverride" "$callLog"
    grep -qxF 'preflight-legacy <unset> <unset>' "$callLog"; grep -qxF 'watcher-legacy <unset> <unset>' "$callLog"
    RefuteCall '--recovery-image|--guestfs-image|^skopeo '
    AssertNoDigestTraced "$(printf 'c%.0s' {1..64})"
  done
  # Empty legacy settings count as unset: no warning, and the helpers fall back to the pinned default.
  ResetRun
  runEnvArr=(BSOD_DET__RECOVERY__IMAGE= BSOD_DET__RECOVERY__RESOLVE_TIMEOUT= BSOD_DET__GUESTFS__NTFS_IMAGE=)
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 0 ]; grep -qxF 'preflight-image <unset>' "$callLog"; RefuteCall '^skopeo '
  [[ "$output" != *'is deprecated'* ]]
}

@test 'BSOD_DET__RECOVERY__RESOLVE_TIMEOUT is deprecated: a positive integer only warns, any other value is refused first' {
  MakeStubTree
  typeset value=''
  runEnvArr=(BSOD_DET__ARMED__TIMEOUT=60 BSOD_DET__RECOVERY__RESOLVE_TIMEOUT=120)
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 0 ]; [[ "$output" == *'evidence verified in'* ]]
  [ "$(grep -cxF 'bsod-runner: WARN: BSOD_DET__RECOVERY__RESOLVE_TIMEOUT is deprecated and has no effect: nothing is looked up in a registry any more; unset it' <<< "$output")" -eq 1 ]
  # No lookup it could bound: no registry tool runs.
  RefuteCall '^skopeo '
  for value in 0 -5 60s abc; do
    ResetRun
    runEnvArr=(BSOD_DET__RECOVERY__RESOLVE_TIMEOUT="$value")
    RunRunner "$stubRunner" --mode watch
    [ "$status" -eq 1 ]
    [[ "$output" == *"BSOD_DET__RECOVERY__RESOLVE_TIMEOUT must be a positive integer (got: '$value'); it is deprecated and has no effect, since nothing is looked up in a registry any more, so unset it"* ]]
    AssertNoSideEffects
  done
}

@test 'an unpinned or malformed BSOD_DET__GUEST_FS__CTR_IMG is refused before any run directory or call' {
  MakeStubTree
  typeset digest='' item=''
  digest="$(printf 'e%.0s' {1..64})"
  for item in 'quay.io/kubevirt/libguestfs-tools:20261112_5c3989e66e' 'registry.test/guestfs' \
      'registry.test/guestfs@sha256:abc' "registry.test/guestfs@sha256:${digest}-extra" \
      "registry.test/guestfs@sha512:${digest}${digest}" "registry.test/a b@sha256:${digest}" \
      "registry.test/guestfs"$'\n'"@sha256:${digest}" "/registry.test/guestfs@sha256:${digest}"; do
    runEnvArr=(BSOD_DET__ARMED__TIMEOUT=60 BSOD_DET__GUEST_FS__CTR_IMG="$item")
    RunRunner "$stubRunner" --mode watch
    [ "$status" -eq 1 ]
    [[ "$output" == *"BSOD_DET__GUEST_FS__CTR_IMG must be digest-pinned (IMAGE[:TAG]@sha256:<64 hex digits>) or unset for the pinned default (got: '${item}')"* ]]
    # No helper, cluster, guest or registry call, and nothing under the evidence root.
    AssertNoSideEffects
  done
}

@test 'the runner needs no registry tool: its source names none and a failing skopeo is never run' {
  MakeStubTree
  # Checked first, from the source alone: no registry tool or lookup is left in the runner.
  [ "$(grep -ciE 'skopeo|docker://|oadp-vmfr' "$runner" || true)" -eq 0 ]
  # The tripwire skopeo (MakeMocks) shadows any installed one and fails every call, so a run that succeeds without
  #   calling it needs no registry tool; no registry is contacted.
  [ "$(<"$mockBin/skopeo")" = "$(printf '%s\n' '#!/usr/bin/env bash' 'printf '"'"'skopeo %s\n'"'"' "$*" >> "$CALL_LOG"' 'exit 97')" ]
  runEnvArr=(BSOD_DET__ARMED__TIMEOUT=60)
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 0 ]; [[ "$output" == *'evidence verified in'* ]]
  RefuteCall '^skopeo '
}

@test 'a piped watch run without BSOD_DET__ARMED__TIMEOUT uses 3600 seconds; overrides and errors are unchanged' {
  MakeStubTree
  typeset item=''
  # Unset, empty, or unset with piped input that must not be read as an answer: 3600 seconds, nothing prompted.
  printf '60\n' > "$BATS_TMPDIR/answers"
  for item in unset empty piped; do
    ResetRun
    runStdin=/dev/null; runEnvArr=()
    [ "$item" != empty ] || runEnvArr=(BSOD_DET__ARMED__TIMEOUT=)
    [ "$item" != piped ] || runStdin="$BATS_TMPDIR/answers"
    RunRunner "$stubRunner" --mode watch
    [ "$status" -eq 0 ]
    [[ "$output" != *'Watch timeout in seconds'* ]]
    [[ "$output" == *'within 3600s (BSOD_DET__ARMED__TIMEOUT).'* ]]
    grep -qxF 'watcher-env armedTimeout=3600' "$callLog"
  done
  runStdin=/dev/null

  # An explicit valid value is used as given.
  ResetRun
  runEnvArr=(BSOD_DET__ARMED__TIMEOUT=120)
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 0 ]; grep -qxF 'watcher-env armedTimeout=120' "$callLog"

  # Invalid values are refused as before, before any helper or cluster call.
  for item in 1h 0 -5; do
    ResetRun
    runEnvArr=(BSOD_DET__ARMED__TIMEOUT="$item")
    RunRunner "$stubRunner" --mode watch
    [ "$status" -eq 1 ]; [[ "$output" == *'BSOD_DET__ARMED__TIMEOUT must be a positive integer'* ]]
    AssertNoSideEffects
  done

  # A caller's BSOD_DET__TIMEOUT__ARMED must still match the deadline, here the 3600-second default.
  ResetRun
  runEnvArr=(BSOD_DET__TIMEOUT__ARMED=7200)
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 1 ]; [[ "$output" == *"BSOD_DET__TIMEOUT__ARMED ('7200') differs from the watcher deadline 3600s"* ]]
  AssertNoSideEffects
}

@test 'a watch run without BSOD_DET__EVIDENCE__DIR uses ~/bsod-evidence, created only after every check' {
  MakeStubTree
  typeset homeEvidence="$BATS_TMPDIR/bsod-evidence" item=''
  typeset -a runDirArr=()
  # A check that fails after the evidence check leaves the default absent.
  runEnvArr=(BSOD_DET__EVIDENCE__DIR= BSOD_DET__ARMED__TIMEOUT=60 BSOD_DET__TIMEOUT__ARMED=7200)
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 1 ]; [[ "$output" == *"BSOD_DET__TIMEOUT__ARMED ('7200') differs from the watcher deadline 60s"* ]]
  [ ! -e "$homeEvidence" ]; [ ! -s "$callLog" ]

  # Missing: created (mode 0700) just before the run directory, and passed to preflight and the watcher.
  ResetRun
  runEnvArr=(BSOD_DET__EVIDENCE__DIR= BSOD_DET__ARMED__TIMEOUT=60)
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 0 ]
  [ -d "$homeEvidence" ]; [ ! -L "$homeEvidence" ]; [ "$(stat -c %a "$homeEvidence")" = 700 ]
  runDirArr=("$homeEvidence"/*/); [ "${#runDirArr[@]}" -eq 1 ]; [ -d "${runDirArr[0]}" ]
  grep -qF -- "--evidence-mount $homeEvidence --evidence-volume-kind" <<< "$(grep '^preflight ' "$callLog")"
  grep -qF -- "--evidence-mount $homeEvidence --evidence-volume-kind" <<< "$(grep '^watcher ' "$callLog")"
  [ -z "$(find "$evidenceRoot" -mindepth 1 -print -quit)" ]

  # Existing: used as it is.
  ResetRun
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 0 ]
  runDirArr=("$homeEvidence"/*/); [ "${#runDirArr[@]}" -eq 2 ]; [ -d "${runDirArr[1]}" ]

  # A symlink at the default, live or dangling, is refused: never followed, replaced or created through.
  rm -rf "$homeEvidence"; ln -s "$evidenceRoot" "$homeEvidence"
  ResetRun
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 1 ]; [[ "$output" == *"evidence mount must be an existing non-symlink directory (BSOD_DET__EVIDENCE__DIR): $homeEvidence"* ]]
  [ -L "$homeEvidence" ]; [ -z "$(find "$evidenceRoot" -mindepth 1 -print -quit)" ]; [ ! -s "$callLog" ]
  rm "$homeEvidence"; ln -s "$BATS_TMPDIR/nowhere" "$homeEvidence"
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 1 ]; [[ "$output" == *'evidence mount must be an existing non-symlink directory'* ]]
  [ -L "$homeEvidence" ]; [ ! -e "$BATS_TMPDIR/nowhere" ]; [ ! -s "$callLog" ]
  # A regular file there is refused and left as it is.
  rm "$homeEvidence"; echo keep > "$homeEvidence"
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 1 ]; [[ "$output" == *'evidence mount must be an existing non-symlink directory'* ]]
  [ "$(<"$homeEvidence")" = keep ]; [ ! -s "$callLog" ]
  rm "$homeEvidence"

  # Only an absolute HOME gives a default; a HOME that does not exist stops the run when the default cannot be created.
  for item in 'HOME=' 'HOME=relative-home'; do
    runEnvArr=(BSOD_DET__EVIDENCE__DIR= BSOD_DET__ARMED__TIMEOUT=60 "$item")
    RunRunner "$stubRunner" --mode watch
    [ "$status" -eq 1 ]; [[ "$output" == *'watch mode needs an absolute HOME for its default evidence directory'* ]]
    [ ! -s "$callLog" ]
  done
  runEnvArr=(BSOD_DET__EVIDENCE__DIR= BSOD_DET__ARMED__TIMEOUT=60 HOME="$BATS_TMPDIR/no-home")
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 1 ]; [[ "$output" == *"cannot create the default evidence directory $BATS_TMPDIR/no-home/bsod-evidence"* ]]
  [ ! -e "$BATS_TMPDIR/no-home" ]; RefuteCall '^preflight |^watcher |^oc '
  ResetRun

  # An explicit BSOD_DET__EVIDENCE__DIR is never created.
  runEnvArr=(BSOD_DET__EVIDENCE__DIR="$BATS_TMPDIR/missing-override" BSOD_DET__ARMED__TIMEOUT=60)
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 1 ]; [[ "$output" == *'evidence mount must be an existing non-symlink directory'* ]]
  [ ! -e "$BATS_TMPDIR/missing-override" ]; [ ! -e "$homeEvidence" ]; [ ! -s "$callLog" ]
}

@test 'failures before arming stop the run without starting the watcher' {
  MakeStubTree
  runEnvArr=(PREFLIGHT_STATUS=4)
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 4 ]; [[ "$output" == *'preflight failed with status 4'* ]]
  grep -q '^preflight ' "$callLog"
  RefuteCall '^oc |^watcher '

  ResetRun
  runEnvArr=(PREFLIGHT_SLEEP=20 BSOD_DET__PREFLIGHT__TIMEOUT=1)
  typeset -i started=SECONDS
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 124 ]; [ "$((SECONDS - started))" -lt 10 ]
  [[ "$output" == *'preflight failed with status 124 (124: BSOD_DET__PREFLIGHT__TIMEOUT expired)'* ]]
  grep -qx 'preflight TERM' "$callLog"
  RefuteCall '^oc |^watcher '

  typeset metadata=''
  for metadata in '{"launcherPod":"launcher-pod"}' '{"launcherPod":"","domain":"fixture-ns_fixture-vm"}' \
      '{"launcherPod":null,"domain":"fixture-ns_fixture-vm"}' 'not-json'; do
    ResetRun
    runEnvArr=(METADATA_RAW="$metadata")
    RunRunner "$stubRunner" --mode watch
    [ "$status" -eq 1 ]; [[ "$output" == *'preflight metadata does not name the launcher Pod and domain'* ]]
    RefuteCall '^oc |^watcher '
  done
}

@test 'the pre-arm identity gate stops the run before any exec when the launcher Pod or domain is not the selected VM' {
  MakeStubTree
  typeset item='' file='' message=''
  # The selected VM is fixture-ns/fixture-vm. Each case changes one fact (a stand-in reply or the recorded metadata) and
  #   must stop the run with that error, after preflight and before the domain patch, the domain copy and the watcher:
  #   <case>|<error after "bsod-runner: ERROR: ">
  typeset -a caseArr=(
    "domain|preflight metadata names the domain 'other-ns_other-vm', not fixture-ns_fixture-vm of the selected VM; the domain was not patched and the watcher not started"
    "pod-missing|launcher Pod 'virt-launcher-other' from the preflight metadata is not the Running virt-launcher Pod of VMI fixture-ns/fixture-vm"
    "pod-other-owner|launcher Pod 'virt-launcher-fixture-vm-current' from the preflight metadata is not the Running virt-launcher Pod of VMI fixture-ns/fixture-vm"
    "pod-not-controller|launcher Pod 'virt-launcher-fixture-vm-current' from the preflight metadata is not the Running virt-launcher Pod of VMI fixture-ns/fixture-vm"
    "pod-no-owner|launcher Pod 'virt-launcher-fixture-vm-current' from the preflight metadata is not the Running virt-launcher Pod of VMI fixture-ns/fixture-vm"
    "pod-not-running|launcher Pod 'virt-launcher-fixture-vm-current' from the preflight metadata is not the Running virt-launcher Pod of VMI fixture-ns/fixture-vm"
    "vmi-other-owner|cannot verify that a Running VMI fixture-ns/fixture-vm is controlled by VirtualMachine fixture-ns/fixture-vm"
    "vmi-not-running|cannot verify that a Running VMI fixture-ns/fixture-vm is controlled by VirtualMachine fixture-ns/fixture-vm"
    "vmi-not-controller|cannot verify that a Running VMI fixture-ns/fixture-vm is controlled by VirtualMachine fixture-ns/fixture-vm"
    "vm-no-uid|cannot verify the identity of VirtualMachine fixture-ns/fixture-vm; the domain was not patched and the watcher not started"
    "vm-unreadable|cannot verify the identity of VirtualMachine fixture-ns/fixture-vm; the domain was not patched and the watcher not started"
  )
  for item in "${caseArr[@]}"; do
    echo "case: ${item%%|*}"
    message="${item#*|}"; file="$BATS_TMPDIR/identity.json"
    ResetRun
    case "${item%%|*}" in
      (domain) runEnvArr=(METADATA_RAW='{"launcherPod":"virt-launcher-fixture-vm-current","domain":"other-ns_other-vm"}') ;;
      (pod-missing) runEnvArr=(METADATA_RAW='{"launcherPod":"virt-launcher-other","domain":"fixture-ns_fixture-vm"}') ;;
      (pod-other-owner)
        jq '.items[0].metadata.ownerReferences[0].uid = "44444444-4444-4444-8444-444444444444"' "$fixtures/pods-running.json" > "$file"
        runEnvArr=(PODS_JSON="$file") ;;
      (pod-not-controller)
        jq '.items[0].metadata.ownerReferences[0].controller = false' "$fixtures/pods-running.json" > "$file"
        runEnvArr=(PODS_JSON="$file") ;;
      (pod-no-owner) jq '.items[0].metadata |= del(.ownerReferences)' "$fixtures/pods-running.json" > "$file"; runEnvArr=(PODS_JSON="$file") ;;
      (pod-not-running) jq '.items[0].status.phase = "Succeeded"' "$fixtures/pods-running.json" > "$file"; runEnvArr=(PODS_JSON="$file") ;;
      (vmi-other-owner)
        jq '.metadata.ownerReferences[0].uid = "55555555-5555-4555-8555-555555555555"' "$fixtures/vmi-running.json" > "$file"
        runEnvArr=(VMI_JSON="$file") ;;
      (vmi-not-running) jq '.status.phase = "Succeeded"' "$fixtures/vmi-running.json" > "$file"; runEnvArr=(VMI_JSON="$file") ;;
      (vmi-not-controller)
        jq '.metadata.ownerReferences[0].controller = false' "$fixtures/vmi-running.json" > "$file"; runEnvArr=(VMI_JSON="$file") ;;
      (vm-no-uid) jq 'del(.metadata.uid)' "$fixtures/vm-manual.json" > "$file"; runEnvArr=(VM_JSON="$file") ;;
      (vm-unreadable) printf 'not json\n' > "$file"; runEnvArr=(VM_JSON="$file") ;;
    esac
    RunRunner "$stubRunner" --mode watch
    [ "$status" -eq 1 ]
    [[ "$output" == *"bsod-runner: ERROR: ${message}"* ]]
    grep -q '^preflight ' "$callLog"
    RefuteCall ' exec |^oc-patch-tail |^watcher '
    [ ! -e "$evidenceRoot/$(RunId)/pre-bsod-domain.xml" ]
  done
}

@test 'watcher readiness failures stop the run before it reports the watcher armed' {
  MakeStubTree
  runEnvArr=(WATCHER_MODE=exit-early)
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 3 ]; [[ "$output" == *'watcher exited (status 3) before publishing readiness'* ]]
  [[ "$output" != *'watcher armed for'* ]]; RefuteCall 'get vm/'

  ResetRun
  runEnvArr=(WATCHER_MODE=exit-zero)
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 1 ]; [[ "$output" == *'watcher exited (status 0) before publishing readiness'* ]]
  [[ "$output" != *'watcher armed for'* ]]; RefuteCall 'get vm/'

  ResetRun
  runEnvArr=(WATCHER_MODE=stale-ready BSOD_DET__READY__TIMEOUT=2)
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 1 ]; [[ "$output" == *'watcher readiness timed out after 2s'* ]]
  grep -qx 'watcher TERM' "$callLog"
  [[ "$output" != *'watcher armed for'* ]]; RefuteCall 'get vm/'
}

@test 'post-arm failures: watcher status, current-run summary and VM state are enforced' {
  MakeStubTree
  typeset item=''
  for item in 'WATCHER_EXIT=6|6|watcher/recovery pipeline failed with status 6' \
      'SUMMARY_OK=false|1|current-run evidence summary is absent or reports failure' \
      'SUMMARY_RUN=other-run|1|current-run evidence summary is absent or reports failure' \
      "VM_STATUS=Running|1|VM fixture-ns/fixture-vm is 'Running' after extraction, expected Stopped" \
      'VM_STATUS_EXIT=7|1|cannot read the status of VM fixture-ns/fixture-vm after extraction'; do
    ResetRun
    runEnvArr=("${item%%|*}")
    RunRunner "$stubRunner" --mode watch
    item="${item#*|}"
    [ "$status" -eq "${item%%|*}" ]
    [[ "$output" == *"${item#*|}"* ]]
  done
}

@test 'INT or TERM while the watcher is armed exits 130 or 143 and stops the watcher' {
  MakeStubTree
  typeset item='' signal=''
  typeset -i rc=0 started=0
  for item in INT:130 TERM:143; do
    signal="${item%%:*}"
    ResetRun
    runEnvArr=(BSOD_DET__ARMED__TIMEOUT=60 WATCHER_MODE=hold)
    StartRunner "$stubRunner" --mode watch
    started=SECONDS; rc=0
    WaitForCall '^watcher ready$'
    kill -s "$signal" "$runnerPid"
    wait "$runnerPid" || rc=$?
    [ "$rc" -eq "${item#*:}" ]; [ "$((SECONDS - started))" -lt 20 ]
    grep -qx 'watcher TERM' "$callLog"
    RefuteCall 'get vm/'
  done
}

@test 'INT or TERM during preflight stops preflight at once and never arms the watcher' {
  MakeStubTree
  typeset item='' signal=''
  typeset -i rc=0 started=0
  for item in INT:130 TERM:143; do
    signal="${item%%:*}"
    ResetRun
    runEnvArr=(PREFLIGHT_SLEEP=60)
    StartRunner "$stubRunner" --mode watch
    started=SECONDS; rc=0
    WaitForCall '^preflight '
    kill -s "$signal" "$runnerPid"
    wait "$runnerPid" || rc=$?
    [ "$rc" -eq "${item#*:}" ]; [ "$((SECONDS - started))" -lt 15 ]
    grep -qx 'preflight TERM' "$callLog"
    RefuteCall '^oc |^watcher '
  done
}

@test 'failed or hung pre-crash copies are dropped without stopping the run' {
  MakeStubTree
  runEnvArr=(BSOD_DET__ARMED__TIMEOUT=60 DUMPXML_STATUS=1 VMI_HANG=1)
  typeset -i started=SECONDS
  RunRunner "$stubRunner" --mode watch
  [ "$status" -eq 0 ]
  # The hung `oc get vmi/` ends at its hard local deadline (10 s request timeout + 5 s).
  [ "$((SECONDS - started))" -ge 14 ]; [ "$((SECONDS - started))" -lt 40 ]
  typeset outDir=''; outDir="$evidenceRoot/$(RunId)"
  [ ! -e "$outDir/pre-bsod-domain.xml" ]; [ ! -e "$outDir/vmi-spec.json" ]
  grep -q '^watcher ready$' "$callLog"
}

@test 'on a terminal nothing is prompted: a run without --mode or BSOD_DET__ARMED__TIMEOUT watches for 3600 seconds' {
  MakeStubTree
  # Typed text is never read as an answer.
  RunOnTerminal $'unexpected answer\n' "$stubRunner"
  [ "$status" -eq 0 ]
  [[ "$output" != *'Mode ('* && "$output" != *'Watch timeout in seconds'* ]]
  [[ "$output" == *'watching passively; nothing is injected.'* ]]
  grep -qxF 'watcher-env armedTimeout=3600' "$callLog"
  [[ "$(RunId)" == *-watch-* ]]
}

# The remaining tests run the runner in place against the real preflight-rhov.sh and bsod-watcher.sh. Both reach the
# guest only through the real bridge--host-guest.py, whose agent commands only the mock `oc` answers (see MakeMocks).
UseRealHelpers() {
  echo fixture-evidence-pvc > "$evidenceRoot/.bsod-storage-identity"
  runEnvArr=(BSOD_DET__EVIDENCE__STORAGE_ID=fixture-evidence-pvc BSOD_DET__MEMORY__DUMP_PVC=fixture-memory
    BSOD_DET__SNAPSHOT__CLASS=fixture-snapshot-class "$@")
}

# AssertWatcherHandoff <outDir>: preflight and the real watcher reached the guest only through the real bridge, on the
# launcher Pod (compute container) and <ns>_<vm> domain that preflight recorded: agent pings, the validator upload and
# preflight's three fixed read-only guest commands, with no execution-policy override. The watcher read preflight's
# metadata and published this run's readiness. Only the bridge's agent commands run `oc` without --request-timeout (the
# bridge bounds them with virsh --timeout and a process timeout).
AssertWatcherHandoff() {
  typeset outDir="$1" pod='' domain='' agentCall='' allowedRe=''
  pod="$(jq -r .launcherPod "$outDir/recovery-metadata.json")"; domain="$(jq -r .domain "$outDir/recovery-metadata.json")"
  [ "$pod" = virt-launcher-fixture-vm-current ]; [ "$domain" = fixture-ns_fixture-vm ]
  agentCall="oc -n fixture-ns exec $pod -c compute -- virsh qemu-agent-command --timeout "
  grep -qxF "${agentCall}10 $domain {\"execute\": \"guest-ping\"}" "$callLog"
  allowedRe="^${agentCall}[0-9]+ ${domain} "
  allowedRe+='\{"execute": "guest-(ping|file-open|file-write|file-close|exec|exec-status)"'
  [ -z "$(grep '^oc .* virsh qemu-agent-command ' "$callLog" | grep -vE "$allowedRe")" ]
  [ "$(grep '^oc ' "$callLog" | grep -c '"execute": "guest-exec"')" -eq 3 ]
  grep -q 'dumpParent=' "$callLog"; grep -q 'MEMORY.DMP' "$callLog"
  [ "$(grep -ci 'executionpolicy' "$callLog" || true)" -eq 0 ]
  [ -z "$(grep '^oc-no-request-timeout ' "$callLog" | grep -v " exec $pod -c compute -- virsh qemu-agent-command ")" ]
  [ "$(<"$outDir/watcher-ready")" = "$(basename "$outDir")" ]
  grep -q 'bridge--host-guest.py ping and event watch healthy; watcher armed' "$outDir/watcher.log"
  RefuteCall '^unexpected oc |^blocked '
}

# AssertOneGuestFsImage <outDir> <image>: preflight's single probe Pod ran exactly <image>, and the metadata records it as
#   the run's guestfs image (contract bash+guestfish-v2), with no registry lookup.
AssertOneGuestFsImage() {
  typeset outDir="${1:?}" image="${2:?}"
  [ "$(jq -sc '[.[] | select(.kind == "Pod") | .spec.containers[].image]' "$callLog.apply")" = \
    "$(jq -nc --arg image "$image" '[$image]')" ]
  jq -e --arg image "$image" '.recoveryImage == $image and .recoveryImageContract == "bash+guestfish-v2"' \
    "$outDir/recovery-metadata.json"
  RefuteCall '^skopeo '
}

@test 'real helpers: a watch run passes preflight through the bridge, arms bsod-watcher.sh and propagates its result' {
  # A non-canonical evidence path: preflight records the resolved output directory, which the watcher must accept.
  UseRealHelpers BSOD_DET__ARMED__TIMEOUT=3 BSOD_DET__EVIDENCE__DIR="$evidenceRoot/../${evidenceRoot##*/}"
  RunRunner "$runner" --mode watch
  [ "$status" -eq 1 ]
  [[ "$output" == *'watcher/recovery pipeline failed with status 1'* ]]
  typeset runId=''; runId="$(RunId)"
  typeset outDir="$evidenceRoot/$runId"
  [ "$(jq -r .runId "$outDir/recovery-metadata.json")" = "$runId" ]
  [ "$(jq -r .outputDir "$outDir/recovery-metadata.json")" = "$(realpath "$evidenceRoot")/$runId" ]
  [ "$(jq -c .preCrashInventory "$outDir/recovery-metadata.json")" = '[]' ]
  # Without an override the probe Pod runs the pinned default guestfs image, which the metadata records for the watcher
  #   to hand to the offline extraction; the watcher accepted it and armed.
  AssertOneGuestFsImage "$outDir" "$guestFsDefault"
  grep -qxF "oc-patch-tail '' fixture-ns_fixture-vm" "$callLog"
  AssertWatcherHandoff "$outDir"
  [[ "$output" != *'--no-restart is deprecated'* ]]
  jq -e --arg run "$runId" '.runId == $run and .mode == "natural-rhov" and .ok == false' "$outDir/evidence-summary.json"
  grep -q 'armed observation phase exceeded 3s without a crash' "$outDir/stage-errors.jsonl"
  RefuteCall '^virtctl (stop|start)|^oc .*delete (pvc|dv|vm|vmi)'
}

@test 'real helpers: a pinned BSOD_DET__GUEST_FS__CTR_IMG is the image preflight probes and records and the watcher accepts' {
  UseRealHelpers BSOD_DET__ARMED__TIMEOUT=3 BSOD_DET__GUEST_FS__CTR_IMG="$guestFsOverride"
  RunRunner "$runner" --mode watch
  [ "$status" -eq 1 ]; [[ "$output" == *'watcher/recovery pipeline failed with status 1'* ]]
  typeset outDir=''; outDir="$evidenceRoot/$(RunId)"
  AssertOneGuestFsImage "$outDir" "$guestFsOverride"
  AssertWatcherHandoff "$outDir"
  grep -q 'armed observation phase exceeded 3s without a crash' "$outDir/stage-errors.jsonl"
}

@test 'real helpers: a legacy image next to the same BSOD_DET__GUEST_FS__CTR_IMG is probed, recorded and accepted once' {
  UseRealHelpers BSOD_DET__ARMED__TIMEOUT=3 BSOD_DET__GUEST_FS__CTR_IMG="$guestFsOverride" \
    BSOD_DET__RECOVERY__IMAGE="$guestFsOverride"
  RunRunner "$runner" --mode watch
  [ "$status" -eq 1 ]; [[ "$output" == *'watcher/recovery pipeline failed with status 1'* ]]
  typeset outDir=''; outDir="$evidenceRoot/$(RunId)"
  AssertOneGuestFsImage "$outDir" "$guestFsOverride"
  AssertWatcherHandoff "$outDir"
  # One warning, the runner's: it drops the accepted legacy setting, so preflight and the watcher never see it.
  [ "$(grep -c 'is deprecated' <<< "$output")" -eq 1 ]
  [[ "$output" == *'bsod-runner: WARN: BSOD_DET__RECOVERY__IMAGE is deprecated and no longer selects an image'* ]]
}

@test 'real helpers: a failed guestfs image probe stops preflight, so the watcher is never armed' {
  UseRealHelpers BSOD_DET__ARMED__TIMEOUT=60 PROBE_PHASE=Failed
  RunRunner "$runner" --mode watch
  [ "$status" -eq 1 ]
  [[ "$output" == *'[recovery-image] recovery-image capability probe failed (bash, guestfish and archive tools contract)'* ]]
  [[ "$output" == *'preflight failed with status 1'* ]]
  typeset outDir=''; outDir="$evidenceRoot/$(RunId)"
  # No metadata, no guest call, no domain patch and no watcher: nothing was armed. The probe Pod is deleted.
  [ ! -e "$outDir/recovery-metadata.json" ]; [ ! -e "$outDir/watcher-ready" ]; [ ! -e "$outDir/watcher.log" ]
  [[ "$output" != *'watcher armed for'* ]]
  RefuteCall 'qemu-agent-command|bash -o pipefail -xc|get events .*--watch-only'
  grep -qE '^oc delete pod bsod-probe-[a-z0-9-]+ -n fixture-ns --ignore-not-found' "$callLog"
}

@test 'real helpers: TERM during preflight stops it at once and preflight deletes its probe Pod' {
  UseRealHelpers BSOD_DET__ARMED__TIMEOUT=60 PROBE_PHASE=Pending
  StartRunner "$runner" --mode watch
  typeset -i rc=0
  WaitForCall '^oc get pod bsod-probe-'
  typeset -i started=SECONDS
  kill -TERM "$runnerPid"
  wait "$runnerPid" || rc=$?
  [ "$rc" -eq 143 ]; [ "$((SECONDS - started))" -lt 15 ]
  grep -qE '^oc delete pod bsod-probe-[a-z0-9-]+ -n fixture-ns --ignore-not-found' "$callLog"
  RefuteCall 'qemu-agent-command|^virtctl (stop|start)'
}
