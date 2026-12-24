#!/bin/bash
set -euxo pipefail; shopt -s inherit_errexit
umask 077
# Passive crash watcher for one Windows guest VM on OpenShift Virtualization. Phases (Main): preflight -> arm -> watch -> respond | expired.
#   preflight  Run preflight-rhov.sh into a new run directory, or accept the metadata it already wrote (--metadata, --run-id).
#   arm        Ping the guest through bridge--host-guest.py, start the pvpanic event watch and publish --ready-file.
#   watch      Ping the guest through the bridge; after missed pings reliability.py decides whether the evidence shows a crash.
#   respond    Capture evidence while sampling the dump writes, require a fresh quiet window after the capture (else stop
#              best effort), stop the VM and run the offline extractor.
#   expired    No capture decision completed before the armed timeout: record it, write the summary and exit 1 (no VM stop).
# The VM is never restarted. Options: see ParseArgs (--help prints a short usage). Environment names and defaults: see cfgArr below.

typeset scriptDir=''; scriptDir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ==== Settings and run state ====
# Settings; read-only once ValidateConfig has passed.
typeset -A cfgArr=(
    [ns]=''                         # --ns (required)
    [vm]=''                         # --vm (required)
    [out]=''                        # --out: the run directory with --metadata, else the default evidence mount (required)
    [metadata]=''                   # --metadata: metadata already written by preflight-rhov.sh (requires --run-id)
    [runId]=''                      # --run-id; generated when absent and preflight runs here
    [readyFile]=''                  # --ready-file: receives the run ID once armed
    [summaryMode]='natural-rhov'    # reliability.py write-summary mode of this passive watcher (fixed)
    [interval]=5                    # --interval: seconds between bridge pings and dump progress samples
    [miss]=2                        # --miss: missed pings before the crash decision
    [quiesceWait]=900               # --quiesce-wait: seconds after the evidence capture to confirm that dump writes quiesced
    [idleSamples]=3                 # --idle-samples: consecutive idle disk samples, after a fresh baseline, that count as quiesced
    # Preflight inputs, used only when preflight runs here (no --metadata). Unset ones are not forwarded, so preflight-rhov.sh
    # applies its own default (named in parentheses).
    [evidenceMount]=''              # --evidence-mount, else BSOD_DET__EVIDENCE__MOUNT, else --out; always forwarded
    [evidenceKind]=''               # --evidence-volume-kind, else BSOD_DET__EVIDENCE__VOLUME_KIND, else legacy BSOD_EVIDENCE_VOLUME_KIND
    [evidenceId]=''                 # --evidence-storage-id (BSOD_DET__EVIDENCE__STORAGE_ID)
    [snapClass]=''                  # --snap-class (BSOD_DET__SNAPSHOT__CLASS)
    [guestFsImage]=''               # --guestfs-image (BSOD_DET__GUEST_FS__CTR_IMG, else the pinned default); see CheckRecordedImage
    [legacyImage]=''                # --recovery-image: deprecated, never selects an image; see ValidateConfig
    [memoryPvc]=''                  # --memory-dump-pvc (BSOD_DET__MEMORY__DUMP_PVC)
    [diskTarget]=''                 # --disk-target (discovered from the VMI and domain XML)
    # Timeout budgets in seconds: BSOD_DET__TIMEOUT__*, else the legacy name in parentheses, else the default.
    [armedTimeout]="${BSOD_DET__TIMEOUT__ARMED:-${BSOD_DET__ARMED__TIMEOUT:-}}"                 # (BSOD_DET__ARMED__TIMEOUT) required
    [preflightTimeout]="${BSOD_DET__TIMEOUT__PREFLIGHT:-${BSOD_DET__PREFLIGHT__TIMEOUT:-300}}"  # (BSOD_DET__PREFLIGHT__TIMEOUT)
    [captureTimeout]="${BSOD_DET__TIMEOUT__CAPTURE:-${BSOD_DET__CAPTURE__TIMEOUT:-300}}"        # (BSOD_DET__CAPTURE__TIMEOUT)
    [memoryTimeout]="${BSOD_DET__TIMEOUT__MEMORY:-${BSOD_MEMORY_CAPTURE_TIMEOUT:-1800}}"        # (BSOD_MEMORY_CAPTURE_TIMEOUT)
    [recoveryTimeout]="${BSOD_DET__TIMEOUT__RECOVERY:-3600}"                                    # offline extraction
    # Helper override (tests).
    [hostSignalsBin]="${BSOD_DET__HOST_SIGNALS__BIN:-${scriptDir}/collect-host-signals.sh}"
)
# Commands reach the guest only through bridge--host-guest.py next to this script (ValidateTools requires it); PrepareRun exports
# its target.
typeset bridgeScript="${scriptDir}/bridge--host-guest.py"
# A digest-pinned image reference, the form preflight-rhov.sh, bsod-runner.sh and the extractor accept too.
typeset -r guestFsImageRe='^[A-Za-z0-9][A-Za-z0-9._/:-]*@sha256:[0-9a-fA-F]{64}$'
# How to replace preflight metadata that cannot arm a run.
typeset -r freshRunHint='start a fresh run, whose preflight-rhov.sh probes and records the guestfs image in a new run directory (bsod-runner.sh, or bsod-watcher.sh without --metadata)'
# Seconds allowed for reliability.py to read the extraction archive, and for the evidence summary, which reads every
# artifact in full (the memory dump and the archive can each be many GiB).
typeset -ri evidenceCheckTimeout=900

# Run state, set while the watcher runs.
typeset -A metaArr=()               # Validated preflight metadata fields.
typeset runId=''
typeset outDir=''                   # Run output directory (evidence).
typeset metadataFile=''
typeset stageErrors=''              # ${outDir}/stage-errors.jsonl
typeset pipelineLog=''              # ${outDir}/watcher.log
typeset runDir=''                   # Private temporary directory, removed on exit.
typeset pvpanicFile=''              # Output of the pvpanic event watch.
typeset progressFile=''             # State of the dump progress sampler of the evidence capture.
typeset confirmFile=''              # State of the post-capture quiet window (see ConfirmDumpQuiescence).
typeset pvpanicPid=''               # Event watch (process group leader).
typeset progressPid=''              # Background dump progress sampler (see MonitorDumpProgress).
typeset -i isMemoryAssociated=0     # A KubeVirt memory dump is associated with the VM; removed on exit.
typeset createdExport=''            # VirtualMachineExport this run created, and the UID the API server assigned to it:
typeset createdExportUid=''         # the only export the run ever deletes (see DeleteCreatedExport).
typeset downloadPid=''              # PID of the running virtctl vmexport download, if any.

# ==== Common helpers ====
function Die () { echo "bsod-watcher: ERROR: $*" >&2; exit 1; }
function RunTimed () { typeset seconds="${1:?}"; shift; timeout --signal=TERM --kill-after=5 "${seconds}" "$@"; }
function Log () { printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*" | tee -a "${pipelineLog}"; true; }
function RecordError () {
    typeset stage="${1:?}"; shift
    jq -cn --arg stage "${stage}" --arg error "$*" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{stage:$stage,error:$error,at:$at}' >> "${stageErrors}"
    Log "ERROR [${stage}]: $*"
}
function WriteSummary () {
    RunTimed "${evidenceCheckTimeout}" python3 "${scriptDir}/reliability.py" write-summary --out "${outDir}" \
        --stage-errors "${stageErrors}" --mode "${cfgArr[summaryMode]}" --vm "${cfgArr[vm]}" \
        --namespace "${cfgArr[ns]}" --run-id "${runId}" --filename evidence-summary.json
}
function StopProgressMonitor () {
    # Stops the background dump progress sampler, if any, and waits until it has exited. MonitorDumpProgress acts on the TERM
    # once its current command has returned (a pause ends at once), so a request in progress ends first, within its own bound
    # (at most --quiesce-wait, plus RunTimed's 5s grace), and nothing the sampler started is left running.
    [[ -n "${progressPid}" ]] || return 0
    kill "${progressPid}" 2>/dev/null || true; wait "${progressPid}" 2>/dev/null || true; progressPid=''
}
function StopEventWatch () {
    # The event watch runs under setsid, so signal its whole process group.
    [[ -n "${pvpanicPid}" ]] || return 0
    kill -- "-${pvpanicPid}" 2>/dev/null || true; wait "${pvpanicPid}" 2>/dev/null || true; pvpanicPid=''
}
function Fatal () {
    # Fatal [stage message...]: record the error (if given), write the summary and exit 1.
    StopProgressMonitor
    if (($#)); then RecordError "$@"; fi
    WriteSummary || true
    exit 1
}
function Cleanup () {
    if [[ -n "${downloadPid}" ]]; then
        kill "${downloadPid}" 2>/dev/null || true
        typeset -i dlDeadline=$((SECONDS + 5))
        while kill -0 "${downloadPid}" 2>/dev/null && ((SECONDS < dlDeadline)); do sleep 0.2; done
        kill -9 "${downloadPid}" 2>/dev/null || true
        wait "${downloadPid}" 2>/dev/null || true
        downloadPid=''
    fi
    # The dump progress sampler is asked to stop now but waited for only after the cluster cleanup, so that its domstats read
    # in progress cannot delay that cleanup; it has exited before its state in runDir is removed.
    [[ -z "${progressPid}" ]] || kill "${progressPid}" 2>/dev/null || true
    StopEventWatch
    DeleteCreatedExport 1>&2
    if ((isMemoryAssociated)) && [[ -n "${cfgArr[vm]}" && -n "${cfgArr[ns]}" ]]; then
        RunTimed 60 virtctl memory-dump remove "${cfgArr[vm]}" -n "${cfgArr[ns]}" >/dev/null 2>&1 || true
        isMemoryAssociated=0
    fi
    StopProgressMonitor
    [[ -z "${runDir}" ]] || rm -rf "${runDir}"
    RemoveApprovedRunFile .domain-bsod.xml.tmp
    true
}
# RemoveApprovedRunFile NAME: removes NAME from the run directory preflight approved, and from no other directory. In a
# subshell it enters the directory the path outDir reaches, and only when `.` there has the identity preflight recorded
# (outputDirIdentity, `stat -L -c %d:%i`) does it remove ./NAME: once entered, `.` stays that directory even if the path is
# replaced afterwards. A directory the path reaches instead (after a CheckRunDirIdentity refusal, or otherwise), and a run
# whose identity is not known yet, are left untouched. Never fails, as it runs in the EXIT cleanup.
function RemoveApprovedRunFile () {
    typeset name="${1:?}" approvedId="${metaArr[outputDirIdentity]:-}"
    [[ -n "${outDir}" && "${approvedId}" =~ ^[0-9]+:[0-9]+$ ]] || return 0
    ( cd -P -- "${outDir}" 2>/dev/null && [[ "$(stat -L -c '%d:%i' -- .)" == "${approvedId}" ]] && rm -f -- "./${name}" ) || true
}
function OnSignal () {
    typeset status="${1:?}"
    [[ -z "${stageErrors}" ]] || RecordError interrupted "received signal; exiting with status ${status}"
    exit "${status}"
}

# ==== Arguments and configuration ====
function ParseArgs () {
    while (($#)); do
        case "${1}" in
          (--ns) cfgArr[ns]="${2:?}"; shift 2;;
          (--vm) cfgArr[vm]="${2:?}"; shift 2;;
          (--out) cfgArr[out]="${2:?}"; shift 2;;
          (--metadata) cfgArr[metadata]="${2:?}"; shift 2;;
          (--run-id) cfgArr[runId]="${2:?}"; shift 2;;
          (--ready-file) cfgArr[readyFile]="${2:?}"; shift 2;;
          (--evidence-mount) cfgArr[evidenceMount]="${2:?}"; shift 2;;
          (--evidence-volume-kind) cfgArr[evidenceKind]="${2:?}"; shift 2;;
          (--evidence-storage-id) cfgArr[evidenceId]="${2:?}"; shift 2;;
          (--interval) cfgArr[interval]="${2:?}"; shift 2;;
          (--miss) cfgArr[miss]="${2:?}"; shift 2;;
          (--quiesce-wait) cfgArr[quiesceWait]="${2:?}"; shift 2;;
          (--idle-samples) cfgArr[idleSamples]="${2:?}"; shift 2;;
          (--snap-class) cfgArr[snapClass]="${2:?}"; shift 2;;
          (--guestfs-image) cfgArr[guestFsImage]="${2:?}"; shift 2;;
          (--recovery-image) cfgArr[legacyImage]="${2:?}"; shift 2;;
          (--memory-dump-pvc) cfgArr[memoryPvc]="${2:?}"; shift 2;;
          (--disk-target) cfgArr[diskTarget]="${2:?}"; shift 2;;
          (--no-restart)
            # Deprecated no-op, still accepted for older callers that pass it. The VM is never restarted.
            echo 'bsod-watcher: WARN: --no-restart is deprecated and has no effect; the watcher never restarts the VM' >&2
            shift;;
          (-h|--help)
            echo 'usage: bsod-watcher.sh --ns NS --vm VM --out EVIDENCE_MOUNT_OR_RUN_DIR [--metadata PREFLIGHT.json --run-id ID]' \
                '--evidence-mount MOUNT --evidence-volume-kind KIND --evidence-storage-id ID --snap-class CLASS' \
                '[--guestfs-image IMAGE@sha256:DIGEST] --memory-dump-pvc PVC [options]'
            exit 0;;
          (*) Die "unknown argument: ${1}";;
        esac
    done
}
function ValidateTools () {
    typeset tool=''
    for tool in oc virtctl jq python3 setsid stat timeout; do
        command -v "${tool}" >/dev/null || Die "required local tool '${tool}' is not installed"
    done
    [[ -r "${bridgeScript}" ]] || Die "required helper missing: ${bridgeScript} (the watcher reaches the guest only through it)"
    true
}
# CheckLegacyImage NAME VALUE HINT GIVEN: a legacy image setting never selects the guestfs image (HINT says what it meant
# instead), so taking it for the image would change its meaning, and ignoring it would hide it. A non-empty VALUE is
# accepted, with a deprecation warning, only when GIVEN, the image given by --guestfs-image or BSOD_DET__GUEST_FS__CTR_IMG,
# is the same; any other value stops the watcher.
function CheckLegacyImage () {
    typeset name="${1:?}" value="${2?}" hint="${3:?}" given="${4?}"
    [[ -n "${value}" ]] || return 0
    [[ -n "${given}" ]] ||
        Die "${name} is deprecated and no longer selects an image (${hint}), so it is not used as the guestfs image: ${value}; give the digest-pinned image to probe and to extract with as --guestfs-image or BSOD_DET__GUEST_FS__CTR_IMG, or drop ${name} (the image is then the one recorded in --metadata, or the pinned default for a new preflight)"
    [[ "${value}" == "${given}" ]] ||
        Die "${name} ${value} differs from the guestfs image ${given} (--guestfs-image or BSOD_DET__GUEST_FS__CTR_IMG): ${name} is deprecated and no longer selects an image (${hint}), and the probe and the offline extraction use one image; drop ${name}"
    echo "bsod-watcher: WARN: ${name} is deprecated and no longer selects an image; it names the same image as --guestfs-image or BSOD_DET__GUEST_FS__CTR_IMG, so it is accepted; drop it" >&2
}
function ValidateConfig () {
    typeset key='' image='' given=''
    [[ -n "${cfgArr[ns]}" && -n "${cfgArr[vm]}" && -n "${cfgArr[out]}" ]] || Die '--ns, --vm, and --out are required'
    [[ -n "${cfgArr[armedTimeout]}" ]] ||
        Die 'BSOD_DET__TIMEOUT__ARMED (or legacy BSOD_DET__ARMED__TIMEOUT) must be set by the caller, e.g. bsod-runner.sh'
    # Counts and the budgets used in shell arithmetic must be plain positive integers of at most 9 digits, checked as text,
    # so that no deadline overflows or wraps to zero; the preflight and capture budgets only reach timeout(1), which also
    # accepts suffixed durations.
    for key in interval miss quiesceWait idleSamples armedTimeout memoryTimeout recoveryTimeout; do
        [[ "${cfgArr[${key}]}" =~ ^[1-9][0-9]{0,8}$ ]] || Die 'all timeout/count values must be positive integers of at most 9 digits'
    done
    if [[ -n "${cfgArr[metadata]}" ]]; then
        [[ -r "${cfgArr[metadata]}" && -n "${cfgArr[runId]}" ]] || Die '--metadata requires a readable file and --run-id'
    fi
    # The guestfs image, before preflight runs or any run file is written: a given image must be digest-pinned and the only
    # one (CheckRecordedImage compares it with the recorded image).
    for image in "${cfgArr[guestFsImage]}" "${BSOD_DET__GUEST_FS__CTR_IMG:-}"; do
        [[ -z "${image}" || "${image}" =~ ${guestFsImageRe} ]] ||
            Die "the guestfs image must be digest-pinned (IMAGE[:TAG]@sha256:<64 hex digits>): ${image}"
    done
    [[ -z "${cfgArr[guestFsImage]}" || -z "${BSOD_DET__GUEST_FS__CTR_IMG:-}" ||
        "${cfgArr[guestFsImage]}" == "${BSOD_DET__GUEST_FS__CTR_IMG}" ]] ||
        Die "--guestfs-image ${cfgArr[guestFsImage]} differs from BSOD_DET__GUEST_FS__CTR_IMG ${BSOD_DET__GUEST_FS__CTR_IMG}: the probe and the offline extraction use one image"
    # Legacy image settings: an accepted one names the given image, so it is dropped here, and neither preflight nor the
    # extractor sees it (the deprecated --recovery-image is not forwarded either).
    given="${cfgArr[guestFsImage]:-${BSOD_DET__GUEST_FS__CTR_IMG:-}}"
    CheckLegacyImage --recovery-image "${cfgArr[legacyImage]}" \
        'it named only the image preflight probed, never the one the offline extraction ran' "${given}"
    CheckLegacyImage BSOD_DET__RECOVERY__IMAGE "${BSOD_DET__RECOVERY__IMAGE:-}" \
        'it named only the image preflight probed, never the one the offline extraction ran' "${given}"
    CheckLegacyImage BSOD_DET__GUESTFS__NTFS_IMAGE "${BSOD_DET__GUESTFS__NTFS_IMAGE:-}" \
        'the offline extraction no longer reads it' "${given}"
    unset BSOD_DET__RECOVERY__IMAGE BSOD_DET__GUESTFS__NTFS_IMAGE
    true
}

# ==== Phase: preflight ====
function ReadMetadata () {
    # Reads the preflight metadata, which must hold exactly one JSON document, in one jq run whose exit status is checked. Fields
    # the watcher relies on must be non-empty single-line strings; .guestPvc is kept only if it is one (PrepareRun refuses it otherwise);
    # .node is informational only and read as is. jq prints `ok`, one line per field and .guestPvc, the .node lines and `end`, or
    # why the metadata is invalid. Values are shaped as `$(jq -r ...)` returns them (NUL bytes dropped, trailing newlines removed).
    # recoveryImageContract precedes recoveryImage, and both precede outputDirIdentity, so metadata without a contract is
    # reported as such (see the case below).
    typeset -a keyArr=(runId outputDir namespace vm launcherPod domain diskTarget memoryDumpPvc recoveryImageContract recoveryImage
        outputDirIdentity)
    typeset -a lineArr=()
    typeset output='' key=''
    typeset -i i=0
    output="$(jq -sr '
        def shell: if type == "string" then gsub("\u0000"; "") | until(endswith("\n") | not; .[:-1]) else . end;
        def valid: type == "string" and length > 0 and (shell | contains("\n") | not);
        if length != 1 then "documents \(length)"
        elif (.[0] | type) as $type | $type != "object" and $type != "null" then "field \($ARGS.positional[0])"
        else .[0] as $meta | ([$ARGS.positional[] | select($meta[.] | valid | not)] | first) as $invalid
            | if $invalid then "field \($invalid)"
              else "ok", ($ARGS.positional[] | $meta[.] | shell), ($meta.guestPvc | if valid then shell else "" end),
                  ($meta.node | shell), "end"
              end
        end' "${metadataFile}" --args "${keyArr[@]}")" || Die "cannot read preflight metadata ${metadataFile} as JSON"
    mapfile -t lineArr <<<"${output}"
    case "${lineArr[0]}" in
      (ok) ;;
      ('documents '*) Die "preflight metadata ${metadataFile} must hold exactly one JSON document (found ${lineArr[0]#documents })";;
      ('field recoveryImageContract')
        Die "missing or invalid \`.recoveryImageContract\` in preflight metadata ${metadataFile}: it was not written by a preflight that records the guestfs image of the offline extraction (recoveryImageContract bash+guestfish-v2), so it cannot arm this run; ${freshRunHint}";;
      ('field outputDirIdentity')
        Die "missing or invalid \`.outputDirIdentity\` in preflight metadata ${metadataFile}: it was not written by a preflight that records the identity of the run directory it approved, so it cannot arm this run; start a fresh run, whose preflight-rhov.sh records it (bsod-runner.sh, or bsod-watcher.sh without --metadata)";;
      ('field '*) Die "missing or invalid \`.${lineArr[0]#field }\` in preflight metadata ${metadataFile}";;
      (*) Die "cannot read preflight metadata ${metadataFile} as JSON";;
    esac
    [[ ${#lineArr[@]} -ge $((${#keyArr[@]} + 4)) && "${lineArr[-1]}" == end ]] || Die "cannot read preflight metadata ${metadataFile} as JSON"
    for key in "${keyArr[@]}" guestPvc; do metaArr[${key}]="${lineArr[++i]}"; done
    printf -v 'metaArr[node]' '%s\n' "${lineArr[@]:i + 1:${#lineArr[@]} - i - 2}"; metaArr[node]="${metaArr[node]%$'\n'}"
}
function RunPreflight () {
    # Creates a new run directory under the evidence mount and runs preflight-rhov.sh into it.
    typeset evidenceMount="${cfgArr[evidenceMount]:-${BSOD_DET__EVIDENCE__MOUNT:-${cfgArr[out]}}}"
    typeset evidenceKind="${cfgArr[evidenceKind]:-${BSOD_DET__EVIDENCE__VOLUME_KIND:-${BSOD_EVIDENCE_VOLUME_KIND:-}}}"
    typeset option=''
    typeset -a argArr=()
    runId="${cfgArr[runId]:-$(date -u +%Y%m%dT%H%M%SZ)-$$-${RANDOM}}"
    outDir="$(realpath -m "${evidenceMount}")/${runId}"
    mkdir "${outDir}" || Die "cannot create unique run directory ${outDir}"
    metadataFile="${outDir}/recovery-metadata.json"
    argArr=(--ns "${cfgArr[ns]}" --vm "${cfgArr[vm]}" --out "${outDir}" --metadata "${metadataFile}" --run-id "${runId}"
        --evidence-mount "${evidenceMount}")
    # Each entry is OPTION=VALUE; options without a value are not forwarded (see the preflight inputs in cfgArr).
    for option in --evidence-volume-kind="${evidenceKind}" --evidence-storage-id="${cfgArr[evidenceId]}" \
        --snap-class="${cfgArr[snapClass]}" --guestfs-image="${cfgArr[guestFsImage]}" \
        --memory-dump-pvc="${cfgArr[memoryPvc]}" --disk-target="${cfgArr[diskTarget]}"; do
        [[ -z "${option#*=}" ]] || argArr+=("${option%%=*}" "${option#*=}")
    done
    RunTimed "${cfgArr[preflightTimeout]}" "${scriptDir}/preflight-rhov.sh" "${argArr[@]}" || Die 'preflight failed or timed out'
}
function CheckRecordedImage () {
    # The run's one guestfs image is the one preflight probed and recorded; StopVMAndRecover hands exactly it to the
    # extractor. Only metadata of contract bash+guestfish-v2 records that image, so only such metadata can arm a run: an
    # earlier preflight's (v1) recoveryImage was only probed, never validated for the extraction, and is neither upgraded nor
    # completed here (ReadMetadata already refused a missing contract or image). Checked right after the metadata is read,
    # before any run file, cluster or guest call. A different image given here is refused rather than ignored.
    [[ "${metaArr[recoveryImageContract]}" == bash+guestfish-v2 ]] ||
        Die "preflight metadata ${metadataFile} has recoveryImageContract ${metaArr[recoveryImageContract]}, not bash+guestfish-v2: its recoveryImage is only an image an earlier preflight probed, not the one validated for the offline extraction, so it cannot arm this run; ${freshRunHint}"
    [[ "${metaArr[recoveryImage]}" =~ ${guestFsImageRe} ]] ||
        Die "preflight metadata .recoveryImage is not digest-pinned: ${metaArr[recoveryImage]}"
    [[ -z "${cfgArr[guestFsImage]}" || "${cfgArr[guestFsImage]}" == "${metaArr[recoveryImage]}" ]] ||
        Die "--guestfs-image ${cfgArr[guestFsImage]} differs from the guestfs image preflight probed: ${metaArr[recoveryImage]}"
    [[ -z "${BSOD_DET__GUEST_FS__CTR_IMG:-}" || "${BSOD_DET__GUEST_FS__CTR_IMG}" == "${metaArr[recoveryImage]}" ]] ||
        Die "BSOD_DET__GUEST_FS__CTR_IMG ${BSOD_DET__GUEST_FS__CTR_IMG} differs from the guestfs image preflight probed: ${metaArr[recoveryImage]}; unset it, or run preflight with it"
    true
}
# CheckRunDirIdentity WHEN CONSEQUENCE: the run directory is still the one preflight approved: `stat -L` reports for outDir
# the device and inode numbers preflight recorded as outputDirIdentity once it had validated the evidence filesystem and
# created the directory, so a directory that the same path reaches after the mount went away or was replaced is refused
# when its numbers differ. Otherwise Die, which writes nothing into that directory; WHEN and CONSEQUENCE complete the message.
function CheckRunDirIdentity () {
    typeset when="${1:?}" consequence="${2:?}" approvedId="${metaArr[outputDirIdentity]:-}" dirId=''
    [[ "${approvedId}" =~ ^[0-9]+:[0-9]+$ ]] || Die "preflight metadata .outputDirIdentity is not <device>:<inode>: ${approvedId:-<none>}"
    dirId="$(stat -L -c '%d:%i' -- "${outDir}")" || dirId=''
    [[ "${dirId}" == "${approvedId}" ]] ||
        Die "run directory ${outDir} is not the directory preflight approved ${when} (identity ${dirId:-<none>}, approved ${approvedId}): ${consequence}"
}
function PrepareRun () {
    if [[ -n "${cfgArr[metadata]}" ]]; then
        metadataFile="${cfgArr[metadata]}"; runId="${cfgArr[runId]}"
        ReadMetadata
        CheckRecordedImage
        [[ "$(realpath -m "${cfgArr[out]}")" == "${metaArr[outputDir]}" && "${metaArr[runId]}" == "${runId}" ]] ||
            Die 'preflight metadata does not identify this run output'
        outDir="${metaArr[outputDir]}"
    else
        RunPreflight
        ReadMetadata
        CheckRecordedImage
    fi
    [[ "${metaArr[namespace]}" == "${cfgArr[ns]}" && "${metaArr[vm]}" == "${cfgArr[vm]}" ]] || Die 'metadata target does not match watcher target'
    # The offline extraction needs the guest PVC: metadata without it, or with a name preflight-rhov.sh would refuse, is refused
    # here, before arming, rather than after the VM stop. The pattern is exactly preflight's ValidName (a Kubernetes DNS label,
    # no length limit), so given metadata meets the same name rule as the metadata preflight writes. The refused name is shown
    # shell-quoted, so control characters in given metadata reach the terminal and logs escaped. StopVMAndRecover still
    # checks that the PVC is Bound and not being deleted.
    [[ -n "${metaArr[guestPvc]:-}" ]] ||
        Die "missing or invalid \`.guestPvc\` in preflight metadata ${metadataFile}: the offline extraction needs the guest PVC, so this run cannot arm"
    [[ "${metaArr[guestPvc]}" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] ||
        Die "invalid \`.guestPvc\` in preflight metadata ${metadataFile}: guest-PVC ${metaArr[guestPvc]@Q} is not a valid Kubernetes DNS label (as preflight-rhov.sh requires), so this run cannot arm"
    # The identity StopVMAndRecover checks again and hands to the extractor is verified here, before any run file is written.
    CheckRunDirIdentity 'when the watcher read its metadata' 'nothing is written there and the watcher does not arm'
    # Target of bridge--host-guest.py. It derives the domain <ns>_<vm>, which is what preflight-rhov.sh records as .domain.
    export BSOD_DET__NS="${cfgArr[ns]}" BSOD_DET__VM__NAME="${cfgArr[vm]}" BSOD_DET__POD__NAME="${metaArr[launcherPod]}"
    mkdir -p "${outDir}"; chmod 0700 "${outDir}"
    stageErrors="${outDir}/stage-errors.jsonl"; : > "${stageErrors}"; chmod 0600 "${stageErrors}"
    pipelineLog="${outDir}/watcher.log"; : > "${pipelineLog}"; chmod 0600 "${pipelineLog}"
    runDir="$(mktemp -d "${TMPDIR:-/tmp}/bsod-watcher.XXXXXX")"
    pvpanicFile="${runDir}/pvpanic.current"
    progressFile="${runDir}/dump-progress.json"
    confirmFile="${runDir}/dump-confirm.json"
}

# ==== Phase: arm ====
function Arm () {
    # Arming failures keep the stage name `preflight`: stage names are part of the evidence summary contract.
    Log "preflight passed; preparing watcher for ${cfgArr[ns]}/${cfgArr[vm]} (run=${runId}, disk=${metaArr[diskTarget]})"
    RunTimed 15 python3 "${bridgeScript}" ping >/dev/null 2>&1 || Fatal preflight 'bridge--host-guest.py ping failed before arming'
    setsid timeout --signal=TERM --kill-after=5 "${cfgArr[armedTimeout]}" oc --request-timeout="${cfgArr[armedTimeout]}s" get events \
        -n "${cfgArr[ns]}" --watch-only --field-selector "reason=GuestPanicked,involvedObject.name=${cfgArr[vm]}" -o name \
        >"${pvpanicFile}" 2>>"${pipelineLog}" &
    pvpanicPid=$!
    sleep 1; kill -0 "${pvpanicPid}" 2>/dev/null || Fatal preflight 'event watcher exited before arming'
    if [[ -n "${cfgArr[readyFile]}" ]]; then
        typeset readyTmp="${cfgArr[readyFile]}.tmp.$$"
        printf '%s\n' "${runId}" > "${readyTmp}"; chmod 0600 "${readyTmp}"; mv -f "${readyTmp}" "${cfgArr[readyFile]}"
    fi
    Log 'bridge--host-guest.py ping and event watch healthy; watcher armed'
}

# ==== Phase: watch ====
# shellcheck disable=SC2034 # nextPhaseRef and crashStateRef are namerefs to the caller's variables.
function Watch () {
    # Sets the next phase (respond or expired) and, on respond, the domain state seen at the capture decision.
    typeset -n nextPhaseRef="${1:?}"; (($#)) && shift
    typeset -n crashStateRef="${1:?}"; (($#)) && shift
    typeset state='' vmiPhase='' decision=''
    typeset -i misses=0 isCapture=0
    typeset -i deadline=$((SECONDS + cfgArr[armedTimeout]))
    typeset -a flagArr=()
    while ((SECONDS < deadline)); do
        if RunTimed 15 python3 "${bridgeScript}" ping >/dev/null 2>&1; then misses=0; sleep "${cfgArr[interval]}"; continue; fi
        misses=$((misses + 1))
        state="$(oc --request-timeout=10s exec -n "${cfgArr[ns]}" "${metaArr[launcherPod]}" -- virsh domstate "${metaArr[domain]}" 2>/dev/null |
            tr -d '[:space:]' || printf unavailable)"
        Log "missed ping ${misses}/${cfgArr[miss]} (domstate=${state})"
        if ((misses >= cfgArr[miss])); then
            vmiPhase="$(oc --request-timeout=30s get vmi "${cfgArr[vm]}" -n "${cfgArr[ns]}" -o jsonpath='{.status.phase}' 2>/dev/null || printf unavailable)"
            flagArr=(--misses "${misses}" --threshold "${cfgArr[miss]}" --domstate "${state}" --vmi-phase "${vmiPhase}")
            [[ -s "${pvpanicFile}" ]] && flagArr+=(--pvpanic)
            oc --request-timeout=30s get pod "${metaArr[launcherPod]}" -n "${cfgArr[ns]}" >/dev/null 2>&1 && flagArr+=(--pod-present)
            decision="$(RunTimed 20 python3 "${scriptDir}/reliability.py" decision "${flagArr[@]}")" ||
                Fatal detection 'ambiguous or unavailable crash evidence'
            isCapture=0
            if [[ "$(jq -r .decision <<<"${decision}")" == capture ]]; then
                StopEventWatch
                isCapture=1
            fi
            # Deadline rule: the response (evidence capture, then the VM stop) starts only when the capture decision is
            # complete before the armed deadline. This check runs after every command of the decision, so nothing that can
            # outlast the deadline runs between it and the response. A decision completed at or after the deadline expires
            # the watch, also when the crash itself began before the deadline: when it began is not known here.
            if ((SECONDS >= deadline)); then
                ((! isCapture)) || Log "capture decision completed after the armed deadline (domstate=${state}); no response"
                nextPhaseRef='expired'
                return 0
            fi
            if ((isCapture)); then
                crashStateRef="${state}"; nextPhaseRef='respond'
                return 0
            fi
        fi
        sleep "${cfgArr[interval]}"
    done
    nextPhaseRef='expired'
}

# ==== Phase: respond (evidence capture) ====
function IsPodTerminated () {
    # IsPodTerminated PHASE_REF [DEADLINE]: the virt-launcher pod phase goes to PHASE_REF (Unknown when unreadable); true when
    # the pod has terminated. With DEADLINE (a SECONDS value), the read ends by it too, and no time left gives Unknown.
    typeset -n phaseRef="${1:?}"
    typeset podDeadline="${2:-}" podSeconds=''
    if [[ -z "${podDeadline}" ]]; then
        phaseRef="$(oc --request-timeout=30s get pod "${metaArr[launcherPod]}" -n "${cfgArr[ns]}" -o jsonpath='{.status.phase}' 2>/dev/null || echo 'Unknown')"
    elif podSeconds="$(BoundedSeconds "${podDeadline}" 30)"; then
        phaseRef="$(RunTimed "${podSeconds}" oc --request-timeout="${podSeconds}s" get pod "${metaArr[launcherPod]}" -n "${cfgArr[ns]}" \
            -o jsonpath='{.status.phase}' 2>/dev/null || echo 'Unknown')"
    else
        phaseRef='Unknown'
    fi
    [[ "${phaseRef}" == Failed || "${phaseRef}" == Succeeded ]]
}
function CaptureDomainXml () {
    # Captures the live domain XML into a temporary file in the same directory and atomically replaces domain-bsod.xml only with
    # a complete, non-empty capture: a failed attempt never truncates or removes a usable earlier copy.
    typeset target="${outDir}/domain-bsod.xml" temporary="${outDir}/.domain-bsod.xml.tmp"
    if oc --request-timeout=30s exec -n "${cfgArr[ns]}" "${metaArr[launcherPod]}" -- virsh dumpxml "${metaArr[domain]}" > "${temporary}" \
        2>>"${pipelineLog}" && [[ -s "${temporary}" ]] && mv -fT "${temporary}" "${target}"; then
        return 0
    fi
    rm -f "${temporary}"
    return 1
}
function CaptureScreenshot () {
    typeset temporary="${outDir}/.bsod-screenshot.tmp"
    typeset result='' format='' target=''
    rm -f "${temporary}"
    RunTimed "${cfgArr[captureTimeout]}" virtctl vnc screenshot "${cfgArr[vm]}" -n "${cfgArr[ns]}" --file="${temporary}" >>"${pipelineLog}" 2>&1 ||
        { RecordError screenshot 'virtctl vnc screenshot failed or timed out'; return 1; }
    if ! result="$(RunTimed 30 python3 "${scriptDir}/reliability.py" validate-artifact --type screenshot --path "${temporary}")"; then
        rm -f "${temporary}"; RecordError screenshot 'screenshot is structurally invalid'; return 1
    fi
    format="$(jq -r .format <<<"${result}")"; target="${outDir}/bsod-screenshot.${format}"
    if ! mv -fT "${temporary}" "${target}"; then
        RecordError screenshot 'screenshot could not be published from its temporary file'; return 1
    fi
    Log "validated screenshot: $(basename "${target}")"
}
function RequestMemoryDump () {
    # Asks KubeVirt to dump guest memory to the memory-dump PVC and waits until the request completes.
    typeset phase='' podPhase=''
    typeset -i deadline=0
    RunTimed 90 virtctl memory-dump get "${cfgArr[vm]}" -n "${cfgArr[ns]}" --claim-name="${metaArr[memoryDumpPvc]}" >>"${pipelineLog}" 2>&1 ||
        { RecordError memory 'KubeVirt memory-dump request failed or timed out'; return 1; }
    isMemoryAssociated=1
    deadline=$((SECONDS + cfgArr[memoryTimeout]))
    while ((SECONDS < deadline)); do
        phase="$(oc --request-timeout=30s get vm "${cfgArr[vm]}" -n "${cfgArr[ns]}" -o jsonpath='{.status.memoryDumpRequest.phase}' \
            2>>"${pipelineLog}" || true)"
        [[ "${phase}" == Completed ]] && return 0
        [[ "${phase}" == Failed ]] && { RecordError memory 'KubeVirt memory-dump API reported Failed'; return 1; }
        IsPodTerminated podPhase && { Log "memory dump: virt-launcher pod is ${podPhase} — memory dump cannot complete, skipping"; return 1; }
        sleep 3
    done
    RecordError memory "KubeVirt memory-dump phase timed out (last=${phase:-unset})"
    return 1
}
function DeleteCreatedExport () {
    # Deletes the VirtualMachineExport this run created, and nothing else: by its exact name, with its UID as a precondition, so
    # an export that replaced it under the same name is refused (409 Conflict) rather than deleted. KubeVirt makes the export the
    # controller owner of its exporter pod, service and token secret; background cascading deletion removes them. Output goes to
    # the caller's stdout/stderr. A failed delete keeps the identity for one more attempt at exit; the export's TTL is 12h.
    # No request is sent unless both path components are DNS-1123 names (URL-safe; never "/", "." or "..") and the complete
    # DeleteOptions with the UID precondition were serialized beforehand: a DELETE with an empty body deletes unconditionally.
    typeset deleteOptions=''
    [[ -n "${createdExport}" && -n "${createdExportUid}" ]] || return 0
    [[ "${cfgArr[ns]}" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ && "${createdExport}" =~ ^[a-z0-9]([-.a-z0-9]*[a-z0-9])?$ ]] ||
        { echo "bsod-watcher: WARN: not deleting VirtualMachineExport '${createdExport}': invalid namespace or name"; return 0; }
    deleteOptions="$(jq -cn --arg uid "${createdExportUid}" \
        '{kind:"DeleteOptions",apiVersion:"v1",propagationPolicy:"Background",preconditions:{uid:$uid}}')" || return 0
    [[ "${deleteOptions}" == *"\"preconditions\":{\"uid\":\"${createdExportUid}\"}"* ]] || return 0
    oc --request-timeout=30s delete -f - --raw "/apis/export.kubevirt.io/v1beta1/namespaces/${cfgArr[ns]}/virtualmachineexports/${createdExport}" \
        <<<"${deleteOptions}" >/dev/null || return 0
    echo "deleted VirtualMachineExport ${createdExport} (uid ${createdExportUid})"
    createdExport=''; createdExportUid=''
}
function WaitForExportReady () {
    typeset exportName="${1:?}"
    typeset exportPhase=''
    typeset -i deadline=$((SECONDS + 300))
    while ((SECONDS < deadline)); do
        exportPhase="$(oc --request-timeout=30s get virtualmachineexport "${exportName}" -n "${cfgArr[ns]}" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
        [[ "${exportPhase}" == Ready ]] && return 0
        sleep 5
    done
    return 1
}
# CheckExportConflicts PVC: right before this run creates its VirtualMachineExport, lists the VirtualMachineExports of the VM
# namespace (one read-only `oc get`, 30s timeout) and refuses when any of them already exports PVC: a source named exactly
# PVC of kind PersistentVolumeClaim in the core API group (apiGroup absent, null or "", as KubeVirt reads it), whatever its
# phase, labels or creator, a terminating one included. Returns 1 with a `memory` stage error that names the blockers, or,
# when the list cannot be read or interpreted (never taken as empty), with a distinct one. Only one complete List of
# VirtualMachineExports is read: no other kind, and no continue token or remaining items (a partial list). It creates,
# changes and deletes nothing. A check, not a lock: an export created after the list was read is not seen.
# It runs in a subshell with xtrace off: the list (every export of the namespace, with its labels, annotations and status)
# never reaches the trace, the caller's trace state is left as it was, and the messages still go to watcher.log.
function CheckExportConflicts () (
    set +x
    typeset pvc="${1:?}" listing='' blockers=''
    typeset -i listStatus=0
    listing="$(RunTimed 30 oc --request-timeout=30s get virtualmachineexports.export.kubevirt.io -n "${cfgArr[ns]}" -o json \
        2>>"${pipelineLog}")" || listStatus=$?
    if ((listStatus)); then
        RecordError memory "cannot list the VirtualMachineExports of namespace ${cfgArr[ns]} (status ${listStatus}, see watcher.log), so another export of memory-dump PVC ${pvc} cannot be ruled out; no export was created"
        return 1
    fi
    # One complete List document whose items are VirtualMachineExports, each with a name and a readable source; anything
    # else is refused, not taken as empty.
    if ! blockers="$(jq -sr --arg pvc "${pvc}" '
        if length != 1 then error("not one JSON document") else .[0] end
        | if type != "object" or (.kind != "List" and .kind != "VirtualMachineExportList") or (.items | type) != "array"
            then error("not a List with items")
          elif (.metadata.continue // "") != "" or (.metadata.remainingItemCount // 0) != 0 then error("partial list")
          else .items end
        | [.[]
            | if type != "object" or (.kind // "VirtualMachineExport") != "VirtualMachineExport"
                or (.metadata.name | type) != "string" or (.spec.source | type) != "object"
                or (.spec.source.name | type) != "string" or (.spec.source.kind | type) != "string"
                or ((.spec.source.apiGroup | type) as $type | $type != "null" and $type != "string")
              then error("unreadable item") else . end
            | select(.spec.source.name == $pvc and .spec.source.kind == "PersistentVolumeClaim"
                and (.spec.source.apiGroup // "") == "")
            | "\(.metadata.name) (phase \(.status.phase | if type == "string" then . else "unknown" end)\(
                if .metadata.deletionTimestamp then ", terminating" else "" end))"]
        | join(", ")' <<<"${listing}" 2>>"${pipelineLog}")"; then
        RecordError memory "the VirtualMachineExport list of namespace ${cfgArr[ns]} could not be interpreted (not one complete JSON List of VirtualMachineExports, each with a name and a source; see watcher.log), so another export of memory-dump PVC ${pvc} cannot be ruled out; no export was created"
        return 1
    fi
    if [[ -n "${blockers}" ]]; then
        RecordError memory "memory-dump PVC ${pvc} is already exported in namespace ${cfgArr[ns]} by VirtualMachineExport ${blockers}; this run creates no export of it and changes or deletes none of them: check whether each is still needed (one marked terminating is already being removed)"
        return 1
    fi
    true
)
function DownloadMemoryDump () {
    # Exports the memory-dump PVC through a VirtualMachineExport created by this run and downloads it to the given file.
    typeset target="${1:?}"
    typeset exportName="bsod-memdump-${runId,,}"; exportName="${exportName:0:63}"; exportName="${exportName%-}"
    typeset -i downloadStatus=0
    # Another export of the memory-dump PVC, whoever made it, stops the export step here, before anything is created.
    CheckExportConflicts "${metaArr[memoryDumpPvc]}" || return 1
    # `create`, not `apply`: an export of that name that already exists is not this run's, so it is neither changed nor deleted.
    # Only a successful create returns the UID that DeleteCreatedExport requires.
    createdExport="${exportName}"
    createdExportUid="$(jq -n --arg name "${exportName}" --arg ns "${cfgArr[ns]}" --arg pvc "${metaArr[memoryDumpPvc]}" \
        '{apiVersion:"export.kubevirt.io/v1beta1",kind:"VirtualMachineExport",metadata:{name:$name,namespace:$ns},
          spec:{source:{apiGroup:"",kind:"PersistentVolumeClaim",name:$pvc},ttlDuration:"12h"}}' |
        oc --request-timeout=30s create -f - -o jsonpath='{.metadata.uid}' 2>>"${pipelineLog}")" || createdExportUid=''
    if [[ -z "${createdExportUid}" ]]; then
        createdExport=''
        RecordError memory "VirtualMachineExport ${exportName} could not be created (see watcher.log)"
        return 1
    fi
    echo "created VirtualMachineExport ${exportName} (uid ${createdExportUid})" >>"${pipelineLog}"
    if ! WaitForExportReady "${exportName}"; then
        RecordError memory 'VirtualMachineExport did not become ready'
        DeleteCreatedExport >>"${pipelineLog}" 2>&1
        return 1
    fi
    Log 'downloading memory dump via virtctl vmexport (unlimited, no hard timeout)...'
    # --port-forward tunnels the download through the API server to the exporter pod, bypassing the virt-exportproxy Route,
    # whose default 30s router server timeout ended slow downloads with "unexpected EOF".
    virtctl vmexport download "${exportName}" -n "${cfgArr[ns]}" --output "${target}" --format gzip --port-forward --insecure --keep-vme \
        >>"${pipelineLog}" 2>&1 &
    downloadPid=$!
    while kill -0 "${downloadPid}" 2>/dev/null; do
        sleep 30
        [[ -f "${target}" ]] && Log "download progress: $(numfmt --to=iec-i --suffix=B "$(stat -c%s "${target}" 2>/dev/null || echo 0)" 2>/dev/null)"
    done
    wait "${downloadPid}" 2>/dev/null || downloadStatus=$?
    downloadPid=''
    DeleteCreatedExport >>"${pipelineLog}" 2>&1
    ((downloadStatus == 0)) || { RecordError memory 'virtctl vmexport download failed'; return 1; }
}
function CaptureMemory () {
    typeset temporary="${outDir}/.vm-memory.elf.tmp"
    typeset target="${outDir}/vm-memory.elf.tar.gz"
    rm -f "${temporary}"
    RequestMemoryDump || return 1
    DownloadMemoryDump "${temporary}" || return 1
    if ! RunTimed 60 python3 "${scriptDir}/reliability.py" validate-artifact --type memory --path "${temporary}" >/dev/null; then
        rm -f "${temporary}"; RecordError memory 'downloaded memory dump is not a structurally valid ELF file'; return 1
    fi
    if ! mv -fT "${temporary}" "${target}"; then
        RecordError memory 'memory dump could not be published from its temporary file'; return 1
    fi
    RunTimed 60 virtctl memory-dump remove "${cfgArr[vm]}" -n "${cfgArr[ns]}" >>"${pipelineLog}" 2>&1 ||
        { RecordError memory 'memory-dump association cleanup failed'; return 1; }
    isMemoryAssociated=0; Log "validated KubeVirt memory dump: $(basename "${target}")"
}
function CaptureHostSignals () {
    typeset domainXml="${outDir}/domain-bsod.xml"
    typeset launcherLog="${outDir}/launcher-compute.log"
    typeset podPhase=''
    typeset -i capturedCount=0 isPodDead=0
    IsPodTerminated podPhase && isPodDead=1
    if [[ -s "${domainXml}" ]]; then
        Log "host-signals: domain-bsod.xml already pre-captured ($(wc -c < "${domainXml}") bytes) — skipping re-capture"
        capturedCount=$((capturedCount + 1))
    elif CaptureDomainXml; then
        capturedCount=$((capturedCount + 1))
    elif ((isPodDead)); then
        Log "host-signals: virt-launcher pod is ${podPhase} — domain XML not available (expected)"
    else
        RecordError host-signals 'domain XML capture failed'
    fi
    if oc --request-timeout=30s logs -n "${cfgArr[ns]}" "${metaArr[launcherPod]}" -c compute > "${launcherLog}" 2>>"${pipelineLog}" &&
        [[ -s "${launcherLog}" ]]; then
        capturedCount=$((capturedCount + 1))
    else
        rm -f "${launcherLog}"
        if ((isPodDead)); then Log "host-signals: virt-launcher pod is ${podPhase} — launcher log not available (expected)"
        else RecordError host-signals 'launcher log capture failed'; fi
    fi
    ((capturedCount == 2)) || return 1
    RunTimed 60 "${cfgArr[hostSignalsBin]}" --vm "${metaArr[domain]}" --log-file "${launcherLog}" --domain-xml "${domainXml}" \
        > "${outDir}/host-signals.json" 2>>"${pipelineLog}" || { RecordError host-signals 'host-signal parser failed'; return 1; }
    Log "captured launcher/domain diagnostics for node ${metaArr[node]:-unknown}"
}
function CaptureCrashEvidence () {
    typeset state="${1:?}"
    typeset -i hasFailed=0
    Log "capturing domain-bsod.xml at crash time (state=${state})..."
    if CaptureDomainXml; then
        Log "domain-bsod.xml captured at crash time ($(wc -c < "${outDir}/domain-bsod.xml") bytes)"
    else
        Log 'WARN: domain-bsod.xml crash-time capture failed — an earlier copy is kept; without one, CaptureHostSignals retries once'
    fi
    Log 'waiting 60 seconds for VNC to become responsive...'
    sleep 60
    StartDumpMonitor || hasFailed=1
    CaptureScreenshot || hasFailed=1
    CaptureMemory || Log 'WARN: memory dump capture failed — offline recovery still copies pagefile.sys from the guest disk PVC (no snapshot)'
    CaptureHostSignals || hasFailed=1
    ((hasFailed == 0)) || Fatal
}

# ==== Phase: respond (crash dump progress monitor) ====
# The guest disk's write counter is sampled at the --interval cadence in two phases, each with its own reliability.py state file
# in runDir. During the evidence capture a background sampler (MonitorDumpProgress) only logs: what it sees, a quiet result or
# failing statistics, is informational and never carried forward, because writes can resume while the capture runs (a memory
# export can outlast an idle window). Once the capture has returned, WaitForDumpMonitor stops that sampler and waits until it has
# exited, so that no sample begun before then can count and no two samplers ever run at once; ConfirmDumpQuiescence then requires
# a fresh window, a new baseline followed by --idle-samples consecutive valid samples without write progress, within --quiesce-wait
# seconds of the end of the capture. Only that window confirms the quiescence, right before StopVMAndRecover requests the stop.
# Otherwise the VM is still stopped, best effort, after a dump-completion stage error. A confirmed window shows only that no
# writes were seen during it: writes between its last sample and the stop are not observed, and it does not prove that Windows
# completed the dump.
# Budget and teardown: --quiesce-wait is the nominal budget; only a window sample that completes before it counts. Requests
# still running then end by bounded teardown: each is limited to the time left (the capture sampler's requests to
# --quiesce-wait as well), and RunTimed kills one that ignores the TERM 5s later; SECONDS counts whole seconds.

# BoundedSeconds DEADLINE CAP: prints CAP, or the seconds left before DEADLINE (a SECONDS value) when fewer; with an empty
# DEADLINE, CAP. Returns 1, printing nothing, when no time is left.
function BoundedSeconds () {
    typeset boundDeadline="${1?}"
    typeset -i boundCap="${2:?}" boundLeft=0
    [[ -n "${boundDeadline}" ]] || { echo "${boundCap}"; return 0; }
    boundLeft=$((boundDeadline - SECONDS))
    ((boundLeft > 0)) || return 1
    echo "$((boundLeft < boundCap ? boundLeft : boundCap))"
}
function ProgressSample () {
    # ProgressSample STATE LABEL [DEADLINE] [STOP_FLAG] [LIMIT]: one disk sample, advanced in the reliability.py state file STATE
    # and logged with LABEL. Returns 0 when that state machine reports --idle-samples consecutive idle samples (complete), 1 while
    # it waits, and 2 when the statistics or their evaluation are unavailable, or no time is left before DEADLINE (a SECONDS
    # value). The domstats read is bounded by 30s and the evaluation by 20s, or by LIMIT seconds or the time left before
    # DEADLINE when less. When the variable STOP_FLAG names is not 0 once the read has returned, the evaluation is skipped (2).
    typeset state="${1:?}" label="${2:?}" deadline="${3:-}" stopFlag="${4:-}" limit="${5:-}" raw='' decision='' seconds=''
    typeset -i readCap=30 evalCap=20
    if [[ -n "${limit}" ]]; then ((readCap <= limit)) || readCap=${limit}; ((evalCap <= limit)) || evalCap=${limit}; fi
    seconds="$(BoundedSeconds "${deadline}" "${readCap}")" || return 2
    raw="$(RunTimed "${seconds}" oc --request-timeout="${seconds}s" exec -n "${cfgArr[ns]}" "${metaArr[launcherPod]}" -- \
        virsh domstats --block "${metaArr[domain]}" 2>>"${pipelineLog}")" || return 2
    [[ -z "${stopFlag}" ]] || ((${!stopFlag} == 0)) || return 2
    seconds="$(BoundedSeconds "${deadline}" "${evalCap}")" || return 2
    decision="$(printf '%s\n' "${raw}" | RunTimed "${seconds}" python3 "${scriptDir}/reliability.py" progress-step \
        --device "${metaArr[diskTarget]}" --state "${state}" --idle-samples "${cfgArr[idleSamples]}")" || return 2
    Log "dump progress: $(jq -r '"\(.status) (\(.reason), writes=\(.writeBytes))"' <<<"${decision}") [${label}]"
    [[ "$(jq -r .status <<<"${decision}")" == complete ]]
}
function MonitorDumpProgress () {
    # The background sampler of the evidence capture (StartDumpMonitor starts it once the baseline is taken). It samples at the
    # --interval cadence and only logs; a complete result is informational. It stops once asked to with TERM (WaitForDumpMonitor,
    # Fatal or Cleanup), once the watcher process is gone, or after maxStatFailures consecutive unavailable samples (logged; the
    # post-capture window still decides). Each of its requests is bounded by --quiesce-wait as well, so one in progress when
    # the capture returns ends by the window's deadline (plus RunTimed's 5s grace). Bash runs the TERM trap once the current
    # command has returned: a domstats read in progress finishes and is not evaluated (an evaluation in progress finishes); the
    # trap also ends a pause at once. So nothing the sampler started outlives it.
    typeset -i sampleStatus=0 statFailures=0 maxStatFailures=5 isStopRequested=0 pausePid=0
    trap 'isStopRequested=1; ((pausePid == 0)) || kill "${pausePid}" 2>/dev/null || true' TERM
    while ((! isStopRequested)) && kill -0 "$$" 2>/dev/null; do
        if ProgressSample "${progressFile}" 'during capture, informational only' '' isStopRequested "${cfgArr[quiesceWait]}"; then
            sampleStatus=0
        else
            sampleStatus=$?
        fi
        ((! isStopRequested)) || break
        if ((sampleStatus != 2)); then
            statFailures=0
        elif ((++statFailures < maxStatFailures)); then
            Log "dump progress: virsh domstats transient failure (${statFailures}/${maxStatFailures}), retrying..."
        else
            Log "WARN: dump progress: disk statistics unavailable for ${maxStatFailures} samples in a row during the evidence capture; sampling stops until the post-capture window"
            break
        fi
        sleep "${cfgArr[interval]}" & pausePid=$!
        ((isStopRequested)) || wait "${pausePid}" || true
        ((! isStopRequested)) || kill "${pausePid}" 2>/dev/null || true
        wait "${pausePid}" 2>/dev/null || true; pausePid=0
    done
    return 0
}
function StartDumpMonitor () {
    typeset -i sampleStatus=0
    if ProgressSample "${progressFile}" 'capture baseline'; then
        RecordError dump-completion 'unexpected completed state at baseline'; return 1
    else
        sampleStatus=$?
    fi
    ((sampleStatus == 1)) || { RecordError dump-completion 'cannot establish bounded pre-capture disk-write baseline'; return 1; }
    [[ -f "${progressFile}" ]] || { RecordError dump-completion 'cannot establish pre-capture disk-write baseline'; return 1; }
    MonitorDumpProgress & progressPid=$!
}
function ConfirmDumpQuiescence () {
    # ConfirmDumpQuiescence DEADLINE: the post-capture window. Samples at the --interval cadence into confirmFile, from a fresh
    # baseline, until --idle-samples consecutive valid samples show no write progress (returns 0). Write progress starts the count
    # again; an unavailable or invalid sample (a regressed write counter included) discards the state, so the next valid sample is
    # a fresh baseline. Returns 1, with the reason recorded, when DEADLINE (a SECONDS value) passes first, or when the statistics
    # stay unavailable for maxStatFailures consecutive samples (a terminated virt-launcher pod is logged as expected instead of
    # recorded). Every request and pause is limited to the time left before DEADLINE (RunTimed gives a request that ignores
    # the TERM 5s more), and a sample that completes at or after DEADLINE never counts.
    typeset -i deadline="${1:?}" sampleStatus=0 statFailures=0 maxStatFailures=5 pause=0
    typeset podPhase=''
    rm -f "${confirmFile:?}"
    Log "dump progress: post-capture window: a fresh baseline, then ${cfgArr[idleSamples]} consecutive idle samples, within $((deadline > SECONDS ? deadline - SECONDS : 0))s"
    while ((SECONDS < deadline)); do
        if ProgressSample "${confirmFile}" 'post-capture window' "${deadline}"; then
            ((SECONDS >= deadline)) || return 0
            Log 'dump progress: the last sample of the post-capture window completed at or after its deadline and does not count'
            break
        else
            sampleStatus=$?
        fi
        if ((sampleStatus == 1)); then
            statFailures=0
        elif ((SECONDS < deadline)); then
            rm -f "${confirmFile}"
            if ((++statFailures >= maxStatFailures)); then
                if IsPodTerminated podPhase "${deadline}"; then
                    Log "dump progress: virt-launcher pod is ${podPhase} — post-capture window skipped (expected)"
                else
                    RecordError dump-completion 'disk statistics or progress evaluation failed/timed out after the evidence capture'
                fi
                return 1
            fi
            Log "dump progress: virsh domstats transient failure (${statFailures}/${maxStatFailures}); the post-capture window starts again"
        fi
        pause=$((deadline - SECONDS)); ((pause <= cfgArr[interval])) || pause=${cfgArr[interval]}
        ((pause <= 0)) || sleep "${pause}"
    done
    if [[ "$(jq -r '.observedProgress // false' "${confirmFile}" 2>/dev/null || echo false)" == true ]]; then
        RecordError dump-completion "write progress did not quiesce within ${cfgArr[quiesceWait]}s after the evidence capture"
    else
        RecordError dump-completion "no window of ${cfgArr[idleSamples]} consecutive idle samples within ${cfgArr[quiesceWait]}s after the evidence capture"
    fi
    return 1
}
function WaitForDumpMonitor () {
    # Runs once the evidence capture has returned, right before StopVMAndRecover: stops the capture's sampler and waits until it
    # has exited (its request in progress, if any, counts against the deadline and ends by it, plus RunTimed's 5s grace), then
    # requires the post-capture window within --quiesce-wait seconds of the end of the capture, whatever the sampler saw.
    # Unconfirmed, the stop is best effort: logged, recorded, and the respond phase goes on.
    typeset -i deadline=$((SECONDS + cfgArr[quiesceWait]))
    StopProgressMonitor
    if ConfirmDumpQuiescence "${deadline}"; then
        Log "dump progress: post-capture window confirmed (${cfgArr[idleSamples]} consecutive idle samples); requesting the VM stop next"
        return 0
    fi
    Log 'WARN: dump write quiescence after the evidence capture is not confirmed — stopping the VM best effort (the page file may be incomplete)'
    RecordError dump-completion 'dump write quiescence after the evidence capture is not confirmed; the VM is stopped best effort'
    true
}

# ==== Phase: respond (stop and recovery) ====
# No live wait for the Windows event logs: commands reach the guest only through bridge--host-guest.py, and the respond phase
# starts only after the guest stopped answering its pings. The extractor reads System.evtx and Application.evtx offline from the
# guest disk once the VM is stopped.
function ReleaseProbe () {
    # ReleaseProbe DEADLINE oc-get-args...: `oc get` in the VM namespace within the time left before DEADLINE (a SECONDS value);
    # returns 124 without a request when no time is left.
    typeset -i left=$((${1:?} - SECONDS)); shift
    ((left > 0)) || return 124
    RunTimed "${left}" oc --request-timeout="${left}s" get "$@" -n "${cfgArr[ns]}" 2>>"${pipelineLog}"
}
function StopVMAndRecover () {
    # Stops the VM (never restarted), runs the offline guest OS crash extraction and writes the evidence summary. The extraction
    # requires the VM to report Stopped; its helper (virtctl guestfs) mounts the guest disk PVC directly and refuses it while any
    # pod still references it. So within one 120s budget, which also bounds every probe and pause, the extraction waits until the
    # VM reports Stopped (KubeVirt reports that also while a final VMI still exists), the exact-name virt-launcher pod no longer
    # exists, and the guest PVC is Bound and not being deleted. A failed or timed-out probe is never taken as proof. These are
    # readiness checks, not a storage lock: the helper's own in-use check (a pod list) remains the final gate.
    typeset recoveryBin="${scriptDir}/extract--guest-os--crash-info.sh"
    typeset vmStatus='' podRef='' pvcState='' pending='' deadlineText=''
    typeset -i deadline=0 pause=0 started=0 elapsed=0 extractStatus=0
    Log 'requesting VMI stop through virtctl'
    RunTimed 90 virtctl stop "${cfgArr[vm]}" -n "${cfgArr[ns]}" >>"${pipelineLog}" 2>&1 || Fatal stop 'virtctl stop failed or timed out'
    deadline=$((SECONDS + 120))
    while true; do
        ((SECONDS < deadline)) || Fatal stop "VM stop and recovery readiness not confirmed within 120s (${pending})"
        vmStatus="$(ReleaseProbe "${deadline}" vm "${cfgArr[vm]}" -o jsonpath='{.status.printableStatus}')" ||
            Fatal stop 'cannot verify within 120s that the VM stopped'
        pending="VM status ${vmStatus:-unset}"
        if [[ "${vmStatus}" == Stopped ]]; then
            podRef="$(ReleaseProbe "${deadline}" pod "${metaArr[launcherPod]}" --ignore-not-found -o name)" ||
                Fatal stop 'cannot verify within 120s that the virt-launcher pod is gone'
            pending="${podRef} still exists"
            if [[ -z "${podRef}" ]]; then
                [[ -n "${metaArr[guestPvc]:-}" ]] || Fatal recovery 'preflight metadata has no .guestPvc; cannot verify the guest PVC'
                pvcState="$(ReleaseProbe "${deadline}" pvc "${metaArr[guestPvc]}" -o jsonpath='{.status.phase}{"/"}{.metadata.deletionTimestamp}')" ||
                    Fatal stop 'cannot verify the guest PVC within 120s'
                [[ "${pvcState}" == Bound/ ]] && break
                pending="guest PVC ${metaArr[guestPvc]} is ${pvcState}"
            fi
        fi
        pause=$((deadline - SECONDS)); ((pause <= 3)) || pause=3
        ((pause <= 0)) || sleep "${pause}"
    done
    ((SECONDS <= deadline)) || Fatal stop 'VM stop and recovery readiness confirmed only after the 120s deadline'
    # The extraction writes only into the run directory preflight approved: checked again now, with the VM stopped, and
    # refused without the extraction, a stage error or the summary, which would all be written to the directory now at that
    # path. The extractor checks the identity verified in PrepareRun again before its first write and before it publishes
    # the archive.
    CheckRunDirIdentity 'before the offline extraction' 'the extraction does not run and the watcher writes nothing more there'
    Log "VM stopped, virt-launcher pod gone, guest PVC ${metaArr[guestPvc]} Bound; starting the offline extraction"
    [[ -x "${recoveryBin}" ]] || Fatal recovery "recovery script missing: ${recoveryBin}"
    # The extractor runs `virtctl guestfs` with exactly the image preflight probed (checked in PrepareRun), and writes only into
    # the run directory whose identity PrepareRun verified. The watcher adds both to the environment only now, after its last
    # bridge call; the remaining steps ignore them.
    export BSOD_DET__GUEST_FS__CTR_IMG="${metaArr[recoveryImage]}"
    export BSOD_DET__EVIDENCE__RUN_DIR_ID="${metaArr[outputDirIdentity]}"
    # Bounded, so a hung extraction cannot hold the run. Its exit status alone proves nothing (it can return 0
    # without an archive, or with an empty or partial one), so only a complete archive written by this run counts.
    : > "${runDir}/extraction-start"
    started="${SECONDS}"
    RunTimed "${cfgArr[recoveryTimeout]}" "${recoveryBin}" --metadata "${metadataFile}" >>"${pipelineLog}" 2>&1 ||
        extractStatus=$?
    # The result is recorded, and the archive checked, only in the approved run directory.
    CheckRunDirIdentity 'after the offline extraction' "its result (status ${extractStatus}) is neither checked nor recorded there"
    if ((extractStatus)); then
        # A failure is recorded with its status and duration; the extractor's output is in watcher.log. Neither shows that
        # the deadline stopped it: RunTimed returns 124 (TERM) or 137 (KILL, 5s later) at the deadline, but the extractor
        # can also return 124 itself (its 900s archive check) or be killed for another reason, and SECONDS counts whole
        # seconds, so an exit in the last second before the deadline can count as the whole bound. So 124 or 137 once the
        # bound has elapsed on the watcher's clock only notes that the deadline may have expired; earlier, they did not
        # come from the bound.
        elapsed=$((SECONDS - started))
        deadlineText="${cfgArr[recoveryTimeout]}s BSOD_DET__TIMEOUT__RECOVERY deadline"
        if ((extractStatus != 124 && extractStatus != 137)); then
            Fatal recovery "offline extraction failed with status ${extractStatus} after ${elapsed}s (see watcher.log)"
        elif ((elapsed >= cfgArr[recoveryTimeout])); then
            Fatal recovery "offline extraction failed with status ${extractStatus} after ${elapsed}s; the ${deadlineText} may have expired (see watcher.log)"
        else
            Fatal recovery "offline extraction failed with status ${extractStatus} after ${elapsed}s, before the ${deadlineText} (see watcher.log)"
        fi
    fi
    CheckExtractionArchive "${runDir}/extraction-start"
    Log 'waiting for recovery artifacts to stabilize...'
    sleep 10
    WriteSummary
}

# CheckExtractionArchive MARKER: the run directory must hold exactly one guest-fs--crash-info--<partition>.tgz newer
# than MARKER (written just before the extraction started), and reliability.py's read-only archive check (it extracts
# nothing) must accept it; otherwise Fatal. A file the check rejects is left in place for inspection.
function CheckExtractionArchive () {
    typeset marker="${1:?}" archive='' result=''
    typeset -a archiveArr=()
    for archive in "${outDir}"/guest-fs--crash-info--*.tgz; do
        if [[ -f "${archive}" && ! -L "${archive}" && "${archive}" -nt "${marker}" ]]; then
            archiveArr+=("${archive}")
        fi
    done
    ((${#archiveArr[@]} == 1)) ||
        Fatal recovery "offline extraction wrote ${#archiveArr[@]} new guest-fs--crash-info archives, expected 1"
    result="$(RunTimed "${evidenceCheckTimeout}" python3 "${scriptDir}/reliability.py" validate-artifact \
        --type archive --path "${archiveArr[0]}")" ||
        Fatal recovery "extraction archive ${archiveArr[0]##*/} failed the read-only check (status $?): ${result}"
    Log "extraction archive ${archiveArr[0]##*/} is complete"
    true
}

# ==== Phase: respond (sequence) ====
function CrashResponse () {
    typeset state="${1:?}"
    Log "corroborated crash/freeze detected (domstate=${state})"
    CaptureCrashEvidence "${state}"
    WaitForDumpMonitor
    StopVMAndRecover
}

# ==== Main ====
function Main () {
    typeset phase='preflight' crashState=''
    ParseArgs "$@"
    ValidateTools
    ValidateConfig
    readonly cfgArr
    while true; do
        case "${phase}" in
          (preflight) PrepareRun; phase='arm';;
          (arm) Arm; phase='watch';;
          (watch) Watch phase crashState;;
          (respond) CrashResponse "${crashState}"; return;;
          (expired) Fatal detection "armed observation phase exceeded ${cfgArr[armedTimeout]}s without a crash";;
        esac
    done
}

trap Cleanup EXIT
trap 'OnSignal 130' INT
trap 'OnSignal 143' TERM
Main "$@"
