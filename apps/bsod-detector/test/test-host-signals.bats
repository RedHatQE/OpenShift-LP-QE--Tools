#!/usr/bin/env bats

bats_require_minimum_version 1.5.0
load test-helper

setup() {
  setup_temp
  SCRIPT="$REPO_ROOT/src/scripts/host/collect-host-signals.sh"
  SPLIT_LOCK_LOG="$BATS_TMPDIR/dmesg-splitlock.txt"
  cat > "$SPLIT_LOCK_LOG" <<'EOF'
[12345.678] x86/split lock detection: #AC: CPU 8/KVM/3051128 took a split_lock trap at address: 0xfffff801c684e9be
[12346.111] x86/split lock detection: #AC: CPU 4/KVM/2799267 took a split_lock trap at address: 0xfffff80275535ed3
[12347.222] x86/split lock detection: #AC: CPU 7/KVM/2823994 took a split_lock trap at address: 0x2143e8a2b36
[12348.333] some unrelated kernel line
EOF
  CLEAN_LOG="$BATS_TMPDIR/clean-dmesg.txt"
  printf '[1] boot line\n[2] nothing interesting\n' > "$CLEAN_LOG"
  DOMAIN_XML_UNMITIGATED="$BATS_TMPDIR/domain-unmitigated.xml"
  cat > "$DOMAIN_XML_UNMITIGATED" <<'EOF'
<domain>
  <features>
    <hyperv>
      <tlbflush state='on'/>
      <ipi state='on'/>
      <vapic state='on'/>
      <spinlocks state='on'/>
      <stimer state='on'/>
    </hyperv>
  </features>
</domain>
EOF
  DOMAIN_XML_MITIGATED="$BATS_TMPDIR/domain-mitigated.xml"
  cat > "$DOMAIN_XML_MITIGATED" <<'EOF'
<domain>
  <features>
    <hyperv>
      <tlbflush state='off'/>
      <ipi state='off'/>
      <vapic state='on'/>
    </hyperv>
  </features>
</domain>
EOF
  unset BSOD_DET__HOST_SIGNALS__FILE || true
  mkdir -p "$BATS_TMPDIR/mockbin"
  cat > "$BATS_TMPDIR/mockbin/virsh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$BATS_TMPDIR/mockbin/virsh"
  export PATH="$BATS_TMPDIR/mockbin:$PATH"
}

teardown() {
  # A collector the TERM test started in its own process group, if an assertion stopped the test before it ended.
  [ -z "${collector:-}" ] || kill -KILL -- "-${collector}" 2> /dev/null || true
  teardown_temp
}

# xtrace goes to stderr; keep $output as clean JSON for jq assertions.
run_host_signals() {
  run --separate-stderr bash "$SCRIPT" "$@"
}

@test "host-signals detects split-lock traps" {
  run_host_signals --log-file "$SPLIT_LOCK_LOG" --vm no-such-vm
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r '.splitLockDetected')" = "true" ]
  [ "$(echo "$output" | jq -r '.kernelSignals[] | select(.id=="split-lock-trap") | .count')" -eq 3 ]
}

@test "host-signals classifies kernel vs user trap addresses" {
  run_host_signals --log-file "$SPLIT_LOCK_LOG" --vm no-such-vm
  [ "$status" -eq 0 ]
  kernel=$(echo "$output" | jq '[.kernelSignals[] | select(.id=="split-lock-trap") | .matches[] | select(.addressSpace=="kernel")] | length')
  user=$(echo "$output" | jq '[.kernelSignals[] | select(.id=="split-lock-trap") | .matches[] | select(.addressSpace=="user")] | length')
  [ "$kernel" -eq 2 ]
  [ "$user" -eq 1 ]
}

@test "host-signals extracts kvm thread and trap address" {
  run_host_signals --log-file "$SPLIT_LOCK_LOG" --vm no-such-vm
  [ "$status" -eq 0 ]
  thread=$(echo "$output" | jq -r '.kernelSignals[] | select(.id=="split-lock-trap") | .matches[0].kvmThread')
  addr=$(echo "$output" | jq -r '.kernelSignals[] | select(.id=="split-lock-trap") | .matches[0].trapAddress')
  [ "$thread" = "CPU 8/KVM/3051128" ]
  [ "$addr" = "0xfffff801c684e9be" ]
}

@test "host-signals reports no split-lock on a clean log" {
  run_host_signals --log-file "$CLEAN_LOG" --vm no-such-vm
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r '.splitLockDetected')" = "false" ]
}

@test "host-signals links split-lock signal to bugcheck 0x00020001" {
  run_host_signals --log-file "$SPLIT_LOCK_LOG" --vm no-such-vm
  [ "$status" -eq 0 ]
  related=$(echo "$output" | jq -r '.kernelSignals[] | select(.id=="split-lock-trap") | .relatedBugCheck')
  [ "$related" = "0x00020001" ]
}

@test "host-signals emits valid JSON with required top-level keys" {
  run_host_signals --log-file "$SPLIT_LOCK_LOG" --vm no-such-vm
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.ok and (.kernelSignals|type=="array") and (.hyperv|type=="object") and (.assessment|type=="array")'
}

@test "host-signals does not claim enlightenments enabled when XML is unreadable" {
  run_host_signals --log-file "$SPLIT_LOCK_LOG" --vm no-such-vm
  [ "$status" -eq 0 ]
  # With no domain XML, must not assert the unmitigated-config claim.
  matched=$(echo "$output" | jq '[.assessment[] | select(contains("enlightenments are enabled"))] | length')
  [ "$matched" -eq 0 ]
}

@test "host-signals exits non-zero on missing log file" {
  run_host_signals --log-file "/nonexistent/log.txt" --vm no-such-vm
  [ "$status" -eq 2 ]
}

@test "host-signals reads Hyper-V features from --domain-xml" {
  run_host_signals --log-file "$SPLIT_LOCK_LOG" --vm no-such-vm --domain-xml "$DOMAIN_XML_UNMITIGATED"
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r '.hyperv.features[] | select(.name=="tlbflush") | .state')" = "on" ]
  [ "$(echo "$output" | jq -r '.hyperv.features[] | select(.name=="ipi") | .state')" = "on" ]
  [ "$(echo "$output" | jq -r '.hyperv.features[] | select(.name=="synictimer") | .state')" = "on" ]
  [ "$(echo "$output" | jq -r '.hyperv.mitigationApplied')" = "false" ]
}

@test "host-signals reports mitigation when tlbflush and ipi are off" {
  run_host_signals --log-file "$CLEAN_LOG" --vm no-such-vm --domain-xml "$DOMAIN_XML_MITIGATED"
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r '.hyperv.mitigationApplied')" = "true" ]
  matched=$(echo "$output" | jq '[.assessment[] | select(contains("Mitigation appears applied"))] | length')
  [ "$matched" -eq 1 ]
}

@test "host-signals correlates unmitigated Hyper-V with split-lock traps" {
  run_host_signals --log-file "$SPLIT_LOCK_LOG" --vm no-such-vm --domain-xml "$DOMAIN_XML_UNMITIGATED"
  [ "$status" -eq 0 ]
  matched=$(echo "$output" | jq '[.assessment[] | select(contains("enlightenments are enabled"))] | length')
  [ "$matched" -eq 1 ]
}

@test "host-signals exits non-zero on missing domain XML" {
  run_host_signals --log-file "$SPLIT_LOCK_LOG" --vm no-such-vm --domain-xml "/nonexistent/domain.xml"
  [ "$status" -eq 2 ]
}

@test "host-signals help prints usage" {
  run_host_signals --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"usage:"* ]]
  [[ "$output" == *"--log-file"* ]]
  [[ "$output" == *"--domain-xml"* ]]
}

# run_signals_file FILE ARGS...: the collector with FILE as its signal definitions (BSOD_DET__HOST_SIGNALS__FILE).
run_signals_file() {
  typeset signalsFile="$1"
  shift
  run --separate-stderr env BSOD_DET__HOST_SIGNALS__FILE="$signalsFile" bash "$SCRIPT" "$@"
}

# The matches of a mixed log, compared field by field with what the collector reported before its records were streamed:
#   order, counts, every KVM thread and trap address of a line (joined by newlines), the address space of the first
#   address (case-sensitive prefix), null for a field a line lacks (also an address without a thread), and the raw line
#   with its spaces, quotes and CR.
# shellcheck disable=SC2016 # The log line carries a literal $(...) that must never be expanded.
@test "host-signals keeps every match of a mixed log in order with all threads and addresses of a line" {
  mixedLog="$BATS_TMPDIR/mixed.log"
  {
    printf '  [1] x86/split lock detection: #AC: CPU 1/KVM/11 took a split_lock trap at address: 0xfffff80000000001  \n'
    printf '[2] KVM: entry failed "quoted" \x27single\x27 back\\slash $(not run)\n'
    printf '[3] KVM: entry failed, trap at address: 0xfffff800000000aa\n'
    printf '[4] kvm: vcpu internal error\ttab\n'
    printf '[5] x86/split lock detection: #AC: CPU 2/KVM/22 and CPU 3/KVM/33 took a split_lock trap at address: '
    printf '0x7ff00000002 address: 0xfffff80000000009\n'
    printf '[6] x86/split lock detection: #AC: CPU 4/KVM/44 took a split_lock trap at address: 0xFFFFF80000000004\r\n'
    printf '[7] unrelated\n\n'
  } > "$mixedLog"
  cat > "$BATS_TMPDIR/expected-signals.json" <<'EOF'
[{"id":"split-lock-trap","count":3,"relatedBugCheck":"0x00020001","matches":[{"raw":"  [1] x86/split lock detection: #AC: CPU 1/KVM/11 took a split_lock trap at address: 0xfffff80000000001  ","kvmThread":"CPU 1/KVM/11","trapAddress":"0xfffff80000000001","addressSpace":"kernel"},{"raw":"[5] x86/split lock detection: #AC: CPU 2/KVM/22 and CPU 3/KVM/33 took a split_lock trap at address: 0x7ff00000002 address: 0xfffff80000000009","kvmThread":"CPU 2/KVM/22\nCPU 3/KVM/33","trapAddress":"0x7ff00000002\n0xfffff80000000009","addressSpace":"user"},{"raw":"[6] x86/split lock detection: #AC: CPU 4/KVM/44 took a split_lock trap at address: 0xFFFFF80000000004\r","kvmThread":"CPU 4/KVM/44","trapAddress":"0xFFFFF80000000004","addressSpace":"user"}]},{"id":"kvm-internal-error","count":3,"relatedBugCheck":null,"matches":[{"raw":"[2] KVM: entry failed \"quoted\" 'single' back\\slash $(not run)","kvmThread":null,"trapAddress":null,"addressSpace":"unknown"},{"raw":"[3] KVM: entry failed, trap at address: 0xfffff800000000aa","kvmThread":null,"trapAddress":"0xfffff800000000aa","addressSpace":"kernel"},{"raw":"[4] kvm: vcpu internal error\ttab","kvmThread":null,"trapAddress":null,"addressSpace":"unknown"}]}]
EOF
  run_host_signals --log-file "$mixedLog" --vm no-such-vm
  [ "$status" -eq 0 ]
  [ "$(jq -cS .kernelSignals <<< "$output")" = "$(jq -cS . "$BATS_TMPDIR/expected-signals.json")" ]
}

# A log whose matches and longest line are each far beyond the 128 KiB limit of one process argument: the matches are
#   streamed to files and combined by jq reading them, within the 60 s bsod-watcher.sh allows the collector.
@test "host-signals handles a log beyond the argument size limit within the watcher's time limit" {
  bigLog="$BATS_TMPDIR/big.log"
  awk 'BEGIN {
    for (n = 1; n <= 5000; n++)
      printf "[%d.0] x86/split lock detection: #AC: CPU %d/KVM/%d took a split_lock trap at address: %s%010x\n",
        n, n % 64, 100000 + n, (n % 4 ? "0xfffff8" : "0x7f"), n
  }' > "$bigLog"
  { printf '[5000.5] KVM: entry failed '; printf '%200000s\n' '' | tr ' ' x; } >> "$bigLog"
  run --separate-stderr timeout 60 bash "$SCRIPT" --log-file "$bigLog" --vm no-such-vm --domain-xml "$DOMAIN_XML_UNMITIGATED"
  [ "$status" -eq 0 ]
  [[ "$stderr" != *'Argument list too long'* ]]
  [ "$(jq -c '[.kernelSignals[] | [.id, .count]]' <<< "$output")" = '[["split-lock-trap",5000],["kvm-internal-error",1]]' ]
  [ "$(jq -r '.kernelSignals[0] | [.matches[0].kvmThread, .matches[-1].trapAddress] | join(" ")' <<< "$output")" = \
    'CPU 1/KVM/100001 0x7f0000001388' ]
  [ "$(jq '[.kernelSignals[0].matches[] | select(.addressSpace == "kernel")] | length' <<< "$output")" -eq 3750 ]
  [ "$(jq '.kernelSignals[1].matches[0].raw | length' <<< "$output")" -eq 200027 ]
  [ "$(jq -r '.assessment[1]' <<< "$output")" = \
    'Hyper-V tlbflush/ipi enlightenments are enabled AND split-lock traps observed: matches the unmitigated HYPERVISOR_ERROR configuration.' ]
}

# The private working directory is gone after a success, an invalid pattern, a failure in the middle of the run (a
#   signal that is not an object) and a TERM (an inert virsh stand-in that only waits); TERM still ends the run.
@test "host-signals leaves no temporary file after success, failure or TERM" {
  export TMPDIR="$BATS_TMPDIR/tmp"
  mkdir "$TMPDIR"
  run_host_signals --log-file "$SPLIT_LOCK_LOG" --vm no-such-vm --domain-xml "$DOMAIN_XML_MITIGATED"
  [ "$status" -eq 0 ]
  [ -z "$(find "$TMPDIR" -mindepth 1 -print -quit)" ]
  printf '{"kernelLogSignals":[{"id":"broken","pattern":"(unclosed"}],"hypervEnlightenments":[]}\n' > "$BATS_TMPDIR/broken.json"
  run_signals_file "$BATS_TMPDIR/broken.json" --log-file "$SPLIT_LOCK_LOG" --vm no-such-vm
  [ "$status" -eq 1 ]
  [[ "$stderr" == *'invalid PCRE pattern for signal broken: (unclosed: '* ]]
  [ -z "$output" ]
  [ -z "$(find "$TMPDIR" -mindepth 1 -print -quit)" ]
  printf '{"kernelLogSignals":{},"hypervEnlightenments":[]}\n' > "$BATS_TMPDIR/broken.json"
  run_signals_file "$BATS_TMPDIR/broken.json" --log-file "$SPLIT_LOCK_LOG" --vm no-such-vm
  [ "$status" -eq 1 ]
  [[ "$stderr" == *'host-signals.json: invalid .kernelLogSignals (not an array)'* ]]
  [ -z "$(find "$TMPDIR" -mindepth 1 -print -quit)" ]
  printf '{"kernelLogSignals":["not an object"],"hypervEnlightenments":[]}\n' > "$BATS_TMPDIR/broken.json"
  run_signals_file "$BATS_TMPDIR/broken.json" --log-file "$SPLIT_LOCK_LOG" --vm no-such-vm
  [ "$status" -ne 0 ]
  [ -z "$output" ]
  [ -z "$(find "$TMPDIR" -mindepth 1 -print -quit)" ]
  # TERM to the collector's process group while the inert virsh stand-in waits: the stand-in publishes a marker, polled
  #   with a bound, so the private directory is known to exist before TERM; it is gone after it.
  printf '#!/usr/bin/env bash\n: > %q\nexec sleep 30\n' "$BATS_TMPDIR/virsh-ready" > "$BATS_TMPDIR/mockbin/virsh"
  setsid bash "$SCRIPT" --log-file "$SPLIT_LOCK_LOG" --vm no-such-vm > /dev/null 2>&1 3>&- &
  collector=$!
  typeset termStatus=0 tries=0
  while [ ! -e "$BATS_TMPDIR/virsh-ready" ] && ((tries++ < 300)); do sleep 0.1; done
  [ -e "$BATS_TMPDIR/virsh-ready" ]
  [ -n "$(find "$TMPDIR" -mindepth 1 -maxdepth 1 -type d -print -quit)" ]
  kill -TERM -- "-$collector"
  wait "$collector" || termStatus=$?
  collector=''
  [ "$termStatus" -eq 143 ]
  [ -z "$(find "$TMPDIR" -mindepth 1 -print -quit)" ]
}

# grep's own messages are part of its output only when it matched: a grep that warns (as GNU grep 2.21-3.5 does when
#   GREP_OPTIONS is set; here an inert wrapper around the real grep) and finds nothing records no match.
@test "host-signals records no match for a signal whose grep warns but finds nothing" {
  realGrep="$(type -P grep)"
  printf '#!/usr/bin/env bash\necho "grep: warning: GREP_OPTIONS is deprecated" >&2\nexec %q "$@"\n' "$realGrep" \
    > "$BATS_TMPDIR/mockbin/grep"
  chmod +x "$BATS_TMPDIR/mockbin/grep"
  run_host_signals --log-file "$CLEAN_LOG" --vm no-such-vm --domain-xml "$DOMAIN_XML_MITIGATED"
  [ "$status" -eq 0 ]
  [ "$(jq -c '[[.kernelSignals[] | [.id, .count, .matches]], .splitLockDetected]' <<< "$output")" = \
    '[[["split-lock-trap",0,[]],["kvm-internal-error",0,[]]],false]' ]
}

# Only grep status 1 is an expected no-match. A signal search that fails otherwise (here an inert wrapper that exits with
#   STUB_GREP_STATUS for the signal search, `grep -P`, and runs the real grep for everything else) fails the run with the
#   signal ID instead of being recorded as zero matches; status 2 is the invalid-pattern case tested above.
# shellcheck disable=SC2016 # The stand-in's body is written literally; it expands $1 and STUB_GREP_STATUS when it runs.
@test "host-signals fails on a signal search that errors and records no match only for grep status 1" {
  realGrep="$(type -P grep)"
  printf '#!/usr/bin/env bash\n[ "$1" != -P ] || exit "$STUB_GREP_STATUS"\nexec %q "$@"\n' "$realGrep" \
    > "$BATS_TMPDIR/mockbin/grep"
  chmod +x "$BATS_TMPDIR/mockbin/grep"
  tmpDir="$BATS_TMPDIR/tmp"
  mkdir "$tmpDir"
  for grepStatus in 3 126 137; do
    run --separate-stderr env TMPDIR="$tmpDir" STUB_GREP_STATUS="$grepStatus" bash "$SCRIPT" --log-file "$SPLIT_LOCK_LOG" \
      --vm no-such-vm --domain-xml "$DOMAIN_XML_MITIGATED"
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"cannot search the kernel log for signal split-lock-trap (grep status $grepStatus)"* ]]
    [ -z "$output" ]
    [ -z "$(find "$tmpDir" -mindepth 1 -print -quit)" ]
  done
  run --separate-stderr env STUB_GREP_STATUS=1 bash "$SCRIPT" --log-file "$SPLIT_LOCK_LOG" --vm no-such-vm \
    --domain-xml "$DOMAIN_XML_MITIGATED"
  [ "$status" -eq 0 ]
  [ "$(jq -c '[[.kernelSignals[] | [.id, .count, .matches]], .splitLockDetected]' <<< "$output")" = \
    '[[["split-lock-trap",0,[]],["kvm-internal-error",0,[]]],false]' ]
}

@test "host-signals keeps the result of empty logs and of an empty or partial signal file" {
  : > "$BATS_TMPDIR/empty.log"
  run_host_signals --log-file "$BATS_TMPDIR/empty.log" --vm no-such-vm --domain-xml "$DOMAIN_XML_MITIGATED"
  [ "$status" -eq 0 ]
  [ "$(jq -c '[[.kernelSignals[] | [.id, .count, .matches]], .splitLockDetected, .warnings]' <<< "$output")" = \
    '[[["split-lock-trap",0,[]],["kvm-internal-error",0,[]]],false,[]]' ]
  printf '\n\n   \n\t\n' > "$BATS_TMPDIR/blank.log"
  run_host_signals --log-file "$BATS_TMPDIR/blank.log" --vm no-such-vm
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.kernelSignals[].count]' <<< "$output")" = '[0,0]' ]
  # Kept as before on purpose: a signal without an id is reported as "null", a numeric relatedBugCheck as a string,
  #   and no feature definition counts as mitigated.
  printf '{"kernelLogSignals":[{"pattern":"KVM"},{"id":"numeric","pattern":"split","relatedBugCheck":32}],' \
    > "$BATS_TMPDIR/partial.json"
  printf '"hypervEnlightenments":[]}\n' >> "$BATS_TMPDIR/partial.json"
  run_signals_file "$BATS_TMPDIR/partial.json" --log-file "$SPLIT_LOCK_LOG" --vm no-such-vm --domain-xml "$DOMAIN_XML_UNMITIGATED"
  [ "$status" -eq 0 ]
  [ "$(jq -c '[[.kernelSignals[] | [.id, .count, .relatedBugCheck]], .splitLockDetected, .hyperv]' <<< "$output")" = \
    '[[["null",3,null],["numeric",3,"32"]],false,{"features":[],"mitigationApplied":true}]' ]
  printf '{"kernelLogSignals":[],"hypervEnlightenments":[]}\n' > "$BATS_TMPDIR/partial.json"
  run_signals_file "$BATS_TMPDIR/partial.json" --log-file "$SPLIT_LOCK_LOG" --vm no-such-vm --domain-xml "$DOMAIN_XML_UNMITIGATED"
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.kernelSignals, .splitLockDetected, .hyperv.features]' <<< "$output")" = '[[],false,[]]' ]
}

# A policy of several JSON documents is refused before any scan, also when the last one is valid (the earlier ones hold
#   null rule lists, which `jq -e` on the last result would not see): no output, nothing left in TMPDIR.
@test "host-signals refuses a policy file of more than one JSON document" {
  export TMPDIR="$BATS_TMPDIR/tmp"
  mkdir "$TMPDIR"
  valid="$(jq -c . "$REPO_ROOT/src/data/host-signals.json")"
  for policy in "{\"kernelLogSignals\":null,\"hypervEnlightenments\":null} ${valid}" "${valid} ${valid}"; do
    printf '%s\n' "$policy" > "$BATS_TMPDIR/multi.json"
    run_signals_file "$BATS_TMPDIR/multi.json" --log-file "$SPLIT_LOCK_LOG" --vm no-such-vm \
      --domain-xml "$DOMAIN_XML_UNMITIGATED"
    [ "$status" -eq 1 ]
    [[ "$stderr" == *'collect-host-signals: host-signals.json: not exactly one JSON document'* ]]
    [ -z "$output" ]
    [ -z "$(find "$TMPDIR" -mindepth 1 -print -quit)" ]
  done
  # The same valid policy as one document is accepted.
  printf '%s\n' "$valid" > "$BATS_TMPDIR/multi.json"
  run_signals_file "$BATS_TMPDIR/multi.json" --log-file "$SPLIT_LOCK_LOG" --vm no-such-vm \
    --domain-xml "$DOMAIN_XML_UNMITIGATED"
  [ "$status" -eq 0 ]
  [ "$(jq -r .ok <<< "$output")" = true ]
}

# dmesg and journalctl are inert stand-ins that print a synthetic log (STUB_OUT) or nothing; no host log is read.
# shellcheck disable=SC2016 # The stand-in's body is written literally; it expands STUB_OUT when it runs.
@test "host-signals reads dmesg and journalctl output and warns when they print nothing" {
  for tool in dmesg journalctl; do
    printf '#!/usr/bin/env bash\n[ -z "${STUB_OUT:-}" ] || cat -- "$STUB_OUT"\n' > "$BATS_TMPDIR/mockbin/$tool"
    chmod +x "$BATS_TMPDIR/mockbin/$tool"
  done
  export STUB_OUT="$SPLIT_LOCK_LOG"
  run_host_signals --dmesg --vm no-such-vm
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.splitLockDetected, .kernelSignals[0].count]' <<< "$output")" = '[true,3]' ]
  run_host_signals --vm no-such-vm --since 1h
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.splitLockDetected, .kernelSignals[0].count]' <<< "$output")" = '[true,3]' ]
  unset STUB_OUT
  run_host_signals --dmesg --vm no-such-vm
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.kernelSignals[].count]' <<< "$output")" = '[0,0]' ]
  jq -e '.warnings | index("dmesg returned no output (may need root)") != null' <<< "$output"
  run_host_signals --vm no-such-vm --since 3h
  [ "$status" -eq 0 ]
  jq -e '.warnings | index("journalctl -k returned no output for window '"'"'3h'"'"' (may need root or --dmesg)") != null' \
    <<< "$output"
}
