#!/usr/bin/env python3
import base64
import contextlib
import hashlib
import importlib.util
import io
import json
import os
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock


APP = Path(__file__).resolve().parents[1]
HOST = APP / 'src' / 'scripts' / 'host'
RELIABILITY = HOST / 'reliability.py'
FIXTURES = APP / 'test' / 'fixtures'


def RunHelper(*args, stdin=''):
    return subprocess.run(
        [sys.executable, str(RELIABILITY), *args], input=stdin, text=True,
        capture_output=True, check=False, timeout=10,
    )


def PngBytes():
    import zlib

    def Chunk(kind, payload):
        return struct.pack('>I', len(payload)) + kind + payload + struct.pack('>I', zlib.crc32(kind + payload) & 0xFFFFFFFF)

    scanline = b'\x00' + bytes(3)
    return b'\x89PNG\r\n\x1a\n' + Chunk(b'IHDR', struct.pack('>II5B', 1, 1, 8, 2, 0, 0, 0)) + Chunk(b'IDAT', zlib.compress(scanline)) + Chunk(b'IEND', b'')


def ElfBytes():
    data = bytearray(124)
    data[:16] = b'\x7fELF\x02\x01\x01' + bytes(9)
    struct.pack_into('<H', data, 0x10, 4)
    struct.pack_into('<Q', data, 0x20, 64)
    struct.pack_into('<H', data, 0x34, 64)
    struct.pack_into('<HH', data, 0x36, 56, 1)
    struct.pack_into('<IIQ', data, 64, 1, 0, 120)
    struct.pack_into('<Q', data, 64 + 32, 4)
    data[120:] = b'CORE'
    return bytes(data)


def Pagedu64Bytes(code=1):
    data = bytearray(0x2000)
    data[:8] = b'PAGEDU64'
    struct.pack_into('<I', data, 0x38, code)
    return bytes(data)


def MemoryTargz(payload):
    '''virtctl-style tar.gz with one vm.memory.dump member holding `payload`.'''
    import gzip
    import tarfile

    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode='w') as tar:
        info = tarfile.TarInfo(name='vm.memory.dump')
        info.size = len(payload)
        tar.addfile(info, io.BytesIO(payload))
    return gzip.compress(buffer.getvalue())


def KubevirtMemoryTargz():
    '''virtctl-style tar.gz whose .memory.dump has KubeVirt e_ehsize=0 / empty phdrs.'''
    header = bytearray(64)
    header[:16] = b'\x7fELF\x02\x01\x01' + bytes(9)
    struct.pack_into('<H', header, 0x10, 4)
    struct.pack_into('<H', header, 0x34, 0)
    return MemoryTargz(bytes(header) + bytes(64))


def EvtxBytes():
    data = bytearray(4096)
    data[:8] = b'ElfFile\x00'
    struct.pack_into('<I', data, 0x78, 4096)
    return bytes(data)


class ReliabilityTests(unittest.TestCase):
    def test_unknown_domstate_fails_at_threshold_instead_of_looping(self):
        for misses in (2, 3, 108):
            result = RunHelper(
                'decision', '--misses', str(misses), '--threshold', '2',
                '--domstate', 'unknown', '--vmi-phase', 'Running', '--pod-present',
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(json.loads(result.stdout)['reason'], 'ambiguous-domstate-unknown')

    def test_current_pvpanic_corroborates_unavailable_domstate(self):
        result = RunHelper(
            'decision', '--misses', '2', '--threshold', '2', '--domstate', 'unavailable',
            '--vmi-phase', 'Running', '--pod-present', '--pvpanic',
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)['decision'], 'capture')

    def test_running_domain_after_guest_agent_loss_is_captured(self):
        result = RunHelper(
            'decision', '--misses', '2', '--threshold', '2', '--domstate', 'running',
            '--vmi-phase', 'Running', '--pod-present',
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        decision = json.loads(result.stdout)
        self.assertEqual(decision['decision'], 'capture')
        self.assertEqual(decision['reason'], 'qga-threshold-domstate-running')

    def DriveProgress(self, samples, idleSamples=3):
        with tempfile.TemporaryDirectory() as temporary:
            state = Path(temporary) / 'progress-state.json'
            last = None
            for text in samples:
                last = RunHelper(
                    'progress-step', '--device', 'vda', '--state', str(state),
                    '--idle-samples', str(idleSamples), stdin=text,
                )
                if last.returncode != 0 or json.loads(last.stdout)['status'] in {'complete', 'failure'}:
                    return last
            return last

    def test_write_progress_then_quiescence_completes(self):
        samples = json.loads((FIXTURES / 'domstats-progress.json').read_text(encoding='utf-8'))
        result = self.DriveProgress(samples)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)['reason'], 'progress-then-quiescence')

    def test_no_progress_at_baseline_completes_but_missing_statistics_fail(self):
        samples = json.loads((FIXTURES / 'domstats-no-progress.json').read_text(encoding='utf-8'))
        result = self.DriveProgress(samples)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)['reason'], 'pre-quiescent-at-baseline')

        missing = json.loads((FIXTURES / 'domstats-missing.json').read_text(encoding='utf-8'))
        result = self.DriveProgress(missing)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(json.loads(result.stdout)['reason'], 'statistics-unavailable')

    def test_structural_artifact_validation(self):
        samples = {'screenshot': PngBytes(), 'memory': ElfBytes(), 'dump': Pagedu64Bytes(), 'evtx': EvtxBytes()}
        with tempfile.TemporaryDirectory() as temporary:
            for kind, data in samples.items():
                path = Path(temporary) / kind
                path.write_bytes(data)
                result = RunHelper('validate-artifact', '--type', kind, '--path', str(path))
                self.assertEqual(result.returncode, 0, (kind, result.stdout, result.stderr))
            # A truncated dump (signature only) fails closed; a complete 0x2000-byte header passes.
            shortDump = Path(temporary) / 'short.dmp'
            shortDump.write_bytes(b'PAGEDU64' + bytes(8))
            short = RunHelper('validate-artifact', '--type', 'dump', '--path', str(shortDump))
            self.assertNotEqual(short.returncode, 0, short.stdout)
            self.assertEqual(json.loads(short.stdout)['format'], 'dump[truncated]')
            fullDump = Path(temporary) / 'full.dmp'
            fullDump.write_bytes(Pagedu64Bytes())
            ok = RunHelper('validate-artifact', '--type', 'dump', '--path', str(fullDump))
            self.assertEqual(ok.returncode, 0, ok.stdout)
            self.assertEqual(json.loads(ok.stdout)['format'], 'dump')

    def test_truncated_and_malformed_artifacts_fail(self):
        malformed = {
            'screenshot': b'\x89PNG\r\n\x1a\nfixture',
            'memory': b'\x7fELFfixture',
            'dump': b'NOTADUMP' + bytes(8),
            'evtx': b'ElfFile\x00fixture',
        }
        with tempfile.TemporaryDirectory() as temporary:
            for kind, data in malformed.items():
                path = Path(temporary) / kind
                path.write_bytes(data)
                self.assertNotEqual(RunHelper('validate-artifact', '--type', kind, '--path', str(path)).returncode, 0, kind)
            badMini = Path(temporary) / 'bad-mini'
            badMini.write_bytes(b'MDMP' + bytes(40))
            self.assertNotEqual(RunHelper('validate-artifact', '--type', 'dump', '--path', str(badMini)).returncode, 0)
            trailing = Path(temporary) / 'memory-with-status'
            trailing.write_bytes(ElfBytes() + b'Domain dumped successfully\n')
            self.assertNotEqual(RunHelper('validate-artifact', '--type', 'memory', '--path', str(trailing)).returncode, 0)

    def test_kubevirt_nonstandard_memory_targz_is_accepted(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / 'vm-memory.elf.tar.gz'
            path.write_bytes(KubevirtMemoryTargz())
            result = RunHelper('validate-artifact', '--type', 'memory', '--path', str(path))
            self.assertEqual(result.returncode, 0, result.stdout)
            self.assertEqual(json.loads(result.stdout)['format'], 'tar.gz[elf]')

    def test_memory_targz_without_its_gzip_trailer_is_rejected_in_both_layouts(self):
        # Only the 8-byte gzip trailer (CRC-32 and length) is cut, so every tar member is still intact. The KubeVirt layout
        #   (no program headers) and a standard ELF core (one program header) each pass intact and fail cut.
        layouts = {'kubevirt': KubevirtMemoryTargz(), 'standard': MemoryTargz(ElfBytes())}
        with tempfile.TemporaryDirectory() as temporary:
            for (layout, data) in layouts.items():
                for (variant, payload, expected) in (('intact', data, (0, True, 'tar.gz[elf]')),
                                                     ('trailer-cut', data[:-8], (1, False, 'tar.gz-corrupt'))):
                    with self.subTest(layout=layout, variant=variant):
                        path = Path(temporary) / f'{layout}-{variant}.elf.tar.gz'
                        path.write_bytes(payload)
                        result = RunHelper('validate-artifact', '--type', 'memory', '--path', str(path))
                        reply = json.loads(result.stdout)
                        self.assertEqual((result.returncode, reply['ok'], reply['format']), expected, result.stdout)

    def test_summary_verifies_a_present_manifest_without_interpreting_stage_results(self):
        with tempfile.TemporaryDirectory() as temporary:
            out = Path(temporary)
            (out / 'MEMORY.DMP').write_bytes(Pagedu64Bytes())
            (out / 'vm-memory.elf').write_bytes(ElfBytes())
            (out / 'System.evtx').write_bytes(EvtxBytes())
            (out / 'recovery.log').write_text('fixture\n', encoding='utf-8')
            (out / 'recovery-metadata.json').write_text('{"runId":"fixture-run"}\n', encoding='utf-8')
            artifactNames = ['MEMORY.DMP', 'vm-memory.elf', 'System.evtx', 'recovery-metadata.json']

            def WriteManifest():
                rows = [f'{hashlib.sha256((out / name).read_bytes()).hexdigest()}  {name}\n' for name in artifactNames]
                (out / 'checksums.sha256').write_text(''.join(rows), encoding='utf-8')

            def Summarize():
                return RunHelper(
                    'write-summary', '--out', str(out), '--stage-errors', str(errors),
                    '--mode', 'rhov-snapshot-recovery', '--vm', 'fixture-vm', '--namespace', 'fixture-ns',
                    '--run-id', 'fixture-run',
                )

            WriteManifest()
            errors = out / 'stage-errors.jsonl'
            errors.write_text('', encoding='utf-8')
            result = Summarize()
            self.assertEqual(result.returncode, 0, result.stdout)
            summary = json.loads((out / 'evidence-summary.json').read_text(encoding='utf-8'))
            self.assertTrue(summary['ok'])
            self.assertNotIn('screenshot', summary['missingRequiredArtifactTypes'])
            # A present manifest is still verified.
            (out / 'recovery-metadata.json').write_text('{"runId":"fixture-run","extra":1}\n', encoding='utf-8')
            tampered = Summarize()
            self.assertNotEqual(tampered.returncode, 0)
            self.assertIn('manifest-hash-mismatch', tampered.stdout)
            # A stale events.json reporting failure is an ordinary JSON artifact, not a failed stage.
            (out / 'events.json').write_text('{"ok":false}\n', encoding='utf-8')
            artifactNames.append('events.json')
            WriteManifest()
            stale = Summarize()
            self.assertEqual(stale.returncode, 0, stale.stdout)
            self.assertNotIn('stage-result-reports-failure', stale.stdout)

    def test_summary_requires_no_stage_result_file(self):
        with tempfile.TemporaryDirectory() as temporary:
            out = Path(temporary)
            (out / 'MEMORY.DMP').write_bytes(Pagedu64Bytes())
            (out / 'System.evtx').write_bytes(EvtxBytes())
            (out / 'recovery.log').write_text('fixture\n', encoding='utf-8')
            (out / 'recovery-metadata.json').write_text('{"ok":true}\n', encoding='utf-8')
            (out / 'checksums.sha256').write_text('fixture\n', encoding='utf-8')
            errors = out / 'stage-errors.jsonl'
            errors.write_text('', encoding='utf-8')
            result = RunHelper(
                'write-summary', '--out', str(out), '--stage-errors', str(errors),
                '--mode', 'rhov-snapshot-recovery', '--vm', 'fixture', '--namespace', 'fixture',
            )
            # The malformed manifest still fails the summary, but no stage result (events.json or the obsolete
            # dump-header result) is listed as missing.
            self.assertNotEqual(result.returncode, 0)
            body = json.loads(result.stdout)
            self.assertEqual([], [item for item in body['missingRequiredArtifactTypes'] if item.startswith('json:')])
            self.assertEqual([{'stage': 'checksum', 'error': 'malformed manifest entry at line 1'}],
                             body['stageErrors'])

    def test_disk_target_maps_to_exact_vmi_pvc(self):
        vmi = {
            'spec': {'volumes': [
                {'name': 'rootdisk', 'persistentVolumeClaim': {'claimName': 'root-pvc'}},
                {'name': 'tools', 'containerDisk': {'image': 'example.invalid/tools'}},
                {'name': 'data', 'dataVolume': {'name': 'data-pvc'}},
            ]}
        }
        # XML attributes use single quotes; outer double quotes avoid escapes (BP string rule).
        xml = """<domain><devices>
          <disk><target dev='vda'/><alias name='ua-rootdisk'/></disk>
          <disk><target dev='vdb'/><alias name='ua-tools'/></disk>
          <disk><target dev='vdc'/><alias name='ua-data'/></disk>
        </devices></domain>"""
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / 'vmi.json').write_text(json.dumps(vmi), encoding='utf-8')
            (root / 'domain.xml').write_text(xml, encoding='utf-8')
            selected = RunHelper('map-disk', '--vmi-json', str(root / 'vmi.json'), '--domain-xml', str(root / 'domain.xml'), '--target', 'vda')
            self.assertEqual(selected.returncode, 0, selected.stdout)
            self.assertEqual(json.loads(selected.stdout)['guestPvc'], 'root-pvc')
            ambiguous = RunHelper('map-disk', '--vmi-json', str(root / 'vmi.json'), '--domain-xml', str(root / 'domain.xml'))
            self.assertNotEqual(ambiguous.returncode, 0)
            wrong = RunHelper('map-disk', '--vmi-json', str(root / 'vmi.json'), '--domain-xml', str(root / 'domain.xml'), '--target', 'vdb')
            self.assertNotEqual(wrong.returncode, 0)


# bridge--host-guest.py (run by bsod-watcher.sh and, for every guest call, preflight-rhov.sh): every test replaces
#   `subprocess.run` with FakeOC and the module clock with FakeClock, so no process, cluster, guest or real sleep is
#   reachable. The replies and targets below are inline, inert fixtures.
BRIDGE = HOST / 'bridge--host-guest.py'
QGA_REPLIES = {
    'guest-ping': {'return': {}},
    'guest-exec': {'return': {'pid': 4242}},
    'guest-exec-status-running': {'return': {'exited': False}},
    'guest-exec-status-exited': {
        'return': {'exited': True, 'exitcode': 3, 'out-data': 'Zml4dHVyZSBzdGRvdXQK', 'err-data': 'Zml4dHVyZSBzdGRlcnIK'},
    },
    'guest-exec-status-exited-zero': {'return': {'exited': True, 'exitcode': 0, 'out-data': 'Zml4dHVyZSBvawo='}},
    'guest-exec-status-no-exitcode': {'return': {'exited': True}},
    # Synthetic stand-in for PowerShell refusing a script under a restrictive execution policy.
    'guest-exec-status-policy-blocked': {'return': {'exited': True, 'exitcode': 1, 'err-data': 'RmlsZSBDOlxXaW5kb3dzXFRlbXBcZml4dHVyZS1jaGVjay5wczEgY2Fubm90IGJlIGxvYWRlZCBiZWNhdXNlIHJ1bm5pbmcgc2NyaXB0cyBpcyBkaXNhYmxlZCBvbiB0aGlzIHN5c3RlbS4K'}},
    'guest-exec-without-pid': {'return': {}},
    'guest-file-open': {'return': 1000},
    # guest-file-write: FakeOC acknowledges exactly the bytes of the chunk it was given, as the agent does (see FakeOC).
    'guest-file-close': {'return': {}},
    'reply-without-return': {'error': {'class': 'GenericError', 'desc': 'fixture agent error'}},
}
BRIDGE_TARGETS = {
    'explicit': {
        'BSOD_DET__NS': 'fixture-ns', 'BSOD_DET__VM__NAME': 'fixture-vm', 'BSOD_DET__POD__NAME': 'virt-launcher-fixture-vm-abcde',
    },
    # The names preflight-rhov.sh exports (bsod-runner.sh passes them on to the watcher).
    'callerExport': {
        'BSOD_DET__NAMESPACE': 'fixture-ns', 'BSOD_DET__VM__NAME': 'fixture-vm',
        'BSOD_DET__POD__NAME': 'virt-launcher-fixture-vm-abcde', 'BSOD_DET__DOMAIN__NAME': 'fixture-ns_fixture-vm',
    },
    # Overlays on top of `explicit`.
    'invalid': {
        'namespaceMismatch': {'BSOD_DET__NAMESPACE': 'other-ns'},
        'domainMismatch': {'BSOD_DET__DOMAIN__NAME': 'other-ns_fixture-vm'},
        'upperCaseVM': {'BSOD_DET__VM__NAME': 'Fixture-VM'},
        'underscoreNamespace': {'BSOD_DET__NS': 'fixture_ns'},
        'optionLikePod': {'BSOD_DET__POD__NAME': '--kubeconfig=fixture'},
        'longNamespace': {'BSOD_DET__NS': 'n' * 64},
        'longVM': {'BSOD_DET__VM__NAME': 'v' * 254},
    },
}


def LoadBridge():
    '''Import bridge--host-guest.py as a fresh module object.'''
    spec = importlib.util.spec_from_file_location('bridge_host_guest', BRIDGE)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def AgentArgv(timeout, qmpCommand, ns='fixture-ns', vmName='fixture-vm', podName='virt-launcher-fixture-vm-abcde'):
    '''The exact `oc` argv the bridge must build for one agent command.'''
    return [
        'oc', '-n', ns, 'exec', podName, '-c', 'compute', '--',
        'virsh', 'qemu-agent-command', '--timeout', str(timeout), f'{ns}_{vmName}', json.dumps(qmpCommand),
    ]


class MockViolation(BaseException):
    '''Raised by FakeOC for a call it must refuse; not an Exception, so the bridge's handlers cannot absorb it.'''


class Delayed:
    '''
    A FakeOC entry that takes `seconds` on the FakeClock before `entry` answers it. Past its subprocess timeout the call
    is cut off there instead, as subprocess.run does (TimeoutExpired); no real time passes.
    '''

    def __init__(self, seconds, entry):
        (self.seconds, self.entry) = (seconds, entry)


class FakeOC:
    '''
    Inert `subprocess.run` stand-in: records each call and answers from QGA_REPLIES; it never starts a process.

    Each scripted entry answers one call in order: a QGA_REPLIES key, 'guest-file-write' (acknowledges every byte of
    its chunk), an (exitCode, stdout, stderr) tuple, an exception to raise, 'refuse' (a MockViolation) or one of these
    wrapped in Delayed. Unscripted calls get the reply for their QMP command (guest-exec-status: exited with code 0). A call that is not a bridge agent command (exact argv shape,
    numeric --timeout, one of AGENT_COMMANDS), whose subprocess timeout is not the virsh wait plus 5s (a status poll's
    may be lower, but above 0) or whose scripted reply key names another command is recorded in `violations` and
    raises MockViolation. Each subprocess timeout is kept in `processTimeouts`; Delayed entries move `clock`.
    '''

    AGENT_COMMANDS = ('guest-ping', 'guest-exec', 'guest-exec-status', 'guest-file-open', 'guest-file-write', 'guest-file-close')

    def __init__(self, *scripted):
        self.scripted = list(scripted)
        self.calls = []
        self.violations = []
        self.processTimeouts = []
        self.clock = None

    def Refuse(self, reason):
        self.violations.append(reason)
        raise MockViolation(reason)

    def __call__(self, argv, **kwargs):
        self.calls.append(argv)
        isAgentCommand = (
            (len(argv) == 14) and (argv[:2] == ['oc', '-n']) and (argv[3] == 'exec') and
            (argv[5:11] == ['-c', 'compute', '--', 'virsh', 'qemu-agent-command', '--timeout'])
        )
        if not (isAgentCommand and argv[11].isdigit()):
            self.Refuse(f'unexpected command reached the oc stand-in: {argv}')
        execute = json.loads(argv[13]).get('execute')
        (processTimeout, processLimit) = (kwargs.get('timeout'), int(argv[11]) + 5)
        isBoundedPoll = (
            (execute == 'guest-exec-status') and isinstance(processTimeout, (int, float)) and
            not isinstance(processTimeout, bool) and (0 < processTimeout < processLimit)
        )
        if ((processTimeout != processLimit) and not isBoundedPoll) or kwargs.get('check') is not False:
            self.Refuse(f'unexpected subprocess options: {kwargs}')
        self.processTimeouts.append(processTimeout)
        if execute not in self.AGENT_COMMANDS:
            self.Refuse(f'unexpected QMP command: {argv[13]}')
        entry = self.scripted.pop(0) if self.scripted else None
        if isinstance(entry, Delayed):
            if self.clock is None:
                self.Refuse('a Delayed entry needs the FakeClock')
            if (entry.seconds > processTimeout):
                self.clock.Advance(processTimeout)
                raise subprocess.TimeoutExpired(argv, processTimeout)
            self.clock.Advance(entry.seconds)
            entry = entry.entry
        if (entry == 'refuse'):
            self.Refuse('scripted refusal')
        if isinstance(entry, str) and (entry != 'reply-without-return'):
            # A reply key names its command, possibly with a -<scenario> suffix; the longest match is that command.
            keyCommand = max((name for name in self.AGENT_COMMANDS if entry == name or entry.startswith(f'{name}-')), key=len, default=None)
            if keyCommand != execute:
                self.Refuse(f'scripted reply {entry!r} answers {execute}')
        if isinstance(entry, BaseException):
            raise entry
        if isinstance(entry, tuple):
            (exitCode, stdout, stderr) = entry
            return subprocess.CompletedProcess(argv, exitCode, stdout, stderr)
        if entry is None:
            entry = 'guest-exec-status-exited-zero' if (execute == 'guest-exec-status') else execute
        if (entry == 'guest-file-write'):
            chunk = base64.b64decode(json.loads(argv[13])['arguments']['buf-b64'])
            return subprocess.CompletedProcess(argv, 0, json.dumps({'return': {'count': len(chunk), 'eof': False}}), '')
        return subprocess.CompletedProcess(argv, 0, json.dumps(QGA_REPLIES[entry]), '')

    def Commands(self):
        '''The QMP command names sent, in order.'''
        return [json.loads(argv[13])['execute'] for argv in self.calls]


class FakeClock:
    '''Monotonic clock advanced only by the bridge's sleeps and Delayed FakeOC calls; any wall-clock read fails the test.'''

    def __init__(self):
        self.now = 1000.0
        self.sleeps = []

    def monotonic(self):
        return self.now

    def sleep(self, seconds):
        self.sleeps.append(seconds)
        self.now += seconds

    def Advance(self, seconds):
        '''Time a FakeOC call takes; not a bridge sleep, so not recorded in `sleeps`.'''
        self.now += seconds

    def time(self):
        raise AssertionError('bridge--host-guest read the wall clock')


class BridgeTestCase(unittest.TestCase):
    '''Runs the bridge CLI or class with FakeOC, FakeClock and an exact environment.'''

    def setUp(self):
        self.module = LoadBridge()

    @contextlib.contextmanager
    def Patched(self, fakeOC, environ):
        '''Patch `subprocess.run`, the clock and `os.environ` inside the `with` block only; yield the FakeClock.'''
        clock = FakeClock()
        fakeOC.clock = clock
        with contextlib.ExitStack() as stack:
            stack.enter_context(mock.patch.object(self.module.subprocess, 'run', fakeOC))
            for name in ('monotonic', 'sleep', 'time'):
                stack.enter_context(mock.patch.object(self.module.time, name, getattr(clock, name)))
            stack.enter_context(mock.patch.dict(os.environ, environ, clear=True))
            yield clock

    def RunCLI(self, *args, fakeOC=None, environ=None):
        '''Return (status, stdout, stderr, fakeOC, clock) of one Main() call.'''
        fakeOC = fakeOC or FakeOC()
        environ = BRIDGE_TARGETS['explicit'] if environ is None else environ
        (stdout, stderr) = (io.StringIO(), io.StringIO())
        with self.Patched(fakeOC, environ) as clock, contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            status = self.module.Main(['bridge--host-guest.py', *args])
        self.assertEqual(fakeOC.violations, [])
        return (status, stdout.getvalue(), stderr.getvalue(), fakeOC, clock)

    def AssertOneLineError(self, result, message):
        (status, stdout, stderr, fakeOC, _) = result
        self.assertEqual((status, stdout, stderr), (1, '', f'bridge--host-guest: {message}\n'))
        return fakeOC


class BridgeTargetTests(BridgeTestCase):
    def test_ExplicitTarget_PingUsesComputeContainerAndDerivedDomain(self):
        (status, stdout, stderr, fakeOC, _) = self.RunCLI('ping')
        self.assertEqual((status, stdout, stderr), (0, '{}\n', ''))
        self.assertEqual(fakeOC.calls, [AgentArgv(10, {'execute': 'guest-ping'})])

    def test_CallerExportedTarget_BuildsTheSameCommand(self):
        for environ in (BRIDGE_TARGETS['callerExport'], {**BRIDGE_TARGETS['callerExport'], **BRIDGE_TARGETS['explicit']},
                        {**BRIDGE_TARGETS['explicit'], 'BSOD_DET__DOMAIN__NAME': ''}):
            with self.subTest(environ=sorted(environ)):
                (status, _, _, fakeOC, _) = self.RunCLI('ping', environ=environ)
                self.assertEqual((status, fakeOC.calls), (0, [AgentArgv(10, {'execute': 'guest-ping'})]))

    def test_MissingTargetSetting_ExitsOneBeforeTransport(self):
        expected = {
            'BSOD_DET__NS': 'BSOD_DET__NS or BSOD_DET__NAMESPACE is not set.',
            'BSOD_DET__VM__NAME': 'BSOD_DET__VM__NAME is not set.',
            'BSOD_DET__POD__NAME': 'BSOD_DET__POD__NAME is not set.',
        }
        for (key, message) in expected.items():
            with self.subTest(missing=key):
                environ = {name: value for (name, value) in BRIDGE_TARGETS['explicit'].items() if name != key}
                self.assertEqual(self.AssertOneLineError(self.RunCLI('ping', environ=environ), message).calls, [])

    def test_EmptyTargetSetting_ExitsOneBeforeTransport(self):
        for key in ('BSOD_DET__NS', 'BSOD_DET__VM__NAME', 'BSOD_DET__POD__NAME'):
            with self.subTest(empty=key):
                environ = {**BRIDGE_TARGETS['explicit'], key: ''}
                self.assertEqual(self.AssertOneLineError(self.RunCLI('ping', environ=environ), f'{key} is empty.').calls, [])
        environ = {**BRIDGE_TARGETS['callerExport'], 'BSOD_DET__NAMESPACE': ''}
        self.assertEqual(self.AssertOneLineError(self.RunCLI('ping', environ=environ), 'BSOD_DET__NAMESPACE is empty.').calls, [])

    def test_MalformedOrInconsistentTarget_ExitsOneBeforeTransport(self):
        expected = {
            'namespaceMismatch': 'BSOD_DET__NS and BSOD_DET__NAMESPACE differ.',
            'domainMismatch': "BSOD_DET__DOMAIN__NAME 'other-ns_fixture-vm' is not the target domain 'fixture-ns_fixture-vm'.",
            'upperCaseVM': "The VM name 'Fixture-VM' is not a Kubernetes name.",
            'underscoreNamespace': "The Namespace 'fixture_ns' is not a Kubernetes name.",
            'optionLikePod': "The virt-launcher Pod name '--kubeconfig=fixture' is not a Kubernetes name.",
            'longNamespace': f"The Namespace {'n' * 64!r} is not a Kubernetes name.",
            'longVM': f"The VM name {'v' * 254!r} is not a Kubernetes name.",
        }
        self.assertEqual(sorted(expected), sorted(BRIDGE_TARGETS['invalid']))
        for (name, overlay) in BRIDGE_TARGETS['invalid'].items():
            with self.subTest(invalid=name):
                environ = {**BRIDGE_TARGETS['explicit'], **overlay}
                self.assertEqual(self.AssertOneLineError(self.RunCLI('exec', 'fixture.exe', environ=environ), expected[name]).calls, [])

    def test_TargetIsInstanceStateReadAtConstruction(self):
        with self.Patched(FakeOC(), BRIDGE_TARGETS['explicit']):
            fromEnviron = self.module.GuestAgent()
            fromArguments = self.module.GuestAgent('other-ns', 'other-vm', 'virt-launcher-other-vm-fghij')
            os.environ['BSOD_DET__VM__NAME'] = 'changed-vm'
            later = self.module.GuestAgent()
        self.assertEqual((fromEnviron.ns, fromEnviron.vmName, fromEnviron.podName, fromEnviron.domain),
                         ('fixture-ns', 'fixture-vm', 'virt-launcher-fixture-vm-abcde', 'fixture-ns_fixture-vm'))
        self.assertEqual((fromArguments.domain, fromArguments.podName), ('other-ns_other-vm', 'virt-launcher-other-vm-fghij'))
        self.assertEqual(later.domain, 'fixture-ns_changed-vm')
        # Arguments never mix with the environment: all three replace it (and its BSOD_DET__DOMAIN__NAME), some are refused.
        with self.Patched(FakeOC(), BRIDGE_TARGETS['callerExport']):
            fromArguments = self.module.GuestAgent('other-ns', 'other-vm', 'virt-launcher-other-vm-fghij')
            self.assertEqual((fromArguments.domain, fromArguments.podName), ('other-ns_other-vm', 'virt-launcher-other-vm-fghij'))
            for partial in (('other-ns',), ('other-ns', 'other-vm'), (None, None, 'virt-launcher-other-vm-fghij')):
                with self.subTest(partial=partial), self.assertRaisesRegex(self.module.TargetError, 'or none of them'):
                    self.module.GuestAgent(*partial)
        # No module-level target or discovery state.
        for name in ('NS', 'VM', 'POD', 'DOM', '_resolved', 'resolve_target', '_resolve_pod'):
            self.assertFalse(hasattr(self.module, name), name)


class BridgeCLITests(BridgeTestCase):
    def test_NoArgumentsOrHelp_PrintUsageWithoutTargetOrTransport(self):
        for (args, expectedStatus) in (((), 2), (('-h',), 0), (('--help',), 0)):
            with self.subTest(args=args):
                (status, stdout, stderr, fakeOC, _) = self.RunCLI(*args, environ={})
                self.assertEqual((status, stderr, fakeOC.calls), (expectedStatus, '', []))
                self.assertIn('bridge--host-guest.py psfile <local.ps1>', stdout)
                self.assertIn('BSOD_DET__NAMESPACE', stdout)
                self.assertNotIn('exec-crash', stdout)

    def test_UnknownOrUnsupportedCommand_ExitsTwoWithoutTargetOrTransport(self):
        # The bridge has no crash launcher or other extra subcommands: these names are refused like any unknown one.
        for subCmd in ('exec-crash', 'get', 'exec-nowait', 'bogus'):
            with self.subTest(subCmd=subCmd):
                (status, stdout, stderr, fakeOC, _) = self.RunCLI(subCmd, 'fixture-a', 'fixture-b', environ={})
                self.assertEqual((status, stdout, stderr, fakeOC.calls), (2, '', f'Unknown cmd: {subCmd}\n', []))
        self.assertFalse(hasattr(self.module.GuestAgent, 'GuestExecCrash'))

    def test_MissingOrMalformedArguments_ExitTwoWithoutTargetOrTransport(self):
        cases = {
            ('exec',): 'The `exec` requires a program.\n',
            ('psfile',): 'The `psfile` requires a local PowerShell file.\n',
            ('put', 'local-only'): 'The `put` requires a local path and a guest path.\n',
            ('psfile', 'fixture.ps1', '--companion', 'local.json'):
                'The `psfile` expects --companion <local> <guest-path> entries followed by -- and PowerShell args.\n',
        }
        for (args, message) in cases.items():
            with self.subTest(args=args):
                (status, stdout, stderr, fakeOC, _) = self.RunCLI(*args, environ={})
                self.assertEqual((status, stdout, stderr, fakeOC.calls), (2, '', message, []))

    def test_PsfileCompanionArguments_SplitAtDoubleDash(self):
        parse = self.module.ParsePSfileArgs
        self.assertEqual(parse(['--companion', 'local.json', 'C:\\Windows\\Temp\\local.json', '--', '-VerifyOnly']),
                         ([('local.json', 'C:\\Windows\\Temp\\local.json')], ['-VerifyOnly']))
        self.assertEqual(parse(['-VerifyOnly', '--', 'x']), ([], ['-VerifyOnly', '--', 'x']))


class BridgeTransportTests(BridgeTestCase):
    def test_Exec_RelaysGuestOutputAndExitCode(self):
        fakeOC = FakeOC('guest-exec', 'guest-exec-status-running', 'guest-exec-status-exited')
        (status, stdout, stderr, _, clock) = self.RunCLI('exec', 'fixture.exe', '/fixture-arg', fakeOC=fakeOC)
        self.assertEqual((status, stdout, stderr), (3, 'fixture stdout\n', 'fixture stderr\n'))
        launch = {'execute': 'guest-exec', 'arguments': {'path': 'fixture.exe', 'arg': ['/fixture-arg'], 'capture-output': True}}
        poll = {'execute': 'guest-exec-status', 'arguments': {'pid': 4242}}
        self.assertEqual(fakeOC.calls, [AgentArgv(300, launch), AgentArgv(300, poll), AgentArgv(300, poll)])
        self.assertEqual((fakeOC.processTimeouts, clock.sleeps), ([305, 305, 305], [3]))

    def test_Exec_TimeoutIs124AndMissingExitCodeIs125(self):
        running = FakeOC('guest-exec', *['guest-exec-status-running'] * 200)
        (status, stdout, stderr, _, clock) = self.RunCLI('exec', 'fixture.exe', fakeOC=running)
        self.assertEqual((status, stdout, stderr), (124, '', 'Waited 600s without exit.\n'))
        self.assertEqual(sum(clock.sleeps), 600)
        noCode = FakeOC('guest-exec', 'guest-exec-status-no-exitcode')
        self.assertEqual(self.RunCLI('exec', 'fixture.exe', fakeOC=noCode)[:3], (125, '', 'Guest command did not report an exit code.\n'))

    def test_Exec_StatusPollErrorsAreRetriedUntilTheLastTenSeconds(self):
        retried = FakeOC('guest-exec', (1, '', 'error: fixture poll lost'), 'guest-exec-status-exited')
        self.assertEqual(self.RunCLI('exec', 'fixture.exe', fakeOC=retried)[0], 3)
        failing = FakeOC('guest-exec', *[(1, '', 'error: fixture poll lost')] * 200)
        fakeOC = self.AssertOneLineError(
            self.RunCLI('exec', 'fixture.exe', fakeOC=failing),
            'The `guest-exec` timed out waiting for pid 4242: The `virsh` failed (timeout=9): error: fixture poll lost',
        )
        # Polls every 3s from t=0 while more than 10s remain: t=0..588 retried, t=591 raised; that last poll's subprocess
        #   gets the 9s left, not 9 + 5.
        self.assertEqual(fakeOC.Commands().count('guest-exec-status'), 198)
        self.assertEqual(fakeOC.processTimeouts[-1], 9)

    # The 600s poll window, with calls that take time (Delayed): launched at t=0, polls start at t=0 and t=299 and take
    #   296s and 297s, so the third poll starts at t=599 with 1s left.
    def test_Exec_StatusPollNearTheDeadlineGetsOnlyTheRemainingTime(self):
        fakeOC = FakeOC('guest-exec', Delayed(296, 'guest-exec-status-running'), Delayed(297, 'guest-exec-status-running'),
                        Delayed(5, 'guest-exec-status-exited'))
        (status, stdout, stderr, _, clock) = self.RunCLI('exec', 'fixture.exe', fakeOC=fakeOC)
        # virsh waits at most what is left (1s at t=599) and its subprocess is stopped with the window, at t=600 exactly:
        #   the exited reply that would have come at t=604 is never received, and the result is the timeout (not an
        #   agent error).
        self.assertEqual((status, stdout, stderr), (124, '', 'Waited 600s without exit.\n'))
        self.assertEqual([int(argv[11]) for argv in fakeOC.calls], [300, 300, 300, 1])
        self.assertEqual(fakeOC.processTimeouts, [305, 305, 301, 1])
        self.assertEqual((clock.sleeps, clock.now), ([3, 3], 1600.0))

    def test_Exec_StatusPollStoppedBeforeTheDeadlineIsRetried(self):
        # The first poll's subprocess is stopped at its own 305s limit, long before the deadline: retried like any
        #   other poll error, then the guest's result.
        fakeOC = FakeOC('guest-exec', Delayed(400, 'guest-exec-status-running'), 'guest-exec-status-exited')
        (status, stdout, stderr, _, clock) = self.RunCLI('exec', 'fixture.exe', fakeOC=fakeOC)
        self.assertEqual((status, stdout, stderr), (3, 'fixture stdout\n', 'fixture stderr\n'))
        # Retried at t=308 with 292s left.
        self.assertEqual((fakeOC.processTimeouts, clock.sleeps, clock.now), ([305, 305, 292], [3], 1308.0))

    def test_Exec_ExitedReplyAtOrAfterTheDeadlineIsNotAccepted(self):
        for (seconds, expected) in ((1, (124, '', 'Waited 600s without exit.\n')), (0.5, (3, 'fixture stdout\n', 'fixture stderr\n'))):
            with self.subTest(seconds=seconds):
                fakeOC = FakeOC('guest-exec', Delayed(296, 'guest-exec-status-running'),
                                Delayed(297, 'guest-exec-status-running'), Delayed(seconds, 'guest-exec-status-exited'))
                (status, stdout, stderr, _, clock) = self.RunCLI('exec', 'fixture.exe', fakeOC=fakeOC)
                # Received at t=600 (the deadline) it is a timeout; at t=599.5 it is the guest's result.
                self.assertEqual((status, stdout, stderr), expected)
                self.assertEqual((fakeOC.Commands().count('guest-exec-status'), clock.now), (3, 1000.0 + 599 + seconds))

    def test_Exec_PauseAfterAPollEndsAtTheDeadline(self):
        fakeOC = FakeOC('guest-exec', Delayed(298.5, 'guest-exec-status-running'), Delayed(297, 'guest-exec-status-running'))
        (status, stdout, stderr, _, clock) = self.RunCLI('exec', 'fixture.exe', fakeOC=fakeOC)
        self.assertEqual((status, stdout, stderr), (124, '', 'Waited 600s without exit.\n'))
        # The second poll starts at t=301.5 with 298.5s left and ends at t=598.5; the pause is the 1.5s left, not 3s.
        self.assertEqual([int(argv[11]) for argv in fakeOC.calls], [300, 300, 298])
        self.assertEqual(fakeOC.processTimeouts, [305, 305, 298.5])
        self.assertEqual((clock.sleeps, clock.now), ([3, 1.5], 1600.0))

    def test_Exec_LaunchReplyWithoutPidIsOneLineErrorWithoutPolling(self):
        fakeOC = self.AssertOneLineError(self.RunCLI('exec', 'fixture.exe', fakeOC=FakeOC('guest-exec-without-pid')),
                                         'The `guest-exec` reply has no pid: {}')
        self.assertEqual(fakeOC.Commands(), ['guest-exec'])

    def test_TransportFailures_AreOneLineErrors(self):
        cases = (
            ((1, '', 'error: fixture transport refused\n'), 'The `virsh` failed (timeout=10): error: fixture transport refused'),
            ((0, 'not json', ''), 'Invalid response from `virsh`: not json: Expecting value: line 1 column 1 (char 0)'),
            ('reply-without-return', 'Invalid response from `virsh`: ' + json.dumps(QGA_REPLIES['reply-without-return']) + ": 'return'"),
            (FileNotFoundError(2, 'No such file or directory', 'oc'), "The `oc exec` failed: [Errno 2] No such file or directory: 'oc'"),
            # The exception's own text would repeat this argv in full.
            (subprocess.TimeoutExpired(['oc', '-n', 'fixture-ns', 'x' * 90000], 15), 'The `oc exec` of guest-ping timed out after 15s.'),
            ((1, '', 'error: fixture transport refused\ncommand terminated with exit code 1\n'),
             'The `virsh` failed (timeout=10): error: fixture transport refused command terminated with exit code 1'),
            ((0, 'x' * 2000, ''), 'Invalid response from `virsh`: ' + 'x' * (497 - len('Invalid response from `virsh`: ')) + '...'),
        )
        for (entry, message) in cases:
            with self.subTest(message=message[:80]):
                self.AssertOneLineError(self.RunCLI('ping', fakeOC=FakeOC(entry)), message)
        self.assertEqual(self.module.errorLimit, len(message))

    def test_Exec_StatusReplyThatIsNotAnObjectIsRetriedAsAPollError(self):
        fakeOC = FakeOC('guest-exec', (0, json.dumps({'return': []}), ''), 'guest-exec-status-exited')
        (status, stdout, _, _, clock) = self.RunCLI('exec', 'fixture.exe', fakeOC=fakeOC)
        self.assertEqual((status, stdout, fakeOC.Commands(), clock.sleeps), (3, 'fixture stdout\n', ['guest-exec'] + ['guest-exec-status'] * 2, [3]))

    def test_FakeOC_RefusesUnexpectedOrMismatchedCommands(self):
        # The stand-in itself fails closed; MockViolation escapes the bridge's error handling.
        cases = (
            (None, {'execute': 'guest-shutdown'}, '10', 'unexpected QMP command'),
            ('guest-exec', {'execute': 'guest-ping'}, '10', "scripted reply 'guest-exec' answers guest-ping"),
            ('guest-exec-status-exited', {'execute': 'guest-exec'}, '300', "scripted reply 'guest-exec-status-exited' answers guest-exec"),
            (None, {'execute': 'guest-ping'}, 'soon', 'unexpected command reached the oc stand-in'),
        )
        for (scripted, qmp, timeout, reason) in cases:
            with self.subTest(reason=reason):
                fakeOC = FakeOC(*([scripted] if scripted else []))
                argv = AgentArgv(10, qmp)
                argv[11] = timeout
                with self.assertRaises(MockViolation):
                    fakeOC(argv, timeout=(int(timeout) + 5) if timeout.isdigit() else 15, check=False)
                self.assertEqual(len(fakeOC.violations), 1)
                self.assertIn(reason, fakeOC.violations[0])
        # Only a status poll may get less than the virsh wait plus 5s: never more, and above 0.
        status = {'execute': 'guest-exec-status', 'arguments': {'pid': 4242}}
        for (qmp, processTimeout) in (({'execute': 'guest-ping'}, 9), (status, 16), (status, 0), (status, True)):
            with self.subTest(qmp=qmp['execute'], processTimeout=processTimeout):
                fakeOC = FakeOC()
                with self.assertRaises(MockViolation):
                    fakeOC(AgentArgv(10, qmp), timeout=processTimeout, check=False)
                self.assertEqual(len(fakeOC.violations), 1)
                self.assertIn('unexpected subprocess options', fakeOC.violations[0])

    def test_RefusedCall_IsNotAbsorbedByPollRetries(self):
        # A refused status poll must fail the test, not be retried as an agent error.
        fakeOC = FakeOC('guest-exec', 'refuse')
        with self.assertRaises(MockViolation):
            self.RunCLI('exec', 'fixture.exe', fakeOC=fakeOC)
        self.assertEqual((fakeOC.Commands(), fakeOC.violations), (['guest-exec', 'guest-exec-status'], ['scripted refusal']))

    def test_Put_ReadsTheLocalFileFirstChunksAndAlwaysCloses(self):
        with tempfile.TemporaryDirectory() as tmp:
            missing = os.path.join(tmp, 'missing.bin')
            fakeOC = self.AssertOneLineError(self.RunCLI('put', missing, 'C:\\fixture\\missing.bin'),
                                             f"[Errno 2] No such file or directory: '{missing}'")
            self.assertEqual(fakeOC.calls, [])
            local = Path(tmp, 'fixture.bin')
            local.write_bytes(b'x' * (64 * 1024 + 1))
            (status, stdout, _, fakeOC, _) = self.RunCLI('put', str(local), 'C:\\fixture\\fixture.bin')
            self.assertEqual((status, stdout), (0, 'Wrote 65537 bytes: C:\\fixture\\fixture.bin\n'))
            self.assertEqual(fakeOC.Commands(), ['guest-file-open', 'guest-file-write', 'guest-file-write', 'guest-file-close'])
            chunks = [base64.b64decode(json.loads(argv[13])['arguments']['buf-b64']) for argv in fakeOC.calls[1:3]]
            self.assertEqual([len(chunk) for chunk in chunks], [64 * 1024, 1])
            failing = FakeOC('guest-file-open', (1, '', 'error: fixture write lost'))
            fakeOC = self.AssertOneLineError(self.RunCLI('put', str(local), 'C:\\fixture\\fixture.bin', fakeOC=failing),
                                             'The `virsh` failed (timeout=600): error: fixture write lost')
            self.assertEqual(fakeOC.Commands(), ['guest-file-open', 'guest-file-write', 'guest-file-close'])

    def test_Put_RejectsAWriteAcknowledgmentThatIsShortMissingOrMalformed(self):
        # The first 64 KiB chunk of a two-chunk file gets each bad acknowledgment: the upload stops there (no second
        #   write) and the guest handle is still closed.
        replies = (
            ({'return': {'count': 64 * 1024 - 1, 'eof': False}}, '65535'),
            ({'return': {'count': 0, 'eof': False}}, "{'count': 0, 'eof': False}"),
            ({'return': {'count': 64 * 1024 + 1, 'eof': False}}, '65537'),
            ({'return': {'eof': False}}, "{'eof': False}"),
            ({'return': {'count': '65536', 'eof': False}}, "'65536'"),
            ({'return': {'count': 65536.0, 'eof': False}}, '65536.0'),
            ({'return': {'count': True, 'eof': False}}, 'True'),
            ({'return': [65536]}, '[65536]'),
            ({'return': None}, 'None'),
        )
        with tempfile.TemporaryDirectory() as tmp:
            local = Path(tmp, 'fixture.bin')
            local.write_bytes(b'x' * (64 * 1024 + 1))
            for (reply, shown) in replies:
                with self.subTest(reply=reply):
                    fakeOC = FakeOC('guest-file-open', (0, json.dumps(reply), ''), 'guest-file-close')
                    (status, stdout, stderr, fakeOC, _) = self.RunCLI('put', str(local), 'C:\\fixture\\fixture.bin',
                                                                      fakeOC=fakeOC)
                    self.assertEqual((status, stdout), (1, ''))
                    self.assertTrue(stderr.startswith('bridge--host-guest: The `guest-file-write` reply does not '
                                                      'acknowledge all 65536 bytes at offset 0 of C:\\fixture\\fixture.bin: '),
                                    stderr)
                    self.assertIn(shown, stderr)
                    self.assertEqual(fakeOC.Commands(), ['guest-file-open', 'guest-file-write', 'guest-file-close'])
        # The last, 1-byte chunk is checked too: `true` equals 1 in Python but is not a byte count.
        fakeOC = FakeOC('guest-file-open', 'guest-file-write', (0, json.dumps({'return': {'count': True, 'eof': False}}), ''),
                        'guest-file-close')
        with tempfile.TemporaryDirectory() as tmp:
            local = Path(tmp, 'fixture.bin')
            local.write_bytes(b'x' * (64 * 1024 + 1))
            self.AssertOneLineError(self.RunCLI('put', str(local), 'C:\\fixture\\fixture.bin', fakeOC=fakeOC),
                                    "The `guest-file-write` reply does not acknowledge all 1 bytes at offset 65536 of "
                                    "C:\\fixture\\fixture.bin: {'count': True, 'eof': False}")
        self.assertEqual(fakeOC.Commands(), ['guest-file-open', 'guest-file-write', 'guest-file-write', 'guest-file-close'])

    def test_Psfile_RunsNothingAfterAnIncompleteUpload(self):
        # A short acknowledgment for the script or for its companion: no guest-exec (the script never runs), every
        #   opened handle is closed, and the bridge reports the upload error.
        short = (0, json.dumps({'return': {'count': 1, 'eof': False}}), '')
        cases = (
            ('script', ('guest-file-open', short, 'guest-file-close'),
             ['guest-file-open', 'guest-file-write', 'guest-file-close'], 'C:\\Windows\\Temp\\fixture-check.ps1'),
            ('companion', ('guest-file-open', 'guest-file-write', 'guest-file-close', 'guest-file-open', short,
                           'guest-file-close'), ['guest-file-open', 'guest-file-write', 'guest-file-close'] * 2,
             'C:\\Windows\\Temp\\fixture.json'),
        )
        with tempfile.TemporaryDirectory() as tmp:
            (script, companion) = (Path(tmp, 'fixture-check.ps1'), Path(tmp, 'fixture.json'))
            script.write_text('Write-Output fixture\n')
            companion.write_text('{"fixture": true}\n')
            for (label, scripted, commands, guestPath) in cases:
                with self.subTest(label=label):
                    (status, stdout, stderr, fakeOC, _) = self.RunCLI(
                        'psfile', str(script), '--companion', str(companion), 'C:\\Windows\\Temp\\fixture.json',
                        fakeOC=FakeOC(*scripted))
                    self.assertEqual((status, stdout), (1, ''))
                    self.assertIn('bridge--host-guest: The `guest-file-write` reply does not acknowledge all ', stderr)
                    self.assertIn(f' at offset 0 of {guestPath}: ' + "{'count': 1, 'eof': False}", stderr)
                    self.assertEqual(fakeOC.Commands(), commands)
                    self.assertNotIn('guest-exec', fakeOC.Commands())

    def test_Psfile_UploadsToWindowsTempThenRunsPowerShellOnOneTarget(self):
        with tempfile.TemporaryDirectory() as tmp:
            (script, companion) = (Path(tmp, 'fixture-check.ps1'), Path(tmp, 'fixture.json'))
            script.write_text('Write-Output fixture\n')
            companion.write_text('{}\n')
            fakeOC = FakeOC(*['guest-file-open', 'guest-file-write', 'guest-file-close'] * 2, 'guest-exec', 'guest-exec-status-exited')
            (status, stdout, stderr, _, _) = self.RunCLI('psfile', str(script), '--companion', str(companion),
                                                         'C:\\Windows\\Temp\\fixture.json', '--', '-VerifyOnly',
                                                         fakeOC=fakeOC, environ=BRIDGE_TARGETS['callerExport'])
        self.assertEqual((status, stdout), (3, 'fixture stdout\n'))
        self.assertIn('Uploaded 21 bytes: C:\\Windows\\Temp\\fixture-check.ps1\n', stderr)
        opened = [json.loads(argv[13])['arguments']['path'] for argv in fakeOC.calls if 'guest-file-open' in argv[13]]
        self.assertEqual(opened, ['C:\\Windows\\Temp\\fixture-check.ps1', 'C:\\Windows\\Temp\\fixture.json'])
        launched = json.loads(fakeOC.calls[6][13])['arguments']
        self.assertEqual((launched['path'], launched['arg']),
                         ('powershell.exe', ['-NoProfile', '-File', 'C:\\Windows\\Temp\\fixture-check.ps1', '-VerifyOnly']))
        # The target read once for this run is reused for all eight agent commands.
        targets = {(argv[2], argv[4], argv[12]) for argv in fakeOC.calls}
        self.assertEqual((len(fakeOC.calls), targets), (8, {('fixture-ns', 'virt-launcher-fixture-vm-abcde', 'fixture-ns_fixture-vm')}))

    def test_Psfile_HonorsTheConfiguredExecutionPolicy(self):
        # Inert: the scripted reply stands in for a guest whose policy blocks the uploaded script. The bridge passes
        #   no -ExecutionPolicy, relays the refusal and exit code, and does not try again some other way.
        with tempfile.TemporaryDirectory() as tmp:
            script = Path(tmp, 'fixture-check.ps1')
            script.write_text('Write-Output fixture\n')
            fakeOC = FakeOC('guest-file-open', 'guest-file-write', 'guest-file-close', 'guest-exec', 'guest-exec-status-policy-blocked')
            (status, stdout, stderr, _, _) = self.RunCLI('psfile', str(script), fakeOC=fakeOC)
        self.assertEqual((status, stdout), (1, ''))
        self.assertTrue(stderr.endswith('cannot be loaded because running scripts is disabled on this system.\n'), stderr)
        self.assertEqual(fakeOC.Commands(), ['guest-file-open', 'guest-file-write', 'guest-file-close', 'guest-exec', 'guest-exec-status'])
        launched = json.loads(fakeOC.calls[3][13])['arguments']
        self.assertEqual((launched['path'], launched['arg']), ('powershell.exe', ['-NoProfile', '-File', 'C:\\Windows\\Temp\\fixture-check.ps1']))
        self.assertNotIn('executionpolicy', ' '.join(launched['arg']).lower())


if __name__ == '__main__':
    unittest.main()
