#!/usr/bin/env bash
# Read offline Windows event logs after watch-crash.sh stops the VM.
set -euxo pipefail; shopt -s inherit_errexit
umask 077

typeset scrDir=''; scrDir="$(dirname -- "${BASH_SOURCE[0]}")"
typeset scrName="${BASH_SOURCE[0]##*/}"
typeset metadataFile='' outDir='' argImg=''

while (($#)); do
    case "${1}" in
      (--metadata)    metadataFile="${2:?}"; shift 2;;
      (--guestfs-image) argImg="${2:?}"; shift 2;;
      (-h|--help)
        echo "usage: ${scrName} --metadata METADATA.json [--guestfs-image IMAGE@sha256:DIGEST]"
        exit 0
        ;;
      (*) echo "${scrName%.sh}: unknown argument: ${1}" 1>&2; exit 2;;
    esac
done
[ -r "${metadataFile}" ] || {
    echo "${scrName%.sh}: \`--metadata\` is required and must be readable" 1>&2
    exit 2
}

typeset tool=''
for tool in oc jq virtctl python3 timeout stat; do
    command -v "${tool}" 1> /dev/null || {
        : "Required tool missing: ${tool}"
        false
    }
done

# The `virtctl guestfs` image: --guestfs-image (an explicit choice for a run on its own), else BSOD_DET__GUEST_FS__CTR_IMG
# (bsod-watcher.sh sets it to the image preflight-rhov.sh probed and recorded), else the pinned default in
# src/data/guestfs-image.json. It must be digest-pinned, and the option and the variable must not name different images.
# The image is never read from the metadata; the selection is checked against the run's record below, before any file or
# cluster change. The legacy BSOD_DET__RECOVERY__IMAGE (it named only the image preflight probed) and
# BSOD_DET__GUESTFS__NTFS_IMAGE (no longer read) never select the image: a non-empty one is accepted, with a deprecation
# warning, only when the given image (option or variable) is the same, and refused otherwise rather than taken for the
# image or ignored.
typeset givenImg="${argImg:-${BSOD_DET__GUEST_FS__CTR_IMG:-}}" ctrImg='' ctrImgFile="${scrDir}/../../data/guestfs-image.json"
typeset ctrImgFrom='' ctrImgCheck='' legacyImgVar='' recordedContract='' recordedImg=''
typeset ctrImgRe='^[A-Za-z0-9][A-Za-z0-9._/:-]*@sha256:[0-9a-fA-F]{64}$'
[ -z "${argImg}" ] || [ -z "${BSOD_DET__GUEST_FS__CTR_IMG:-}" ] || [ "${argImg}" = "${BSOD_DET__GUEST_FS__CTR_IMG}" ] || {
    : "Option --guestfs-image ${argImg} differs from BSOD_DET__GUEST_FS__CTR_IMG ${BSOD_DET__GUEST_FS__CTR_IMG}: give one image"
    false
}
for legacyImgVar in BSOD_DET__RECOVERY__IMAGE BSOD_DET__GUESTFS__NTFS_IMAGE; do
    [ -n "${!legacyImgVar:-}" ] || continue
    [ -n "${givenImg}" ] || {
        : "Deprecated ${legacyImgVar} selects no image, so it is not used as the guestfs image: ${!legacyImgVar}; give the digest-pinned image to extract with as --guestfs-image or BSOD_DET__GUEST_FS__CTR_IMG, or unset ${legacyImgVar}"
        false
    }
    [ "${!legacyImgVar}" = "${givenImg}" ] || {
        : "Deprecated ${legacyImgVar} selects no image and differs from the given guestfs image (${givenImg}): ${!legacyImgVar}; unset ${legacyImgVar}"
        false
    }
    : "Deprecated ${legacyImgVar} names the given guestfs image, so it is accepted; unset it."
done
if [ -n "${argImg}" ]; then
    ctrImg="${argImg}" ctrImgFrom='--guestfs-image'
elif [ -n "${BSOD_DET__GUEST_FS__CTR_IMG:-}" ]; then
    ctrImg="${BSOD_DET__GUEST_FS__CTR_IMG}" ctrImgFrom='BSOD_DET__GUEST_FS__CTR_IMG'
else
    ctrImgFrom="the pinned default of ${ctrImgFile}"
    ctrImg="$(jq -er '.image | strings' "${ctrImgFile}")" || {
        : "Cannot read the default guestfs image (.image) of: ${ctrImgFile}"
        false
    }
fi
[[ "${ctrImg}" =~ ${ctrImgRe} ]] || {
    : "The guestfs image must be digest-pinned (IMAGE[:TAG]@sha256:<64 hex digits>): ${ctrImg}"
    false
}

typeset k=''
typeset -A fldChk=(
    [runId]=.runId
    [outDir]=.outputDir
    [ns]=.namespace
    [vm]=.vm
    [guestPVC]=.guestPvc
)
for k in "${!fldChk[@]}"; do
    eval "typeset ${k}=''"
    typeset -n varRef="${k}"
    varRef="$(
        jq -er \
            "
                ${fldChk[${k}]}"' |
                select((type == "string") and (length > 0))
            ' \
            "${metadataFile}"
    )" || {
        : "Missing \`${fldChk[${k}]}\` in metadata."
        false
    }
done
# The selection against the run's record, before any file or cluster change. Metadata of contract bash+guestfish-v2 records
# the image preflight probed, which bsod-watcher.sh exports, so it must name a digest-pinned image. Run on its own, the
# extractor runs another image only when --guestfs-image chooses it (with a warning); an inherited variable or the pinned
# default that differs from the record stops it. Older metadata (contract v1 or none) records no image for the extraction:
# a v1 recoveryImage was only probed, so it is never used or compared.
recordedContract="$(jq -r '.recoveryImageContract | strings' "${metadataFile}")"
if [ "${recordedContract}" = bash+guestfish-v2 ]; then
    recordedImg="$(jq -r '.recoveryImage | strings' "${metadataFile}")"
    [[ "${recordedImg}" =~ ${ctrImgRe} ]] || {
        : "Metadata of contract bash+guestfish-v2 must record a digest-pinned guestfs image (.recoveryImage): ${recordedImg:-<none>}"
        false
    }
    if [ "${ctrImg}" = "${recordedImg}" ]; then
        ctrImgCheck='the image preflight probed and recorded for this run'
    elif [ "${ctrImgFrom}" = --guestfs-image ]; then
        ctrImgCheck="explicitly chosen, not the image preflight probed for this run (${recordedImg})"
        echo "${scrName%.sh}: WARN: --guestfs-image ${ctrImg} is not the guestfs image preflight probed for this run (${recordedImg}); extracting with it as chosen" 1>&2
    else
        : "The preflight of this run probed and recorded the guestfs image ${recordedImg} (metadata .recoveryImage), not ${ctrImg} (from ${ctrImgFrom}): export BSOD_DET__GUEST_FS__CTR_IMG with the recorded image to extract as the pipeline does, or choose another image explicitly with --guestfs-image"
        false
    fi
else
    ctrImgCheck='the metadata records no image preflight validated for the extraction'
fi
: "Guestfs image: ${ctrImg} (from ${ctrImgFrom}; ${ctrImgCheck})"
# The run directory preflight approved, by identity rather than by path: the device and inode numbers (`stat -L -c %d:%i`)
# that preflight recorded as .outputDirIdentity once it had validated the evidence filesystem and created the directory.
# bsod-watcher.sh verifies them when it reads the metadata and passes them as BSOD_DET__EVIDENCE__RUN_DIR_ID, which must then
# be the same; run on its own, the extractor checks the metadata's record itself. The output directory must be that
# directory (also through an alias) before the first write, when the temporary archive is opened, before it is checked and
# before it is published or rejected, so no archive byte goes to another directory that the same path reaches after the
# approved mount went away or was replaced (one with other device and inode numbers). Metadata without the identity is
# refused: it cannot show which directory preflight approved.
typeset approvedDirId='' givenDirId="${BSOD_DET__EVIDENCE__RUN_DIR_ID:-}"
approvedDirId="$(jq -r '.outputDirIdentity | strings' "${metadataFile}")"
[[ "${approvedDirId}" =~ ^[0-9]+:[0-9]+$ ]] || {
    : "Metadata must record the identity of the run directory preflight approved (.outputDirIdentity, <device>:<inode>): ${approvedDirId:-<none>}; without it the extractor cannot tell which directory may receive the archive"
    false
}
[ -z "${givenDirId}" ] || [ "${givenDirId}" = "${approvedDirId}" ] || {
    : "BSOD_DET__EVIDENCE__RUN_DIR_ID ${givenDirId} (the run directory bsod-watcher.sh verified) differs from the metadata .outputDirIdentity ${approvedDirId}; unset it to extract on its own."
    false
}
# The read-only archive check that bsod-watcher.sh also applies; an archive replaces the final one only if it passes.
typeset archiveCheck="${scrDir}/reliability.py"
[ -r "${archiveCheck}" ] || {
    : "Missing the read-only archive check: ${archiveCheck}"
    false
}

# CheckRunDir DIR APPROVED_ID: DIR is the run directory preflight approved, `stat -L` reporting APPROVED_ID for it; otherwise
# it says so and returns 1. A missing directory is refused rather than created: a new directory is never the approved one.
function CheckRunDir () {
    typeset dir="${1:?}"; (($#)) && shift
    typeset approvedId="${1:?}"; (($#)) && shift
    typeset dirId=''

    dirId="$(stat -L -c '%d:%i' -- "${dir}")" || dirId=''
    [ "${dirId}" = "${approvedId}" ] || {
        : "Output directory ${dir} is not the run directory preflight approved (identity ${dirId:-<none>}, approved ${approvedId}); nothing is written there."
        return 1
    }

    true
}
CheckRunDir "${outDir}" "${approvedDirId}"

function FindNTFS () {
    typeset podName="${1:?}"; (($#)) && shift
    typeset ctrName="${1:?}"; (($#)) && shift

    typeset blkDev='' fsType='' fsList=''
    typeset -a partArr=()

    # The listing is parsed only after guestfish succeeded: a failed discovery fails here with its status, even when it
    # listed some filesystems first.
    fsList="$(
        oc -n "${ns}" exec \
            "${podName}" \
            -c "${ctrName}" \
            -- \
            guestfish \
            --ro \
            -a /dev/vda \
            run : list-filesystems
    )"
    while IFS=': ' read -r blkDev fsType; do
        if { [ -n "${blkDev}" ] && [ "${fsType}" = ntfs ]; } then
            partArr+=("${blkDev}")
        fi
    done 0<<<"${fsList}"
    ((${#partArr[@]}))
    printf '%s\n' "${partArr[@]}"

    true
}

function Cleanup () {
    typeset -i es="${1?}"; (($#)) && shift
    typeset -i hlprPodPid="${1?}"; (($#)) && shift
    typeset -i hlprPodStdIn="${1?}"; (($#)) && shift
    typeset hlprPodName="${1?}"; (($#)) && shift
    typeset tmpArchive="${1?}"; (($#)) && shift
    typeset -i hlprPodDelES=0 hlprPodES=0

    # This run's temporary archive, if it was neither renamed into place nor removed yet (for example after an
    # interrupt or TERM during tar or the check; this trap runs for catchable signals only). Removed first, before the
    # helper cleanup can take its time; a failed removal does not change the status. The final archive is never named.
    [ -z "${tmpArchive}" ] || rm -f -- "${tmpArchive}" || true
    # An exited `virtctl` already requested deletion of any Pod it created, so
    # a same-name Pod is then not this run's to delete.
    ((hlprPodPid)) && kill -0 ${hlprPodPid} || hlprPodName=''
    # EOF ends the `virtctl guestfs` child process, then deletes its helper.
    ((hlprPodStdIn)) && exec {hlprPodStdIn}>&-
    # On clean exit, close the `virtctl guestfs` child process first, then
    # ensure the helper Pod is deleted.
    # On failure exit, delete the helper Pod first, in case the
    # `virtctl guestfs` child process is still waiting (hence not yet reading
    # its STDIN).
    ((es)) || ((! hlprPodPid)) || wait "${hlprPodPid}" || hlprPodES=$?
    [ -z "${hlprPodName}" ] || {
        oc -n "${ns}" delete "pod/${hlprPodName}" \
            --ignore-not-found \
            --timeout=60s \
            --wait=true ||
        hlprPodDelES=$?
    }
    ((! es)) || ((! hlprPodPid)) || wait "${hlprPodPid}" || hlprPodES=$?

    ((hlprPodDelES)) && return ${hlprPodDelES}
    ((hlprPodES)) && return ${hlprPodES}
    return ${es}
}

typeset hlprPod="libguestfs-tools-${guestPVC}"
typeset helperPodCtr='libguestfs'
typeset podRef='' ntfsList=''
typeset -i guestfsPid=0 guestfsStdIn=0
typeset archiveTmp=''
trap 'Cleanup $? ${guestfsPid} ${guestfsStdIn} "${hlprPod}" "${archiveTmp}"' EXIT

# One pipeline under pipefail: a failed read fails it, before the helper starts, even when it printed a Stopped VM first
# (the status is the read's, or jq's when the check fails too). The VM JSON goes only to jq, never to the xtrace.
oc -n "${ns}" get vm/"${vm}" -o json |
jq -es '
    ((length == 1) and (.[0].status.printableStatus == "Stopped"))
' 1> /dev/null

# The `virtctl guestfs` names the helper Pod as `libguestfs-tools-<pvc>`.
# Do NOT adopt or delete a same-name Pod that existed before this run.
podRef="$(oc -n "${ns}" get -o name "Pod/${hlprPod}" --ignore-not-found)"
[ -z "${podRef}" ] || {
    : "Pre-existing helper Pod: ${podRef}"
    false
}
coproc guestfsProc {
    exec virtctl -n "${ns}" guestfs \
        --vm "${vm}" \
        --image "${ctrImg}" \
        "${guestPVC}" \
        1>&2
}
# shellcheck disable=SC2154 # Set by the `coproc` builtin.
guestfsPid=${guestfsProc_PID}
# When the `coproc` process is terminated and reaped, Bash also closes the
# parent's write end of its STDIN pipe, `${guestfsProc[1]}`, freeing that FD
# for reuse. If only the FD number was stored in another variable, that
# variable may now refer to a closed or reused FD. A safer approach is to
# duplicate the pipe's write end into another FD and close the original.
# This new FD remains open in the parent even after the coprocess is reaped.
# The following redirection opens a new unused FD (>=10), stores its number
# in the given variable and, through the trailing '-', closes the original
# `coproc` write FD.
exec {guestfsStdIn}>&"${guestfsProc[1]}"-

oc -n "${ns}" wait "pod/${hlprPod}" \
    --for=create \
    --timeout=60s 1> /dev/null
oc -n "${ns}" wait "pod/${hlprPod}" \
    --for=condition=Ready \
    --timeout=180s 1> /dev/null
kill -0 ${guestfsPid} # Ensure the `virtctl guestfs` process is alive.

# Preflight validates that the guest page file is exactly C:\pagefile.sys (preflight-rhov.sh:441-442),
# so the hardcoded path here is safe; non-standard page-file paths are rejected before arming.
typeset -A fileArr=(
    [/pagefile.sys]='/MEMORY.DMP'
    [/Windows/System32/winevt/Logs/System.evtx]=''
    [/Windows/System32/winevt/Logs/Application.evtx]=''
)
typeset ntfsPart='' checkResult=''
typeset -i copiedCount=0 archiveStatus=0 checkStatus=0 renameStatus=0 archiveFd=0
# A failed discovery, or one that lists no NTFS partition, stops the extractor here with that status; the EXIT cleanup
# deletes the helper. The guest disk is only read, so the extraction can be run again.
ntfsList="$(FindNTFS "${hlprPod}" "${helperPodCtr}")"
while IFS= read -r ntfsPart; do
    # ntfsPart: /dev/sda<N>
    # Each partition stages into its own helper directory, so the files of different partitions never mix.
    typeset podTmp="/tmp/bsod--guest-files--$(date -u +'%s')--${ntfsPart##*/}"
    typeset src='' dst=''

    {
        oc -n "${ns}" exec "Pod/${hlprPod}" \
            -c "${helperPodCtr}" \
            -- \
            guestfish \
            -ra /dev/vda \
            set-program virt-sh \
            : run \
            : mount-ro "${ntfsPart}" / \
            : ls /Windows \
            : umount-all ||
        continue
    }
    # Copy each file independently; only a partition whose every requested file was copied is archived.
    copiedCount=0
    for src in "${!fileArr[@]}"; do
        dst="${fileArr[${src}]:-${src}}"
        src="/${src#/}"
        while [[ "${src}" == */ ]]; do src="${src%/}"; done
        [[ "${dst}" == /* ]] || dst="/${dst#/}"
        dst="${podTmp}${dst}"
        while [[ "${dst}" == */ ]]; do dst="${dst%/}"; done
        {
            oc -n "${ns}" exec "Pod/${hlprPod}" \
                -c "${helperPodCtr}" \
                -- \
                bash -o pipefail -O inherit_errexit -euxc '
                    typeset ntfsPart="${1:?}"; (($#)) && shift
                    typeset src="${1:?}"; (($#)) && shift
                    typeset dst="${1:?}"; (($#)) && shift

                    mkdir -p "${dst%/*}"
                    (
                        exec -a virt-sh guestfish \
                            -ra /dev/vda \
                            run \
                            : mount-ro "${ntfsPart}" / \
                            : copy-out "${src}" "${dst%/*}" \
                            : umount-all
                    )
                    [ "${src##*/}" = "${dst##*/}" ] ||
                    mv -T -- "${dst%/*}/${src##*/}" "${dst}"

                    true
                ' '' "${ntfsPart}" "${src}" "${dst}" ||
            continue
        }
        copiedCount+=1
    done
    ((copiedCount == ${#fileArr[@]})) || {
        : "Partition ${ntfsPart}: ${copiedCount} of ${#fileArr[@]} requested files copied, not archived; trying the next partition"
        continue
    }
    oc -n "${ns}" exec \
        "Pod/${hlprPod}" \
        -c "${helperPodCtr}" \
        -- \
        test -d "${podTmp}/" ||
    continue
    # The archive goes to a private file next to the final one (same filesystem; mode 0600 under the umask above) and
    # replaces it only once the read-only archive check accepts it: a failed or rejected archive never replaces or
    # truncates an existing one. The temporary name does not match guest-fs--crash-info--*.tgz. archiveTmp names it only
    # until it is renamed or removed, so the EXIT cleanup removes nothing else.
    CheckRunDir "${outDir}" "${approvedDirId}"
    archiveTmp="$(mktemp "${outDir}/.guest-fs--crash-info--${ntfsPart##*/}.tgz.XXXXXX")"
    # The archive is written through a descriptor opened before the first byte, to a file on the approved filesystem, in the
    # directory checked again once the file was open: it stays bound to that file whatever the path reaches afterwards.
    exec {archiveFd}> "${archiveTmp}"
    { [ "$(stat -L -c '%d' -- "/dev/fd/${archiveFd}")" = "${approvedDirId%%:*}" ] &&
        CheckRunDir "${outDir}" "${approvedDirId}"; } || {
        exec {archiveFd}>&-
        rm -f -- "${archiveTmp}"; archiveTmp=''
        : "The temporary archive of ${ntfsPart} is not on the run directory preflight approved; nothing was written to it and no archive was replaced."
        exit 1
    }
    archiveStatus=0
    oc -n "${ns}" exec "Pod/${hlprPod}" \
        -c "${helperPodCtr}" \
        -- \
        tar zc -C "${podTmp}/" ./ \
        1>&"${archiveFd}" ||
    archiveStatus=$?
    exec {archiveFd}>&-
    ((! archiveStatus)) || {
        rm -f -- "${archiveTmp}"; archiveTmp=''
        : "The archive of ${ntfsPart} failed with status ${archiveStatus}; no archive was replaced."
        exit "${archiveStatus}"
    }
    # The check and the rename find the archive by path, so the directory is checked again first.
    CheckRunDir "${outDir}" "${approvedDirId}" || {
        rm -f -- "${archiveTmp}"; archiveTmp=''
        : "The archive of ${ntfsPart} is not checked, its run directory is no longer the approved one; no archive was replaced."
        exit 1
    }
    # --foreground keeps the check in this process group, so an interrupt or the watcher's TERM also reaches it.
    checkStatus=0
    checkResult="$(
        timeout --foreground --signal=TERM --kill-after=5 900 python3 "${archiveCheck}" validate-artifact \
            --type archive --path "${archiveTmp}"
    )" ||
    checkStatus=$?
    printf '%s\n' "${checkResult}" 1>&2
    # Whatever the verdict, it counts only for the file in the run directory preflight approved: checked again before the
    # archive is published or rejected, so a directory replaced during the check stops the extractor.
    CheckRunDir "${outDir}" "${approvedDirId}" || {
        rm -f -- "${archiveTmp}"; archiveTmp=''
        : "The archive of ${ntfsPart} is neither published nor rejected, its run directory is no longer the approved one; no archive was replaced."
        exit 1
    }
    ((checkStatus)) || {
        renameStatus=0
        mv -fT -- "${archiveTmp}" "${outDir}/guest-fs--crash-info--${ntfsPart##*/}.tgz" || renameStatus=$?
        ((! renameStatus)) || {
            rm -f -- "${archiveTmp}"; archiveTmp=''
            : "The accepted archive of ${ntfsPart} cannot be renamed into place (status ${renameStatus}); no archive was replaced."
            exit "${renameStatus}"
        }
        archiveTmp=''
        break
    }
    rm -f -- "${archiveTmp}"; archiveTmp=''
    # Only status 1 with the check's own verdict ({"ok": false, ...}) rejects the archive; any other result (a crash, a
    # timeout) is a failure of the check itself.
    { ((checkStatus == 1)) && jq -e '.ok == false' 1> /dev/null 0<<<"${checkResult}"; } || {
        : "The read-only check of the ${ntfsPart} archive failed with status ${checkStatus}; no archive was replaced."
        exit "${checkStatus}"
    }
    : "The archive of ${ntfsPart} failed the read-only check, not kept; trying the next partition."
done 0<<<"${ntfsList}"
kill -0 ${guestfsPid} # Ensure the `virtctl guestfs` process is alive.

# Python Code to parse MEMORY.DMP
# Revisit summary validation when reliability.py is refactored.
# timeout --signal=TERM --kill-after=5 60 python3 "${scrDir}/reliability.py" write-summary \
#     --out "${outDir}" --stage-errors "${outDir}/stage-errors.jsonl" --mode rhov-snapshot-recovery \
#     --vm "${vm}" --namespace "${ns}" --run-id "${runId}" --filename extraction-summary.json 1> /dev/null || exit 1

true
