#!/usr/bin/env bash
# Fail-closed RHOV preflight validation of a passive run before watcher arming.
# Verifies: local inputs and helpers, evidence storage, cluster permissions, VM/VMI state, storage
# configuration, recovery-image capability and the guest's crash settings.
# Produces the metadata JSON consumed by bsod-watcher.sh and extract--guest-os--crash-info.sh.
# Side effects, only after the args, tools, config and local-inputs phases pass: the run output
# directory is created when missing (only after its placement is validated), and only once it passed the
# run-output checks is it set to mode 0700 and a durability probe file written and removed in it; missing
# evidence and memory-dump PVCs are created; a temporary probe Pod runs (with a small scratch volume for a
# synthetic archive) and is deleted on exit. In the guest, through bridge--host-guest.py only, it
# uploads and runs the read-only validate-crash-settings.ps1 with crash-control.json (C:\Windows\Temp) and runs fixed
# read-only path and dump-inventory checks. No VM lifecycle, registry, page file, agent installation or reboot changes
# (runStrategy must be Manual).
# Phases run in this order and Die names the failing one: args, tools, config, local-inputs,
# evidence-storage, run-output, vm, storage, rbac, recovery-image, guest, metadata.
set -euxo pipefail; shopt -s inherit_errexit
umask 077

typeset srcDir=''; srcDir="$(dirname -- "${BASH_SOURCE[0]}")"
typeset scrName="${BASH_SOURCE[0]##*/}"
typeset appDir="${srcDir}/../../.."
# All configuration: environment defaults overridden by the flags in flagArr; paths are canonicalized in place once validated.
# guestFsImage is the run's one guestfs image: --guestfs-image, else BSOD_DET__GUEST_FS__CTR_IMG, else (resolved in the
# local-inputs phase) the pinned default in src/data/guestfs-image.json. The probe below checks it, the metadata records it
# as recoveryImage and bsod-watcher.sh hands exactly it to the offline extractor. legacyImage is the deprecated
# --recovery-image, which never selects the image (see CheckLegacyImage).
# BSOD_DET__VALIDATE__CRASH_SETTINGS overrides the read-only guest validator path.
# BSOD_DET__CONFIGURE__DUMPS is a deprecated alias kept for existing callers; it must name a copy of
# validate-crash-settings.ps1 (any other file name is refused before anything runs, and the output
# must come from that validator). There is no fallback to the former configuration script.
typeset -A cfgArr=(
    [ns]='' [vm]='' [outDir]='' [metadataFile]='' [runId]='' [diskTarget]=''
    [snapClass]="${BSOD_DET__SNAPSHOT__CLASS:-}" [guestFsImage]="${BSOD_DET__GUEST_FS__CTR_IMG:-}" [legacyImage]=''
    [memoryPvc]="${BSOD_DET__MEMORY__DUMP_PVC:-}" [evidenceRoot]="${BSOD_DET__EVIDENCE__MOUNT:-}"
    [evidenceKind]="${BSOD_EVIDENCE_VOLUME_KIND:-}" [evidenceId]="${BSOD_DET__EVIDENCE__STORAGE_ID:-}"
    [evidenceSize]="${BSOD_DET__EVIDENCE__STORAGE_SIZE:-200Gi}" [minFreeGiB]="${BSOD_DET__EVIDENCE__MIN_FREE_GIB:-20}"
    # Empty unless overridden: FindFile resolves the default in the local-inputs phase.
    [validatorScript]="${BSOD_DET__VALIDATE__CRASH_SETTINGS:-${BSOD_DET__CONFIGURE__DUMPS:-}}"
    [crashControlFile]="${BSOD_DET__CRASH_CONTROL__FILE:-}"
    [guestCtlFile]='C:\Windows\Temp\crash-control.json'
)
typeset -A flagArr=(
    [--ns]=ns [--vm]=vm [--out]=outDir [--metadata]=metadataFile [--run-id]=runId
    [--evidence-mount]=evidenceRoot [--evidence-volume-kind]=evidenceKind [--evidence-storage-id]=evidenceId
    [--snap-class]=snapClass [--guestfs-image]=guestFsImage [--recovery-image]=legacyImage
    [--memory-dump-pvc]=memoryPvc [--disk-target]=diskTarget
)
# Validated facts for the metadata document, keyed by metadata field name; every value is a string.
typeset -A metaArr=()
typeset phase=args probePod='' temporaryDir='' evidenceMount='' mountJson='' mountFs='' key='' item='' verb='' resource=''
# A digest-pinned image reference, the form bsod-runner.sh, bsod-watcher.sh and the extractor accept too.
typeset guestFsImageRe='^[A-Za-z0-9][A-Za-z0-9._/:-]*@sha256:[0-9a-fA-F]{64}$'
typeset -i isProbeCreated=0 isTestMode=0 isEvidencePvcRequired=0 isPingOk=0 i=0 waitSec=120 pingTries=5

function Die () {
    : "preflight-rhov: ERROR: [${phase}] $*"
    false
}
# Prints the path of the one file named $1 in the source directories below, so preflight does not
# hardcode which directory a file lives in (files have moved between them before). A directory that
# does not exist is skipped; no match, or a match in more than one directory, is fatal.
function FindFile () {
    typeset name="${1:?}"; (($#)) && shift
    typeset dir=''
    typeset -a hitArr=()
    for dir in scripts/guest scripts/host scripts/bsod-pipeline data; do
        [[ ! -f "${appDir}/src/${dir}/${name}" ]] || hitArr+=("${appDir}/src/${dir}/${name}")
    done
    case "${#hitArr[@]}" in
      (1) printf '%s\n' "${hitArr[0]}";;
      (0) Die "required file not found under guest/host/bsod-pipeline/data: ${name}";;
      (*) Die "ambiguous file name present in more than one directory: ${name} (${hitArr[*]})";;
    esac
    true
}
function ValidName () {
    typeset value="${1:?}"; (($#)) && shift
    typeset label="${1:?}"; (($#)) && shift
    [[ "${value}" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || Die "${label} '${value}' is not a valid Kubernetes DNS label"
    true
}
# RunTimed — tools without built-in timeout flags (python3, virtctl, findmnt).
# For oc API calls, use oc --request-timeout directly.
function RunTimed () {
    typeset seconds="${1:?}"; (($#)) && shift
    timeout --signal=TERM --kill-after=5 "${seconds}" "$@"
}
# Prints the size in bytes of Kubernetes quantity $1 (such as a PVC's .status.capacity.storage), rounded down to a whole
# byte so that a capacity is never overstated; with `up` as $2, a remaining fraction of a byte rounds up instead, so that a
# requirement is never understated (an empty $2 means `down`; any other $2 returns 1). Accepted forms are those of
# Kubernetes: an optional '+', digits with an
# optional fraction ('5.', '.5' and '1.5' included), then no suffix, a binary suffix (Ki Mi Gi Ti Pi Ei: 1024^1..1024^6),
# a decimal suffix (n u m k M G T P E: 1000^-3..1000^6) or a decimal exponent (e or E with a signed integer). Returns 1
# without output for any other text, a negative value included, and for a value it cannot compute exactly in 64-bit shell
# arithmetic: more than 18 digits once leading zeros and trailing zeros of the fraction are dropped, an exponent of more
# than 4 digits, a fraction of more than 18 digits before a binary suffix, or 2^63 bytes or more.
function QuantityBytes () {
    typeset quantity="${1?}"; (($#)) && shift
    typeset rounding="${1:-down}"; (($#)) && shift
    typeset intPart='' fracPart='' suffix='' expSign='' digits=''
    # 10^18 < 2^63: the largest power of ten, and the most digits, that shell integers hold exactly.
    typeset -i maxPow10=18 exp10=0 exp2=0 scale=1 quotient=0 remainder=0 fraction=0 i=0 up=0 bytes=0
    case "${rounding}" in (down) ;; (up) up=1;; (*) return 1;; esac
    [[ "${quantity}" =~ ^[+]?([0-9]*)([.]([0-9]*))?(Ki|Mi|Gi|Ti|Pi|Ei|[numkMGTPE]|[eE]([-+]?)0*([0-9]{1,4}))?$ ]] || return 1
    intPart="${BASH_REMATCH[1]}" fracPart="${BASH_REMATCH[3]}" suffix="${BASH_REMATCH[4]}" expSign="${BASH_REMATCH[5]}"
    [[ -n "${intPart}${fracPart}" ]] || return 1
    case "${suffix}" in
      ('') ;;
      (Ki) exp2=10;; (Mi) exp2=20;; (Gi) exp2=30;; (Ti) exp2=40;; (Pi) exp2=50;; (Ei) exp2=60;;
      (n) exp10=-9;; (u) exp10=-6;; (m) exp10=-3;; (k) exp10=3;; (M) exp10=6;; (G) exp10=9;; (T) exp10=12;; (P) exp10=15;; (E) exp10=18;;
      (*) exp10="${expSign}10#${BASH_REMATCH[6]}";;
    esac
    # Trailing zeros of the fraction and leading zeros of the digits do not change the value: digits x 10^exp10 x 2^exp2,
    # where exp10 <= 0 whenever exp2 > 0.
    [[ "${fracPart}" =~ ^([0-9]*[1-9])?0*$ ]] || return 1
    fracPart="${BASH_REMATCH[1]}"
    [[ "${intPart}${fracPart}" =~ ^0*([0-9]*)$ ]] || return 1
    digits="${BASH_REMATCH[1]}"
    exp10=$((exp10 - ${#fracPart}))
    [[ -n "${digits}" ]] || { echo 0; return 0; }
    ((${#digits} <= maxPow10)) || return 1
    # At most 18 digits divided by more than 10^18: more than zero and below one byte.
    if ((exp2 == 0 && exp10 < -maxPow10)); then echo "${up}"; return 0; fi
    ((exp10 >= -maxPow10 && exp10 <= maxPow10)) || return 1
    for ((i = 0; i < (exp10 < 0 ? -exp10 : exp10); i++)); do scale=$((scale * 10)); done
    if ((exp2 > 0)); then
        # floor(digits x 2^exp2 / scale): the whole part shifted, plus the fraction's share computed one bit at a time
        # until nothing is left (remainder < scale <= 10^18 keeps every step below 2^63).
        quotient=$((10#${digits} / scale)) remainder=$((10#${digits} % scale))
        ((quotient < (1 << (63 - exp2)))) || return 1
        for ((i = 0; i < exp2 && remainder > 0; i++)); do
            remainder=$((remainder * 2)) fraction=$((fraction * 2))
            ((remainder < scale)) || { remainder=$((remainder - scale)); fraction=$((fraction + 1)); }
        done
        bytes=$(((quotient << exp2) + (fraction << (exp2 - i))))
        # A remainder left after exp2 steps is a fraction of a byte; rounding it up must not pass 2^63 - 1.
        if ((up && remainder > 0)); then ((bytes < 0x7fffffffffffffff)) || return 1; bytes=$((bytes + 1)); fi
        echo "${bytes}"
    elif ((exp10 >= 0)); then
        ((10#${digits} <= 0x7fffffffffffffff / scale)) || return 1
        echo "$((10#${digits} * scale))"
    else
        # Below 10^18, so rounding up cannot pass 2^63 - 1.
        bytes=$((10#${digits} / scale))
        if ((up && 10#${digits} % scale > 0)); then bytes=$((bytes + 1)); fi
        echo "${bytes}"
    fi
    true
}
function Cleanup () {
    ((isProbeCreated == 0)) || oc --request-timeout=20s delete pod "${probePod}" -n "${cfgArr[ns]}" --ignore-not-found --wait=true --timeout=15s 1> /dev/null || true
    isProbeCreated=0
    [ -z "${temporaryDir}" ] || rm -rf "${temporaryDir}"
    true
}
# Polls .status.phase of a resource in namespace cfgArr[ns] for up to waitSec seconds; the named state variable moves
# Waiting -> Done (wanted phase reached) | Failed (failure phase reached) | TimedOut (deadline passed).
# Polling stays in the calling shell (no command substitution), so the INT/TERM traps also end it.
function AwaitPhase () {
    typeset -n stateRef="${1:?}"; (($#)) && shift
    typeset kind="${1:?}"; (($#)) && shift
    typeset name="${1:?}"; (($#)) && shift
    typeset donePhase="${1:?}"; (($#)) && shift
    typeset failPhase="${1?}"; (($#)) && shift
    typeset -i interval="${1:?}"; (($#)) && shift
    typeset current='' deadline=$((SECONDS + waitSec))
    stateRef=Waiting
    while [[ "${stateRef}" == Waiting ]]; do
        if ((SECONDS >= deadline)); then stateRef=TimedOut; break; fi
        current="$(oc --request-timeout=30s get "${kind}" "${name}" -n "${cfgArr[ns]}" -o jsonpath='{.status.phase}' || true)"
        if [[ "${current}" == "${donePhase}" ]]; then stateRef=Done
        elif [[ -n "${failPhase}" && "${current}" == "${failPhase}" ]]; then stateRef=Failed
        else : "waiting for ${kind} ${name} (current phase: ${current})"; sleep "${interval}"
        fi
    done
    true
}
# In namespace cfgArr[ns], only a PVC reported NotFound is created (Filesystem, ReadWriteOnce, given storage class and size)
# and must bind within waitSec seconds; other read errors fail. The PVC must then be Bound and in Filesystem volume mode.
# WaitForFirstConsumer storage classes are handled by creating a temporary consumer Pod to trigger binding.
# An existing Pending PVC with a WaitForFirstConsumer storage class also gets a consumer (e.g. a previous run created
# the PVC but the consumer Pod was denied before the PVC could bind); already Bound PVCs are left unchanged.
# With a fifth argument above 0 (a byte count; the memory-dump PVC only), the Bound PVC's .status.capacity.storage, created
# or existing, must also be at least that size; a missing, unreadable or smaller capacity fails. Its .spec.accessModes must
# not include ReadOnlyMany, which KubeVirt refuses for a memory dump (as it does Block mode); a value that is not a list
# of names fails too. Nothing is resized, replaced or deleted.
function EnsurePVC () {
    typeset label="${1:?}"; (($#)) && shift
    typeset pvc="${1:?}"; (($#)) && shift
    typeset storageClass="${1:?}"; (($#)) && shift
    typeset size="${1:?}"; (($#)) && shift
    typeset -i minBytes="${1:-0}"; (($#)) && shift
    typeset pvcJson='' bindState='' bindingMode='' capacity=''
    typeset -i capacityBytes=0
    pvcJson="$(oc --request-timeout=30s get pvc "${pvc}" -n "${cfgArr[ns]}" -o json --ignore-not-found)" || Die "cannot read ${label} PVC ${cfgArr[ns]}/${pvc}"
    [[ -n "${pvcJson}" ]] || {
        jq -n --arg name "${pvc}" --arg ns "${cfgArr[ns]}" --arg sc "${storageClass}" --arg size "${size}" \
          '{apiVersion:"v1",kind:"PersistentVolumeClaim",metadata:{name:$name,namespace:$ns},spec:{accessModes:["ReadWriteOnce"],storageClassName:$sc,resources:{requests:{storage:$size}},volumeMode:"Filesystem"}}' |
          oc --request-timeout=30s apply -f - 1> /dev/null || Die "failed to create ${label} PVC ${pvc}"
        # WaitForFirstConsumer storage classes need a temporary consumer Pod to trigger PVC binding.
        bindingMode="$(oc --request-timeout=30s get storageclass "${storageClass}" -o jsonpath='{.volumeBindingMode}' 2>/dev/null || true)"
        typeset bindConsumer=''
        if [[ "${bindingMode}" == WaitForFirstConsumer ]]; then
            bindConsumer="bsod-bind-${pvc}-$$"
            bindConsumer="${bindConsumer:0:63}"; bindConsumer="${bindConsumer%-}"
            jq -n --arg name "${bindConsumer}" --arg ns "${cfgArr[ns]}" --arg pvc "${pvc}" \
              '{apiVersion:"v1",kind:"Pod",metadata:{name:$name,namespace:$ns},spec:{restartPolicy:"Never",terminationGracePeriodSeconds:0,containers:[{name:"bind",image:"registry.access.redhat.com/ubi9/ubi-minimal:latest",command:["sleep","5"],volumeMounts:[{name:"vol",mountPath:"/mnt"}]}],volumes:[{name:"vol",persistentVolumeClaim:{claimName:$pvc}}]}}' |
              oc --request-timeout=30s apply -f - 1> /dev/null || Die "failed to create bind consumer Pod for ${label} PVC ${pvc}"
        fi
        AwaitPhase bindState pvc "${pvc}" Bound '' 5
        # Clean up the temporary consumer Pod regardless of binding outcome.
        if [[ -n "${bindConsumer}" ]]; then
            oc --request-timeout=30s delete pod "${bindConsumer}" -n "${cfgArr[ns]}" --ignore-not-found --wait=false 1>/dev/null 2>&1 || true
        fi
        [[ "${bindState}" == Done ]] || Die "${label} PVC ${pvc} failed to bind within ${waitSec} seconds"
        pvcJson="$(oc --request-timeout=30s get pvc "${pvc}" -n "${cfgArr[ns]}" -o json)" || Die "cannot read ${label} PVC ${cfgArr[ns]}/${pvc}"
    }
    # An existing Pending PVC with a WaitForFirstConsumer storage class needs a consumer to trigger binding
    # (e.g. a previous run created it but the consumer Pod was denied before it could bind).
    # Read the PVC's own storage class — it may differ from the guest disk's storage class passed to this function.
    if jq -e '.status.phase == "Pending"' <<<"${pvcJson}" 1>/dev/null 2>&1; then
        typeset pvcStorageClass=''
        pvcStorageClass="$(jq -r '.spec.storageClassName // empty' <<<"${pvcJson}")"
        bindingMode="$(oc --request-timeout=30s get storageclass "${pvcStorageClass}" -o jsonpath='{.volumeBindingMode}' 2>/dev/null || true)"
        if [[ "${bindingMode}" == WaitForFirstConsumer ]]; then
            typeset bindConsumer="bsod-bind-${pvc}-$$"
            bindConsumer="${bindConsumer:0:63}"; bindConsumer="${bindConsumer%-}"
            jq -n --arg name "${bindConsumer}" --arg ns "${cfgArr[ns]}" --arg pvc "${pvc}" \
              '{apiVersion:"v1",kind:"Pod",metadata:{name:$name,namespace:$ns},spec:{restartPolicy:"Never",terminationGracePeriodSeconds:0,containers:[{name:"bind",image:"registry.access.redhat.com/ubi9/ubi-minimal:latest",command:["sleep","5"],volumeMounts:[{name:"vol",mountPath:"/mnt"}]}],volumes:[{name:"vol",persistentVolumeClaim:{claimName:$pvc}}]}}' |
              oc --request-timeout=30s apply -f - 1> /dev/null || Die "failed to create bind consumer Pod for ${label} PVC ${pvc}"
            AwaitPhase bindState pvc "${pvc}" Bound '' 5
            oc --request-timeout=30s delete pod "${bindConsumer}" -n "${cfgArr[ns]}" --ignore-not-found --wait=false 1>/dev/null 2>&1 || true
            [[ "${bindState}" == Done ]] || Die "${label} PVC ${pvc} failed to bind within ${waitSec} seconds"
            pvcJson="$(oc --request-timeout=30s get pvc "${pvc}" -n "${cfgArr[ns]}" -o json)" || Die "cannot read ${label} PVC ${cfgArr[ns]}/${pvc}"
        fi
    fi
    jq -e '.status.phase == "Bound" and (.spec.volumeMode // "Filesystem") == "Filesystem"' <<<"${pvcJson}" 1> /dev/null || Die "${label} PVC must be Bound and Filesystem mode"
    if ((minBytes > 0)); then
        jq -e '(.spec.accessModes // []) | type == "array" and all(.[]; type == "string") and
            (any(.[]; . == "ReadOnlyMany") | not)' <<<"${pvcJson}" 1> /dev/null ||
            Die "${label} PVC ${pvc} access modes $(jq -c '.spec.accessModes' <<<"${pvcJson}") include ReadOnlyMany or are not a list of names; KubeVirt refuses a memory dump to a ReadOnlyMany claim, and preflight does not change it: use a ReadWriteOnce or ReadWriteMany PVC"
        capacity="$(jq -er '.status.capacity.storage | strings' <<<"${pvcJson}")" ||
            Die "${label} PVC ${pvc} reports no .status.capacity.storage string, so it cannot be checked against the required ${minBytes} bytes"
        capacityBytes="$(QuantityBytes "${capacity}")" ||
            Die "${label} PVC ${pvc} capacity '${capacity}' is not a Kubernetes quantity preflight can read exactly (64-bit), so it cannot be checked against the required ${minBytes} bytes"
        ((capacityBytes >= minBytes)) ||
            Die "${label} PVC ${pvc} capacity ${capacity} (${capacityBytes} bytes) is below the required ${minBytes} bytes; preflight does not resize or replace it: expand it or use a larger PVC"
    fi
    true
}
# A legacy image setting NAME (VALUE; empty counts as unset) never selects the guestfs image: HINT says what it meant
# instead, so taking it for the image would change its meaning, and ignoring it would hide it. It is accepted, with a
# deprecation warning, only when the given image (--guestfs-image or BSOD_DET__GUEST_FS__CTR_IMG) is the same; any other
# value stops preflight. Each refusal returns 1 too, so a conditional caller cannot go on past it.
function CheckLegacyImage () {
    typeset name="${1:?}"; (($#)) && shift
    typeset value="${1?}"; (($#)) && shift
    typeset hint="${1:?}"; (($#)) && shift
    [[ -n "${value}" ]] || return 0
    if [[ -z "${cfgArr[guestFsImage]}" ]]; then
        Die "${name} is deprecated and no longer selects an image (${hint}), so it is not used as the guestfs image, got: ${value}; give the digest-pinned image to probe and to extract with as --guestfs-image or BSOD_DET__GUEST_FS__CTR_IMG, or drop ${name} for the pinned default"
        return 1
    fi
    if [[ "${value}" != "${cfgArr[guestFsImage]}" ]]; then
        Die "${name} ${value} differs from the guestfs image ${cfgArr[guestFsImage]} (--guestfs-image or BSOD_DET__GUEST_FS__CTR_IMG): ${name} is deprecated and no longer selects an image (${hint}), and the probe and the offline extraction use one image; drop ${name}"
        return 1
    fi
    : "preflight-rhov: WARN: ${name} is deprecated and no longer selects an image; it names the same image as --guestfs-image or BSOD_DET__GUEST_FS__CTR_IMG, so it is accepted; drop it"
    true
}
# Self access review of VERB on RESOURCE in namespace cfgArr[ns]; nothing is granted. Only exactly `yes` with exit status
# 0 passes. A `no` (`oc auth can-i` prints it, optionally as `no - <reason>`, and exits 1) stops preflight as a denial;
# any other result (an API or connection error without an answer, a timeout, any other output) stops it as a failed check,
# never as permission. oc's own error output is left on stderr. Call it as a plain command: it ends with `return 1`, so even
# in a conditional context, where errexit does not stop the script inside it, it never reports access it did not get.
function RequireAccess () {
    typeset verb="${1:?}"; (($#)) && shift
    typeset resource="${1:?}"; (($#)) && shift
    typeset purpose="${1:?}"; (($#)) && shift
    typeset answer=''
    typeset -i es=0
    answer="$(oc --request-timeout=30s auth can-i "${verb}" "${resource}" -n "${cfgArr[ns]}")" || es=$?
    if ((es == 0)) && [[ "${answer}" == yes ]]; then return 0; fi
    [[ "${answer}" != no && "${answer}" != 'no - '* ]] ||
        Die "RBAC denies ${verb} on ${resource} in namespace ${cfgArr[ns]} (${purpose})"
    Die "cannot check ${verb} on ${resource} in namespace ${cfgArr[ns]}: oc auth can-i exited ${es} without a plain yes or no (answer: ${answer:-<none>}) (${purpose}); the run stops rather than assume access"
    return 1
}
# CheckOnEvidenceMount PATH WHAT: without the identity marker, findmnt must report for PATH the mount the evidence-storage
# phase validated (evidenceMount: the same target and MAJ:MIN), so neither another filesystem mounted there nor what the
# path reaches once the evidence mount went away passes; WHAT names PATH in the refusal. In test mode evidenceMount is
# synthetic and nothing is checked. Call it as a plain command: it ends with `return 1` after a refusal.
function CheckOnEvidenceMount () {
    typeset path="${1:?}"; (($#)) && shift
    typeset what="${1:?}"; (($#)) && shift
    typeset pathMount='' found='' validated=''
    ((isTestMode == 0)) || return 0
    validated="$(jq -r '"\(.target) (\(.device))"' <<<"${evidenceMount}")"
    pathMount="$(RunTimed 10 findmnt -J -b -T "${path}" -o TARGET,MAJ:MIN)" || { Die "cannot inspect the mount of ${what}: ${path}"; return 1; }
    found="$(jq -r '.filesystems[0] | "\(.target) (\(.["maj:min"]))"' <<<"${pathMount}")" || found='<unreadable>'
    [[ "${found}" == "${validated}" ]] || { Die "${what} ${path} is not on the validated evidence mount ${validated} (findmnt reports ${found})"; return 1; }
    true
}
trap Cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

while (($#)); do
    case "${1}" in
      (-h|--help)
        echo "usage: ${scrName} --ns NS --vm VM --out RUN_DIR --metadata FILE --run-id ID --evidence-mount MOUNT --evidence-volume-kind pvc|network|csi --evidence-storage-id ID --snap-class CLASS [--guestfs-image IMAGE@sha256:DIGEST] --memory-dump-pvc PVC [--disk-target vda]"
        exit 0
        ;;
      (*)
        [[ -n "${1}" && -n "${flagArr[${1}]:-}" ]] || Die "unknown argument: ${1}"  # -n first: an empty subscript is an error
        cfgArr[${flagArr[${1}]}]="${2:?}"; shift 2
        ;;
    esac
done
[[ -z "${BSOD_DET__GUEST_AGENT__BIN:-}" ]] ||
    Die 'BSOD_DET__GUEST_AGENT__BIN is not supported: every guest call uses bridge--host-guest.py; unset it'

phase=tools
for item in oc virtctl jq python3 sha256sum findmnt timeout realpath stat sync; do command -v "${item}" 1> /dev/null || Die "required local tool '${item}' is not installed"; done

phase=config
for key in ns vm outDir metadataFile runId; do
    [[ -n "${cfgArr[${key}]}" ]] || Die '--ns, --vm, --out, --metadata, and --run-id are required'
done
# Checked in order: <cfgArr key> <ERE the value must match; '.' means non-empty> <failure message>.
# An empty validatorScript is resolved by name in the local-inputs phase.
typeset -a cfgRuleArr=(
    runId           '^[a-zA-Z0-9][a-zA-Z0-9._-]{5,80}$'      "run ID '${cfgArr[runId]}' is invalid"
    snapClass       .                                        'snapshot class is required'
    guestFsImage    "^$|${guestFsImageRe}"                   "--guestfs-image or BSOD_DET__GUEST_FS__CTR_IMG must be digest-pinned as IMAGE[:TAG]@sha256:<64 hex digits>, or both unset for the pinned default, got: ${cfgArr[guestFsImage]}"
    memoryPvc       .                                        'a dedicated KubeVirt memory-dump PVC is required'
    evidenceKind    '^(pvc|network|csi)$'                    'evidence volume kind must explicitly be pvc, network, or csi'
    evidenceId      '^[A-Za-z0-9][A-Za-z0-9._:/-]+$'         'evidence storage ID is required and must be stable'
    minFreeGiB      '^(0|[1-9][0-9]{0,5})$'                  "BSOD_DET__EVIDENCE__MIN_FREE_GIB '${cfgArr[minFreeGiB]}' must be a whole number of GiB (0-999999)"
    validatorScript '^$|(^|/)validate-crash-settings\.ps1$'  "refusing to run ${cfgArr[validatorScript]}: the guest validator must be validate-crash-settings.ps1"
)
for ((i = 0; i < ${#cfgRuleArr[@]}; i += 3)); do
    [[ "${cfgArr[${cfgRuleArr[i]}]}" =~ ${cfgRuleArr[i + 1]} ]] || Die "${cfgRuleArr[i + 2]}"
done
for item in ns:namespace vm:VM snapClass:snapshot-class memoryPvc:memory-dump-PVC; do ValidName "${cfgArr[${item%%:*}]}" "${item#*:}"; done
# bsod-watcher.sh refuses a BSOD_DET__GUEST_FS__CTR_IMG that differs from the recorded image, so refuse it here first.
[[ -z "${BSOD_DET__GUEST_FS__CTR_IMG:-}" || "${cfgArr[guestFsImage]}" == "${BSOD_DET__GUEST_FS__CTR_IMG}" ]] ||
    Die "--guestfs-image ${cfgArr[guestFsImage]} differs from BSOD_DET__GUEST_FS__CTR_IMG ${BSOD_DET__GUEST_FS__CTR_IMG}: the probe and the offline extraction use one image; give one of them or the same value"
CheckLegacyImage --recovery-image "${cfgArr[legacyImage]}" 'it named only the image preflight probed, never the one the offline extraction ran'
CheckLegacyImage BSOD_DET__RECOVERY__IMAGE "${BSOD_DET__RECOVERY__IMAGE:-}" 'it named only the image preflight probed, never the one the offline extraction ran'
CheckLegacyImage BSOD_DET__GUESTFS__NTFS_IMAGE "${BSOD_DET__GUESTFS__NTFS_IMAGE:-}" 'the offline extraction no longer reads it'
[[ -n "${BSOD_DET__CONFIGURE__DUMPS:-}" && -z "${BSOD_DET__VALIDATE__CRASH_SETTINGS:-}" ]] && : 'preflight-rhov: WARN: BSOD_DET__CONFIGURE__DUMPS is deprecated; set BSOD_DET__VALIDATE__CRASH_SETTINGS instead'

phase=local-inputs
[[ -d "${srcDir}" && -r "${srcDir}" && -x "${srcDir}" ]] || Die "host scripts directory not accessible: ${srcDir}"
# bsod-watcher.sh runs the extractor and collect-host-signals.sh from this directory after a crash, and
# reliability.py through python3; preflight runs reliability.py itself and bridge--host-guest.py (found by name below).
# Checking them here stops a run before arming instead of losing the evidence of a crash it cannot process.
for item in extract--guest-os--crash-info.sh collect-host-signals.sh; do
    [[ -f "${srcDir}/${item}" && -x "${srcDir}/${item}" ]] || Die "watcher helper is missing or not executable: ${srcDir}/${item}"
done
[[ -f "${srcDir}/reliability.py" && -r "${srcDir}/reliability.py" ]] ||
    Die "watcher helper is missing or not readable: ${srcDir}/reliability.py"
# Files preflight reads or runs itself are found by name. Each is a separate assignment, so a FindFile
# failure stops the script here (a failure inside a declaration or a command argument would not).
[[ -n "${cfgArr[validatorScript]}" ]] || cfgArr[validatorScript]="$(FindFile validate-crash-settings.ps1)"
[[ -n "${cfgArr[crashControlFile]}" ]] || cfgArr[crashControlFile]="$(FindFile crash-control.json)"
[[ -r "${cfgArr[validatorScript]}" && -r "${cfgArr[crashControlFile]}" ]] || Die 'guest validation inputs are missing'
typeset reliabilityPy=''; reliabilityPy="$(FindFile reliability.py)"
# Without an explicit image, the pinned default the extractor falls back to as well.
if [[ -z "${cfgArr[guestFsImage]}" ]]; then
    typeset guestFsImageFile=''; guestFsImageFile="$(FindFile guestfs-image.json)"
    cfgArr[guestFsImage]="$(jq -er '.image | strings' "${guestFsImageFile}")" || Die "cannot read the default guestfs image from ${guestFsImageFile}"
    [[ "${cfgArr[guestFsImage]}" =~ ${guestFsImageRe} ]] || Die "the default guestfs image in ${guestFsImageFile} is not digest-pinned: ${cfgArr[guestFsImage]}"
fi
# Every guest call is a fixed read-only command (agent ping, crash-settings validation, guest paths, pre-crash dump
# inventory) sent through bridge--host-guest.py, which targets only the exported Pod and <ns>_<vm> domain. Its psfile
# adds no execution-policy override, so a guest policy that blocks the validator stops the run.
typeset bridgePy=''; bridgePy="$(FindFile bridge--host-guest.py)"
[[ -r "${bridgePy}" ]] || Die "guest bridge is not readable: ${bridgePy}"
# The bridge also reads BSOD_DET__NS; dropping an inherited value keeps it on the namespace preflight exports.
typeset -a checkAgentArr=(env -u BSOD_DET__NS python3 "${bridgePy}")
typeset policyHint=' (passive run: the guest execution policy applies, nothing is bypassed; a refusal shows above)'
for item in get download; do
    RunTimed 10 virtctl memory-dump "${item}" --help 1> /dev/null || Die "virtctl does not provide memory-dump ${item}"
done

phase=evidence-storage
# evidenceRoot no longer has to be a dedicated, pre-mounted filesystem (no privileged one-time
# `mount` required): a plain directory is enough, as long as it has enough free space. Preflight only
# checks it and never creates it: the callers (bsod-runner.sh, bsod-watcher.sh) create the
# run directory inside it before invoking preflight. `findmnt -T` (the mount that contains any path)
# replaces `-M` (exact mount point only), so the filesystem type and free space of whatever backs the
# path are still known without requiring evidenceRoot itself to be that mount's exact target.
[[ -d "${cfgArr[evidenceRoot]}" && ! -L "${cfgArr[evidenceRoot]}" ]] || Die "evidence directory must already exist and not be a symlink: ${cfgArr[evidenceRoot]}"
cfgArr[evidenceRoot]="$(realpath -e "${cfgArr[evidenceRoot]}")"
# The device of the evidence directory, read once while it is validated here: the run-output phase compares the run
# directory with this record, not with a later lookup by path.
typeset evidenceDevice=''
evidenceDevice="$(stat -L -c '%d' -- "${cfgArr[evidenceRoot]}")" || Die "cannot read the device of the evidence directory: ${cfgArr[evidenceRoot]}"
typeset identityMarker="${cfgArr[evidenceRoot]}/.bsod-storage-identity"
if [[ -f "${identityMarker}" && ! -L "${identityMarker}" && "$(<"${identityMarker}")" == "${cfgArr[evidenceId]}" ]]; then
    : 'preflight-rhov: evidence storage validated (identity marker present, test mode)'
    isTestMode=1
fi
# The filesystem record is kept as jq-validated JSON; it becomes the metadata evidenceMount object
# (schema unchanged: target/source/fsType/device).
if ((isTestMode)); then
    evidenceMount="$(jq -cn --arg target "${cfgArr[evidenceRoot]}" '{target:$target,source:"test-volume",fsType:"ext4",device:"test-device"}')"
else
    mountJson="$(RunTimed 10 findmnt -J -b -T "${cfgArr[evidenceRoot]}" -o TARGET,SOURCE,FSTYPE,MAJ:MIN,AVAIL)" || Die "${cfgArr[evidenceRoot]} is not on a known filesystem"
    evidenceMount="$(jq -ce '.filesystems[0] | {target,source,fsType:.fstype,device:.["maj:min"]} | select(all(.[]; type == "string"))' <<<"${mountJson}")" || Die 'findmnt returned an incomplete filesystem record'
    mountFs="$(jq -r .fsType <<<"${evidenceMount}")"
    case "${mountFs}" in (overlay|tmpfs|ramfs|rootfs) Die "ephemeral evidence filesystem is forbidden: ${mountFs}";; esac
    # Evidence must sit on a distinct mount, not the root filesystem; test-mode is the only exception.
    typeset mountTarget=''; mountTarget="$(jq -r .target <<<"${evidenceMount}")"
    [[ "${mountTarget}" != / ]] || Die "evidence directory ${cfgArr[evidenceRoot]} is on the root filesystem (/); use a dedicated mount or set a .bsod-storage-identity marker for test mode"
    [[ "${cfgArr[evidenceKind]}" != network || "${mountFs}" =~ ^(nfs|nfs4|cifs|ceph|glusterfs|fuse\..+)$ ]] || Die "network evidence kind requires a network filesystem, got ${mountFs}"
    # Memory dumps alone can exceed 16GiB; guard against a plain (non-dedicated) directory running
    # out of room mid-run. Override with BSOD_DET__EVIDENCE__MIN_FREE_GIB (validated in config) if the default is wrong.
    typeset availBytes=''; availBytes="$(jq -r '.filesystems[0].avail // empty' <<<"${mountJson}")"
    typeset -i minFreeBytes=$((cfgArr[minFreeGiB] * 1024 * 1024 * 1024))
    [[ "${availBytes}" =~ ^[0-9]+$ ]] || Die "findmnt did not report free space for ${cfgArr[evidenceRoot]}"
    ((availBytes >= minFreeBytes)) || Die "insufficient free space at evidence root ${cfgArr[evidenceRoot]}: ${availBytes} bytes available, need >= ${minFreeBytes} bytes (override with BSOD_DET__EVIDENCE__MIN_FREE_GIB)"
fi
# Fast-fail on bad evidence PVC name before contacting cluster further. Its existence check and
# auto-creation happen later, once storageClass is known from the guest disk.
[[ "${isTestMode}" -eq 0 || "${cfgArr[evidenceKind]}" != network ]] && isEvidencePvcRequired=1
((isEvidencePvcRequired == 0)) || ValidName "${cfgArr[evidenceId]}" evidence-PVC

phase=run-output
# Placement is validated on the resolved path before anything is created, so a rejected --out leaves
# nothing behind. Only the last component can be missing: its parent must be the evidence root.
cfgArr[outDir]="$(realpath -m "${cfgArr[outDir]}")"; cfgArr[metadataFile]="$(realpath -m "${cfgArr[metadataFile]}")"
[[ "${cfgArr[outDir]}" == "${cfgArr[evidenceRoot]}/"* && "$(dirname "${cfgArr[outDir]}")" == "${cfgArr[evidenceRoot]}" ]] || Die 'run output must be one unique direct child of the validated evidence mount'
[[ "$(basename "${cfgArr[outDir]}")" == "${cfgArr[runId]}" ]] || Die 'run output basename must equal the run ID'
# The run directory is bound to the evidence directory the evidence-storage phase validated before preflight creates,
# changes or writes anything in it. A missing run directory is created only while the evidence directory is still on the
# device recorded for it and, without the identity marker, on the validated mount (CheckOnEvidenceMount); it gets mode 0700
# from the umask. Callers such as bsod-runner.sh and bsod-watcher.sh create it before preflight runs. Then, before the mode
# change and the durability probe, the run directory must be a directory on that device, on the validated mount (no other
# filesystem mounted at it), and empty. A run directory refused by these checks is left as it was; one that preflight
# created for this run stays, empty. Its identity, the device and inode numbers `stat -L -c %d:%i` reports, is recorded
# as outputDirIdentity: bsod-watcher.sh and the offline extractor write the extraction archive only while the output
# directory is still this directory. These are checks, not a lock: the identity is read again after the mode change and
# the probe, so a directory replaced in between is refused then, after those changes; this narrows the window but does
# not make the checks and the later writes atomic.
if [[ ! -e "${cfgArr[outDir]}" ]]; then
    [[ "$(stat -L -c '%d' -- "${cfgArr[evidenceRoot]}")" == "${evidenceDevice}" ]] ||
        Die "evidence directory ${cfgArr[evidenceRoot]} is no longer on the device validated before (${evidenceDevice}); the run output is not created"
    CheckOnEvidenceMount "${cfgArr[evidenceRoot]}" 'evidence directory'
    mkdir -- "${cfgArr[outDir]}" || Die "cannot create the run output: ${cfgArr[outDir]}"
fi
[[ -d "${cfgArr[outDir]}" && ! -L "${cfgArr[outDir]}" ]] || Die "run output is not a directory: ${cfgArr[outDir]}"
typeset outDirIdentity='' entry=''
outDirIdentity="$(stat -L -c '%d:%i' -- "${cfgArr[outDir]}")" || Die "cannot read the identity of the run output: ${cfgArr[outDir]}"
[[ "${outDirIdentity}" =~ ^[0-9]+:[0-9]+$ && "${outDirIdentity%%:*}" == "${evidenceDevice}" ]] ||
    Die "run output ${cfgArr[outDir]} is not on the validated evidence filesystem (identity ${outDirIdentity}, evidence device ${evidenceDevice})"
CheckOnEvidenceMount "${cfgArr[outDir]}" 'run output'
entry="$(find "${cfgArr[outDir]}" -mindepth 1 -maxdepth 1 -print -quit)" || Die "cannot list the run output: ${cfgArr[outDir]}"
[[ -z "${entry}" ]] || Die "run output is not empty: ${cfgArr[outDir]}"
chmod 0700 "${cfgArr[outDir]}"
typeset probe=''; probe="$(mktemp "${cfgArr[outDir]}/.write-probe.XXXXXX")"; printf 'durability-probe\n' > "${probe}"; sync "${probe}"; rm -f "${probe}"
[[ "$(stat -L -c '%d:%i' -- "${cfgArr[outDir]}")" == "${outDirIdentity}" ]] ||
    Die "run output ${cfgArr[outDir]} is no longer the directory preflight checked (identity ${outDirIdentity}); start a fresh run"

phase=vm
temporaryDir="$(mktemp -d "${TMPDIR:-/tmp}/bsod-preflight.XXXXXX")"
typeset vmFile="${temporaryDir}/vm.json" vmiFile="${temporaryDir}/vmi.json" xmlFile="${temporaryDir}/domain.xml"
# runStrategy must be Manual — preflight must not patch it.
oc --request-timeout=30s get vm "${cfgArr[vm]}" -n "${cfgArr[ns]}" -o json > "${vmFile}" || Die "cannot read VirtualMachine ${cfgArr[ns]}/${cfgArr[vm]}"
jq -e '.spec.runStrategy == "Manual"' "${vmFile}" 1> /dev/null || Die 'VM runStrategy must be Manual; preflight will not patch it'
oc --request-timeout=30s get vmi "${cfgArr[vm]}" -n "${cfgArr[ns]}" -o json > "${vmiFile}" || Die "running VMI ${cfgArr[ns]}/${cfgArr[vm]} is required"
jq -e '.status.phase == "Running"' "${vmiFile}" 1> /dev/null || Die 'VMI phase must be Running'
metaArr[node]="$(jq -r '.status.nodeName // ""' "${vmiFile}")"
metaArr[launcherPod]="$(oc --request-timeout=30s get pod -n "${cfgArr[ns]}" -l "kubevirt.io/vm=${cfgArr[vm]}" -o json |
  jq -er '[.items[] | select(.status.phase == "Running") | .metadata.name] | select(length == 1) | .[0]')" || Die 'exactly one running virt-launcher pod is required'
metaArr[domain]="${cfgArr[ns]}_${cfgArr[vm]}"
oc --request-timeout=30s exec -n "${cfgArr[ns]}" "${metaArr[launcherPod]}" -- virsh dumpxml "${metaArr[domain]}" > "${xmlFile}" || Die 'cannot read libvirt domain XML for disk/PVC correlation'
typeset -a mapArgArr=(--vmi-json "${vmiFile}" --domain-xml "${xmlFile}"); [[ -z "${cfgArr[diskTarget]}" ]] || mapArgArr+=(--target "${cfgArr[diskTarget]}")
typeset mapping=''; mapping="$(RunTimed 15 python3 "${reliabilityPy}" map-disk "${mapArgArr[@]}")" || Die 'selected libvirt target does not map uniquely to a VMI PVC/DataVolume'
for key in guestPvc diskTarget diskName; do
    metaArr[${key}]="$(jq -er --arg key "${key}" '.[$key] | strings' <<<"${mapping}")" || Die "disk mapping has no ${key}"
done
ValidName "${metaArr[guestPvc]}" guest-PVC
typeset pvcJson=''; pvcJson="$(oc --request-timeout=30s get pvc "${metaArr[guestPvc]}" -n "${cfgArr[ns]}" -o json)" || Die "cannot read guest PVC ${metaArr[guestPvc]}"
jq -e '.spec | .volumeMode == "Block" and ([.storageClassName, .resources.requests.storage] | all(type == "string" and length > 0))' <<<"${pvcJson}" 1> /dev/null || Die 'snapshot recovery requires a Block-mode guest PVC with storage class and requested size'
metaArr[storageClass]="$(jq -r .spec.storageClassName <<<"${pvcJson}")"
metaArr[storageSize]="$(jq -r .spec.resources.requests.storage <<<"${pvcJson}")"
metaArr[volumeMode]="$(jq -r .spec.volumeMode <<<"${pvcJson}")"

phase=storage
# Memory-dump PVC must be large enough for VMI memory plus filesystem overhead; guest disk size is irrelevant.
# The memory of the running VMI, read above: KubeVirt checks the claim against the VMI's memory request when the dump is
# requested, and the VM template can differ from the running VMI (an edit that waits for a restart), so it is not used.
typeset vmMemory=''
vmMemory="$(jq -r '.spec.domain.resources.requests.memory // .spec.domain.memory.guest // empty' "${vmiFile}")" || true
[[ -n "${vmMemory}" ]] || Die 'cannot determine VM memory from the running VMI (need .spec.domain.resources.requests.memory or .spec.domain.memory.guest)'
# KubeVirt requires memory-dump PVC capacity >= VMI memory × ~1.5 (ELF headers + filesystem overhead).
# The VMI memory is read exactly as a Kubernetes quantity, with the same QuantityBytes as the PVC capacity it is compared
# with (decimal suffixes are powers of 1000: 2G is 2000000000 bytes, 2Gi 2147483648); a 50% overhead factor covers dump
# and FS metadata, rounded up. A fraction of a byte rounds the memory up (`up`), so a fractional memory never understates
# the minimum (it can overstate it by one byte); the capacity it is compared with is rounded down. The memory's whole
# bytes (rounded down) must be positive, so a memory below one byte is refused as zero.
typeset -i vmMemoryBytes=0 vmMemoryWholeBytes=0
vmMemoryBytes="$(QuantityBytes "${vmMemory}" up)" ||
    Die "cannot parse VM memory value: ${vmMemory} (not a Kubernetes quantity preflight can read exactly)"
vmMemoryWholeBytes="$(QuantityBytes "${vmMemory}")" ||
    Die "cannot parse VM memory value: ${vmMemory} (not a Kubernetes quantity preflight can read exactly)"
# Checked before the arithmetic: a zero memory, or one for which 3 × memory + 1 would pass 2^63 - 1, would let any
# capacity pass; a positive memory below one byte (no whole byte) is refused with the zero memory.
((vmMemoryWholeBytes > 0 && vmMemoryBytes <= (0x7fffffffffffffff - 1) / 3)) ||
    Die "VM memory ${vmMemory} (read as ${vmMemoryWholeBytes} bytes) is zero or too large to derive the memory-dump PVC minimum"
typeset -i memDumpMinBytes=$(( (vmMemoryBytes * 3 + 1) / 2 ))   # ceil(1.5 × vmMemoryBytes)
# Request size of a new memory-dump PVC: --to=iec-i already appends the "i" of the binary suffix and rounds up.
typeset memDumpMinSize=''
memDumpMinSize="$(LC_ALL=C numfmt --to=iec-i --suffix='' "${memDumpMinBytes}")" || Die "cannot format the memory-dump PVC minimum of ${memDumpMinBytes} bytes"
# Evidence PVC sized to hold multiple run evidence dirs (independent of VM memory).
((isEvidencePvcRequired == 0)) || EnsurePVC evidence "${cfgArr[evidenceId]}" "${metaArr[storageClass]}" "${cfgArr[evidenceSize]}"
# Checked before EnsurePVC so the guest system disk can never become the target of a PVC apply.
[[ "${cfgArr[memoryPvc]}" != "${metaArr[guestPvc]}" ]] || Die 'memory-dump PVC must be distinct from the guest system disk'
# EnsurePVC sizes only a PVC it creates; the minimum also makes it check the actual capacity of an existing or new one.
EnsurePVC memory-dump "${cfgArr[memoryPvc]}" "${metaArr[storageClass]}" "${memDumpMinSize}" "${memDumpMinBytes}"
# Snapshot class driver must match PVC provisioner — mismatches produce silent failures at snapshot time.
metaArr[storageProvisioner]="$(oc --request-timeout=30s get storageclass "${metaArr[storageClass]}" -o json | jq -er .provisioner)" || Die "cannot read the provisioner of storage class ${metaArr[storageClass]}"
typeset snapshotDriver=''; snapshotDriver="$(oc --request-timeout=30s get volumesnapshotclass "${cfgArr[snapClass]}" -o json | jq -er .driver)" || Die "cannot read the driver of snapshot class ${cfgArr[snapClass]}"
[[ "${snapshotDriver}" == "${metaArr[storageProvisioner]}" ]] || Die 'snapshot class driver does not match guest PVC provisioner'
oc --request-timeout=30s api-resources --api-group snapshot.storage.k8s.io -o name | grep -x volumesnapshots.snapshot.storage.k8s.io 1> /dev/null || Die 'VolumeSnapshot API v1 is unavailable'

phase=rbac
# bsod-watcher.sh downloads the memory dump with `virtctl vmexport download --port-forward -n <namespace>`, which
# opens a port-forward through the portforward subresource of the export server Pod in that namespace. `auth can-i`
# reads a slash as TYPE/NAME (pods/portforward would mean a Pod named portforward), so the subresource is passed with
# --subresource.
[[ "$(oc --request-timeout=30s auth can-i create pods --subresource=portforward -n "${cfgArr[ns]}")" == yes ]] ||
    Die "RBAC denies 'create' on the pods/portforward subresource in namespace ${cfgArr[ns]} (needed by virtctl vmexport download --port-forward)"
# bsod-watcher.sh DownloadMemoryDump uses exactly these verbs on VirtualMachineExports in the VM namespace: `oc get` lists them
# right before the create, to refuse when another export already exports the memory-dump PVC (CheckExportConflicts); `oc
# create` makes its own; `oc get` polls its phase (`virtctl vmexport download --keep-vme` reads it too and never deletes
# it); and `oc delete --raw` removes it. Checked in that namespace before the probe Pod and any guest call.
for verb in get list create delete; do
    RequireAccess "${verb}" virtualmachineexports.export.kubevirt.io 'needed by bsod-watcher.sh for the memory-dump VirtualMachineExport'
done
typeset -a permArr=(
  'get virtualmachines.kubevirt.io' 'update virtualmachines.kubevirt.io'
  'get virtualmachineinstances.kubevirt.io' 'update virtualmachines/stop' 'update virtualmachines/start'
  'update virtualmachines/memorydump' 'update virtualmachines/removememorydump'
  'get virtualmachineinstances/vnc'
  'get pods' 'create pods' 'delete pods' 'create pods/exec' 'get pods/log' 'get events' 'watch events'
  'get persistentvolumeclaims' 'create persistentvolumeclaims' 'delete persistentvolumeclaims'
  'create volumesnapshots.snapshot.storage.k8s.io' 'get volumesnapshots.snapshot.storage.k8s.io'
  'delete volumesnapshots.snapshot.storage.k8s.io'
)
for item in "${permArr[@]}"; do
    read -r verb resource <<<"${item}"
    if [[ "${resource}" == */* ]]; then
        typeset base="${resource%%/*}" sub="${resource#*/}"; sub="${sub%%.*}"
        [[ "$(oc --request-timeout=30s auth can-i "${verb}" "${base}" --subresource="${sub}" -n "${cfgArr[ns]}")" == yes ]] || Die "RBAC denies '${verb} ${base} --subresource=${sub}'"
    else
        [[ "$(oc --request-timeout=30s auth can-i "${verb}" "${resource}" -n "${cfgArr[ns]}")" == yes ]] || Die "RBAC denies '${verb} ${resource}'"
    fi
done

phase=recovery-image
# A probe Pod checks, before the watcher is armed, that the guestfs image the offline extraction runs has what the extractor
# uses in it: bash and guestfish (unchanged checks), and the archive steps of extract--guest-os--crash-info.sh run on one
# tiny inert file: `mkdir -p`, `mv -T` and an external `test -d` on a staging directory, then `tar zc -C <stage>/ ./` to
# standard output (the extractor's own form, compression included), unpacked again with tar to compare the file's
# content; the pipeline is a statement of its own, so under pipefail a failing tar fails the probe, as the extractor fails
# on it. The files live in a scratch emptyDir of at most 1 MiB mounted at /tmp, the only writable volume (the root
# filesystem stays read-only); no guest disk or PVC is mounted, and the restricted security context is unchanged. The
# script gets the scratch path as $1. The Pod is marked for cleanup before the apply, so a pod created by an apply that
# still reports failure is deleted too.
typeset probeScript=''
read -rd '' probeScript <<'PROBE_EOF' || true
command -v guestfish; command -v bash; guestfish --version
type -P mkdir mv test tar
stage="${1:?}/bsod-probe/stage"
mkdir -p "${stage}/sub"
printf '%s\n' bsod-probe > "${stage}/sub/probe.tmp"
mv -T -- "${stage}/sub/probe.tmp" "${stage}/sub/probe.txt"
"$(type -P test)" -d "${stage}/"
tar zc -C "${stage}/" ./ | tar zxOf - ./sub/probe.txt > "${1}/bsod-probe/unpacked"
[ "$(<"${1}/bsod-probe/unpacked")" = bsod-probe ]
PROBE_EOF
[[ -n "${probeScript}" ]] || Die 'the recovery-image probe script is empty'
probePod="bsod-probe-$(printf '%s' "${cfgArr[runId],,}" | tr -cd 'a-z0-9-' | cut -c1-35)-$$"
isProbeCreated=1
jq -n --arg name "${probePod}" --arg ns "${cfgArr[ns]}" --arg image "${cfgArr[guestFsImage]}" --arg script "${probeScript}" \
  '{apiVersion:"v1",kind:"Pod",metadata:{name:$name,namespace:$ns},spec:{restartPolicy:"Never",automountServiceAccountToken:false,containers:[{name:"probe",image:$image,command:["/bin/bash","-o","pipefail","-ceu",$script,"bsod-probe","/tmp"],volumeMounts:[{name:"scratch",mountPath:"/tmp"}],securityContext:{allowPrivilegeEscalation:false,readOnlyRootFilesystem:true,runAsNonRoot:true,seccompProfile:{type:"RuntimeDefault"},capabilities:{drop:["ALL"]}}}],volumes:[{name:"scratch",emptyDir:{sizeLimit:"1Mi"}}]}}' |
  oc --request-timeout=30s apply -f - 1> /dev/null || Die 'cannot create recovery-image capability probe'
typeset probeState=''; AwaitPhase probeState pod "${probePod}" Succeeded Failed 2
case "${probeState}" in
  (Done) ;;
  (Failed) Die 'recovery-image capability probe failed (bash, guestfish and archive tools contract)';;
  (*) Die 'recovery-image capability probe timed out';;
esac
Cleanup

phase=guest
# bridge--host-guest.py identifies its target from these variables (it accepts BSOD_DET__NAMESPACE for BSOD_DET__NS);
# bsod-runner.sh exports the launcher Pod and domain the same way for the watcher.
export BSOD_DET__NAMESPACE="${cfgArr[ns]}" BSOD_DET__VM__NAME="${cfgArr[vm]}" BSOD_DET__POD__NAME="${metaArr[launcherPod]}" BSOD_DET__DOMAIN__NAME="${metaArr[domain]}"
# The QEMU guest agent is installed and checked when the golden image is built (configure--OS.ps1
# -task 0x02 installs it and verifies the QEMU-GA service). There is no bootstrap: installing the
# agent needs a responding agent, so an unresponsive agent is a golden-image problem.
for ((i = 1; i <= pingTries; i++)); do
    RunTimed 15 "${checkAgentArr[@]}" ping 1> /dev/null && { isPingOk=1; break; }
    : "qemu guest agent ping attempt ${i} failed; retrying..."
    sleep 3
done
((isPingOk)) || Die "qemu guest agent did not answer ${pingTries} pings: the VM must run a golden image with the QEMU-GA service installed and running (configure--OS.ps1 -task 0x02 installs and verifies it); start the service or rebuild the image"

# Read-only validation: the guest's crash settings must already match crash-control.json (the
# golden image configures them; nothing is changed or rebooted here).
typeset -a validatorArgArr=(-dataFile "${cfgArr[guestCtlFile]}")
typeset validation=''; validation="$(RunTimed 300 "${checkAgentArr[@]}" psfile "${cfgArr[validatorScript]}" \
  --companion "${cfgArr[crashControlFile]}" "${cfgArr[guestCtlFile]}" -- \
  "${validatorArgArr[@]}")" || Die "guest crash-setting validation failed${policyHint}: ${validation}"
# Accepted only as exactly one validate-crash-settings.ps1 JSON result that matches the golden image.
jq -se 'length == 1' <<<"${validation}" 1> /dev/null || Die "guest crash-setting validator did not return exactly one JSON document: ${validation}"
jq -e '.script == "validate-crash-settings.ps1" and .action == "validated" and .ok == true and
  .matchesRecommended == true and .current.AutoReboot == 0 and .pageFile.adequate == true' <<<"${validation}" 1> /dev/null || \
  Die "guest crash settings do not match the golden image (nothing was changed; rebuild or fix the golden image): $(jq -c '{mismatches,pageFile}' <<<"${validation}" || printf '%s' "${validation}")"
typeset pageFileConfigured=''; pageFileConfigured="$(jq -r '.pageFile.configured // empty' <<<"${validation}")"
[[ "${pageFileConfigured}" =~ ^[Cc]:\\pagefile\.sys[[:space:]][0-9]+[[:space:]][0-9]+$ ]] || Die "guest page file must be C:\\pagefile.sys with fixed sizes, got: ${pageFileConfigured:-<empty>}; extractor expects C:\\pagefile.sys"

typeset guestChecks=''; guestChecks="$(RunTimed 60 "${checkAgentArr[@]}" exec powershell.exe -NoProfile -Command \
  "\$r=[ordered]@{windows=(Test-Path 'C:\Windows');dumpParent=(Test-Path 'C:\Windows')}; \$r|ConvertTo-Json -Compress")" || Die 'guest diagnostic path verification failed'
jq -e '.windows == true and .dumpParent == true' <<<"${guestChecks}" 1> /dev/null || Die 'required guest dump paths are missing'

# Pre-crash inventory: records an existing MEMORY.DMP so post-crash comparison can identify a new one.
typeset inventory=''; inventory="$(RunTimed 60 "${checkAgentArr[@]}" exec powershell.exe -NoProfile -Command \
  "\$p=@('C:\Windows\MEMORY.DMP'); \$r=@(\$p|? {Test-Path \$_}|% {\$i=Get-Item \$_; [ordered]@{path=\$i.FullName;size=\$i.Length;mtime=([DateTimeOffset]\$i.LastWriteTimeUtc).ToUnixTimeSeconds()}}); ConvertTo-Json -InputObject \$r -Compress")" || Die 'cannot inventory pre-existing guest dumps'
# Exactly one JSON document: null (no dump) is recorded as []; otherwise an array of {path, size, mtime} records.
inventory="$(jq -cse 'select(length == 1) | .[0] | if . == null then [] else . end | select(type == "array" and all(.[]; (.path|type)=="string" and (.size|type)=="number" and (.mtime|type)=="number"))' <<<"${inventory}")" || Die 'guest dump inventory is invalid'

phase=metadata
# Schema version 2: defines all fields expected by bsod-watcher.sh and extract--guest-os--crash-info.sh.
# String fields come from metaArr through $ARGS.named; jq refuses to write a document with a missing top-level field.
# recoveryImageContract bash+guestfish-v2: recoveryImage is the probed image that the offline extraction runs (v1 recorded
# only the probed image; bsod-watcher.sh refuses it).
metaArr+=([runId]="${cfgArr[runId]}" [outputDir]="${cfgArr[outDir]}" [namespace]="${cfgArr[ns]}" [vm]="${cfgArr[vm]}"
    [memoryDumpPvc]="${cfgArr[memoryPvc]}" [snapshotClass]="${cfgArr[snapClass]}" [recoveryImage]="${cfgArr[guestFsImage]}"
    [mountKind]="${cfgArr[evidenceKind]}" [mountId]="${cfgArr[evidenceId]}" [outputDirIdentity]="${outDirIdentity}")
typeset -a metaArgArr=()
for key in "${!metaArr[@]}"; do metaArgArr+=(--arg "${key}" "${metaArr[${key}]}"); done
typeset armedEpoch=''; armedEpoch="$(date -u +%s)"
typeset temporary="${cfgArr[metadataFile]}.tmp"
jq -ne "${metaArgArr[@]}" --argjson armedEpoch "${armedEpoch}" --argjson inventory "${inventory}" \
  --argjson evidenceMount "${evidenceMount}" \
  '$ARGS.named | {schema:2,runId,outputDir,outputDirIdentity,namespace,vm,launcherPod,domain,node,
    guestPvc,diskName,diskTarget,memoryDumpPvc,snapshotClass,storageClass,storageProvisioner,
    storageSize,volumeMode,recoveryImage,recoveryImageContract:"bash+guestfish-v2",
    armedEpoch,preCrashInventory:.inventory,
    evidenceMount:(.evidenceMount + {kind:.mountKind,id:.mountId})} | select(all(.[]; . != null))' > "${temporary}" || { rm -f "${temporary}"; Die 'metadata document is incomplete'; }
chmod 0600 "${temporary}"; mv -f "${temporary}" "${cfgArr[metadataFile]}"

: "preflight-rhov: OK: ${cfgArr[ns]}/${cfgArr[vm]}; run=${cfgArr[runId]}; disk=${metaArr[diskTarget]}/${metaArr[diskName]}; PVC=${metaArr[guestPvc]}; evidence=${cfgArr[evidenceRoot]} (${cfgArr[evidenceId]})"

true
