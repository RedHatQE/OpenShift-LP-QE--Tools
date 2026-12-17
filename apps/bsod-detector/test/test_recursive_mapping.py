import json
import re
import subprocess
import sys
import tarfile
import unittest
import zlib
from pathlib import Path

if __package__:
    from . import test_recovery as fixtures
else:
    import test_recovery as fixtures


guestfish = r'''
import json, os, shutil, sys
from pathlib import Path
root = Path(os.environ['MOCK_ROOT'])
args = sys.argv[1:]
with (root / 'helper-argv.jsonl').open('a') as calls:
    calls.write(json.dumps(['guestfish', *args]) + '\n')
assert args[:2] == ['-ra', '/dev/vda']
assert args[args.index('mount-ro') + 1] == '/dev/sda3'
assert args[-2:] == [':', 'umount-all']
index = args.index('copy-out')
source, parent = args[index + 1:index + 3]
assert source.startswith('/') and not source.endswith('/')
origin = root / 'guest-disk' / source.lstrip('/')
destination = root / 'helper-fs' / parent.lstrip('/')
assert destination.is_dir()
if not origin.exists() or source == os.environ.get('FAIL_SOURCE'):
    sys.exit(22)
destination /= origin.name
if origin.is_dir():
    shutil.copytree(origin, destination, dirs_exist_ok=True)
else:
    shutil.copy2(origin, destination)
'''

move = r'''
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


class RecursiveMappingTests(unittest.TestCase):
    RunRecovery = fixtures.RecoveryTests.RunRecovery
    Calls = fixtures.RecoveryTests.Calls

    def setUp(self):
        fixtures.RecoveryTests.setUp(self)
        self.disk = self.root / 'guest-disk'
        self.disk.mkdir()
        for name, body in (('guestfish', guestfish), ('mv', move)):
            command = self.root / 'helper-bin' / name
            command.write_text(f'#!{sys.executable}\n' + body)
            command.chmod(0o755)
        fixtures.WriteRecordingPython(self.bin)
        # The default mapping's files, synthetic: the EVTX logs start with their signature, so the archive passes the
        #   real read-only check.
        self.files = {'pagefile.sys': b'RAW PAGEFILE NOT A CONVERTED DUMP',
                      'Windows/System32/winevt/Logs/System.evtx': b'ElfFile\x00system fixture',
                      'Windows/System32/winevt/Logs/Application.evtx': b'ElfFile\x00application fixture'}
        for name, content in self.files.items():
            self.WriteGuest(name, content)

    def WriteGuest(self, name, content):
        path = self.disk / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content)

    def MappedScript(self, mapping):
        '''
        The extractor with `mapping` as its fileArr. Such an archive never holds the Windows set the read-only check
        requires, so that check is stood in for (ARCHIVE_CHECK=accept, recorded): these tests cover the mapping.
        '''
        self.env['ARCHIVE_CHECK'] = 'accept'
        source = fixtures.recovery.read_text()
        entries = '\n'.join(f"    ['{key}']='{value}'" for key, value in mapping.items())
        source, count = re.subn(r'typeset -A fileArr=\(\n.*?\n\)',
                               'typeset -A fileArr=(\n' + entries + '\n)', source,
                               count=1, flags=re.DOTALL)
        self.assertEqual(count, 1)
        script = self.root / fixtures.recovery.name
        script.write_text(source)
        script.chmod(0o755)
        # The extractor needs the read-only archive check next to it, as in the repository.
        (self.root / 'reliability.py').symlink_to(fixtures.hostDir / 'reliability.py')
        return script

    def Contents(self):
        archive = self.out / 'guest-fs--crash-info--sda3.tgz'
        self.assertEqual(archive.stat().st_mode & 0o777, 0o600)
        with tarfile.open(archive) as payload:
            return {entry.name.removeprefix('./'): payload.extractfile(entry).read()
                    for entry in payload if entry.isfile()}

    def AssertCompleted(self, result):
        self.assertEqual(result.returncode, 0, result.stderr)
        for name in ('parse-dump-header.json', 'events.json', 'checksums.sha256',
                     'checksums.sha256.tmp', 'extraction-summary.json'):
            self.assertFalse((self.out / name).exists(), name)
        self.assertEqual([call[:3] for call in fixtures.ReliabilityCalls(self.root)],
                         [['validate-artifact', '--type', 'archive']])
        self.AssertBlockingDelete()
        self.assertFalse((self.root / 'helper-pod').exists())
        self.assertFalse(list(self.out.rglob('*.evtx')))

    def AssertBlockingDelete(self):
        deletes = [call for call in self.Calls() if call[0] == 'delete']
        self.assertEqual(len(deletes), 1)
        self.assertEqual(deletes[0][1:3], ['-n', self.metadata['namespace']])
        self.assertEqual(deletes[0][3], 'pod/libguestfs-tools-'
                         + self.metadata['guestPvc'])
        self.assertEqual(deletes[0][4:], ['--ignore-not-found', '--timeout=60s', '--wait=true'])
        self.assertFalse(any(call[0] == 'wait' and '--for=delete' in call for call in self.Calls()))

    def test_Cleanup_BlockingDeleteOfAbsentHelperSucceedsWithoutSeparateWait(self):
        self.AssertCompleted(self.RunRecovery('helper-absent-client48'))
        self.assertEqual(len(self.Contents()), 3)
        # The Pod was already absent when the blocking delete ran.
        states = [json.loads(line) for line in (self.root / 'delete-pod-state.jsonl').read_text().splitlines()]
        self.assertTrue(states)
        self.assertFalse(states[-1]['podPresent'])

    def test_Extractor_DefaultMappingArchivesRawPagefileWithoutGeneratedReports(self):
        before = (self.out / 'vm-memory.elf').read_bytes()
        self.AssertCompleted(self.RunRecovery())
        expected = dict(self.files)
        expected['MEMORY.DMP'] = expected.pop('pagefile.sys')
        self.assertEqual(self.Contents(), expected)
        self.assertEqual((self.out / 'vm-memory.elf').read_bytes(), before)

    def test_Extractor_MapsFilesDirectoriesSlashesSpacesDotfilesAndSameBasename(self):
        for source, destination in (('/foo/bar', '/foo/new'), ('foo/bar/', 'foo/new/'),
                                    ('/foo/bar///', '/foo/new///'), ('foo/bar', ''),
                                    ('/foo/bar/', '/other/bar/')):
            for directory in (False, True):
                with self.subTest(source=source, destination=destination, directory=directory):
                    case = RecursiveMappingTests('test_Extractor_DefaultMappingArchivesRawPagefileWithoutGeneratedReports')
                    case.setUp()
                    self.addCleanup(case.doCleanups)
                    children = {'nested/space file': b'child', '.hidden': b'dot'} if directory else {'': b'file'}
                    for child, content in children.items():
                        case.WriteGuest('foo/bar' + ('/' + child if child else ''), content)
                    result = case.RunRecovery(script=case.MappedScript({source: destination}))
                    case.AssertCompleted(result)
                    final = (destination or source).strip('/')
                    self.assertEqual(case.Contents(), {final + ('/' + child if child else ''): content
                                                      for child, content in children.items()})

    def test_Extractor_LooksUpSpacePathMappingsBeforeNormalization(self):
        self.WriteGuest('space dir/file name', b'spaces')
        script = self.MappedScript({'space dir/file name/': '/new dir/new name/'})
        self.AssertCompleted(self.RunRecovery(script=script))
        self.assertEqual(self.Contents(), {'new dir/new name': b'spaces'})

    def test_Extractor_MissingItemDoesNotPreventOtherCopiesButIsNotArchived(self):
        # The page file is missing: both EVTX logs are still copied, but the incomplete set is not archived or checked.
        (self.disk / 'pagefile.sys').unlink()
        result = self.RunRecovery()
        self.assertEqual(result.returncode, 0, result.stderr)
        staged = self.root / 'helper-fs'
        self.assertEqual(sorted(path.name for path in staged.rglob('*') if path.is_file()),
                         ['Application.evtx', 'System.evtx'])
        self.assertFalse(list(self.out.glob('*guest-fs--crash-info--*')))
        self.assertEqual(fixtures.ReliabilityCalls(self.root), [])
        self.AssertBlockingDelete()

    def test_Extractor_PartitionArchiveReplacesExistingArchiveWithOneGzipMember(self):
        archive = self.out / 'guest-fs--crash-info--sda3.tgz'
        archive.write_bytes(b'previous archive bytes')
        archive.chmod(0o600)
        self.AssertCompleted(self.RunRecovery())
        decoder = zlib.decompressobj(16 + zlib.MAX_WBITS)
        decoder.decompress(archive.read_bytes())
        self.assertTrue(decoder.eof)
        self.assertEqual(decoder.unused_data, b'')
        self.assertEqual(len(self.Contents()), 3)

    def test_RemoteCopyScript_FailedCopyNeverRenamesPreexistingUnrelatedArtifact(self):
        source = fixtures.recovery.read_text()
        remote = re.search(r"bash -o pipefail -O inherit_errexit -euxc '(.*?)' ''", source, re.DOTALL).group(1)
        parent = '/tmp/mapping-fixture'
        physical = self.root / 'helper-fs' / parent.lstrip('/')
        physical.mkdir(parents=True)
        sentinel = physical / 'pagefile.sys'
        sentinel.write_bytes(b'unrelated preexisting bytes')
        env = dict(self.env, PATH=str(self.root / 'helper-bin') + ':' + self.env['PATH'],
                   FAIL_SOURCE='/pagefile.sys')
        result = subprocess.run(['bash', '-o', 'pipefail', '-O', 'inherit_errexit', '-euxc',
                                 remote, '', '/dev/sda3', '/pagefile.sys', parent + '/MEMORY.DMP'],
                                env=env, text=True, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 22, result.stderr)
        self.assertEqual(sentinel.read_bytes(), b'unrelated preexisting bytes')
        self.assertFalse((physical / 'MEMORY.DMP').exists())
        self.assertNotIn('"mv"', (self.root / 'helper-argv.jsonl').read_text())

    def test_Extractor_HelperFilesystemIsSeparateAndReadonly(self):
        self.AssertCompleted(self.RunRecovery())
        calls = [json.loads(line) for line in (self.root / 'helper-argv.jsonl').read_text().splitlines()]
        copies = [call for call in calls if call[0] == 'guestfish']
        self.assertEqual(len(copies), 3)
        self.assertEqual(len([call for call in calls if call[0] == 'mv']), 1)
        for call in copies:
            self.assertEqual(call[1:3], ['-ra', '/dev/vda'])
            self.assertIn('mount-ro', call)
            destination = call[call.index('copy-out') + 2]
            self.assertRegex(destination, r'^/tmp/bsod--guest-files--[0-9]+--sda3(?:/.*)?$')
            self.assertFalse(Path(destination).exists())
        self.assertEqual({key: (self.disk / key).read_bytes() for key in self.files}, self.files)

    def test_Extractor_ExistingOutputsAreNotRewrittenOrValidated(self):
        names = ('events.json', 'parse-dump-header.json', 'checksums.sha256',
                 'stage-errors.jsonl', 'extraction-summary.json', 'watcher.log')
        for name in names:
            (self.out / name).write_text('preserve invalid existing ' + name)
        before = {name: (self.out / name).read_bytes() for name in names}
        result = self.RunRecovery()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual({name: (self.out / name).read_bytes() for name in names}, before)
        self.assertEqual(len(self.Contents()), 3)

    def test_Extractor_NativeFailuresAndCleanupReturnContractStatuses(self):
        for scenario, status in (('api-error', 17), ('wait-error', 19),
                                 ('virtctl-error', 41),
                                 ('cleanup-error', 25), ('cleanup-wait-error', 28),
                                 ('cleanup-wait-timeout', 28), ('tar-error', 35)):
            with self.subTest(scenario=scenario):
                case = RecursiveMappingTests('test_Extractor_DefaultMappingArchivesRawPagefileWithoutGeneratedReports')
                case.setUp()
                self.addCleanup(case.doCleanups)
                result = case.RunRecovery(scenario)
                self.assertEqual(result.returncode, status, result.stderr)
                if scenario in ('api-error', 'virtctl-error'):
                    self.assertFalse([call for call in case.Calls()
                                      if call[0] == 'delete'])
                    continue
                case.AssertBlockingDelete()
                if scenario.startswith('cleanup-'):
                    self.assertTrue((case.root / 'helper-pod').exists())
                    self.assertEqual(len(case.Contents()), 3)
                    self.assertIn('mock delete failure' if scenario == 'cleanup-error' else
                                  'mock blocking delete failed', result.stderr)

    def test_Recover_DispatchesActualExtractor(self):
        command = fixtures.WatcherDispatchCommand(fixtures.hostDir)
        self.meta.write_text(json.dumps(self.metadata))
        result = subprocess.run(['bash', '-c', command, '', str(fixtures.hostDir),
                                 str(self.meta), str(self.root / 'watcher.log')],
                                env=self.env, text=True, capture_output=True, timeout=10)
        self.AssertCompleted(result)
        self.assertEqual(len(self.Contents()), 3)


if __name__ == '__main__':
    unittest.main()
