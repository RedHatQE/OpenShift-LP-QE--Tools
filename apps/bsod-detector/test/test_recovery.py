#!/usr/bin/env python3
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import tarfile
import time
import unittest
from unittest.mock import patch
import zlib


hostDir = Path(__file__).resolve().parents[1] / 'src/scripts/host'
recovery = hostDir / 'extract--guest-os--crash-info.sh'
# The pinned default guestfs image (src/data/guestfs-image.json) and a synthetic digest-pinned override.
dfltImg = 'quay.io/kubevirt/libguestfs-tools@sha256:409132560f8effdad2640c8cb978ac0441351d7d402638873bc550dd87c270b3'
fixtureImg = 'registry.test/guestfs:fixture@sha256:' + 'f' * 64


def DirIdentity(path):
    '''The identity preflight records for a run directory (.outputDirIdentity): `stat -L -c %d:%i`, device and inode.'''
    status = os.stat(path)
    return f'{status.st_dev}:{status.st_ino}'


def WatcherDispatchCommand(watcherDir=hostDir):
    '''
    Return a bash script that runs the extractor exactly as bsod-watcher.sh StopVMAndRecover does: its RunTimed helper,
    the extractor path, the exports of the recorded guestfs image and of the verified run directory identity, and the
    bounded call are taken verbatim from the shipped watcher, with the default extraction bound. The script reads
    scriptDir, metadataFile and pipelineLog from $1-$3 and takes metaArr[recoveryImage] and metaArr[outputDirIdentity]
    from the metadata's .recoveryImage and .outputDirIdentity, as the watcher's ReadMetadata does.
    '''
    watcher = (watcherDir / 'bsod-watcher.sh').read_text()
    lines = {
        'runTimed': r'^(function RunTimed \(\) \{ .* \})$',
        'recoveryBin': r'^ *typeset recoveryBin="(\$\{scriptDir\}/extract--guest-os--crash-info\.sh)"$',
        'imageExport': r'^ *(export BSOD_DET__GUEST_FS__CTR_IMG="\$\{metaArr\[recoveryImage\]\}")$',
        'dirIdExport': r'^ *(export BSOD_DET__EVIDENCE__RUN_DIR_ID="\$\{metaArr\[outputDirIdentity\]\}")$',
        'dispatch': r'^ *(RunTimed "\$\{cfgArr\[recoveryTimeout\]\}" "\$\{recoveryBin\}"'
                    r' --metadata "\$\{metadataFile\}" >>"\$\{pipelineLog\}" 2>&1) \|\|$',
        'recoveryTimeout': r'^ *\[recoveryTimeout\]="\$\{BSOD_DET__TIMEOUT__RECOVERY:-([1-9][0-9]*)\}"',
    }
    found = {}
    for (name, pattern) in lines.items():
        matches = re.findall(pattern, watcher, re.MULTILINE)
        if len(matches) != 1:
            raise AssertionError(f'bsod-watcher.sh: expected one {name} line of its extractor call, found {len(matches)}')
        found[name] = matches[0]
    return ('set -euxo pipefail; shopt -s inherit_errexit\n'
            'typeset scriptDir="${1}" metadataFile="${2}" pipelineLog="${3}"\n'
            f'typeset -A cfgArr=([recoveryTimeout]={found["recoveryTimeout"]})\n'
            f'{found["runTimed"]}\n'
            f'typeset recoveryBin="{found["recoveryBin"]}"\n'
            'typeset -A metaArr=(); metaArr[recoveryImage]="$(jq -er .recoveryImage "${metadataFile}")"\n'
            'metaArr[outputDirIdentity]="$(jq -er .outputDirIdentity "${metadataFile}")"\n'
            f'{found["imageExport"]}\n{found["dirIdExport"]}\n' + found['dispatch'] + '\n')

mockOC = r'''
import json, os, signal, subprocess, sys, time
from pathlib import Path
root = Path(os.environ['MOCK_ROOT'])
args = sys.argv[1:]
with (root / 'oc-argv.jsonl').open('a') as calls:
    calls.write(json.dumps(args) + '\n')
if args[0].startswith('--request-timeout='):
    args.pop(0)
if args[:1] == ['-n']:
    namespace = args[1]
    if args[2] == 'get' and args[3].startswith('vm/'):
        args = ['get', 'vm', args[3].removeprefix('vm/'), '-n', namespace, *args[4:]]
    else:
        args = [args[2], '-n', namespace, *args[3:]]
with (root / 'calls.jsonl').open('a') as calls:
    calls.write(json.dumps(args) + '\n')
with (root / 'lifecycle.jsonl').open('a') as events:
    events.write(json.dumps(['oc', *args]) + '\n')
scenario = os.environ.get('SCENARIO', '')
if args[0] == 'get':
    if args[1] == 'vm':
        if scenario == 'api-error':
            print('mock API unavailable', file=sys.stderr)
            sys.exit(17)
        if scenario == 'bad-json':
            print('{')
        elif scenario == 'vm-missing':
            print('mock VM not found', file=sys.stderr)
            sys.exit(1)
        elif scenario == 'vm-status-missing':
            print('{"spec":{"running":false},"status":{"ready":false}}')
        elif scenario == 'vm-status-null':
            print('{"status":{"printableStatus":null}}')
        elif scenario == 'vm-empty':
            pass
        elif scenario == 'vm-multiple':
            print('{"status":{"printableStatus":"Stopped"}}\n{"status":{"printableStatus":"Stopped"}}')
        elif scenario == 'vm-status-bool':
            print('{"status":{"printableStatus":true}}')
        elif scenario.startswith('vm-status-'):
            status = scenario.removeprefix('vm-status-')
            print(json.dumps({'spec': {'running': False}, 'status': {'ready': False, 'printableStatus': status}}))
        elif scenario == 'vm-api-partial':
            print('{"status":{"printableStatus":"Stopped"}}')
            print('mock VM API unavailable', file=sys.stderr)
            sys.exit(17)
        else:
            print('{"status":{"printableStatus":"Stopped"}}')
    elif any(arg.lower().startswith('pod/') for arg in args):
        podArg = next(a for a in args if a.lower().startswith('pod/'))
        if (root / 'helper-pod').exists():
            print('pod/' + podArg.split('/', 1)[1])
    else:
        sys.exit(91)
elif args[0] == 'wait':
    if '--for=delete' in args:
        if scenario == 'helper-absent-client48':
            print('error: no matching resources found', file=sys.stderr)
            sys.exit(1)
        if scenario == 'transient-wait' and not (root / 'cleanup-attempted').exists():
            (root / 'cleanup-attempted').touch()
            print('mock transient deletion wait failure', file=sys.stderr)
            sys.exit(28)
        if scenario in ('cleanup-wait-error', 'cleanup-wait-timeout'):
            print('mock deletion wait failed: ' + scenario, file=sys.stderr)
            sys.exit(28)
        if (root / 'helper-pod').exists():
            print('mock helper pod still exists', file=sys.stderr)
            sys.exit(29)
        sys.exit(0)
    if '--for=create' in args:
        # kubectl polls until the named Pod exists or the timeout ends. Test
        # speed shortcut: fail at once when virtctl exited without creating
        # it, instead of waiting out the real 60s timeout.
        deadline = time.monotonic() + 5
        while not (root / 'helper-pod').exists():
            if (scenario == 'create-timeout' or time.monotonic() > deadline
                    or (root / 'virtctl-exited').exists()):
                print('error: timed out waiting for the condition',
                      file=sys.stderr)
                sys.exit(1)
            time.sleep(0.05)
        sys.exit(0)
    if not (root / 'helper-pod').exists():
        print('Error from server (NotFound): mock helper pod', file=sys.stderr)
        sys.exit(1)
    if scenario in ('virtctl-attach-error', 'virtctl-foreign-race'):
        (root / 'ready-waited').touch()
        while not (root / 'virtctl-exited').exists():
            time.sleep(0.05)
        time.sleep(0.2)
    if scenario == 'signal-group':
        os.killpg(0, signal.SIGTERM)
        time.sleep(1)
    if scenario in ('signal', 'signal-int'):
        os.kill(os.getppid(), signal.SIGINT if scenario == 'signal-int' else signal.SIGTERM)
        time.sleep(0.1)
    if scenario in ('wait-error', 'virtctl-pending'):
        print('mock startup timeout', file=sys.stderr)
        sys.exit(19)
elif args[0] == 'exec':
    if not (root / 'helper-pod').exists():
        print('mock helper pod not found', file=sys.stderr)
        sys.exit(96)
    (root / 'exec-started').touch()
    command = args[args.index('--') + 1:]
    if command[0] == 'guestfish':
        # exec-error: the discovery works; every later guestfish call (each partition probe) fails.
        if scenario == 'exec-error' and 'list-filesystems' not in command:
            print('mock guestfish exec failure', file=sys.stderr)
            sys.exit(27)
        if scenario == 'no-guestfish':
            print('mock guestfish unavailable', file=sys.stderr)
            sys.exit(20)
        if 'list-filesystems' in command:
            if scenario in ('discovery-error', 'discovery-partial-error'):
                if scenario == 'discovery-partial-error':
                    print('/dev/sda3: ntfs')
                print('mock discovery failure', file=sys.stderr)
                sys.exit(26)
            if scenario == 'no-ntfs':
                print('/dev/sda1: vfat\n/dev/sda2: ext4')
            elif scenario != 'empty-filesystems':
                print('/dev/sda1: vfat\n/dev/sda2: ntfs\n/dev/sda3: ntfs\n/dev/sda4: ntfs')
        else:
            part = command[command.index('mount-ro') + 1]
            if part != '/dev/sda3' and not (part == '/dev/sda2' and scenario.startswith('sda2-')):
                sys.exit(21)
            for index, arg in enumerate(command):
                if arg == 'download':
                    src, dest = command[index + 1:index + 3]
                    if scenario == 'partial-batch' and src.endswith('Application.evtx'):
                        sys.exit(22)
                    (root / Path(dest).name).write_bytes((root / 'fixture.evtx').read_bytes())
    elif command[:2] == ['rm', '-f']:
        (root / Path(command[2]).name).unlink(missing_ok=True)
    elif command[0] == 'bash':
        helperEnv = dict(os.environ, PATH=str(root / 'helper-bin') + ':' + os.environ['PATH'])
        sys.exit(subprocess.run(command, env=helperEnv).returncode)
    elif command[:2] == ['test', '-d']:
        if scenario == 'helper-test-error':
            sys.exit(34)
        if scenario == 'replace-run-dir':
            # The run directory is replaced at its path (as when its mount went away or was replaced) once the helper
            #   staged a partition's files, just before the extractor creates the temporary archive.
            runDir = Path(os.environ['MOCK_RUN_DIR'])
            runDir.rename(runDir.with_name(runDir.name + '.approved'))
            runDir.mkdir(mode=0o700)
        destination = root / 'helper-fs' / command[2].lstrip('/')
        sys.exit(0 if destination.is_dir() else 1)
    elif command[0] == 'tar':
        if scenario == 'tar-hang':
            # Some archive bytes, then a wait that only a signal ends.
            sys.stdout.buffer.write(b'partial archive')
            sys.stdout.flush()
            (root / 'interrupt-ready').touch()
            time.sleep(30)
            sys.exit(36)
        if scenario == 'tar-error':
            sys.stdout.buffer.write(b'partial archive')
            sys.exit(35)
        translated = list(command)
        index = translated.index('-C') + 1
        translated[index] = str(root / 'helper-fs' / translated[index].lstrip('/'))
        archived = subprocess.run(translated).returncode
        if scenario == 'replace-run-dir-after-tar':
            # The run directory is replaced at its path once the archive was written into the temporary file.
            runDir = Path(os.environ['MOCK_RUN_DIR'])
            runDir.rename(runDir.with_name(runDir.name + '.approved'))
            runDir.mkdir(mode=0o700)
        sys.exit(archived)
    else:
        sys.exit(92)
elif args[0] == 'cp':
    src = root / Path(args[1].split(':', 1)[1]).name
    dest = Path(args[2])
    if scenario == 'copy-error':
        dest.write_bytes(b'partial')
        sys.exit(23)
    if not src.exists():
        print('mock missing guest file', file=sys.stderr)
        sys.exit(24)
    dest.write_bytes(b'' if scenario == 'empty-copy' else src.read_bytes())
elif args[0] == 'delete':
    if os.environ.get('MOCK_DELETE_STATUS'):
        print('mock delete failure', file=sys.stderr)
        sys.exit(int(os.environ['MOCK_DELETE_STATUS']))
    if scenario == 'transient-delete' and not (root / 'cleanup-attempted').exists():
        (root / 'cleanup-attempted').touch()
        print('mock transient deletion failure', file=sys.stderr)
        sys.exit(25)
    if scenario == 'cleanup-error':
        print('mock delete failure', file=sys.stderr)
        sys.exit(25)
    if '--wait=true' in args and (root / 'helper-pod').exists():
        if scenario == 'transient-wait' and not (root / 'cleanup-attempted').exists():
            (root / 'cleanup-attempted').touch()
            print('mock transient blocking deletion failure', file=sys.stderr)
            sys.exit(28)
        if scenario in ('cleanup-wait-error', 'cleanup-wait-timeout'):
            print('mock blocking delete failed: ' + scenario, file=sys.stderr)
            sys.exit(28)
    with (root / 'delete-pod-state.jsonl').open('a') as state:
        state.write(json.dumps({'podPresent': (root / 'helper-pod').exists()}) + '\n')
    (root / 'helper-pod').unlink(missing_ok=True)
else:
    sys.exit(93)
'''


mockVirtctl = r'''
import json, os, signal, stat, sys, time
from pathlib import Path
signal.alarm(30)
root = Path(os.environ['MOCK_ROOT'])
args = sys.argv[1:]
scenario = os.environ.get('SCENARIO', '')
pod = root / 'helper-pod'


def Log(event):
    with (root / 'lifecycle.jsonl').open('a') as events:
        events.write(json.dumps(['virtctl', event]) + '\n')


def OnTerm(signum, frame):
    Log('sigterm')
    Log('removePod')
    Log({'exit': 1})
    (root / 'virtctl-exited').touch()
    os._exit(1)


Log({'argv': args, 'pid': os.getpid(),
     'stdinFIFO': stat.S_ISFIFO(os.fstat(0).st_mode)})
print('Use image: ' + args[args.index('--image') + 1], flush=True)
status = 0
if scenario == 'virtctl-error':
    print('mock PVC is used by another pod', file=sys.stderr)
    status = 41
elif scenario == 'create-timeout':
    # A virtctl that never creates its Pod. Test speed shortcut: it ends on
    # stdin EOF, whereas upstream reads stdin only after it attaches.
    while os.read(0, 1024):
        pass
    Log('eof')
else:
    pod.write_text('foreign' if scenario == 'virtctl-foreign-race' else '')
    Log('created')
    if os.environ.get('VIRTCTL_STAYS_ATTACHED'):
        # Still attached when the extractor's cleanup begins: interrupts and TERM do not end it, stdin EOF does.
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
    else:
        signal.signal(signal.SIGTERM, OnTerm)
    if scenario in ('virtctl-attach-error', 'virtctl-foreign-race'):
        while not (root / 'ready-waited').exists():
            time.sleep(0.05)
        status = 42 if scenario == 'virtctl-attach-error' else 1
    elif scenario == 'virtctl-pending':
        while pod.exists():
            time.sleep(0.05)
        print('mock pod is not in running state', file=sys.stderr)
        status = 44
    elif scenario == 'virtctl-drop':
        while not (root / 'exec-started').exists():
            time.sleep(0.05)
    else:
        # virtctl attaches only after it observes the Pod Running.
        time.sleep(float(os.environ.get('VIRTCTL_ATTACH_DELAY', '0')))
        if not pod.exists():
            print('mock helper pod not found', file=sys.stderr)
            status = 46
        else:
            while os.read(0, 1024):
                pass
            Log('eof')
            status = int(os.environ.get('VIRTCTL_EOF_STATUS', '0'))
    if scenario != 'virtctl-foreign-race':
        # Deferred non-blocking delete: the Pod can linger while terminating.
        Log('removePod')
        # helper-absent scenarios: the Pod is gone before the blocking delete.
        if scenario.startswith('helper-absent'):
            pod.unlink(missing_ok=True)
Log({'exit': status})
(root / 'virtctl-exited').touch()
sys.exit(status)
'''


helperMkdir = r'''
import json, os, sys
from pathlib import Path
root = Path(os.environ['MOCK_ROOT'])
with (root / 'helper-argv.jsonl').open('a') as calls:
    calls.write(json.dumps(['mkdir', *sys.argv[1:]]) + '\n')
if os.environ.get('SCENARIO') == 'mkdir-error':
    sys.exit(30)
assert sys.argv[1] == '-p'
for destination in sys.argv[2:]:
    (root / 'helper-fs' / destination.lstrip('/')).mkdir(parents=True, exist_ok=True)
'''


# A python3 stand-in for the extractor's read-only archive check: it records the arguments of each reliability.py call
#   (after the script path) in MOCK_ROOT/reliability-calls.jsonl, then runs the real interpreter. With ARCHIVE_CHECK
#   set, `validate-artifact` is not run: `accept` prints an accepting verdict and exits 0, `reject` prints a rejecting
#   verdict and exits 1, `hang` waits until a signal ends it, a number exits with it and prints nothing (a crash or a
#   timeout). For tests of mapping mechanics, whose archives never hold the Windows set, and of each outcome of the
#   check.
recordingPython = r'''
import json, os, sys, time
from pathlib import Path
script = next((index for (index, arg) in enumerate(sys.argv[1:], 1) if arg.endswith('/reliability.py')), None)
if script is not None:
    with Path(os.environ['MOCK_ROOT'], 'reliability-calls.jsonl').open('a') as calls:
        calls.write(json.dumps(sys.argv[script + 1:]) + '\n')
    outcome = os.environ.get('ARCHIVE_CHECK')
    if outcome and sys.argv[script + 1:script + 2] == ['validate-artifact']:
        if outcome == 'accept':
            print(json.dumps({'ok': True, 'format': 'archive'}))
            sys.exit(0)
        if outcome == 'reject':
            print(json.dumps({'ok': False, 'error': 'invalid-signature', 'format': 'archive[incomplete]'}))
            sys.exit(1)
        if outcome == 'hang':
            # A check that only a signal ends.
            Path(os.environ['MOCK_ROOT'], 'interrupt-ready').touch()
            time.sleep(30)
            sys.exit(37)
        sys.exit(int(outcome))
os.execv(sys.executable, [sys.executable, *sys.argv[1:]])
'''


def WriteStandIn(path, body):
    '''
    Install the Python code `body` as the executable stand-in `path`, run by this interpreter. The code goes to
    `<path>.py` next to it, and `path` is a /bin/sh launcher that executes the interpreter as one quoted argument: a
    shebang line would split an interpreter path that contains spaces (as a virtual environment's can). The launcher
    replaces itself with the interpreter, so the stand-in keeps its process ID and parent.
    '''
    path = Path(path)
    code = path.with_name(path.name + '.py')
    code.write_text(body)
    path.write_text(f'#!/bin/sh\nexec {shlex.quote(sys.executable)} {shlex.quote(str(code))} "$@"\n')
    path.chmod(0o755)


# Variables the stand-ins read to change their behavior; the shared setup clears any a caller's shell exported, and
#   the tests that need one set it themselves.
MOCK_SETTINGS = ('SCENARIO', 'MOCK_DELETE_STATUS', 'VIRTCTL_ATTACH_DELAY', 'VIRTCTL_EOF_STATUS', 'VIRTCTL_STAYS_ATTACHED',
                 'FAIL_SOURCE', 'ARCHIVE_CHECK', 'MOCK_RUN_DIR')


def WriteRecordingPython(binDir):
    '''Install recordingPython as binDir/python3, run by this interpreter.'''
    WriteStandIn(Path(binDir) / 'python3', recordingPython)


def ReliabilityCalls(root):
    '''The recorded reliability.py calls (lists of arguments after the script), in order.'''
    path = Path(root) / 'reliability-calls.jsonl'
    return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []


# The helper's `mv` (the page file copy is renamed to MEMORY.DMP), applied to the helper filesystem stand-in.
helperMv = r'''
import json, os, subprocess, sys
from pathlib import Path
root = Path(os.environ['MOCK_ROOT'])
args = sys.argv[1:]
assert args[:2] == ['-T', '--']
with (root / 'helper-argv.jsonl').open('a') as calls:
    calls.write(json.dumps(['mv', *args]) + '\n')
paths = [str(root / 'helper-fs' / value.lstrip('/')) for value in args[2:]]
sys.exit(subprocess.run(['/usr/bin/mv', '-T', '--', *paths]).returncode)
'''


helperGuestfish = r'''
import json, os, sys
from pathlib import Path
root = Path(os.environ['MOCK_ROOT'])
args = sys.argv[1:]
with (root / 'helper-argv.jsonl').open('a') as calls:
    calls.write(json.dumps(['guestfish', *args]) + '\n')
scenario = os.environ.get('SCENARIO', '')
partition = args[args.index('mount-ro') + 1]
assert args[:2] == ['-ra', '/dev/vda']
# sda3 holds the complete set; the sda2-* scenarios add an earlier NTFS partition whose set is incomplete or invalid.
assert partition == '/dev/sda3' or (partition == '/dev/sda2' and scenario.startswith('sda2-'))
index = args.index('copy-out')
source, destination = args[index + 1:index + 3]
assert source in ('/pagefile.sys', '/Windows/System32/winevt/Logs/System.evtx', '/Windows/System32/winevt/Logs/Application.evtx')
target = root / 'helper-fs' / destination.lstrip('/')
assert target.is_dir(), 'copy-out destination must exist in helper filesystem'
if scenario == 'copy-error' or (scenario == 'system-missing' and source.endswith('System.evtx')) or (scenario == 'partial-batch' and source.endswith('Application.evtx')):
    sys.exit(22)
if source == '/pagefile.sys' and (scenario == 'pagefile-missing' or (scenario == 'sda2-incomplete' and partition == '/dev/sda2')):
    sys.exit(22)
if source == '/pagefile.sys':
    # Inert synthetic bytes standing in for the raw page file copy (MEMORY.DMP in the archive).
    content = b'synthetic page file\n' * 64
elif scenario == 'sda2-rejected' and partition == '/dev/sda2':
    # A copied EVTX without its signature: the read-only archive check rejects this partition's archive.
    content = bytes(4096)
else:
    content = (root / 'fixture.evtx').read_bytes()
(target / Path(source).name).write_bytes(content)
'''


# The archive members of a complete extraction (the extractor's fileArr destinations).
ARCHIVE_MEMBERS = ['MEMORY.DMP', 'Windows/System32/winevt/Logs/Application.evtx',
                   'Windows/System32/winevt/Logs/System.evtx']
SYNTHETIC_PAGE_FILE = b'synthetic page file\n' * 64


class RecoveryTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='recovery test ')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.out = self.root / 'run-001'
        self.out.mkdir()
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        WriteStandIn(self.bin / 'oc', mockOC)
        WriteStandIn(self.bin / 'virtctl', mockVirtctl)
        helperBin = self.root / 'helper-bin'
        helperBin.mkdir()
        (self.root / 'helper-fs').mkdir()
        for name, body in (('mkdir', helperMkdir), ('guestfish', helperGuestfish), ('mv', helperMv)):
            WriteStandIn(helperBin / name, body)
        WriteStandIn(self.bin / 'findmnt', 'import json, os\n'
                     'print(json.dumps({"filesystems": [{"target": os.environ["MOCK_ROOT"], '
                     '"source": "server:/evidence", "fstype": "xfs", "maj:min": "0:99"}]}))\n')
        self.metadata = {
            'schema': 2, 'runId': self.out.name, 'outputDir': str(self.out), 'outputDirIdentity': DirIdentity(self.out),
            'namespace': 'fixture-ns', 'vm': 'fixture-vm', 'guestPvc': 'rootdisk',
            'snapshotClass': 'snapshot', 'storageClass': 'storage', 'storageSize': '32Gi',
            'volumeMode': 'Block', 'recoveryImage': fixtureImg,
            'recoveryImageContract': 'bash+guestfish-v2', 'armedEpoch': 100, 'preCrashInventory': [],
            'evidenceMount': {'target': str(self.root), 'source': 'server:/evidence',
                              'fsType': 'xfs', 'device': '0:99', 'kind': 'pvc', 'id': 'evidence'},
        }
        self.meta = self.root / 'metadata.json'
        self.marker = self.root / '.bsod-storage-identity'
        self.marker.write_text('evidence\n')
        evtx = bytearray(4096)
        evtx[:8] = b'ElfFile\x00'
        struct.pack_into('<I', evtx, 0x78, len(evtx))
        (self.root / 'fixture.evtx').write_bytes(evtx)
        memory = bytearray(124)
        memory[:16] = b'\x7fELF\x02\x01\x01' + bytes(9)
        struct.pack_into('<H', memory, 0x10, 4)
        struct.pack_into('<Q', memory, 0x20, 64)
        struct.pack_into('<H', memory, 0x34, 64)
        struct.pack_into('<HH', memory, 0x36, 56, 1)
        struct.pack_into('<IIQ', memory, 64, 1, 0, 120)
        struct.pack_into('<Q', memory, 96, 4)
        memory[120:] = b'CORE'
        (self.out / 'vm-memory.elf').write_bytes(memory)
        self.env = dict(os.environ, PATH=f'{self.bin}:{os.environ["PATH"]}',
                        MOCK_ROOT=str(self.root),
                        BSOD_DET__GUEST_FS__CTR_IMG=fixtureImg)
        self.env.pop('BSOD_DET__RECOVERY__IMAGE', None)
        self.env.pop('BSOD_DET__GUESTFS__NTFS_IMAGE', None)
        self.env.pop('BSOD_DET__EVIDENCE__RUN_DIR_ID', None)
        for name in MOCK_SETTINGS:
            self.env.pop(name, None)

    def RunRecovery(self, scenario='', *args, script=recovery, cwd=None):
        self.meta.write_text(json.dumps(self.metadata))
        return subprocess.run([str(script), *(args or ('--metadata', str(self.meta)))],
                              cwd=cwd, env=dict(self.env, SCENARIO=scenario), text=True, capture_output=True, timeout=10)

    def Calls(self):
        path = self.root / 'calls.jsonl'
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def Lifecycle(self):
        path = self.root / 'lifecycle.jsonl'
        return ([json.loads(line) for line in path.read_text().splitlines()]
                if path.exists() else [])

    def VirtctlArgv(self):
        return [event[1]['argv'] for event in self.Lifecycle()
                if event[0] == 'virtctl' and 'argv' in event[1]]

    def AssertOnlyArchiveChecks(self, count):
        '''
        reliability.py ran exactly `count` read-only archive checks (needs WriteRecordingPython), each on a private
        temporary archive in the output directory that is gone now, and nothing else (no summary).
        '''
        calls = ReliabilityCalls(self.root)
        self.assertEqual([call[:3] for call in calls], [['validate-artifact', '--type', 'archive']] * count)
        for call in calls:
            self.assertEqual(call[3:4], ['--path'])
            temporary = Path(call[4])
            self.assertEqual(temporary.parent.resolve(), self.out.resolve())
            self.assertRegex(temporary.name, r'^\.guest-fs--crash-info--sda[0-9]+\.tgz\.[A-Za-z0-9]{6}$')
            self.assertFalse(temporary.exists())
        self.assertFalse(list(self.out.glob('.guest-fs--crash-info--*')))

    def AssertDeleted(self, waitCount=None, count=1):
        # One blocking delete of the run's helper Pod: the extractor writes no summary, so a summary already in the run
        #   directory adds no second cleanup.
        deletes = [call for call in self.Calls() if call[0] == 'delete']
        self.assertEqual(len(deletes), count)
        for call in deletes:
            self.assertEqual(call[1:3], ['-n', self.metadata['namespace']])
            self.assertEqual(call[3], 'pod/libguestfs-tools-'
                             + self.metadata['guestPvc'])
            self.assertEqual(call[4:], ['--ignore-not-found', '--timeout=60s', '--wait=true'])
        waits = [call for call in self.Calls() if call[0] == 'wait' and '--for=delete' in call]
        self.assertEqual(len(waits), 0 if waitCount is None else waitCount)
        for call in waits:
            self.assertEqual(call[1:4], deletes[0][1:4])
            self.assertEqual(call[4:], ['--for=delete', '--timeout=60s'])

    def test_Extractor_ContainerNameMatchesHelperCalls(self):
        self.assertIn("helperPodCtr='libguestfs'", recovery.read_text())
        result = self.RunRecovery()
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = [call for call in self.Calls() if call[0] in ('exec', 'cp')]
        self.assertTrue(calls)
        for call in calls:
            self.assertEqual(call[call.index('-c') + 1], 'libguestfs')
        self.AssertDeleted()

    def test_Extractor_PassesImageEnvironmentLiterally(self):
        # A digest-pinned reference reaches virtctl as one argument; unpinned or malformed ones are refused (see
        # test_guestfs_lifecycle.py).
        image = 'registry.test/guestfs:literal@sha256:' + 'e' * 64
        self.env['BSOD_DET__GUEST_FS__CTR_IMG'] = image
        self.metadata['recoveryImage'] = image
        result = self.RunRecovery(cwd=self.root)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.VirtctlArgv(), [[
            '-n', 'fixture-ns', 'guestfs', '--vm', 'fixture-vm',
            '--image', image, 'rootdisk']])
        self.assertFalse((self.root / 'injected').exists())
        self.AssertDeleted()

    def test_Extractor_UnsetOrEmptyImageUsesPinnedDefault(self):
        # Legacy image variables never select the image (see test_guestfs_lifecycle.py). The metadata records the default
        #   as the probed image: the default never silently replaces another recorded image (also there).
        for value in (None, ''):
            with self.subTest(value=value):
                case = RecoveryTests('test_Extractor_SuccessFollowsRecoveryContract')
                case.setUp()
                self.addCleanup(case.doCleanups)
                case.metadata['recoveryImage'] = dfltImg
                del case.env['BSOD_DET__GUEST_FS__CTR_IMG']
                if value is not None:
                    case.env['BSOD_DET__GUEST_FS__CTR_IMG'] = value
                case.env.pop('BSOD_DET__GUESTFS__NTFS_IMAGE', None)
                result = case.RunRecovery()
                self.assertEqual(result.returncode, 0, result.stderr)
                argv, = case.VirtctlArgv()
                self.assertEqual(argv[argv.index('--image') + 1], dfltImg)
                self.assertTrue(any(call[0] == 'exec' for call in case.Calls()))
                self.assertTrue(list(case.out.glob('guest-fs--crash-info--*.tgz')))
                case.AssertDeleted()

    def test_Extractor_SuccessFollowsRecoveryContract(self):
        result = self.RunRecovery()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.AssertDeleted()
        self.assertFalse(list(self.root.glob('bsod-evtx-*')))
        argv, = self.VirtctlArgv()
        self.assertEqual(argv[argv.index('--image') + 1],
                         self.env['BSOD_DET__GUEST_FS__CTR_IMG'])
        # Partition probes use guestfish -ra (read-only access).
        probes = [call for call in self.Calls() if 'mount-ro' in call]
        self.assertEqual(len(probes), 2)
        self.assertTrue(all('-ra' in call for call in probes))
        self.assertEqual(probes[-1][probes[-1].index('mount-ro') + 1], '/dev/sda3')
        # The extractor writes a partition archive, not loose files or generated reports: the complete set of one
        #   partition, renamed into place from a private temporary file that is gone now.
        archive = self.out / 'guest-fs--crash-info--sda3.tgz'
        self.assertTrue(archive.is_file())
        self.assertEqual(archive.stat().st_mode & 0o777, 0o600)
        with tarfile.open(archive) as payload:
            names = sorted(entry.name.removeprefix('./') for entry in payload if entry.isfile())
        self.assertEqual(names, ARCHIVE_MEMBERS)
        self.assertFalse(list(self.out.glob('.guest-fs--crash-info--*')))
        self.assertFalse(list(self.out.rglob('*.evtx')))
        for name in ('events.json', 'checksums.sha256', 'extraction-summary.json'):
            self.assertFalse((self.out / name).exists(), name)

    def test_Extractor_PartialBatchIsNotArchived(self):
        # Application.evtx is not copied: the partition's set is incomplete, so nothing is archived (no tar, no
        #   archive or temporary file), the extractor still exits 0 and deletes its helper.
        result = self.RunRecovery('partial-batch')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(list(self.out.glob('guest-fs--crash-info--*')))
        self.assertFalse(list(self.out.glob('.guest-fs--crash-info--*')))
        commands = [call[call.index('--') + 1:] for call in self.Calls() if call[0] == 'exec']
        self.assertEqual(len([command for command in commands if command[0] == 'bash']), 3)
        self.assertFalse([command for command in commands if command[0] in ('test', 'tar')])
        self.AssertDeleted()

    def test_Extractor_DirectOcPreservesOnlyScopedDeadlines(self):
        realTimeout = shutil.which('timeout', path=os.environ['PATH'])
        self.assertIsNotNone(realTimeout)
        WriteStandIn(self.bin / 'timeout', 'import json, os, sys\n'
                     'from pathlib import Path\n'
                     'with (Path(os.environ["MOCK_ROOT"]) / "timeouts.jsonl").open("a") as calls:\n'
                     '    calls.write(json.dumps(sys.argv[1:]) + "\\n")\n'
                     f'os.execv({realTimeout!r}, [{realTimeout!r}, *sys.argv[1:]])\n')
        self.env['BSOD_DET__COMMAND__TIMEOUT'] = 'not-a-timeout'
        result = self.RunRecovery()
        self.assertEqual(result.returncode, 0, result.stderr)
        rawCalls = [json.loads(line) for line in (self.root / 'oc-argv.jsonl').read_text().splitlines()]
        self.assertFalse(any(arg.startswith('--request-timeout') for call in rawCalls for arg in call))
        wait, = [call for call in rawCalls if '--for=condition=Ready' in call]
        self.assertEqual(wait, ['-n', 'fixture-ns', 'wait',
                                'pod/libguestfs-tools-rootdisk',
                                '--for=condition=Ready', '--timeout=180s'])
        self.assertTrue(all(call[0] in ('exec', '-n')
                            for call in rawCalls))
        discoveries = [call for call in rawCalls if 'list-filesystems' in call]
        self.assertEqual(len(discoveries), 1)
        discovery = discoveries[0]
        self.assertEqual(discovery[discovery.index('--') + 1:],
                         ['guestfish', '--ro', '-a', '/dev/vda', 'run', ':', 'list-filesystems'])
        self.assertLess(rawCalls.index(wait), rawCalls.index(discovery))
        # The only timeout bounds the read-only archive check (reliability.py write-summary stays deferred).
        timeouts = [json.loads(line) for line in (self.root / 'timeouts.jsonl').read_text().splitlines()]
        self.assertEqual([call[:10] for call in timeouts], [['--foreground', '--signal=TERM', '--kill-after=5', '900',
                                                             'python3', str(hostDir / 'reliability.py'),
                                                             'validate-artifact', '--type', 'archive', '--path']])
        cleanup = [call for call in rawCalls if call[:3] == ['-n', 'fixture-ns', 'delete'] or
                   (call[:3] == ['-n', 'fixture-ns', 'wait'] and '--for=delete' in call)]
        self.assertEqual(len(cleanup), 1)
        self.AssertDeleted()
        source = recovery.read_text()
        self.assertNotRegex(source, r'\bOc\b')
        self.assertNotIn('cmdTimeout', source)
        self.assertNotIn('BSOD_DET__COMMAND__TIMEOUT', source)
        self.assertNotIn('--request-timeout', source)
        self.assertNotIn('unset -n varRef', source)
        self.AssertDeleted()

    def test_Extractor_ReadyWaitFailurePreventsHelperExecution(self):
        result = self.RunRecovery('wait-error')
        self.assertEqual(result.returncode, 19, result.stderr)
        self.assertIn('mock startup timeout', result.stderr)
        self.assertFalse(any(call[0] in ('exec', 'cp') for call in self.Calls()))
        self.assertFalse((self.out / 'extraction-summary.json').exists())
        self.AssertDeleted()

    def test_Extractor_DirectFailureBreadcrumbsReplaceDie(self):
        source = recovery.read_text()
        self.assertNotRegex(source, r'\bDie\b')
        messages = re.findall(r'(?:^|\{)[ \t]*: ([\'"])(.*?)\1', source, re.MULTILINE)
        self.assertEqual(len(messages), 24)
        for quote, message in messages:
            with self.subTest(message=message):
                self.assertTrue(message[0].isupper())
                if ': ' not in message:
                    self.assertTrue(message.endswith('.'))
        self.assertIn(('"', 'Required tool missing: ${tool}'), messages)
        self.assertIn(('"', r'Missing \`${fldChk[${k}]}\` in metadata.'), messages)
        self.assertIn(('"', 'The guestfs image must be digest-pinned (IMAGE[:TAG]@sha256:<64 hex digits>): ${ctrImg}'),
                      messages)
        self.assertIn(('"', 'Guestfs image: ${ctrImg} (from ${ctrImgFrom}; ${ctrImgCheck})'), messages)

    def test_Extractor_RelativeHostPathResolvesHelpers(self):
        result = self.RunRecovery(script=f'./{recovery.name}', cwd=hostDir)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(list(self.out.glob('guest-fs--crash-info--*.tgz')))
        self.AssertDeleted()

    def LoneExtractor(self):
        '''A copy of the extractor in a directory of its own, without the sibling reliability.py.'''
        lone = self.root / 'lone'
        lone.mkdir()
        script = lone / recovery.name
        shutil.copy2(recovery, script)
        return script

    def test_Extractor_MissingArchiveCheckStopsBeforeAnyChange(self):
        # Without reliability.py next to it the extractor stops after reading its settings, before it creates the
        #   output directory or makes any oc or virtctl call.
        self.metadata['outputDir'] = str(self.root / 'not-yet-created')
        result = self.RunRecovery(script=self.LoneExtractor())
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('Missing the read-only archive check: ', result.stderr)
        self.assertEqual((self.Calls(), self.VirtctlArgv()), ([], []))
        self.assertFalse((self.root / 'not-yet-created').exists())

    def test_Extractor_MissingPython3OrTimeoutStopsBeforeAnyChange(self):
        # The read-only check needs python3 and timeout: either one missing stops the extractor at its tool check,
        #   before any file or cluster change. Only the oc and virtctl stand-ins and the other tools are reachable.
        for missing in ('python3', 'timeout'):
            with self.subTest(missing=missing):
                tools = self.root / f'tools-without-{missing}'
                tools.mkdir()
                for tool in ('dirname', 'jq', 'python3', 'timeout'):
                    if tool != missing:
                        (tools / tool).symlink_to(shutil.which(tool))
                self.metadata['outputDir'] = str(self.root / f'not-created-{missing}')
                self.meta.write_text(json.dumps(self.metadata))
                result = subprocess.run([shutil.which('bash'), str(recovery), '--metadata', str(self.meta)],
                                        env=dict(self.env, PATH=f'{self.bin}:{tools}'), text=True,
                                        capture_output=True, check=False, timeout=10)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn(f'Required tool missing: {missing}', result.stderr)
                self.assertEqual((self.Calls(), self.VirtctlArgv()), ([], []))
                self.assertFalse((self.root / f'not-created-{missing}').exists())

    def test_Extractor_TakesOutputOnlyFromMetadata(self):
        source = recovery.read_text()
        self.assertNotIn('--out', source[:source.index('typeset tool=')])
        self.assertNotIn('expectedOut', source)
        self.assertNotIn('realpath', source)
        self.assertNotIn('${outDir##*/}', source)
        self.assertNotIn('[ ! -L "${outDir}" ]', source)
        for removed in ('evidenceMount', 'storageId', 'marker', 'findmnt',
                        'snapshotClass', 'storageClass', 'storageSize', 'volumeMode',
                        'armedEpoch', 'preCrashInventory'):
            self.assertNotIn(removed, source)
        # The recorded guestfs image is read only to check the selection, and only from bash+guestfish-v2 metadata; it is
        #   never assigned to the image the extractor runs (see test_guestfs_lifecycle.py).
        self.assertEqual(re.findall(r"jq -r '\.recoveryImage\w* \| strings'", source),
                         ["jq -r '.recoveryImageContract | strings'", "jq -r '.recoveryImage | strings'"])
        self.assertIn('if [ "${recordedContract}" = bash+guestfish-v2 ]; then\n    recordedImg=', source)
        self.assertNotRegex(source, r'ctrImg="?\$\{recordedImg')
        result = self.RunRecovery()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(list(self.out.glob('guest-fs--crash-info--*.tgz')))
        self.AssertDeleted()

    def test_Extractor_PreservesOutputSpellingAndIndependentRunId(self):
        for pathKind in ('parent-alias', 'leaf-alias', 'relative-alias', 'arbitrary-directory'):
            with self.subTest(pathKind=pathKind):
                case = RecoveryTests('test_Extractor_SuccessFollowsRecoveryContract')
                case.setUp()
                self.addCleanup(case.doCleanups)
                alias = case.root / 'different alias'
                if pathKind == 'arbitrary-directory':
                    case.out = case.out.rename(case.root / 'arbitrary capture directory')
                    providedOut = str(case.out)
                else:
                    alias.symlink_to(case.root if pathKind == 'parent-alias' else case.out, target_is_directory=True)
                    providedOut = (str(alias / case.out.name) if pathKind == 'parent-alias' else
                                   './different alias' if pathKind == 'relative-alias' else str(alias) + '/.')
                case.metadata['outputDir'] = providedOut
                case.metadata['runId'] = 'summary-run-id'
                result = case.RunRecovery(cwd=case.root)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue(list(case.out.glob('guest-fs--crash-info--*.tgz')))
                case.AssertDeleted()

    def test_Extractor_DirectoryAliasWithExistingOutputsReachesExtraction(self):
        for staleName in ('MEMORY.DMP', 'Minidump', 'guestFS_sda3', 'events.json',
                          'extraction-summary.json', 'checksums.sha256'):
            with self.subTest(staleName=staleName):
                case = ArchiveRecoveryTests('test_Extractor_ArchiveContainsOnlyRequestedFilesAndSummaryRemainsDeferred')
                case.setUp()
                self.addCleanup(case.doCleanups)
                alias = case.root / 'directory alias'
                alias.symlink_to(case.out, target_is_directory=True)
                case.metadata['outputDir'] = str(alias)
                stale = case.out / staleName
                stale.mkdir() if staleName in ('Minidump', 'guestFS_sda3') else stale.write_text('preserve-stale')
                if stale.is_dir():
                    (stale / 'watcher-note.txt').write_text('preserve-watcher')
                result = case.RunRecovery()
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn('Pre-existing extraction artifact rejected:', result.stderr)
                self.assertEqual(len(case.ArchiveContents()), 3)
                case.AssertDeleted()
                self.assertTrue(stale.exists())
                if stale.is_dir():
                    self.assertEqual((stale / 'watcher-note.txt').read_text(), 'preserve-watcher')
                else:
                    self.assertEqual(stale.read_text(), 'preserve-stale')
                self.assertFalse((case.out / 'extraction.log').exists())

    def test_Extractor_ApiFailurePreservesDescendantDirectoryAlias(self):
        external = self.root / 'external'
        external.mkdir()
        (external / 'events.json').write_text('external-stale')
        (self.out / 'nested alias').symlink_to(external, target_is_directory=True)
        result = self.RunRecovery('api-error')
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('mock API unavailable', result.stderr)
        self.assertNotIn('Pre-existing extraction artifact rejected:', result.stderr)
        self.assertEqual([call[0] for call in self.Calls()], ['get'])
        self.assertEqual((external / 'events.json').read_text(), 'external-stale')

    def test_Extractor_RejectsInvalidMetadataOutputBeforeOcOrWrites(self):
        for scenario in ('missing', 'null', 'empty', 'non-string', 'file'):
            with self.subTest(scenario=scenario):
                case = RecoveryTests('test_Extractor_SuccessFollowsRecoveryContract')
                case.setUp()
                self.addCleanup(case.doCleanups)
                if scenario == 'missing':
                    del case.metadata['outputDir']
                elif scenario in ('null', 'empty', 'non-string'):
                    case.metadata['outputDir'] = {'null': None, 'empty': '', 'non-string': 42}[scenario]
                elif scenario == 'file':
                    case.metadata['outputDir'] = str(case.root / 'fixture.evtx')
                before = {path.name: path.read_bytes() for path in case.out.iterdir()}
                result = case.RunRecovery()
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn('is not the run directory preflight approved' if scenario == 'file' else
                              'Missing `.outputDir` in metadata.', result.stderr)
                self.assertFalse(case.Calls())
                self.assertEqual({path.name: path.read_bytes() for path in case.out.iterdir()}, before)

    def AssertRefusedBeforeAnyCall(self, result, message):
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn(message, result.stderr)
        self.assertEqual((self.Calls(), self.VirtctlArgv()), ([], []))

    def test_Extractor_RefusesOutputThatIsNotTheApprovedRunDirectory(self):
        # The output directory must be the run directory preflight approved (.outputDirIdentity), and the same as the one
        #   bsod-watcher.sh verified when it passes BSOD_DET__EVIDENCE__RUN_DIR_ID: a missing directory is not created, and
        #   a directory reached by the same path that is not the approved one (a mount that went away or was replaced)
        #   gets nothing. Each case stops before any oc or virtctl call.
        approved = DirIdentity(self.out)
        refusal = 'is not the run directory preflight approved (identity {}, approved {}); nothing is written there.'
        for scenario in ('missing', 'replaced', 'other-directory', 'watcher-differs'):
            with self.subTest(scenario=scenario):
                case = RecoveryTests('test_Extractor_SuccessFollowsRecoveryContract')
                case.setUp()
                self.addCleanup(case.doCleanups)
                other = case.root / 'other directory'
                other.mkdir()
                if scenario == 'missing':
                    target = case.root / 'new output' / 'nested'
                    case.metadata['outputDir'] = str(target) + '/.'
                    message = f'Output directory {target}/. ' + refusal.format('<none>', case.metadata['outputDirIdentity'])
                elif scenario == 'replaced':
                    case.out.rename(case.root / 'approved run')
                    case.out.mkdir()
                    message = refusal.format(DirIdentity(case.out), case.metadata['outputDirIdentity'])
                elif scenario == 'other-directory':
                    case.metadata['outputDir'] = str(other)
                    message = refusal.format(DirIdentity(other), case.metadata['outputDirIdentity'])
                else:
                    case.env['BSOD_DET__EVIDENCE__RUN_DIR_ID'] = DirIdentity(other)
                    message = (f'BSOD_DET__EVIDENCE__RUN_DIR_ID {DirIdentity(other)} (the run directory bsod-watcher.sh '
                               f"verified) differs from the metadata .outputDirIdentity {case.metadata['outputDirIdentity']}; "
                               'unset it to extract on its own.')
                case.AssertRefusedBeforeAnyCall(case.RunRecovery(), message)
                self.assertFalse((case.root / 'new output').exists())
                self.assertEqual(list(other.iterdir()), [])
                if scenario == 'replaced':
                    self.assertEqual(list(case.out.iterdir()), [])
        # Metadata that does not record the identity, or not as <device>:<inode>, cannot show which directory preflight
        #   approved.
        for value in ('drop', None, '', 42, 'run-001', '12', '1:2:3', ':5', '7:', f' {approved}', f'{approved}\n1:2'):
            with self.subTest(outputDirIdentity=value):
                case = RecoveryTests('test_Extractor_SuccessFollowsRecoveryContract')
                case.setUp()
                self.addCleanup(case.doCleanups)
                if value == 'drop':
                    del case.metadata['outputDirIdentity']
                else:
                    case.metadata['outputDirIdentity'] = value
                # The trace quotes a value with a newline as $'...', so only the message before it is matched then.
                shown = (value if isinstance(value, str) and value not in ('', 'drop') else '<none>').split('\n')[0]
                before = {path.name: path.read_bytes() for path in case.out.iterdir()}
                case.AssertRefusedBeforeAnyCall(case.RunRecovery(), 'Metadata must record the identity of the run directory '
                                                f'preflight approved (.outputDirIdentity, <device>:<inode>): {shown}')
                self.assertEqual({path.name: path.read_bytes() for path in case.out.iterdir()}, before)
        # The identity the watcher verified, equal to the record, extracts as before.
        self.env['BSOD_DET__EVIDENCE__RUN_DIR_ID'] = approved
        result = self.RunRecovery()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.out / 'guest-fs--crash-info--sda3.tgz').is_file())
        self.AssertDeleted()

    def test_Extractor_RunDirectoryReplacedDuringExtractionGetsNoArchive(self):
        # The run directory is replaced at its path while the extractor runs (inert stand-ins rename it and create an
        #   empty one in its place): before the temporary archive is created, between its creation and its opening, once
        #   the archive was written, and during the read-only check, whether the check then accepts the archive or rejects
        #   the missing file. Or the opened temporary file is reported on another filesystem. Each time the extractor
        #   stops with status 1, writes no archive byte to the directory now at that path, publishes and rejects nothing
        #   and deletes its helper.
        realMktemp = shutil.which('mktemp')
        realStat = shutil.which('stat')
        replace = ('runDir = Path(os.environ["MOCK_RUN_DIR"])\n'
                   'runDir.rename(runDir.with_name(runDir.name + ".approved"))\n'
                   'runDir.mkdir(mode=0o700)\n')
        temporaryRefused = ('The temporary archive of /dev/sda3 is not on the run directory preflight approved; nothing was '
                            'written to it and no archive was replaced.')
        verdictRefused = ('The archive of /dev/sda3 is neither published nor rejected, its run directory is no longer the '
                          'approved one; no archive was replaced.')
        for scenario in ('before-create', 'after-create', 'after-tar', 'check-accepts', 'check-rejects', 'other-filesystem'):
            with self.subTest(scenario=scenario):
                case = RecoveryTests('test_Extractor_SuccessFollowsRecoveryContract')
                case.setUp()
                self.addCleanup(case.doCleanups)
                case.env['MOCK_RUN_DIR'] = str(case.out)
                approvedDir = case.root / (case.out.name + '.approved')
                if scenario == 'after-create':
                    WriteStandIn(case.bin / 'mktemp', 'import os, subprocess, sys\nfrom pathlib import Path\n'
                                 f'made = subprocess.run([{realMktemp!r}, *sys.argv[1:]], check=True, text=True, '
                                 'capture_output=True).stdout\n' + replace + 'print(made, end="")\n')
                elif scenario in ('check-accepts', 'check-rejects'):
                    # Replaced after the real check accepted the archive, or before it runs, so that it rejects the
                    #   missing file; only around the read-only check.
                    after = scenario == 'check-accepts'
                    WriteStandIn(case.bin / 'python3', 'import os, subprocess, sys\nfrom pathlib import Path\n'
                                 'isCheck = "validate-artifact" in sys.argv\n'
                                 f'if isCheck and not {after}:\n' + ''.join(f'    {line}\n' for line in replace.splitlines())
                                 + 'check = subprocess.run([sys.executable, *sys.argv[1:]], text=True, capture_output=True)\n'
                                 f'if isCheck and {after} and check.returncode == 0:\n'
                                 + ''.join(f'    {line}\n' for line in replace.splitlines())
                                 + 'print(check.stdout, end="")\nsys.exit(check.returncode)\n')
                elif scenario == 'other-filesystem':
                    WriteStandIn(case.bin / 'stat', 'import os, sys\n'
                                 'if any(arg.startswith("/dev/fd/") for arg in sys.argv[1:]):\n'
                                 '    print("999999")\n    sys.exit(0)\n'
                                 f'os.execv({realStat!r}, [{realStat!r}, *sys.argv[1:]])\n')
                result = case.RunRecovery({'before-create': 'replace-run-dir',
                                           'after-tar': 'replace-run-dir-after-tar'}.get(scenario, ''))
                self.assertEqual(result.returncode, 1, result.stderr)
                commands = [call[call.index('--') + 1:][0] for call in case.Calls() if call[0] == 'exec']
                self.assertEqual('tar' in commands, scenario in ('after-tar', 'check-accepts', 'check-rejects'))
                self.assertNotIn('failed the read-only check, not kept', result.stderr)
                # Nothing was written to the directory at the path: the empty replacement, or the run directory itself.
                self.assertEqual([path.name for path in case.out.iterdir()],
                                 ['vm-memory.elf'] if scenario == 'other-filesystem' else [])
                for directory in (case.out, approvedDir):
                    self.assertFalse(list(directory.glob('guest-fs--crash-info--*')), directory)
                if scenario == 'before-create':
                    # Stopped by the check before the temporary archive is created, not by a later one.
                    self.assertIn(f'Output directory {case.out} is not the run directory preflight approved', result.stderr)
                    self.assertNotIn('The temporary archive of', result.stderr)
                    self.assertFalse(list(approvedDir.glob('.guest-fs--crash-info--*')))
                elif scenario == 'after-create':
                    # mktemp created an empty file in the approved directory; the file opened at the path was removed.
                    self.assertIn(temporaryRefused, result.stderr)
                    leftover, = approvedDir.glob('.guest-fs--crash-info--sda3.tgz.*')
                    self.assertEqual(leftover.stat().st_size, 0)
                elif scenario in ('after-tar', 'check-accepts', 'check-rejects'):
                    # The written temporary archive stays hidden in the approved directory, which the path no longer
                    #   reaches; nothing was renamed or rejected.
                    self.assertIn('The archive of /dev/sda3 is not checked, its run directory is no longer the approved '
                                  'one; no archive was replaced.' if scenario == 'after-tar' else verdictRefused,
                                  result.stderr)
                    leftover, = approvedDir.glob('.guest-fs--crash-info--sda3.tgz.*')
                    self.assertGreater(leftover.stat().st_size, 0)
                else:
                    self.assertIn(temporaryRefused, result.stderr)
                    self.assertFalse(approvedDir.exists())
                case.AssertDeleted()

    def test_Extractor_StoppedTargetAllowsExtractionWithoutVmiQuery(self):
        result = self.RunRecovery()
        self.assertEqual(result.returncode, 0, result.stderr)
        reads = [call for call in self.Calls() if call[0] == 'get']
        self.assertEqual(reads[0], ['get', 'vm', 'fixture-vm',
                                    '-n', 'fixture-ns', '-o', 'json'])
        self.assertFalse(any('vmi' in call for call in reads))
        rawReads = [json.loads(line) for line in (self.root / 'oc-argv.jsonl').read_text().splitlines()
                    if '"get"' in line]
        podRead = ['-n', 'fixture-ns', 'get', '-o', 'name',
                   'Pod/libguestfs-tools-rootdisk', '--ignore-not-found']
        self.assertEqual(rawReads[0], ['-n', 'fixture-ns', 'get',
                                       'vm/fixture-vm', '-o', 'json'])
        self.assertEqual(rawReads[1:], [podRead])
        self.AssertDeleted()

    def test_Extractor_FailedVmReadStopsBeforeTheHelperEvenAfterAStoppedVm(self):
        # The read printed a Stopped VM and then failed (status 17): the extractor stops with that status before the
        #   helper starts, with no archive, no delete and the earlier outputs unchanged. A successful Stopped read is the
        #   positive control (test_Extractor_StoppedTargetAllowsExtractionWithoutVmiQuery).
        before = {path.name: path.read_bytes() for path in self.out.iterdir()}
        result = self.RunRecovery('vm-api-partial')
        self.assertEqual(result.returncode, 17, result.stderr)
        self.assertIn('mock VM API unavailable', result.stderr)
        # The VM JSON goes only to jq: the trace never shows it.
        self.assertNotIn('printableStatus', result.stderr.replace('.[0].status.printableStatus', ''))
        self.assertEqual(self.Calls(), [['get', 'vm', 'fixture-vm', '-n', 'fixture-ns', '-o', 'json']])
        self.assertFalse(self.VirtctlArgv())
        self.assertEqual(before, {path.name: path.read_bytes() for path in self.out.iterdir()})
        producer = subprocess.run([str(self.bin / 'oc'), '-n', 'fixture-ns', 'get', 'vm/fixture-vm', '-o', 'json'],
                                  env=dict(self.env, SCENARIO='vm-api-partial'), text=True,
                                  capture_output=True, timeout=10)
        self.assertEqual(producer.returncode, 17, producer.stderr)
        self.assertEqual(json.loads(producer.stdout)['status']['printableStatus'], 'Stopped')

    def test_Extractor_PoweredOffGuardRejectsBeforeHelperMutation(self):
        scenarios = (
            'vm-status-Running', 'vm-status-Starting', 'vm-status-Stopping',
            'vm-status-Unknown', 'vm-status-', 'vm-status-missing', 'vm-status-null',
            'vm-status-bool', 'vm-missing', 'vm-empty', 'vm-multiple', 'bad-json',
            'api-error',
        )
        for scenario in scenarios:
            with self.subTest(scenario=scenario):
                case = RecoveryTests('test_Extractor_SuccessFollowsRecoveryContract')
                case.setUp()
                self.addCleanup(case.doCleanups)
                before = {path.name: path.read_bytes() for path in case.out.iterdir()}
                result = case.RunRecovery(scenario)
                self.assertNotEqual(result.returncode, 0, result.stderr)
                self.assertTrue(case.Calls())
                self.assertTrue(all(call[0] == 'get' for call in case.Calls()))
                self.assertFalse(case.VirtctlArgv())
                self.assertEqual(before, {path.name: path.read_bytes() for path in case.out.iterdir()})
                if scenario == 'api-error':
                    # The read printed nothing and failed, so the check fails too: the pipeline gives jq's status.
                    self.assertEqual(result.returncode, 1, result.stderr)
                    self.assertIn('mock API unavailable', result.stderr)

    def test_Extractor_UnsafeFailuresStopScript(self):
        for scenario in ('api-error', 'bad-json', 'vm-status-Running', 'vm-status-Starting', 'metadata-error'):
            with self.subTest(scenario=scenario):
                case = RecoveryTests('test_Extractor_SuccessFollowsRecoveryContract')
                case.setUp()
                self.addCleanup(case.doCleanups)
                if scenario == 'metadata-error':
                    case.metadata['guestPvc'] = False
                result = case.RunRecovery(scenario)
                self.assertNotEqual(result.returncode, 0, result.stderr)
                self.assertFalse(any(call[0] == 'cp' for call in case.Calls()))
                self.assertFalse(case.VirtctlArgv())
                self.assertFalse((case.root / 'helper-pod').exists())
                self.assertFalse((case.out / 'extraction-summary.json').exists())

    def test_Cleanup_AbsentHelperIsIdempotentWithBlockingDelete(self):
        result = self.RunRecovery('helper-absent')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.AssertDeleted()
        # The Pod was already absent when the blocking delete ran.
        states = [json.loads(line) for line in (self.root / 'delete-pod-state.jsonl').read_text().splitlines()]
        self.assertTrue(states)
        self.assertFalse(states[-1]['podPresent'])

    def test_Cleanup_EmptyHelperExitTrapMakesNoCleanupCalls(self):
        result = self.RunRecovery('api-error')
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual([call[0] for call in self.Calls()], ['get'])
        self.assertIn('Cleanup', result.stderr)
        self.assertNotIn('parameter null or not set', result.stderr)
        self.assertFalse((self.root / 'helper-pod').exists())

    def test_Cleanup_ErrorReplacesOriginalFailureOnExit(self):
        mock = self.bin / 'oc.py'
        mock.write_text(mock.read_text().replace("scenario == 'cleanup-error'", "scenario == 'wait-error'"))
        result = self.RunRecovery('wait-error')
        self.assertEqual(result.returncode, 25, result.stderr)
        self.assertIn('mock startup timeout', result.stderr)
        self.assertIn('mock delete failure', result.stderr)
        self.assertEqual([call[0] for call in self.Calls()],
                         ['get', 'get', 'wait', 'wait', 'delete'])
        self.assertTrue((self.root / 'helper-pod').exists())
        self.assertFalse((self.out / 'extraction-summary.json').exists())

    def test_Cleanup_MalformedVmJsonKeepsTheJqStatusWithoutHelper(self):
        # The VM status check's jq fails on the malformed JSON, before any helper exists; Cleanup returns jq's own status
        #   (it never fails on an empty argument), whatever jq version reports it.
        jqStatus = subprocess.run(['jq', '-es', '.'], input='{\n', text=True, capture_output=True, check=False,
                                  timeout=10).returncode
        self.assertNotEqual(jqStatus, 0)
        result = self.RunRecovery('bad-json')
        self.assertEqual(result.returncode, jqStatus, result.stderr)
        self.assertIn('parse error', result.stderr)
        self.assertNotIn('parameter null or not set', result.stderr)
        self.assertEqual([call[0] for call in self.Calls()], ['get'])
        self.assertFalse((self.root / 'helper-pod').exists())
        self.assertFalse(list(self.out.glob('guest-fs--crash-info--*.tgz')))
        self.assertFalse((self.out / 'extraction-summary.json').exists())

    def test_Cleanup_HasOnlyExitTrapAndSuppliedCommands(self):
        source = recovery.read_text()
        self.assertNotIn('hasPod', source)
        self.assertNotIn("trap 'exit 130' INT", source)
        self.assertNotIn("trap 'exit 143' TERM", source)
        self.assertEqual(re.findall(r'^trap .*$', source, re.MULTILINE), [(
            'trap \'Cleanup $? ${guestfsPid} ${guestfsStdIn} '
            '"${hlprPod}" "${archiveTmp}"\' EXIT')])
        cleanup = re.search(r'^function Cleanup \(\) \{\n.*?^\}', source, re.MULTILINE | re.DOTALL).group()
        self.assertNotIn('timeout --', cleanup)
        self.assertNotIn('--wait=false', cleanup)
        self.assertNotIn('--request-timeout', cleanup)

    def test_CleanupAndFindNTFS_ValidateAndUseArgumentsOverGlobals(self):
        source = recovery.read_text()
        for name, arguments, expected in (
            ('Cleanup', [], 1), ('Cleanup', ['0', '0', '0'], 1), ('Cleanup', ['0', '0', '0', ''], 1),
            ('Cleanup', ['0', '0', '0', '', ''], 0),
            ('Cleanup', ['0', '0', '0', 'other-pod', ''], 0),
            ('Cleanup', ['0', 'LIVE', '0', 'other-pod', ''], 0),
            ('Cleanup', ['3', 'LIVE', '0', 'other-pod', '', 'ignored'], 3),
            ('FindNTFS', [], 1), ('FindNTFS', ['other-pod'], 1),
            ('FindNTFS', ['', 'other-container'], 1), ('FindNTFS', ['other-pod', ''], 1),
            ('FindNTFS', ['other-pod', 'other-container'], 0),
            ('FindNTFS', ['other-pod', 'other-container', 'ignored'], 0),
        ):
            with self.subTest(name=name, arguments=arguments):
                callsFile = self.root / 'oc-argv.jsonl'
                callsFile.unlink(missing_ok=True)
                (self.root / 'helper-pod').touch()
                helper = re.search(r'^function ' + name + r' \(\) \{\n.*?^\}', source,
                                   re.MULTILINE | re.DOTALL).group()
                live = ('sleep 0.2 &\nset -- "${@/#LIVE/$!}"\n'
                        if 'LIVE' in arguments else '')
                command = ('set -euxo pipefail; shopt -s inherit_errexit\n'
                           'typeset ns=fixture-ns hlprPod=wrong-pod '
                           'helperPodCtr=wrong-container\n'
                           + helper + '\n' + live + name + ' "$@"\n')
                result = subprocess.run(['bash', '-c', command, 'argument-fixture', *arguments],
                                        env=self.env, text=True, capture_output=True, timeout=10)
                self.assertEqual(result.returncode, expected, result.stderr)
                calls = [json.loads(line) for line in callsFile.read_text().splitlines()] if callsFile.exists() else []
                if expected == 1:
                    self.assertEqual(calls, [])
                    self.assertIn('parameter not set' if name == 'Cleanup' else
                                  'parameter null or not set', result.stderr)
                elif name == 'Cleanup':
                    # No child (PID 0) means nothing to delete or reap.
                    self.assertNotIn('+ kill -0 0\n', result.stderr)
                    self.assertNotIn('+ wait 0\n', result.stderr)
                    self.assertEqual(calls, [
                        ['-n', 'fixture-ns', 'delete', 'pod/other-pod', '--ignore-not-found',
                         '--timeout=60s', '--wait=true'],
                    ] if arguments[1] == 'LIVE' else [])
                    if arguments[1] == 'LIVE':
                        reap = result.stderr.index('+ wait ')
                        delete = result.stderr.index(
                            '+ oc -n fixture-ns delete')
                        self.assertEqual(reap < delete, arguments[0] == '0')
                else:
                    self.assertEqual(calls, [[
                        '-n', 'fixture-ns', 'exec', 'other-pod', '-c', 'other-container', '--',
                        'guestfish', '--ro', '-a', '/dev/vda', 'run', ':', 'list-filesystems',
                    ]])
                    self.assertEqual(result.stdout, '/dev/sda2\n/dev/sda3\n/dev/sda4\n')

    def test_SharedSetup_IgnoresMockSettingsExportedByTheCaller(self):
        # A setting the stand-ins read, exported in the caller's shell, would change every case (a failed helper delete,
        #   a slow or failing virtctl, a failing copy or archive check): the shared setup clears them all.
        inherited = {'SCENARIO': 'api-error', 'MOCK_DELETE_STATUS': '25', 'VIRTCTL_ATTACH_DELAY': '2',
                     'VIRTCTL_EOF_STATUS': '9', 'VIRTCTL_STAYS_ATTACHED': '1', 'FAIL_SOURCE': '/pagefile.sys',
                     'ARCHIVE_CHECK': 'reject', 'MOCK_RUN_DIR': '/nonexistent/run-directory'}
        self.assertEqual(set(inherited), set(MOCK_SETTINGS))
        # Nor does a run directory identity a watcher shell exported reach the extractor.
        with patch.dict(os.environ, dict(inherited, BSOD_DET__EVIDENCE__RUN_DIR_ID='1:2')):
            case = RecoveryTests('test_Extractor_SuccessFollowsRecoveryContract')
            case.setUp()
        self.addCleanup(case.doCleanups)
        self.assertFalse((set(inherited) | {'BSOD_DET__EVIDENCE__RUN_DIR_ID'}) & set(case.env))
        result = case.RunRecovery()
        self.assertEqual(result.returncode, 0, result.stderr)
        case.AssertDeleted()
        self.assertEqual(len(list(case.out.glob('guest-fs--crash-info--*.tgz'))), 1)

    def test_WriteStandIn_RunsUnderAnInterpreterPathWithSpaces(self):
        # A shebang line would split this interpreter path at its space; the launcher passes it as one argument, and the
        #   stand-in keeps the launcher's process ID (its parent sees it as its own child).
        spaced = self.root / 'python with spaces'
        spaced.mkdir()
        (spaced / 'python3').symlink_to(sys.executable)
        with patch.object(sys, 'executable', str(spaced / 'python3')):
            WriteStandIn(self.bin / 'probe', 'import os, sys\nprint(os.getpid(), *sys.argv[1:])\n')
        launcher = (self.bin / 'probe').read_text()
        self.assertIn(shlex.quote(str(spaced / 'python3')), launcher)
        process = subprocess.Popen([str(self.bin / 'probe'), 'one arg', 'two'], stdout=subprocess.PIPE, text=True)
        (output, _) = process.communicate(timeout=10)
        self.assertEqual(process.returncode, 0)
        self.assertEqual(output.split(maxsplit=1), [str(process.pid), 'one arg two\n'])

    def test_Cleanup_RemovesOnlyThisRunsTemporaryArchiveAndKeepsTheStatus(self):
        # Cleanup's fifth argument names this run's temporary archive: only that file is removed, an archive at the
        #   final path is left byte-identical, and the status is the original one even when the removal fails (the
        #   path is a directory) or there is nothing to remove.
        source = recovery.read_text()
        helper = re.search(r'^function Cleanup \(\) \{\n.*?^\}', source, re.MULTILINE | re.DOTALL).group()
        final = self.out / 'guest-fs--crash-info--sda3.tgz'
        final.write_bytes(b'published archive bytes')
        cases = (('3', 'file', 3), ('0', 'file', 0), ('3', 'directory', 3), ('0', 'missing', 0), ('3', '', 3))
        for (status, kind, expected) in cases:
            with self.subTest(status=status, kind=kind):
                temporary = self.out / '.guest-fs--crash-info--sda3.tgz.AbC123'
                if kind == 'file':
                    temporary.write_bytes(b'partial archive')
                elif kind == 'directory':
                    temporary.mkdir()
                path = '' if not kind else str(temporary)
                command = ('set -euxo pipefail; shopt -s inherit_errexit\ntypeset ns=fixture-ns\n' + helper +
                           '\nCleanup "$@"\n')
                result = subprocess.run(['bash', '-c', command, 'cleanup-fixture', status, '0', '0', '', path],
                                        env=self.env, text=True, capture_output=True, check=False, timeout=10)
                self.assertEqual(result.returncode, expected, result.stderr)
                self.assertEqual(final.read_bytes(), b'published archive bytes')
                self.assertEqual(temporary.exists(), kind == 'directory')
                self.assertEqual(self.Calls(), [])
                if kind == 'directory':
                    temporary.rmdir()

    def test_CleanupAndFindNTFS_HaveDirectMainAndExitCallers(self):
        source = recovery.read_text()
        self.assertEqual(source.count('ntfsList="$(FindNTFS "${hlprPod}" "${helperPodCtr}")"\n'), 1)
        self.assertEqual(source.count('done 0<<<"${ntfsList}"\n'), 1)
        self.assertIn('"${hlprPod}" "${archiveTmp}"\' EXIT', source)
        self.assertNotIn('ntfsOutput', source)
        self.assertNotRegex(source, r'\bcontainer=|\$\{container\}|\bdevice=|\$\{device\}')
        self.assertNotIn('Cleanup ||', source)

    def test_Cleanup_WaitAndDeleteFailuresRemainVisible(self):
        for scenario in ('cleanup-error', 'cleanup-wait-error', 'cleanup-wait-timeout'):
            with self.subTest(scenario=scenario):
                case = RecoveryTests('test_Extractor_SuccessFollowsRecoveryContract')
                case.setUp()
                self.addCleanup(case.doCleanups)
                result = case.RunRecovery(scenario)
                self.assertEqual(result.returncode, 25 if scenario == 'cleanup-error' else 28, result.stderr)
                case.AssertDeleted(count=1)
                self.assertFalse((case.out / 'extraction-summary.json').exists())
                self.assertFalse((case.out / 'stage-errors.jsonl').exists())
                self.assertFalse((case.out / 'extraction.log').exists())
                self.assertIn('mock delete failure' if scenario == 'cleanup-error' else
                              'mock blocking delete failed', result.stderr)

    def test_Extractor_SigintWithoutCustomTrapCanContinue(self):
        result = self.RunRecovery('signal-int')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(list(self.out.glob('guest-fs--crash-info--*.tgz')))
        self.AssertDeleted()

    def test_Extractor_IgnoresObsoleteStorageAndImagePolicy(self):
        identity = self.root / 'identity'
        self.marker.rename(identity)
        self.marker.symlink_to(identity)
        self.metadata['evidenceMount']['source'] = 'other:/mount'
        self.metadata['evidenceMount']['kind'] = 'temporary'
        self.metadata['evidenceMount']['id'] = ''
        self.metadata['recoveryImage'] = 'unused-unpinned-image'
        self.metadata['recoveryImageContract'] = 'unused-contract'
        (self.bin / 'findmnt').write_text('#!/bin/sh\nexit 99\n')
        result = self.RunRecovery()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.AssertDeleted()

    def test_Recover_UsesMetadataOnly(self):
        self.env.pop('BSOD_DET__GUEST_FS__CTR_IMG', None)
        command = WatcherDispatchCommand()
        self.meta.write_text(json.dumps(self.metadata))
        result = subprocess.run(['bash', '-c', command, 'watcher-fixture', str(hostDir),
                                 str(self.meta), str(self.root / 'pipeline.log')],
                                cwd=self.root, env=self.env, text=True, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr + (self.root / 'pipeline.log').read_text())
        self.assertTrue(list(self.out.glob('guest-fs--crash-info--*.tgz')))
        # The watcher hands the extractor the image preflight probed and recorded, not the extractor's own default.
        argv, = self.VirtctlArgv()
        self.assertEqual(argv[argv.index('--image') + 1], self.metadata['recoveryImage'])
        self.AssertDeleted()

    def test_Recover_ReportsTransientCleanupFailure(self):
        command = WatcherDispatchCommand()
        for scenario, expected in (('transient-delete', 25), ('transient-wait', 28)):
            with self.subTest(scenario=scenario):
                case = RecoveryTests('test_Extractor_SuccessFollowsRecoveryContract')
                case.setUp()
                self.addCleanup(case.doCleanups)
                case.meta.write_text(json.dumps(case.metadata))
                result = subprocess.run(['bash', '-c', command, 'watcher-fixture', str(hostDir),
                                         str(case.meta), str(case.root / 'pipeline.log')],
                                        cwd=case.root, env=dict(case.env, SCENARIO=scenario),
                                        text=True, capture_output=True, timeout=10)
                log = (case.root / 'pipeline.log').read_text()
                self.assertIn('mock transient', log)
                case.AssertDeleted(count=1)
                self.assertTrue((case.root / 'helper-pod').exists())
                self.assertFalse((case.out / 'extraction-summary.json').exists())
                self.assertNotEqual(result.returncode, 0, log)
                self.assertEqual(result.returncode, expected, log)

    def test_Extractor_ReportsTransientCleanupFailure(self):
        for scenario, expected in (('transient-delete', 25), ('transient-wait', 28)):
            with self.subTest(scenario=scenario):
                case = RecoveryTests('test_Extractor_SuccessFollowsRecoveryContract')
                case.setUp()
                self.addCleanup(case.doCleanups)
                result = case.RunRecovery(scenario)
                self.assertEqual(result.returncode, expected, result.stderr)
                self.assertIn('mock transient', result.stderr)
                case.AssertDeleted(count=1)
                self.assertTrue((case.root / 'helper-pod').exists())
                self.assertFalse((case.out / 'extraction-summary.json').exists())

    def test_Extractor_RelativeRepositoryPathResolvesHelpers(self):
        repoRoot = Path(__file__).resolve().parents[3]
        result = self.RunRecovery(script=os.path.relpath(recovery, repoRoot), cwd=repoRoot)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(list(self.out.glob('guest-fs--crash-info--*.tgz')))
        self.AssertDeleted()

    def test_Extractor_AbsolutePathFromUnrelatedDirectoryResolvesHelpers(self):
        result = self.RunRecovery(cwd=self.root)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(list(self.out.glob('guest-fs--crash-info--*.tgz')))
        self.AssertDeleted()

    def test_Extractor_DiagnosticsFollowInvokedName(self):
        alias = self.root / 'fixture-extractor.sh'
        alias.symlink_to(recovery)
        for args, expected, message in (
                (('--help',), 0, f'usage: {alias.name} '),
                (('--unknown',), 2, f'{alias.stem}: unknown argument:'),
                (('--metadata', str(self.root / 'missing.json')), 2, f'{alias.stem}: `--metadata` is required and must be readable')):
            with self.subTest(args=args):
                result = self.RunRecovery('', *args, script=alias)
                self.assertEqual(result.returncode, expected, result.stderr)
                self.assertIn(message, result.stdout if expected == 0 else result.stderr)
        self.metadata['guestPvc'] = ''
        result = self.RunRecovery(script=alias)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f'typeset scrName={alias.name}', result.stderr)
        self.assertIn('Missing `.guestPvc` in metadata.', result.stderr)
        self.assertFalse(self.Calls())

    def test_Extractor_RejectsMissingOrUnreadableMetadata(self):
        unreadable = self.root / 'unreadable.json'
        unreadable.write_text('{}')
        unreadable.chmod(0o000)
        for args in ((),
                     ('--metadata', str(self.root / 'missing.json')),
                     ('--metadata', str(unreadable))):
            with self.subTest(args=args):
                if args == ('--metadata', str(unreadable)) and os.access(unreadable, os.R_OK):
                    self.skipTest('effective user can read mode-000 files')
                result = (self.RunRecovery('', *args) if args else
                          subprocess.run([str(recovery)], env=self.env, text=True, capture_output=True, timeout=10))
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertEqual([line for line in result.stderr.splitlines() if not line.startswith('+')],
                                 [f'{recovery.stem}: `--metadata` is required and must be readable'])
                self.assertEqual(result.stdout, '')
        self.assertFalse(self.Calls())

    def test_Extractor_PreservesWatcherParserOutput(self):
        parser = self.out / 'parse-dump-header.json'
        content = '{"ok":true,"totalDumps":0,"dumps":[],"fixture":"watcher"}\n'
        parser.write_text(content)
        result = self.RunRecovery()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(parser.read_text(), content)

    def test_Extractor_InvalidParserDoesNotBlockExtraction(self):
        (self.out / 'parse-dump-header.json').write_text('{"ok":false}')
        result = self.RunRecovery()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.AssertDeleted()
        self.assertEqual((self.out / 'parse-dump-header.json').read_text(), '{"ok":false}')

    def test_Extractor_GuestSideFailuresEndWithoutACompleteArchiveAndCleanUp(self):
        # A partition discovery that fails, even after listing a partition, or that lists no NTFS partition stops the
        #   extractor with its status (FindNTFS runs in a checked assignment) before any probe. A failed probe or copy
        #   only skips its partition (`|| continue`), so the extractor then exits 0 with no archive, and
        #   bsod-watcher.sh rejects a run without one complete new archive. Either way the helper is deleted once.
        #   ArchiveRecoveryTests covers the statuses of failed Kubernetes steps (wait, delete) and the copy-error case.
        #   The extractor archives through `tar` and makes no `oc cp` call, so the mock's `oc cp` scenarios (empty-copy)
        #   no longer apply.
        # scenario: (exit status, text on STDERR, if any)
        cases = {
            # guestfish is unavailable at the discovery.
            'no-guestfish': (20, 'mock guestfish unavailable'),
            # The discovery fails after listing /dev/sda3, which is not probed.
            'discovery-partial-error': (26, 'mock discovery failure'),
            # The discovery succeeds but lists no NTFS partition.
            'no-ntfs': (1, None),
            'empty-filesystems': (1, None),
            # Every listed partition fails its probe.
            'exec-error': (0, 'mock guestfish exec failure'),
        }
        for (scenario, (status, message)) in cases.items():
            with self.subTest(scenario=scenario):
                case = RecoveryTests('test_Extractor_SuccessFollowsRecoveryContract')
                case.setUp()
                self.addCleanup(case.doCleanups)
                result = case.RunRecovery(scenario)
                self.assertEqual(result.returncode, status, result.stderr)
                case.AssertDeleted()
                probes = [call for call in case.Calls() if call[0] == 'exec' and 'mount-ro' in call]
                self.assertEqual(bool(probes), scenario == 'exec-error')
                self.assertEqual(list(case.out.glob('*guest-fs--crash-info--*')), [])
                self.assertFalse([call for call in case.Calls() if call[0] == 'exec' and 'bash' in call])
                self.assertFalse(list(case.out.rglob('*.evtx')))
                for name in ('extraction-summary.json', 'stage-errors.jsonl'):
                    self.assertFalse((case.out / name).exists(), name)
                if message:
                    self.assertIn(message, result.stderr)

    def test_FindNTFS_FailsOnAFailedDiscoveryOrWhenItListsNoNtfsPartition(self):
        source = recovery.read_text()
        helper = re.search(r'^function FindNTFS \(\) \{\n.*?^\}', source, re.MULTILINE | re.DOTALL).group()
        # The guestfish listing goes to a variable first, so its status is checked before anything is parsed, and the
        #   extractor takes FindNTFS's output the same way (see
        #   test_Extractor_GuestSideFailuresEndWithoutACompleteArchiveAndCleanUp).
        self.assertIn('    fsList="$(\n        oc -n "${ns}" exec', helper)
        self.assertIn('    done 0<<<"${fsList}"\n', helper)
        self.assertNotIn('0< <(', helper)
        self.assertIn('ntfsList="$(FindNTFS "${hlprPod}" "${helperPodCtr}")"', source)
        # FindNTFS fails with the discovery's status, also after a partial listing, and with 1 when it lists no NTFS
        #   partition. It runs here as in the extractor: not in a conditional context, so errexit applies, with the
        #   helper Pod present.
        (self.root / 'helper-pod').touch()
        cases = {
            '': (0, '/dev/sda2\n/dev/sda3\n/dev/sda4\n'),
            'discovery-error': (26, ''),
            'discovery-partial-error': (26, ''),
            'no-ntfs': (1, ''),
            'empty-filesystems': (1, ''),
        }
        for (scenario, (status, stdout)) in cases.items():
            with self.subTest(scenario=scenario):
                command = ('set -euxo pipefail; shopt -s inherit_errexit\n'
                           'typeset ns=fixture-ns\n'
                           + helper + '\nFindNTFS fixture-pod libguestfs\n')
                result = subprocess.run(['bash', '-c', command, 'discovery-fixture'],
                                        env=dict(self.env, SCENARIO=scenario), text=True, capture_output=True, timeout=10)
                self.assertEqual((result.returncode, result.stdout), (status, stdout), result.stderr)
                if scenario.startswith('discovery-'):
                    self.assertIn('mock discovery failure', result.stderr)

    def test_Extractor_UnsafeInputsNeverLaunchHelper(self):
        for scenario in ('api-error', 'bad-json', 'vm-status-Running', 'vm-status-Starting'):
            with self.subTest(scenario=scenario):
                case = RecoveryTests('test_Extractor_SuccessFollowsRecoveryContract')
                case.setUp()
                self.addCleanup(case.doCleanups)
                result = case.RunRecovery(scenario)
                self.assertNotEqual(result.returncode, 0, result.stderr)
                self.assertFalse(case.VirtctlArgv())
                if scenario == 'api-error':
                    self.assertIn('mock API unavailable', result.stderr)
                if scenario == 'bad-json':
                    self.assertIn('parse error', result.stderr)

    def test_Extractor_RequiresOnlyConsumedMetadataFields(self):
        self.metadata = {key: self.metadata[key] for key in
                         ('runId', 'outputDir', 'outputDirIdentity', 'namespace', 'vm', 'guestPvc')}
        self.marker.unlink()
        (self.bin / 'findmnt').unlink()
        result = self.RunRecovery()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.AssertDeleted()

    def test_Extractor_MalformedRequiredFieldsFailBeforeMutation(self):
        for field in ('runId', 'outputDir', 'namespace', 'vm', 'guestPvc'):
            for value in ('missing', None, '', 42, [], {}, False, True):
                with self.subTest(field=field, value=value):
                    case = RecoveryTests('test_Extractor_SuccessFollowsRecoveryContract')
                    case.setUp()
                    self.addCleanup(case.doCleanups)
                    if value == 'missing':
                        del case.metadata[field]
                    else:
                        case.metadata[field] = value
                    before = {path.name: path.read_bytes() for path in case.out.iterdir()}
                    result = case.RunRecovery()
                    self.assertEqual(result.returncode, 1, result.stderr)
                    self.assertIn(f'Missing `.{field}` in metadata.', result.stderr)
                    self.assertNotIn('command not found', result.stderr)
                    self.assertFalse(case.Calls())
                    self.assertEqual({path.name: path.read_bytes() for path in case.out.iterdir()}, before)

    def test_Extractor_MetadataMappingPreservesSchemaAndTreatsValuesAsData(self):
        source = recovery.read_text()
        self.assertIn('[guestPVC]=.guestPvc', source)
        self.assertIn('typeset -n varRef="${k}"', source)
        self.assertIn('eval "typeset ${k}=\'\'"', source)
        self.assertNotIn('${guestPvc}', source)
        for obsolete in ('fieldArr', 'fieldRef', 'fldChkLst', '--arg kPath', '--arg key'):
            self.assertNotIn(obsolete, source)
        self.assertIn('select((type == "string") and (length > 0))', source)
        sentinel = self.root / 'must-not-execute'
        self.metadata['vm'] = f'$(touch "{sentinel}")'
        self.metadata['guestPVC'] = 'ignored-schema-alias'
        for name in ('k', 'fldChk', 'varRef'):
            self.metadata[name] = f'$(touch "{sentinel}")'
        result = self.RunRecovery()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(sentinel.exists())
        self.assertEqual(self.VirtctlArgv()[0][-1], 'rootdisk')
        self.assertTrue(list(self.out.glob('guest-fs--crash-info--*.tgz')))
        self.AssertDeleted()

    def test_Extractor_MetadataLoopPreservesAllFiveLiteralValues(self):
        source = recovery.read_text()
        start = source.index("typeset k=''")
        loop = source[start:source.index('\ndone\n', start) + len('\ndone\n')]
        mappings = {'runId': 'runId', 'outDir': 'outputDir', 'ns': 'namespace',
                    'vm': 'vm', 'guestPVC': 'guestPvc'}
        self.assertEqual(dict(re.findall(r'^    \[(\w+)\]=\.(\w+)$', loop, re.M)), mappings)
        self.assertEqual(re.findall(r'^    eval (.*)$', loop, re.M), ['"typeset ${k}=\'\'"'])
        sentinel = self.root / 'must-not-execute'
        values = [f'{key} \' " `touch {sentinel}` $(touch {sentinel}) \\ literal\nnext'
                  for key in mappings]
        self.meta.write_text(json.dumps(dict(zip(mappings.values(), values))))
        command = ('set -euxo pipefail; shopt -s inherit_errexit\nmetadataFile="${1}"\n'
                   + loop + '\nprintf \'%s\\0\' "${runId}" "${outDir}" "${ns}" "${vm}" "${guestPVC}"\n')
        result = subprocess.run(['bash', '-c', command, 'literal-metadata', str(self.meta)],
                                env=self.env, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr.decode())
        self.assertEqual(result.stdout.decode().split('\0'), values + [''])
        self.assertFalse(sentinel.exists())
        self.assertFalse(self.Calls())

    def test_Extractor_SigtermUsesDefaultSignalAndExitCleanup(self):
        result = self.RunRecovery('signal')
        self.assertEqual(result.returncode, -15, result.stderr)
        self.AssertDeleted()
        self.assertFalse((self.out / 'stage-errors.jsonl').exists())

    def test_Extractor_InheritsStreamsWithoutLogArtifacts(self):
        source = recovery.read_text()
        for obsolete in ('RecordError', 'extractLog', 'stageErrors', 'extraction.log'):
            self.assertNotIn(obsolete, source)
        mock = self.bin / 'oc.py'
        mock.write_text(mock.read_text().replace('args = sys.argv[1:]',
                        'args = sys.argv[1:]\n'
                        'if "delete" in args[:3]:\n'
                        '    print("mock native stdout")\n'
                        'print("mock native stderr", file=sys.stderr)'))
        result = self.RunRecovery()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('mock native stdout', result.stdout)
        self.assertIn('mock native stderr', result.stderr)
        self.assertFalse((self.out / 'extraction.log').exists())
        self.assertFalse((self.out / 'stage-errors.jsonl').exists())
        self.AssertDeleted()

    def test_Extractor_PreservesWatcherStageErrorsWithoutModification(self):
        errors = self.out / 'stage-errors.jsonl'
        content = '{"stage":"watcher","error":"prior watcher failure","at":"fixture"}\n'
        errors.write_text(content)
        errors.chmod(0o640)
        result = self.RunRecovery()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(errors.read_text(), content)
        self.assertEqual(errors.stat().st_mode & 0o777, 0o640)
        self.assertTrue(list(self.out.glob('guest-fs--crash-info--*.tgz')))
        self.AssertDeleted()

    def test_Extractor_HelpSucceedsAndRejectsUnknownOrRemovedOptions(self):
        for args, expected in ((('--help',), 0), (('--unknown',), 2), (('--out', str(self.out)), 2)):
            with self.subTest(args=args):
                result = self.RunRecovery('', *args)
                self.assertEqual(result.returncode, expected)
                if args == ('--help',):
                    self.assertEqual(result.stdout, 'usage: extract--guest-os--crash-info.sh --metadata METADATA.json'
                                                    ' [--guestfs-image IMAGE@sha256:DIGEST]\n')
                    self.assertNotIn('PRE_STOP_METADATA.json', result.stdout)
        self.assertFalse(self.Calls())


class ArchiveRecoveryTests(unittest.TestCase):
    RunRecovery = RecoveryTests.RunRecovery
    Calls = RecoveryTests.Calls
    AssertDeleted = RecoveryTests.AssertDeleted

    AssertOnlyArchiveChecks = RecoveryTests.AssertOnlyArchiveChecks

    def setUp(self):
        RecoveryTests.setUp(self)
        WriteRecordingPython(self.bin)

    def ArchiveContents(self):
        # The extractor writes partition-specific archives: guest-fs--crash-info--<partition>.tgz
        archives = sorted(self.out.glob('guest-fs--crash-info--*.tgz'))
        self.assertTrue(archives, 'no guest-fs--crash-info--*.tgz archive found')
        archive = archives[0]
        self.assertEqual(archive.stat().st_mode & 0o777, 0o600)
        with tarfile.open(archive, 'r:gz') as payload:
            return {member.name.removeprefix('./'): payload.extractfile(member).read()
                    for member in payload.getmembers() if member.isfile()}

    def AssertSummaryBypassed(self, result, archiveChecks=1):
        '''A clean exit, no generated summary or loose output, `archiveChecks` read-only archive checks, one delete.'''
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(list(self.out.rglob('*.evtx')))
        self.assertFalse(list(self.out.glob('guestFS_*')))
        self.assertFalse(any(call[0] == 'cp' for call in self.Calls()))
        for call in self.Calls():
            if call[0] == 'exec':
                self.assertEqual(call[3].split('/', 1)[-1],
                                 'libguestfs-tools-rootdisk')
                self.assertEqual(call[call.index('-c') + 1], 'libguestfs')
        self.assertFalse((self.out / 'extraction-summary.json').exists())
        self.AssertOnlyArchiveChecks(archiveChecks)
        self.AssertDeleted()

    def test_Extractor_ArchiveContainsOnlyRequestedFilesAndSummaryRemainsDeferred(self):
        result = self.RunRecovery()
        self.AssertSummaryBypassed(result)
        content = self.ArchiveContents()
        expected = {f'Windows/System32/winevt/Logs/{name}.evtx': (self.root / 'fixture.evtx').read_bytes()
                    for name in ('System', 'Application')}
        expected['MEMORY.DMP'] = SYNTHETIC_PAGE_FILE
        self.assertEqual(content, expected)

    def test_Extractor_ExistingSummaryAndStageErrorsAreNotRevalidatedOrModified(self):
        summary = self.out / 'extraction-summary.json'
        stageErrors = self.out / 'stage-errors.jsonl'
        summary.write_bytes(b'preexisting summary sentinel')
        stageErrors.write_bytes(b'{"stage":"fixture","error":"preserve"}\n')
        before = {path: path.read_bytes() for path in (summary, stageErrors)}
        result = self.RunRecovery()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.AssertOnlyArchiveChecks(1)
        self.assertEqual({path: path.read_bytes() for path in before}, before)
        self.assertEqual(len(self.ArchiveContents()), 3)
        self.AssertDeleted(count=1)

    def test_Extractor_DoesNotWriteJsonStubsOrChecksumManifest(self):
        (self.out / 'extra data.dat').write_bytes(b'include this file')
        (self.out / 'stage-errors.jsonl').write_text('')
        result = self.RunRecovery()
        self.AssertSummaryBypassed(result)
        self.assertEqual(len(self.ArchiveContents()), 3)
        for name in ('parse-dump-header.json', 'events.json', 'checksums.sha256'):
            self.assertFalse((self.out / name).exists(), name)
        self.assertEqual((self.out / 'extra data.dat').read_bytes(), b'include this file')
        self.assertEqual((self.out / 'stage-errors.jsonl').read_text(), '')

    def test_Extractor_PreservesExistingJsonAndChecksumFiles(self):
        for content in ('', '{"ok":true,"totalDumps":0,"dumps":[],"watcher":"preserve"}\n'):
            with self.subTest(parser=content):
                case = ArchiveRecoveryTests('test_Extractor_ArchiveContainsOnlyRequestedFilesAndSummaryRemainsDeferred')
                case.setUp()
                self.addCleanup(case.doCleanups)
                parser = case.out / 'parse-dump-header.json'
                parser.write_text(content)
                parser.chmod(0o640)
                events = case.out / 'events.json'
                events.write_text('existing events')
                events.chmod(0o644)
                checksum = case.out / 'checksums.sha256'
                checksum.write_text('existing checksum')
                checksum.chmod(0o644)
                result = case.RunRecovery()
                case.AssertSummaryBypassed(result)
                self.assertEqual(parser.stat().st_mode & 0o777, 0o640)
                self.assertEqual(parser.read_text(), content)
                self.assertEqual(events.stat().st_mode & 0o777, 0o644)
                self.assertEqual(events.read_text(), 'existing events')
                self.assertEqual(checksum.stat().st_mode & 0o777, 0o644)
                self.assertEqual(checksum.read_text(), 'existing checksum')
                self.assertEqual(len(case.ArchiveContents()), 3)

    def test_Extractor_ReplacesExistingArchiveInsteadOfAppending(self):
        # Pre-create an archive with the partition-specific name the extractor uses.
        archive = self.out / 'guest-fs--crash-info--sda3.tgz'
        original = b'preexisting archive sentinel' * 4096
        archive.write_bytes(original)
        archive.chmod(0o600)
        result = self.RunRecovery()
        self.AssertSummaryBypassed(result)
        self.assertEqual(len(self.ArchiveContents()), 3)
        replacement = archive.read_bytes()
        self.assertNotEqual(replacement, original)
        payload = zlib.decompressobj(16 + zlib.MAX_WBITS)
        payload.decompress(replacement)
        self.assertTrue(payload.eof)
        self.assertEqual(payload.unused_data, b'')

    def test_Extractor_KeepsExistingWatcherFilesUnmodified(self):
        parser = self.out / 'parse-dump-header.json'
        parser.write_text('{"ok":true,"totalDumps":0,"dumps":[],"watcher":"preserve"}\n')
        note = self.out / 'watcher.log'
        note.write_text('preserve watcher log\n')
        watched = [self.out / 'vm-memory.elf', parser, note]
        before = {path: path.read_bytes() for path in watched}
        result = self.RunRecovery()
        self.AssertSummaryBypassed(result)
        self.assertEqual(len(self.ArchiveContents()), 3)
        self.assertEqual({path: path.read_bytes() for path in watched}, before)

    def test_Extractor_CreatesTimestampedDirectoryInHelperFilesystem(self):
        result = self.RunRecovery()
        self.AssertSummaryBypassed(result)
        calls = self.Calls()
        tests = [call for call in calls if call[0] == 'exec' and call[call.index('--') + 1:][:2] == ['test', '-d']]
        self.assertEqual(len(tests), 1)
        destination = tests[0][-1]
        self.assertRegex(destination, r'^/tmp/bsod--guest-files--[0-9]+--sda3/$')
        self.assertFalse(Path(destination).exists())
        self.assertTrue((self.root / 'helper-fs' / destination.lstrip('/')).is_dir())
        helperCalls = [json.loads(line) for line in (self.root / 'helper-argv.jsonl').read_text().splitlines()]
        directories = [call[2] for call in helperCalls if call[0] == 'mkdir']
        baseDir = destination.rstrip('/')
        evtxDir = baseDir + '/Windows/System32/winevt/Logs'
        # Three mkdir calls: one for pagefile.sys base dir, two for EVTX log dirs.
        self.assertEqual(len(directories), 3)
        self.assertIn(evtxDir, directories)
        self.assertNotIn('.bin', destination)
        copies = [call[call.index('--') + 1:] for call in calls if call[0] == 'exec' and 'bash' in call]
        # Three bash exec calls: pagefile.sys (renamed to MEMORY.DMP), System.evtx, Application.evtx.
        self.assertEqual(len(copies), 3)
        evtxCopies = [cmd for cmd in copies if cmd[-2].endswith('.evtx')]
        self.assertEqual(len(evtxCopies), 2)
        for command in evtxCopies:
            self.assertEqual(command[:6], ['bash', '-o', 'pipefail', '-O', 'inherit_errexit', '-euxc'])
            self.assertIn('exec -a virt-sh guestfish', command[6])
            self.assertEqual(command[-4], '')
            self.assertEqual(command[-3], '/dev/sda3')
        self.assertEqual(len(self.ArchiveContents()), 3)

    def test_Extractor_GuestfishProbeAndEachCopyAreReadonly(self):
        result = self.RunRecovery()
        self.AssertSummaryBypassed(result)
        commands = [call[call.index('--') + 1:] for call in self.Calls() if call[0] == 'exec']
        discovery = [command for command in commands if 'list-filesystems' in command]
        self.assertEqual(len(discovery), 1)
        self.assertIn('--ro', discovery[0])
        probes = [command for command in commands if 'set-program' in command]
        self.assertEqual(len(probes), 2)
        self.assertTrue(all(command[:5] == ['guestfish', '-ra', '/dev/vda', 'set-program', 'virt-sh'] for command in probes))
        helperCalls = [json.loads(line) for line in (self.root / 'helper-argv.jsonl').read_text().splitlines()]
        copies = [command for command in helperCalls if command[0] == 'guestfish']
        # The page file and both EVTX logs, each copied read-only.
        self.assertEqual(len(copies), 3)
        self.assertTrue(all(command[1:3] == ['-ra', '/dev/vda'] and 'mount-ro' in command and command[-1] == 'umount-all'
                            for command in copies))
        tar = [command for command in commands if command[0] == 'tar']
        self.assertEqual(len(tar), 1)
        self.assertEqual(tar[0][1:3], ['zc', '-C'])
        self.assertEqual(tar[0][-1], './')

    def test_Extractor_EachMissingFileStopsTheArchiveButNotTheOtherCopies(self):
        # One EVTX log is not copied: the other files are still copied, but the incomplete set is not archived.
        for scenario, copied in (('system-missing', 'Application.evtx'), ('partial-batch', 'System.evtx')):
            with self.subTest(scenario=scenario):
                case = ArchiveRecoveryTests('test_Extractor_ArchiveContainsOnlyRequestedFilesAndSummaryRemainsDeferred')
                case.setUp()
                self.addCleanup(case.doCleanups)
                result = case.RunRecovery(scenario)
                case.AssertSummaryBypassed(result, archiveChecks=0)
                self.assertFalse(list(case.out.glob('guest-fs--crash-info--*')))
                staged = case.root / 'helper-fs'
                self.assertEqual(sorted(path.name for path in staged.rglob('*') if path.is_file()),
                                 sorted(['MEMORY.DMP', copied]))

    def test_Extractor_FailedCopiesReturnZeroWithoutAnArchive(self):
        result = self.RunRecovery('copy-error')
        self.AssertSummaryBypassed(result, archiveChecks=0)
        self.assertFalse(list(self.out.glob('guest-fs--crash-info--*')))

    def test_Extractor_RemoteMkdirFailureDoesNotCreateRunnerDestination(self):
        result = self.RunRecovery('mkdir-error')
        self.AssertSummaryBypassed(result, archiveChecks=0)
        self.assertFalse(list(self.out.glob('guest-fs--crash-info--*.tgz')))
        self.assertFalse(any('tar' in call for call in self.Calls()))
        self.assertFalse(list((self.root / 'helper-fs').rglob('*.evtx')))

    def test_Extractor_HelperDirectoryTestFailurePreventsTar(self):
        result = self.RunRecovery('helper-test-error')
        self.AssertSummaryBypassed(result, archiveChecks=0)
        self.assertFalse(list(self.out.glob('guest-fs--crash-info--*.tgz')))
        self.assertFalse(any('tar' in call for call in self.Calls()))

    def ExistingArchive(self):
        '''Write a complete, valid archive of an earlier run at the final path; return its bytes.'''
        files = {name: (SYNTHETIC_PAGE_FILE if name == 'MEMORY.DMP' else (self.root / 'fixture.evtx').read_bytes())
                 for name in ARCHIVE_MEMBERS}
        buffer = io.BytesIO()
        with tarfile.open(fileobj=buffer, mode='w:gz') as payload:
            for (name, content) in files.items():
                info = tarfile.TarInfo('./' + name)
                info.size = len(content)
                payload.addfile(info, io.BytesIO(content))
        data = buffer.getvalue()
        archive = self.out / 'guest-fs--crash-info--sda3.tgz'
        archive.write_bytes(data)
        archive.chmod(0o600)
        return data

    def test_Extractor_TarFailureKeepsItsStatusAndTheExistingArchive(self):
        # The helper's tar fails after writing some bytes: they never reach the final archive, which keeps the bytes of
        #   the earlier run; the temporary file is removed, the check never runs, and the status is tar's.
        before = self.ExistingArchive()
        result = self.RunRecovery('tar-error')
        self.assertEqual(result.returncode, 35, result.stderr)
        self.assertEqual((self.out / 'guest-fs--crash-info--sda3.tgz').read_bytes(), before)
        self.assertEqual(sorted(path.name for path in self.out.glob('*guest-fs--crash-info--*')),
                         ['guest-fs--crash-info--sda3.tgz'])
        self.AssertOnlyArchiveChecks(0)
        self.assertFalse((self.out / 'extraction-summary.json').exists())
        self.AssertDeleted()

    def test_Extractor_RejectedOrFailedCheckNeverReplacesTheExistingArchive(self):
        # The read-only check rejects the new archive (status 1 with its own verdict: the extractor tries the next
        #   partition and exits 0 without an archive) or fails itself (status 1 without a verdict, as a crash; any other
        #   status, such as a timeout: the extractor exits with it). Either way the temporary archive is removed and the
        #   earlier run's archive keeps its bytes.
        for (checkStatus, exitStatus) in (('reject', 0), ('1', 1), ('3', 3), ('124', 124)):
            with self.subTest(checkStatus=checkStatus):
                case = ArchiveRecoveryTests('test_Extractor_ArchiveContainsOnlyRequestedFilesAndSummaryRemainsDeferred')
                case.setUp()
                self.addCleanup(case.doCleanups)
                before = case.ExistingArchive()
                case.env['ARCHIVE_CHECK'] = checkStatus
                result = case.RunRecovery()
                self.assertEqual(result.returncode, exitStatus, result.stderr)
                self.assertEqual((case.out / 'guest-fs--crash-info--sda3.tgz').read_bytes(), before)
                case.AssertOnlyArchiveChecks(1)
                case.AssertDeleted()

    def Interrupt(self, signum, env):
        '''
        Run the extractor in a new session and, once a stand-in reports it is writing the archive or checking it, send
        `signum` to the whole process group, as a terminal interrupt or the watcher's timeout does. Return the status.
        '''
        self.meta.write_text(json.dumps(self.metadata))
        process = subprocess.Popen([str(recovery), '--metadata', str(self.meta)],
                                   env=dict(self.env, VIRTCTL_STAYS_ATTACHED='1', **env), stdout=subprocess.DEVNULL,
                                   stderr=subprocess.DEVNULL, start_new_session=True)
        try:
            deadline = time.monotonic() + 30
            while not (self.root / 'interrupt-ready').exists():
                self.assertLess(time.monotonic(), deadline, 'the stand-in never started')
                self.assertIsNone(process.poll(), 'the extractor ended before the interrupt')
                time.sleep(0.05)
            os.killpg(process.pid, signum)
            return process.wait(timeout=60)
        finally:
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()

    def test_Extractor_InterruptDuringTheArchiveOrItsCheckRemovesOnlyTheTemporaryArchive(self):
        # An interrupt or TERM while the helper's tar writes the temporary archive, or while the read-only check reads
        #   it: the extractor ends by that signal after its EXIT cleanup, which removes this run's temporary archive and
        #   deletes the helper once; the earlier run's archive keeps its bytes and nothing new is published.
        for (phase, env) in (('tar', {'SCENARIO': 'tar-hang'}), ('check', {'ARCHIVE_CHECK': 'hang'})):
            for signum in (signal.SIGINT, signal.SIGTERM):
                with self.subTest(phase=phase, signal=signum.name):
                    case = ArchiveRecoveryTests('test_Extractor_ArchiveContainsOnlyRequestedFilesAndSummaryRemainsDeferred')
                    case.setUp()
                    self.addCleanup(case.doCleanups)
                    before = case.ExistingArchive()
                    self.assertEqual(case.Interrupt(signum, env), -signum)
                    self.assertEqual((case.out / 'guest-fs--crash-info--sda3.tgz').read_bytes(), before)
                    self.assertEqual(sorted(path.name for path in case.out.glob('*guest-fs--crash-info--*')),
                                     ['guest-fs--crash-info--sda3.tgz'])
                    case.AssertOnlyArchiveChecks(1 if phase == 'check' else 0)
                    case.AssertDeleted()

    def test_Extractor_FailedRenameRemovesTheTemporaryArchive(self):
        # The archive is accepted but cannot be renamed into place (the final path is a directory): the temporary file
        #   is removed, what is at the final path is left as it was, and the extractor exits with the rename's status.
        final = self.out / 'guest-fs--crash-info--sda3.tgz'
        final.mkdir()
        (final / 'keep').write_text('existing content')
        result = self.RunRecovery()
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('cannot be renamed into place (status 1); no archive was replaced.', result.stderr)
        self.assertEqual(sorted(path.name for path in final.iterdir()), ['keep'])
        self.assertEqual((final / 'keep').read_text(), 'existing content')
        self.AssertOnlyArchiveChecks(1)
        self.AssertDeleted()

    def test_Extractor_IncompleteSetKeepsTheExistingArchive(self):
        # The page file is not copied: nothing is archived or checked, and the earlier run's archive keeps its bytes.
        before = self.ExistingArchive()
        result = self.RunRecovery('pagefile-missing')
        self.AssertSummaryBypassed(result, archiveChecks=0)
        self.assertEqual((self.out / 'guest-fs--crash-info--sda3.tgz').read_bytes(), before)

    def test_Extractor_EarlierPartitionWithAnIncompleteSetIsNotArchived(self):
        # sda2 also holds Windows (its probe passes) but its page file is not copied: it is not archived, and sda3, the
        #   next partition, gives the archive. Each partition stages into its own helper directory.
        result = self.RunRecovery('sda2-incomplete')
        self.AssertSummaryBypassed(result)
        self.assertEqual(sorted(path.name for path in self.out.glob('guest-fs--crash-info--*')),
                         ['guest-fs--crash-info--sda3.tgz'])
        self.assertEqual(sorted(self.ArchiveContents()), ARCHIVE_MEMBERS)
        helperCalls = [json.loads(line) for line in (self.root / 'helper-argv.jsonl').read_text().splitlines()]
        destinations = {(call[call.index('mount-ro') + 1], call[call.index('copy-out') + 2].split('/')[2])
                        for call in helperCalls if call[0] == 'guestfish'}
        self.assertEqual({partition for (partition, _) in destinations}, {'/dev/sda2', '/dev/sda3'})
        for (partition, staging) in destinations:
            self.assertRegex(staging, r'^bsod--guest-files--[0-9]+--' + partition.split('/')[-1] + '$')

    def test_Extractor_EarlierPartitionRejectedByTheCheckIsNotKept(self):
        # sda2's files all copy, but its EVTX logs lack their signature: the real read-only check rejects that archive,
        #   which is removed, and sda3's archive, accepted, is the only one written.
        result = self.RunRecovery('sda2-rejected')
        self.AssertSummaryBypassed(result, archiveChecks=2)
        self.assertEqual(sorted(path.name for path in self.out.glob('guest-fs--crash-info--*')),
                         ['guest-fs--crash-info--sda3.tgz'])
        checked = [Path(call[4]).name for call in ReliabilityCalls(self.root)]
        self.assertEqual([name.split('.tgz.')[0] for name in checked],
                         ['.guest-fs--crash-info--sda2', '.guest-fs--crash-info--sda3'])
        self.assertEqual(sorted(self.ArchiveContents()), ARCHIVE_MEMBERS)

    def test_Extractor_NativeWaitVirtctlAndCleanupFailuresReturnTheirStatus(self):
        for scenario, expected in (('wait-error', 19), ('virtctl-error', 41),
                                   ('cleanup-error', 25),
                                   ('cleanup-wait-error', 28),
                                   ('transient-delete', 25), ('transient-wait', 28)):
            with self.subTest(scenario=scenario):
                case = ArchiveRecoveryTests('test_Extractor_ArchiveContainsOnlyRequestedFilesAndSummaryRemainsDeferred')
                case.setUp()
                self.addCleanup(case.doCleanups)
                result = case.RunRecovery(scenario)
                self.assertEqual(result.returncode, expected, result.stderr)
                self.assertFalse((case.out / 'extraction-summary.json').exists())
                if scenario == 'virtctl-error':
                    self.assertFalse([call for call in case.Calls()
                                      if call[0] in ('delete', 'exec')])
                    continue
                case.AssertDeleted(count=1)
                if scenario == 'wait-error':
                    self.assertFalse(any(call[0] == 'exec' for call in case.Calls()))
                    self.assertFalse(list(case.out.glob('guest-fs--crash-info--*.tgz')))

    def test_Extractor_FailedDiscoveryFailsAndStillCleansWithoutCopyOrArchive(self):
        # A failed discovery is the extractor's status (the mock's 26); the helper is still deleted once, and nothing
        #   is probed, copied, archived or checked.
        result = self.RunRecovery('discovery-error')
        self.assertEqual(result.returncode, 26, result.stderr)
        self.assertIn('mock discovery failure', result.stderr)
        self.AssertOnlyArchiveChecks(0)
        self.AssertDeleted()
        self.assertFalse((self.out / 'extraction-summary.json').exists())
        self.assertFalse(list(self.out.glob('*guest-fs--crash-info--*')))
        self.assertFalse(any(call[0] == 'exec' and 'bash' in call for call in self.Calls()))

    def test_Recover_ReturnsArchiveWithoutSummaryValidation(self):
        command = WatcherDispatchCommand()
        self.meta.write_text(json.dumps(self.metadata))
        result = subprocess.run(['bash', '-c', command, 'watcher-fixture', str(hostDir),
                                 str(self.meta), str(self.root / 'pipeline.log')],
                                cwd=self.root, env=self.env, text=True, capture_output=True, timeout=10)
        self.AssertSummaryBypassed(result)
        self.assertEqual(len(self.ArchiveContents()), 3)

    def test_ExtractorAndRecover_EarlyVmFailuresSkipHelper(self):
        dispatch = WatcherDispatchCommand()
        # Each early VM failure, through the extractor itself and through the call bsod-watcher.sh makes.
        for consumer in ('executable', 'watcher'):
            for scenario in ('vm-status-Running', 'api-error'):
                with self.subTest(consumer=consumer, scenario=scenario):
                    case = RecoveryTests('test_Extractor_SuccessFollowsRecoveryContract')
                    case.setUp()
                    self.addCleanup(case.doCleanups)
                    case.meta.write_text(json.dumps(case.metadata))
                    env = dict(case.env, SCENARIO=scenario)
                    if consumer == 'executable':
                        command = [str(recovery), '--metadata', str(case.meta)]
                    else:
                        body = dispatch
                        command = ['bash', '-c', body, 'watcher-fixture', str(hostDir),
                                   str(case.meta), str(case.root / 'pipeline.log')]
                    result = subprocess.run(command, cwd=case.root, env=env,
                                            text=True, capture_output=True, timeout=10)
                    # The read and the check run as one pipeline; both early failures end with jq's status, 1.
                    self.assertEqual(result.returncode, 1, result.stderr)
                    diagnostics = result.stderr
                    if consumer == 'watcher':
                        diagnostics += (case.root / 'pipeline.log').read_text()
                    self.assertNotIn('parameter null or not set', diagnostics)
                    if scenario == 'api-error':
                        self.assertIn('mock API unavailable', diagnostics)
                    self.assertEqual([call[0] for call in case.Calls()],
                                     ['get'])
                    self.assertFalse(case.VirtctlArgv())
                    self.assertFalse((case.root / 'helper-pod').exists())
                    self.assertFalse(list(case.out.glob('guest-fs--crash-info--*.tgz')))


if __name__ == '__main__':
    unittest.main()
