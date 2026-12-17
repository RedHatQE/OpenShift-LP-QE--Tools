#!/usr/bin/env bash
# Capture Linux/KVM host-side crash-correlation signals invisible from the guest.
# Greps kernel log for patterns in host-signals.json and reads Hyper-V
# enlightenments from domain XML; emits one JSON object on stdout.
# Offline OpenShift/KubeVirt: pass --log-file and --domain-xml from pre-captured files.
# Matches, per-signal and per-feature results are written once each as records in one private temporary directory
# (removed on every exit) and combined by jq reading those files, so the work no longer grows quadratically with the
# matches and no match or aggregate is passed as a process argument.
set -euxo pipefail; shopt -s inherit_errexit
umask 077

typeset scrDir="${BASH_SOURCE[0]%/*}"
typeset scrName="${BASH_SOURCE[0]##*/}"
typeset signalsFile="${BSOD_DET__HOST_SIGNALS__FILE:-${scrDir}/../../data/host-signals.json}"
typeset vmName="${VM_NAME:-bsod-test}"
typeset since='2 hours ago'
typeset -i useDmesg=0
typeset logFile='' domainXmlFile=''
export LIBVIRT_DEFAULT_URI="${LIBVIRT_DEFAULT_URI:-qemu:///system}"

while (($#)); do
    case "${1}" in
      (--vm) vmName="${2:?}"; shift 2;;
      (--since) since="${2:?}"; shift 2;;
      (--dmesg) useDmesg=1; shift;;
      (--log-file) logFile="${2:?}"; shift 2;;
      (--domain-xml) domainXmlFile="${2:?}"; shift 2;;
      (-h|--help)
        echo "usage: ${scrName} --vm NAME [--since TIMESPEC] [--dmesg] [--log-file FILE] [--domain-xml FILE]"
        exit 0
        ;;
      (*)
        echo "${scrName%.sh}: unknown argument: ${1}" 1>&2
        exit 2
        ;;
    esac
done

command -v jq 1> /dev/null || {
    echo "${scrName%.sh}: jq not found" 1>&2
    exit 2
}
[ -f "${signalsFile}" ] || {
    echo "${scrName%.sh}: host-signals.json not found at ${signalsFile}" 1>&2
    exit 2
}

typeset -a warnings=()
typeset kernelLog=''

if [ -n "${logFile}" ]; then
    [ -f "${logFile}" ] || {
        echo "${scrName%.sh}: log file not found: ${logFile}" 1>&2
        exit 2
    }
    kernelLog="$(cat -- "${logFile}")"
elif ((useDmesg)); then
    if command -v dmesg 1> /dev/null; then
        kernelLog="$(dmesg 2> /dev/null || true)"
        [ -n "${kernelLog}" ] || warnings+=('dmesg returned no output (may need root)')
    else
        warnings+=('dmesg not available')
    fi
elif command -v journalctl 1> /dev/null; then
    kernelLog="$(journalctl -k --since "${since}" --no-pager 2> /dev/null || true)"
    [ -n "${kernelLog}" ] || \
        warnings+=("journalctl -k returned no output for window '${since}' (may need root or --dmesg)")
else
    warnings+=('journalctl not available; try --dmesg')
fi

# The policy is exactly one JSON document: with several, `jq -e` would judge only the last one, and the scans below
#   would read them all.
jq -es 'length == 1' "${signalsFile}" >/dev/null || {
    echo "${scrName%.sh}: host-signals.json: not exactly one JSON document" >&2
    exit 1
}
jq -e '.kernelLogSignals | type == "array"' "${signalsFile}" >/dev/null || {
    echo "${scrName%.sh}: host-signals.json: invalid .kernelLogSignals (not an array)" >&2
    exit 1
}
jq -e '.hypervEnlightenments | type == "array"' "${signalsFile}" >/dev/null || {
    echo "${scrName%.sh}: host-signals.json: invalid .hypervEnlightenments (not an array)" >&2
    exit 1
}

# One private directory (mode 0700) for every intermediate file of this run, removed on any exit. On INT, TERM or HUP it
#   is removed first and the run then ends by that signal, as it did before the directory existed.
typeset workDir=''

# RemoveWorkDir DIR: remove the run's private directory, if it was created.
function RemoveWorkDir () {
    typeset dir="${1?}"; (($#)) && shift

    [ -z "${dir}" ] || rm -rf -- "${dir}"
    true
}

# EndBySignal SIGNAL DIR: remove DIR, then end the run by SIGNAL with its default action.
function EndBySignal () {
    typeset sigName="${1:?}"; (($#)) && shift
    typeset dir="${1?}"; (($#)) && shift

    RemoveWorkDir "${dir}"
    trap - "${sigName}" EXIT
    kill -s "${sigName}" "$$"
    true
}

trap 'RemoveWorkDir "${workDir}"' EXIT
trap 'EndBySignal INT "${workDir}"' INT
trap 'EndBySignal TERM "${workDir}"' TERM
trap 'EndBySignal HUP "${workDir}"' HUP
workDir="$(mktemp -d)"
typeset signalRecords="${workDir}/kernel-signals.jsonl" featureRecords="${workDir}/hyperv-features.jsonl"
typeset matchLines="${workDir}/matches.txt" threadHits="${workDir}/kvm-threads.txt"
typeset addrHits="${workDir}/trap-addresses.txt"
typeset assessFile="${workDir}/assessment.txt" warnFile="${workDir}/warnings.txt"
typeset kernelLogFile="${workDir}/kernel.log"
typeset signalRules="${workDir}/kernel-signal-rules.jsonl" featureRules="${workDir}/hyperv-feature-rules.jsonl"
typeset -i hasKernelLog=0
: > "${signalRecords}"
: > "${featureRecords}"
# Both rule lists, one compact rule per line, each read in one checked jq call before any scan.
jq -c '.kernelLogSignals[]' "${signalsFile}" 1> "${signalRules}" || {
    echo "${scrName%.sh}: host-signals.json: cannot read .kernelLogSignals" >&2
    exit 1
}
jq -c '.hypervEnlightenments[]' "${signalsFile}" 1> "${featureRules}" || {
    echo "${scrName%.sh}: host-signals.json: cannot read .hypervEnlightenments" >&2
    exit 1
}
# The kernel log as grep always got it (its text and the newline a here-string adds), written once; only its length
#   decides whether to grep, so the trace does not repeat the log for every signal.
if ((${#kernelLog})); then
    hasKernelLog=1
    cat 0<<<"${kernelLog}" 1> "${kernelLogFile}"
fi

# ScanMatches REGEX MATCHES HITS SIGNAL: every occurrence of the PCRE REGEX in the matched lines of MATCHES, written to
#   HITS as "<line number>:<occurrence>" (grep -no; -a so that grep never treats the matched lines as binary). Fails the
#   run for SIGNAL on a grep error; no occurrence is not an error.
function ScanMatches () {
    typeset regex="${1:?}"; (($#)) && shift
    typeset matchesFile="${1:?}"; (($#)) && shift
    typeset hitsFile="${1:?}"; (($#)) && shift
    typeset signalId="${1?}"; (($#)) && shift
    typeset -i scanStatus=0

    grep -naoP -e "${regex}" 0< "${matchesFile}" 1> "${hitsFile}" || scanStatus=$?
    ((scanStatus <= 1)) || {
        echo "${scrName%.sh}: cannot scan the matches of signal ${signalId} (grep status ${scanStatus})" >&2
        exit 1
    }
    true
}

typeset sig='' id='' pattern='' related=''
typeset -i grepStatus=0
typeset splitLock=false

while IFS= read -r sig; do
    id="$(jq -r '.id' <<<"${sig}")"
    pattern="$(jq -r '.pattern' <<<"${sig}")"
    related="$(jq -r '.relatedBugCheck // empty' <<<"${sig}")"
    : > "${matchLines}"
    : > "${threadHits}"
    : > "${addrHits}"

    if ((hasKernelLog)); then
        # grep's diagnostics stay with its output, as before: the invalid-pattern message quotes them, and a successful
        #   grep keeps any it prints with its matches. Only a successful grep's output is recorded.
        grepStatus=0
        grep -P "${pattern}" 0< "${kernelLogFile}" 1> "${matchLines}" 2>&1 || grepStatus=$?
        if ((grepStatus == 2)); then
            echo "${scrName%.sh}: invalid PCRE pattern for signal ${id}: ${pattern}: $(cat -- "${matchLines}")" >&2
            exit 1
        fi
        # Only status 1 means no match; any other failure (grep not run, killed, ...) fails the scan for this signal.
        ((grepStatus <= 1)) || {
            echo "${scrName%.sh}: cannot search the kernel log for signal ${id} (grep status ${grepStatus})" >&2
            exit 1
        }
        ((grepStatus == 0)) || : > "${matchLines}"
        if ((grepStatus == 0)); then
            ScanMatches 'CPU\s+\d+/KVM/\d+' "${matchLines}" "${threadHits}" "${id}"
            ScanMatches 'address:\s*\K0x[0-9a-fA-F]+' "${matchLines}" "${addrHits}" "${id}"
        fi
    fi

    # This signal's record, built once from the three files: every non-empty matched line in order, with all KVM threads
    #   and all trap addresses of its line joined by newlines (null when there is none); the address space follows the
    #   first trap address.
    jq -cn \
        --arg id "${id}" \
        --arg related "${related}" \
        --rawfile lines "${matchLines}" \
        --rawfile threads "${threadHits}" \
        --rawfile addrs "${addrHits}" \
        '
            def ByLine($hits):
                [$hits | split("\n")[] | select(length > 0) | capture("^(?<n>[0-9]+):(?<v>.*)$")] |
                group_by(.n) | map({key: .[0].n, value: map(.v)}) | from_entries;
            def Joined($byLine; $n): ($byLine[$n] // []) | join("\n") | if . == "" then null else . end;
            ByLine($threads) as $threadsByLine |
            ByLine($addrs) as $addrsByLine |
            [
                $lines | split("\n") | to_entries[] | select(.value != "") |
                ((.key + 1) | tostring) as $n |
                Joined($addrsByLine; $n) as $addr |
                {
                    raw: .value,
                    kvmThread: Joined($threadsByLine; $n),
                    trapAddress: $addr,
                    addressSpace: (
                        if $addr == null then "unknown"
                        elif ($addr | startswith("0xfffff8")) then "kernel"
                        else "user" end
                    )
                }
            ] |
            {id: $id, count: length, relatedBugCheck: (if $related == "" then null else $related end), matches: .}
        ' 1>> "${signalRecords}" \
    || { echo "${scrName%.sh}: failed to write signal record for ${id}" >&2; exit 1; }
done 0< "${signalRules}"
splitLock="$(jq -s 'any(.[]; .id == "split-lock-trap" and .count > 0)' "${signalRecords}")"

typeset mitigationApplied=false hypervInspected=false
typeset domainXml='' feat='' name='' risk='' elem='' state=''
typeset present=false tlbState='' ipiState=''

if [ -n "${domainXmlFile}" ]; then
    [ -f "${domainXmlFile}" ] || {
        echo "${scrName%.sh}: domain XML file not found: ${domainXmlFile}" 1>&2
        exit 2
    }
    domainXml="$(cat -- "${domainXmlFile}")"
    [ -n "${domainXml}" ] || warnings+=("domain XML file '${domainXmlFile}' is empty")
elif command -v virsh 1> /dev/null; then
    domainXml="$(virsh dumpxml "${vmName}" 2> /dev/null || true)"
    [ -n "${domainXml}" ] || \
        warnings+=("could not read domain XML for '${vmName}' (is it defined? on OpenShift/KubeVirt use --domain-xml)")
else
    warnings+=('virsh not available and no --domain-xml provided; skipping Hyper-V feature extraction')
fi

if [ -n "${domainXml}" ]; then
    hypervInspected=true
    while IFS= read -r feat; do
        name="$(jq -r '.name' <<<"${feat}")"
        risk="$(jq -r '.risk' <<<"${feat}")"
        # XML element may differ from feature name (e.g. synictimer -> stimer).
        elem="$(jq -r '.element // .name' <<<"${feat}")"
        state='absent'
        present=false
        if grep -qP "<${elem}\b[^>]*state=['\"]on['\"]" <<<"${domainXml}"; then
            state='on'
            present=true
        elif grep -qP "<${elem}\b[^>]*state=['\"]off['\"]" <<<"${domainXml}"; then
            state='off'
            present=true
        fi
        jq -cn \
            --arg n "${name}" \
            --arg s "${state}" \
            --arg r "${risk}" \
            --argjson p "${present}" \
            '{name: $n, state: $s, risk: $r, present: $p}' \
            1>> "${featureRecords}" \
        || { echo "${scrName%.sh}: failed to write feature record for ${name}" >&2; exit 1; }
    done 0< "${featureRules}"

    tlbState="$(jq -rs '.[] | select(.name=="tlbflush") | .state' "${featureRecords}")"
    ipiState="$(jq -rs '.[] | select(.name=="ipi") | .state' "${featureRecords}")"
    if [ "${tlbState}" != 'on' ] && [ "${ipiState}" != 'on' ]; then
        mitigationApplied=true
    fi
fi

typeset -a assessment=()
typeset kernelHits=''

if [ "${splitLock}" = true ]; then
    kernelHits="$(
        jq -s \
            '[.[] | select(.id=="split-lock-trap") | .matches[] | select(.addressSpace=="kernel")] | length' \
            "${signalRecords}"
    )"
    assessment+=(
        "Split-lock #AC traps present in host kernel log (${kernelHits} kernel-space). Consistent with HYPERVISOR_ERROR (0x20001) mechanism."
    )
    if [ "${hypervInspected}" = false ]; then
        assessment+=(
            'Could not read the guest Hyper-V config; unable to correlate the traps with tlbflush/ipi enlightenments.'
        )
    elif [ "${mitigationApplied}" = false ]; then
        assessment+=(
            'Hyper-V tlbflush/ipi enlightenments are enabled AND split-lock traps observed: matches the unmitigated HYPERVISOR_ERROR configuration.'
        )
    else
        assessment+=(
            'Split-lock traps observed but tlbflush/ipi already off; traps may originate outside the enlightened TLB-flush path.'
        )
    fi
else
    assessment+=('No split-lock #AC traps found in the examined kernel-log window.')
fi

if [ "${hypervInspected}" = true ] && [ "${mitigationApplied}" = true ]; then
    assessment+=('Mitigation appears applied: Hyper-V tlbflush and ipi are not enabled.')
fi

# One line per assessment and warning entry; the final document drops empty lines.
printf '%s\n' "${assessment[@]:-}" 1> "${assessFile}"
printf '%s\n' "${warnings[@]:-}" 1> "${warnFile}"

jq -n \
    --arg vm "${vmName}" \
    --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --slurpfile signals "${signalRecords}" \
    --argjson splitlock "${splitLock}" \
    --slurpfile features "${featureRecords}" \
    --argjson mitigation "${mitigationApplied}" \
    --rawfile assessment "${assessFile}" \
    --rawfile warnings "${warnFile}" \
    '
        def Lines: split("\n") | map(select(length > 0));
        {
            ok: true,
            vm: $vm,
            collectedAt: $at,
            kernelSignals: $signals,
            splitLockDetected: $splitlock,
            hyperv: {features: $features, mitigationApplied: $mitigation},
            assessment: ($assessment | Lines),
            warnings: ($warnings | Lines)
        }
    '

true
