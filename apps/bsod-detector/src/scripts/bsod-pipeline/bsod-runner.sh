#!/usr/bin/env bash
typeset useMsg=''; read -rd '' useMsg 0<<'useMsg-EOF'
RHOV BSOD pipeline for an explicitly disposable test VM, passive only:
preflight -> watcher armed -> wait for a crash that happens on its own -> offline extraction.
Nothing is injected and existing guest crash dumps are not deleted. The watcher (../host/bsod-watcher.sh) never
restarts the VM, so a successful run leaves it Stopped. This script never starts it.

Usage:
    bsod-runner.sh [--mode watch]

Where:
    --mode watch  Optional: watching passively is the only behaviour, so nothing is prompted for. Any other mode and
                  any other argument are refused before any check or call.

Environment:
    BSOD_DET__NAMESPACE, BSOD_DET__VM__NAME  Target VM (required, Kubernetes DNS labels).
    BSOD_DET__ARMED__TIMEOUT                 Watcher deadline in seconds (default when unset or empty: 3600).
                                             Passed to the watcher as BSOD_DET__TIMEOUT__ARMED; a different
                                             BSOD_DET__TIMEOUT__ARMED is refused.
    BSOD_DET__EVIDENCE__DIR                  Existing evidence directory, not a symlink. Default: ${HOME}/bsod-evidence
                                             (created, mode 0700, when missing).
    BSOD_DET__GUEST_FS__CTR_IMG              The run's one guestfs image, digest-pinned (IMAGE[:TAG]@sha256:DIGEST):
                                             preflight probes it and the offline extraction runs it. Default when unset
                                             or empty: the pinned image in src/data/guestfs-image.json. Nothing is looked
                                             up in a registry.
    BSOD_EVIDENCE_VOLUME_KIND, BSOD_DET__EVIDENCE__STORAGE_ID, BSOD_DET__MEMORY__DUMP_PVC, BSOD_DET__SNAPSHOT__CLASS,
    BSOD_DET__READY__TIMEOUT (300), BSOD_DET__PREFLIGHT__TIMEOUT (1800)  Optional overrides.
    BSOD_DET__CONFIRM_TARGET, BSOD_DET__GUEST_AGENT__BIN
                                             Not supported: a non-empty value is refused before any check or call.
    BSOD_DET__RECOVERY__IMAGE, BSOD_DET__GUESTFS__NTFS_IMAGE
                                             Deprecated; they never select an image. A non-empty value is accepted, with
                                             a warning, only when BSOD_DET__GUEST_FS__CTR_IMG names the same image;
                                             otherwise it is refused before any cluster call or file change.
    BSOD_DET__RECOVERY__RESOLVE_TIMEOUT      Deprecated, no effect (nothing is looked up): a positive integer is accepted
                                             with a warning, any other non-empty value is refused.
    The watcher's other settings still apply. See README.md next to this script.
useMsg-EOF
set -euxo pipefail; shopt -s inherit_errexit
umask 077

typeset scrDir=''; scrDir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
typeset scrName="${BASH_SOURCE[0]##*/}"; scrName="${scrName%.sh}"
typeset hostDir="${scrDir}/../host"
typeset preflightPid='' watcherPid='' unsupportedName='' legacyName=''
typeset -i es=0
typeset vm="${BSOD_DET__VM__NAME:-}" ns="${BSOD_DET__NAMESPACE:-}"
typeset armedTimeout="${BSOD_DET__ARMED__TIMEOUT:-}"
# Default: ${HOME}/bsod-evidence, set below once HOME is checked.
typeset evidenceRoot="${BSOD_DET__EVIDENCE__DIR:-}"
typeset -i isEvidenceCreatable=0 isEvidenceMissing=0
typeset evidenceKind="${BSOD_EVIDENCE_VOLUME_KIND:-pvc}"
typeset evidenceId="${BSOD_DET__EVIDENCE__STORAGE_ID:-shared-bsod-evidence}"
typeset memoryPvc="${BSOD_DET__MEMORY__DUMP_PVC:-${vm}-memdump}"
typeset snapClass="${BSOD_DET__SNAPSHOT__CLASS:-ocs-storagecluster-rbdplugin-snapclass}"
typeset readyTimeout="${BSOD_DET__READY__TIMEOUT:-300}"
typeset preflightTimeout="${BSOD_DET__PREFLIGHT__TIMEOUT:-1800}"
# Same patterns preflight-rhov.sh enforces (ValidName, evidence storage ID, positive integer values, digest-pinned image).
typeset dnsLabelRe='^[a-z0-9]([-a-z0-9]*[a-z0-9])?$' evidenceIdRe='^[A-Za-z0-9][A-Za-z0-9._:/-]+$' posIntRe='^[1-9][0-9]*$'
# Timeouts in seconds, checked as text before shell arithmetic: at most 9 digits (under 32 years), so a deadline never
#   overflows or wraps to zero.
typeset timeoutRe='^[1-9][0-9]{0,8}$'
typeset guestFsImageRe='^[A-Za-z0-9][A-Za-z0-9._/:-]*@sha256:[0-9a-fA-F]{64}$'
# Why each legacy image setting cannot select the run's guestfs image (see the image settings below).
typeset -A legacyImageHintArr=(
    [BSOD_DET__RECOVERY__IMAGE]='it named only the image preflight probed, never the one the offline extraction ran'
    [BSOD_DET__GUESTFS__NTFS_IMAGE]='the offline extraction no longer reads it'
)
typeset -a timeoutArr=(timeout --signal=TERM --kill-after=5)

# `set +x` keeps xtrace from printing the usage text a second time.
function Usage () { set +x; echo "${scrName}: ${1:?}" 1>&2; echo "${useMsg}" 1>&2; exit 2; }
function Die () { echo "${scrName}: ERROR: ${1:?}" 1>&2; exit "${2:-1}"; }
function Warn () { echo "${scrName}: WARN: ${1:?}" 1>&2; }
function RunTimed () { typeset sec="${1:?}"; shift; "${timeoutArr[@]}" "${sec}" "$@"; }
# oc in the target namespace: API request timeout <sec>, plus a hard local deadline 5 seconds later.
function Oc () { typeset sec="${1:?}"; shift; RunTimed "$((sec + 5))" oc --request-timeout="${sec}s" -n "${ns}" "$@"; }

# Asks a still-running preflight or watcher to stop and waits for it. Each removes only its own temporary state
# (preflight its probe Pod; the watcher finishes its current step first) and never deletes evidence.
function Cleanup () {
    typeset pid=''
    for pid in "${preflightPid}" "${watcherPid}"; do
        [ -z "${pid}" ] || { kill "${pid}" || true; wait "${pid}" || true; }
    done

    true
}
trap Cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Watching passively is the only behaviour: --mode is optional and nothing is prompted for or read from stdin. Every
# value is checked as it is parsed, so an unknown mode is refused even next to `--mode watch`.
while (($#)); do
    case "${1}" in
      (--mode)
        (($# >= 2)) || Usage '--mode needs a value'
        case "${2}" in
          (watch) ;;
          (*)     Usage "unsupported mode '${2}' (supported: watch)";;
        esac
        shift 2
        ;;
      (-h|--help)   set +x; echo "${useMsg}"; exit 0;;
      (-*)          Usage "unknown option: ${1}";;
      (*)           Usage "unexpected argument: ${1} (this script takes no positional arguments)";;
    esac
done
# Settings this script does not support are refused rather than ignored, before any check or call.
for unsupportedName in BSOD_DET__CONFIRM_TARGET BSOD_DET__GUEST_AGENT__BIN; do
    [ -z "${!unsupportedName:-}" ] ||
        Die "${unsupportedName} is not supported by this script; unset it"
done
# The image settings, next, with xtrace off, so the runner's own trace carries no image digest (error messages keep the
# values). The runner passes no image: preflight and the watcher read BSOD_DET__GUEST_FS__CTR_IMG themselves (preflight falls
# back to the pinned default), preflight probes and records the image, and the watcher hands that recorded image to the
# offline extraction. An explicit one must already be digest-pinned.
# Legacy image settings never select the image, since neither ever named the image the extraction ran (see
# legacyImageHintArr). Taking one for the guestfs image would change what it meant, and ignoring it would hide it, so a
# non-empty one is accepted only when BSOD_DET__GUEST_FS__CTR_IMG names the same image: with a deprecation warning, and then
# unset, so the helpers see only BSOD_DET__GUEST_FS__CTR_IMG. Any other value stops the run here.
set +x
[ -z "${BSOD_DET__GUEST_FS__CTR_IMG:-}" ] || [[ "${BSOD_DET__GUEST_FS__CTR_IMG}" =~ ${guestFsImageRe} ]] ||
    Die "BSOD_DET__GUEST_FS__CTR_IMG must be digest-pinned (IMAGE[:TAG]@sha256:<64 hex digits>) or unset for the pinned default (got: '${BSOD_DET__GUEST_FS__CTR_IMG}')"
for legacyName in BSOD_DET__RECOVERY__IMAGE BSOD_DET__GUESTFS__NTFS_IMAGE; do
    [ -n "${!legacyName:-}" ] || continue
    [ -n "${BSOD_DET__GUEST_FS__CTR_IMG:-}" ] ||
        Die "${legacyName} is deprecated and no longer selects an image (${legacyImageHintArr[${legacyName}]}), so it is not used as the guestfs image (got: '${!legacyName}'); set BSOD_DET__GUEST_FS__CTR_IMG to the digest-pinned image preflight is to probe and the offline extraction to run, or unset ${legacyName} for the pinned default"
    [ "${!legacyName}" = "${BSOD_DET__GUEST_FS__CTR_IMG}" ] ||
        Die "${legacyName} ('${!legacyName}') differs from BSOD_DET__GUEST_FS__CTR_IMG ('${BSOD_DET__GUEST_FS__CTR_IMG}'): ${legacyName} is deprecated and no longer selects an image (${legacyImageHintArr[${legacyName}]}), and one image serves the probe and the offline extraction; unset ${legacyName}"
    Warn "${legacyName} is deprecated and no longer selects an image; it names the same image as BSOD_DET__GUEST_FS__CTR_IMG, so it is accepted; unset it"
    unset "${legacyName}"
done
set -x
# BSOD_DET__RECOVERY__RESOLVE_TIMEOUT bounded the registry lookup of the former default recovery image, which no longer
# happens: a value that was valid is accepted with a deprecation warning and has no effect, any other is refused as before.
if [ -n "${BSOD_DET__RECOVERY__RESOLVE_TIMEOUT:-}" ]; then
    [[ "${BSOD_DET__RECOVERY__RESOLVE_TIMEOUT}" =~ ${posIntRe} ]] ||
        Die "BSOD_DET__RECOVERY__RESOLVE_TIMEOUT must be a positive integer (got: '${BSOD_DET__RECOVERY__RESOLVE_TIMEOUT}'); it is deprecated and has no effect, since nothing is looked up in a registry any more, so unset it"
    Warn 'BSOD_DET__RECOVERY__RESOLVE_TIMEOUT is deprecated and has no effect: nothing is looked up in a registry any more; unset it'
    unset BSOD_DET__RECOVERY__RESOLVE_TIMEOUT
fi

# Without BSOD_DET__EVIDENCE__DIR the run uses a directory in the operator's home, which it may create (below, just
# before the run directory). An explicit BSOD_DET__EVIDENCE__DIR is never created.
if [ -z "${evidenceRoot}" ]; then
    # Only an absolute HOME gives a predictable default; an unset, empty or relative one stops the run.
    [[ "${HOME:-}" == /* ]] ||
        Die "watch mode needs an absolute HOME for its default evidence directory, or set BSOD_DET__EVIDENCE__DIR (got HOME: '${HOME:-}')"
    evidenceRoot="${HOME%/}/bsod-evidence"; isEvidenceCreatable=1
fi
# Without trailing slashes or `/.` components, the symlink test below checks the link itself rather than its target.
while [[ "${evidenceRoot}" == ?*/ ]] || [[ "${evidenceRoot}" == ?*/. ]]; do
    if [[ "${evidenceRoot}" == ?*/ ]]; then
        evidenceRoot="${evidenceRoot%/}"
    else
        evidenceRoot="${evidenceRoot%/.}"
    fi
done
# A relative path starting with `-` would be read as an option by mkdir and by the helpers: anchor it to the current
#   directory.
[[ "${evidenceRoot}" != -* ]] || evidenceRoot="./${evidenceRoot}"

# Everything below up to `mkdir` fails closed before any file, cluster or guest change.
[[ "${vm}" =~ ${dnsLabelRe} && "${ns}" =~ ${dnsLabelRe} ]] ||
    Die "BSOD_DET__VM__NAME and BSOD_DET__NAMESPACE must identify the disposable RHOV test VM as Kubernetes DNS labels (got: '${ns}/${vm}')"
[[ "${readyTimeout}" =~ ${timeoutRe} && "${preflightTimeout}" =~ ${timeoutRe} ]] ||
    Die 'BSOD_DET__READY__TIMEOUT and BSOD_DET__PREFLIGHT__TIMEOUT must be positive integers of at most 9 digits (seconds)'
[[ "${snapClass}" =~ ${dnsLabelRe} && "${memoryPvc}" =~ ${dnsLabelRe} ]] ||
    Die "BSOD_DET__SNAPSHOT__CLASS and BSOD_DET__MEMORY__DUMP_PVC must be Kubernetes DNS labels (got: '${snapClass}', '${memoryPvc}')"
[[ "${evidenceKind}" =~ ^(pvc|network|csi)$ && "${evidenceId}" =~ ${evidenceIdRe} ]] ||
    Die "BSOD_EVIDENCE_VOLUME_KIND must be pvc, network or csi and BSOD_DET__EVIDENCE__STORAGE_ID a stable storage ID (got: '${evidenceKind}', '${evidenceId}')"
# Only the default may be absent (nothing at all there, not even a dangling symlink).
if ((isEvidenceCreatable)) && [[ ! -e "${evidenceRoot}" && ! -L "${evidenceRoot}" ]]; then
    isEvidenceMissing=1
else
    [[ -d "${evidenceRoot}" && ! -L "${evidenceRoot}" ]] ||
        Die "evidence mount must be an existing non-symlink directory (BSOD_DET__EVIDENCE__DIR): ${evidenceRoot}"
fi
# Without BSOD_DET__ARMED__TIMEOUT (unset or empty) the deadline is 3600 seconds, on a terminal or not; nothing is
# prompted.
# Validated here because the watcher rejects a bad deadline only after preflight and the domain patch.
armedTimeout="${armedTimeout:-3600}"
[[ "${armedTimeout}" =~ ${timeoutRe} ]] || Die 'BSOD_DET__ARMED__TIMEOUT must be a positive integer of at most 9 digits (seconds)'
# The watcher gets this deadline as BSOD_DET__TIMEOUT__ARMED (see below), so a caller's different value of that name is refused
# instead of being replaced silently.
[ -z "${BSOD_DET__TIMEOUT__ARMED:-}" ] || [ "${BSOD_DET__TIMEOUT__ARMED}" = "${armedTimeout}" ] ||
    Die "BSOD_DET__TIMEOUT__ARMED ('${BSOD_DET__TIMEOUT__ARMED}') differs from the watcher deadline ${armedTimeout}s; unset it or set BSOD_DET__ARMED__TIMEOUT"

typeset runId=''; runId="$(date -u +%Y%m%dT%H%M%SZ)-watch-$$-${RANDOM}"
typeset outDir="${evidenceRoot}/${runId}"
typeset metadataFile="${outDir}/recovery-metadata.json" readyFile="${outDir}/watcher-ready"
typeset -a commonArgArr=(
    --ns "${ns}" --vm "${vm}" --out "${outDir}" --metadata "${metadataFile}" --run-id "${runId}"
    --evidence-mount "${evidenceRoot}" --evidence-volume-kind "${evidenceKind}" --evidence-storage-id "${evidenceId}"
    --snap-class "${snapClass}" --memory-dump-pvc "${memoryPvc}"
)
typeset -a preflightArgArr=("${commonArgArr[@]}") watchArgArr=("${commonArgArr[@]}" --ready-file "${readyFile}")
# The missing default is created only now, after every check above: one level, mode 0700 (umask 077), and
# never through an existing path, so a symlink or file placed there in the meantime stops the run.
if ((isEvidenceMissing)); then
    mkdir -- "${evidenceRoot}" || Die "cannot create the default evidence directory ${evidenceRoot}"
fi
mkdir "${outDir}" || Die "cannot create unique run directory ${outDir}"

# `timeout` runs preflight in its own process group, so a foreground run would hold INT/TERM until preflight ends.
# In the background, a trapped signal interrupts `wait` at once and Cleanup stops preflight through `timeout`.
"${timeoutArr[@]}" "${preflightTimeout}" "${hostDir}/preflight-rhov.sh" "${preflightArgArr[@]}" &
preflightPid=$!
wait "${preflightPid}" || es=$?
preflightPid=''
((es == 0)) || Die "preflight failed with status ${es} (124: BSOD_DET__PREFLIGHT__TIMEOUT expired); see its error above" "${es}"
# One jq call reads both launcher values; an empty or missing value stops the run before any domain or guest call.
typeset launcherTsv='' pod='' dom=''
launcherTsv="$(jq -er '[.launcherPod, .domain] | select(all(type == "string" and . != "")) | @tsv' "${metadataFile}")" ||
    Die "preflight metadata does not name the launcher Pod and domain: ${metadataFile}"
IFS=$'\t' read -r pod dom 0<<< "${launcherTsv}"
# Identity gate before the first exec: the launcher Pod and domain come from the metadata file, so they are checked
# against what the cluster reports for the selected VM, ${ns}/${vm}. The VirtualMachine's UID must control the Running
# VMI of that name, whose UID must control the named Pod, Running; the domain must be <ns>_<vm>, the name KubeVirt gives
# it. A failed read, a missing object or any mismatch stops the run before the domain patch, the domain copy and the
# watcher. This checks the target of those execs; it does not change them. Exec is addressed by Pod name, so a Pod
# replaced under that name after this check is not excluded.
typeset vmUid='' vmiUid=''
[ "${dom}" = "${ns}_${vm}" ] ||
    Die "preflight metadata names the domain '${dom}', not ${ns}_${vm} of the selected VM; the domain was not patched and the watcher not started"
vmUid="$(Oc 30 get vm "${vm}" -o json | jq -er --arg vm "${vm}" '
    select(.kind == "VirtualMachine" and .metadata.name == $vm) | .metadata.uid | strings | select(length > 0)')" ||
    Die "cannot verify the identity of VirtualMachine ${ns}/${vm}; the domain was not patched and the watcher not started"
vmiUid="$(Oc 30 get vmi "${vm}" -o json | jq -er --arg vm "${vm}" --arg owner "${vmUid}" '
    select(.kind == "VirtualMachineInstance" and .metadata.name == $vm and .status.phase == "Running"
        and ([.metadata.ownerReferences[]? | select(.controller == true and .kind == "VirtualMachine"
            and .name == $vm and .uid == $owner)] | length == 1))
    | .metadata.uid | strings | select(length > 0)')" ||
    Die "cannot verify that a Running VMI ${ns}/${vm} is controlled by VirtualMachine ${ns}/${vm} (uid ${vmUid}); the domain was not patched and the watcher not started"
Oc 30 get pod "${pod}" -o json | jq -e --arg pod "${pod}" --arg vm "${vm}" --arg owner "${vmiUid}" '
    select(.kind == "Pod" and .metadata.name == $pod and .status.phase == "Running"
        and ([.metadata.ownerReferences[]? | select(.controller == true and .kind == "VirtualMachineInstance"
            and .name == $vm and .uid == $owner)] | length == 1))' 1> /dev/null ||
    Die "launcher Pod '${pod}' from the preflight metadata is not the Running virt-launcher Pod of VMI ${ns}/${vm} (uid ${vmiUid}); the domain was not patched and the watcher not started"
# The watcher inherits the launcher Pod and domain preflight recorded; its bridge accepts the domain only as <ns>_<vm>,
# which is what preflight records.
export BSOD_DET__POD__NAME="${pod}" BSOD_DET__DOMAIN__NAME="${dom}"

# Best effort: hot-add pvpanic so the BSOD is reported to QEMU instead of a hard reset, and persist
# on_crash=preserve (effective only if KubeVirt keeps that definition).
# shellcheck disable=SC2016 # Expanded by the launcher Pod shell.
Oc 25 exec "${pod}" -- bash -o pipefail -xc '
    es=0
    virsh qemu-monitor-command "${1}" --hmp "device_add pvpanic-pci,id=pvpanic0" || es=1
    { virsh dumpxml "${1}" | sed "s|<on_crash>.*</on_crash>|<on_crash>preserve</on_crash>|" 1> /tmp/dom-patch.xml &&
        virsh define /tmp/dom-patch.xml 1> /dev/null; } || es=1
    rm -f /tmp/dom-patch.xml
    exit "${es}"
' '' "${dom}" || : 'WARN: domain crash-behaviour patch failed (non-fatal, evidence capture may be limited)'

# Pre-crash copies for the evidence package; the VMI spec stays readable even if the launcher Pod fails after the BSOD.
Oc 25 exec "${pod}" -- virsh dumpxml "${dom}" 1> "${outDir}/pre-bsod-domain.xml" || rm -f "${outDir}/pre-bsod-domain.xml"
Oc 10 get "vmi/${vm}" -o json 1> "${outDir}/vmi-spec.json" || rm -f "${outDir}/vmi-spec.json"

# The watcher reads BSOD_DET__TIMEOUT__ARMED before the legacy BSOD_DET__ARMED__TIMEOUT, so the validated deadline goes
# under that name.
BSOD_DET__TIMEOUT__ARMED="${armedTimeout}" bash "${hostDir}/bsod-watcher.sh" "${watchArgArr[@]}" &
watcherPid=$!

# Poll with `read` (no subshell per check) until the watcher publishes this run's ID.
typeset readyId=''
typeset -i readyDeadline=$((SECONDS + readyTimeout))
until [ -s "${readyFile}" ] && read -r readyId 0< "${readyFile}" && [ "${readyId}" = "${runId}" ]; do
    if ! kill -0 "${watcherPid}"; then
        wait "${watcherPid}" || es=$?
        watcherPid=''
        Die "watcher exited (status ${es}) before publishing readiness; inspect ${outDir}" "$((es ? es : 1))"
    fi
    ((SECONDS < readyDeadline)) || Die "watcher readiness timed out after ${readyTimeout}s"
    sleep 1
done

printf '%s: watcher armed for %s/%s (run %s).\n' "${scrName}" "${ns}" "${vm}" "${runId}"
printf '%s: watching passively; nothing is injected. Evidence is captured if the guest crashes within %ss (BSOD_DET__ARMED__TIMEOUT).\n' \
    "${scrName}" "${armedTimeout}"

wait "${watcherPid}" || es=$?
watcherPid=''
((es == 0)) || Die "watcher/recovery pipeline failed with status ${es}; inspect ${outDir}" "${es}"
jq -e --arg run "${runId}" '.ok == true and .runId == $run' "${outDir}/evidence-summary.json" 1> /dev/null ||
    Die 'current-run evidence summary is absent or reports failure'

# The watcher stopped the VM before the offline extraction and never restarts it, so it must still be Stopped.
typeset vmStatus=''
vmStatus="$(Oc 30 get "vm/${vm}" -o jsonpath='{.status.printableStatus}')" ||
    Die "cannot read the status of VM ${ns}/${vm} after extraction"
[ "${vmStatus}" = Stopped ] || Die "VM ${ns}/${vm} is '${vmStatus}' after extraction, expected Stopped"
printf '%s: evidence verified in %s; VM %s/%s left Stopped.\n' "${scrName}" "${outDir}" "${ns}" "${vm}"

true
