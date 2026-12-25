import json
import os
import subprocess
import unittest

if __package__:
    from . import test_recovery as fixtures
    from . import test_recursive_mapping as mapping
else:
    import test_recovery as fixtures
    import test_recursive_mapping as mapping


dfltImg = fixtures.dfltImg
fixtureImg = fixtures.fixtureImg
guestFsImageFile = fixtures.hostDir.parents[1] / 'data' / 'guestfs-image.json'
helperRef = 'pod/libguestfs-tools-rootdisk'
deleteCall = ['delete', '-n', 'fixture-ns', helperRef,
              '--ignore-not-found', '--timeout=60s', '--wait=true']
createWait = ['wait', '-n', 'fixture-ns', helperRef,
              '--for=create', '--timeout=60s']
readyWait = ['wait', '-n', 'fixture-ns', helperRef,
             '--for=condition=Ready', '--timeout=180s']


class GuestfsLifecycleTests(unittest.TestCase):
    RunRecovery = fixtures.RecoveryTests.RunRecovery
    Calls = fixtures.RecoveryTests.Calls
    Lifecycle = fixtures.RecoveryTests.Lifecycle
    VirtctlArgv = fixtures.RecoveryTests.VirtctlArgv
    WriteGuest = mapping.RecursiveMappingTests.WriteGuest
    Contents = mapping.RecursiveMappingTests.Contents

    def setUp(self):
        mapping.RecursiveMappingTests.setUp(self)

    def Labels(self):
        labels = []
        for source, *event in self.Lifecycle():
            if source == 'oc':
                labels.append(' '.join(['oc', event[0]] + (
                    ['vm' if event[1] == 'vm' else 'pod']
                    if event[0] == 'get' else [])))
            elif isinstance(event[0], str):
                labels.append('virtctl ' + event[0])
            elif 'exit' in event[0]:
                labels.append(f"virtctl exit {event[0]['exit']}")
            else:
                labels.append('virtctl start')
        return labels

    def Waits(self):
        return [call for call in self.Calls() if call[0] == 'wait']

    def Deletes(self):
        return [call for call in self.Calls() if call[0] == 'delete']

    def VirtctlStart(self):
        start, = [event[1] for event in self.Lifecycle()
                  if event[0] == 'virtctl' and 'argv' in event[1]]
        return start

    def AssertReaped(self, result, status):
        start = self.VirtctlStart()
        self.assertTrue(start['stdinFIFO'])
        self.assertIn(['virtctl', {'exit': status}], self.Lifecycle())
        self.assertTrue((self.root / 'virtctl-exited').exists())
        self.assertIn(f"+ wait {start['pid']}\n", result.stderr)
        with self.assertRaises(ProcessLookupError):
            os.kill(start['pid'], 0)

    def AssertCleanupOrder(self, result, reapFirst):
        reap = result.stderr.rindex('+ wait ')
        delete = result.stderr.index('+ oc -n fixture-ns delete')
        self.assertEqual(reap < delete, reapFirst)

    def AssertNoChildCleanup(self, result):
        self.assertNotIn('+ kill -0 0\n', result.stderr)
        self.assertNotIn('+ wait 0\n', result.stderr)
        self.assertFalse(self.Deletes())

    def AssertNoExec(self):
        self.assertFalse([call for call in self.Calls()
                          if call[0] in ('exec', 'cp')])
        self.assertFalse(list(self.out.glob('*.tgz')))

    def test_success_waits_for_create_and_ready_then_eof_reap(self):
        result = self.RunRecovery()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.VirtctlArgv(), [[
            '-n', 'fixture-ns', 'guestfs', '--vm', 'fixture-vm',
            '--image', fixtureImg, 'rootdisk']])
        self.assertIn('Use image: ' + fixtureImg, result.stderr)
        self.assertNotIn('Use image:', result.stdout)
        labels = self.Labels()
        self.assertEqual(labels[:3], ['oc get vm', 'oc get pod',
                                      'virtctl start'])
        self.assertEqual(labels.count('oc get pod'), 1)
        self.assertEqual(self.Waits(), [createWait, readyWait])
        execs = [index for index, label in enumerate(labels)
                 if label == 'oc exec']
        ready = len(labels) - labels[::-1].index('oc wait') - 1
        self.assertTrue(execs)
        self.assertLess(labels.index('virtctl created'), ready)
        self.assertLess(ready, execs[0])
        self.assertLess(execs[-1], labels.index('virtctl eof'))
        self.assertLess(labels.index('virtctl exit 0'),
                        labels.index('oc delete'))
        self.assertEqual(self.Deletes(), [deleteCall])
        self.AssertCleanupOrder(result, reapFirst=True)
        self.AssertReaped(result, 0)
        self.assertFalse((self.root / 'helper-pod').exists())
        expected = dict(self.files)
        expected['MEMORY.DMP'] = expected.pop('pagefile.sys')
        self.assertEqual(self.Contents(), expected)

    def test_source_waits_natively_without_polling(self):
        source = fixtures.recovery.read_text()
        for retired in ('podPoll', 'ownedPod', 'helperPod=', 'sleep 1'):
            self.assertNotIn(retired, source)
        create = source.index('--for=create')
        ready = source.index('--for=condition=Ready')
        self.assertLess(create, ready)
        self.assertLess(ready, source.index('FindNTFS "${hlprPod}"'))

    def test_owned_stdin_descriptor_survives_coprocess_reaping(self):
        line = 'exec {guestfsStdIn}>&"${guestfsProc[1]}"-'
        self.assertEqual(fixtures.recovery.read_text().count(line), 1)
        # The coprocess exits only after the parent moved its stdin descriptor and wrote a line to it, so the move never
        #   races the coprocess's exit (which unsets guestfsProc once it is reaped).
        script = ('set -euo pipefail\n'
                  'typeset -i guestfsStdIn=0\n'
                  'coproc guestfsProc { read -r _; exit 3; }\n'
                  'typeset -i pid="${guestfsProc_PID}"\n'
                  + line + '\n'
                  'printf \'release\\n\' 1>&"${guestfsStdIn}"\n'
                  'wait "${pid}" || (($? == 3))\n'
                  '/bin/true\n'
                  '[ -e "/proc/$$/fd/${guestfsStdIn}" ]\n'
                  'echo "${guestfsStdIn} ${guestfsProc[1]-unset}"\n'
                  'exec {guestfsStdIn}>&-\n'
                  '[ ! -e "/proc/$$/fd/${guestfsStdIn}" ]\n')
        result = subprocess.run(['bash', '-c', script], text=True,
                                capture_output=True, timeout=10, check=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        number, slot = result.stdout.split()
        self.assertGreaterEqual(int(number), 10)
        self.assertEqual(slot, 'unset')

    def test_default_pin_and_literal_image_override(self):
        # The default is the digest-pinned image of src/data/guestfs-image.json, the tag it was pinned from (verified
        # against the registry) recorded next to it; a digest-pinned override is passed as given.
        data = json.loads(guestFsImageFile.read_text())
        self.assertEqual(data['image'], dfltImg)
        self.assertEqual(data['image'], data['source']['repository'] + '@' + data['source']['digest'])
        self.assertEqual(data['source']['tag'], '20261112_5c3989e66e')
        pinnedTag = 'registry.test/a:tag@sha256:' + 'c' * 64
        for value, image in ((None, dfltImg), ('', dfltImg), (pinnedTag, pinnedTag),
                             (fixtureImg, fixtureImg)):
            with self.subTest(value=value):
                case = GuestfsLifecycleTests(
                    'test_success_waits_for_create_and_ready_then_eof_reap')
                case.setUp()
                self.addCleanup(case.doCleanups)
                # The run recorded the expected image, so the selection is the image preflight probed.
                case.metadata['recoveryImage'] = image
                case.env.pop('BSOD_DET__GUEST_FS__CTR_IMG')
                if value is not None:
                    case.env['BSOD_DET__GUEST_FS__CTR_IMG'] = value
                result = case.RunRecovery()
                self.assertEqual(result.returncode, 0, result.stderr)
                argv, = case.VirtctlArgv()
                self.assertEqual(argv[argv.index('--image') + 1], image)
                source = 'BSOD_DET__GUEST_FS__CTR_IMG' if value else f'the pinned default of {fixtures.hostDir}/../../data'
                self.assertIn(f'Guestfs image: {image} (from {source}', result.stderr)

    def test_default_is_found_when_run_by_bare_name_from_its_directory(self):
        # `bash extract--guest-os--crash-info.sh` from the host directory still finds src/data/guestfs-image.json.
        self.metadata['recoveryImage'] = dfltImg
        self.env.pop('BSOD_DET__GUEST_FS__CTR_IMG')
        result = self.RunRecovery('', fixtures.recovery.name, '--metadata', str(self.meta), script='bash',
                                  cwd=fixtures.hostDir)
        self.assertEqual(result.returncode, 0, result.stderr)
        argv, = self.VirtctlArgv()
        self.assertEqual(argv[argv.index('--image') + 1], dfltImg)

    def AssertRefusedBeforeAnyCall(self, result, message):
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn(message, result.stderr)
        self.assertFalse(self.Calls())
        self.assertFalse(self.VirtctlArgv())
        self.AssertNoChildCleanup(result)
        self.AssertNoExec()

    def test_unpinned_or_malformed_image_is_refused_before_any_call(self):
        digest = 'd' * 64
        for value in ('registry.test/guestfs:fixture', 'registry.test/guestfs',
                      'registry.test/guestfs@sha256:' + digest[:63],
                      'registry.test/guestfs@sha256:' + digest + '0',
                      'registry.test/guestfs@sha512:' + digest + digest,
                      'registry.test/guestfs@sha256:' + digest + ' extra',
                      'registry.test/a b:"c" $(touch injected)@sha256:' + digest,
                      'registry.test/guestfs\n@sha256:' + digest,
                      '/registry.test/guestfs@sha256:' + digest):
            with self.subTest(value=value):
                case = GuestfsLifecycleTests('test_success_waits_for_create_and_ready_then_eof_reap')
                case.setUp()
                self.addCleanup(case.doCleanups)
                case.env['BSOD_DET__GUEST_FS__CTR_IMG'] = value
                result = case.RunRecovery(cwd=case.root)
                case.AssertRefusedBeforeAnyCall(result, 'The guestfs image must be digest-pinned')
                self.assertFalse((case.root / 'injected').exists())

    def NewCase(self):
        case = GuestfsLifecycleTests('test_success_waits_for_create_and_ready_then_eof_reap')
        case.setUp()
        self.addCleanup(case.doCleanups)
        return case

    def RunWithOption(self, image):
        return self.RunRecovery('', '--metadata', str(self.meta), '--guestfs-image', image)

    def AssertRunsImage(self, result, image, check):
        self.assertEqual(result.returncode, 0, result.stderr)
        argv, = self.VirtctlArgv()
        self.assertEqual(argv[argv.index('--image') + 1], image)
        self.assertIn(f'Guestfs image: {image} (from ', result.stderr)
        self.assertIn(f'; {check})', result.stderr)

    def test_legacy_image_variables_never_select_the_image(self):
        # Neither legacy variable is taken for the image or ignored: alone (even naming the pinned default) or next to
        #   another given image it stops the extractor before any call; next to the same given image, as the variable or
        #   the option, it is accepted with a warning.
        legacy = 'registry.test/legacy@sha256:' + 'b' * 64
        for name in ('BSOD_DET__RECOVERY__IMAGE', 'BSOD_DET__GUESTFS__NTFS_IMAGE'):
            for value in (legacy, dfltImg):
                with self.subTest(name=name, given=None, value=value):
                    case = self.NewCase()
                    case.metadata['recoveryImage'] = dfltImg
                    case.env.pop('BSOD_DET__GUEST_FS__CTR_IMG')
                    case.env[name] = value
                    case.AssertRefusedBeforeAnyCall(
                        case.RunRecovery(),
                        f'Deprecated {name} selects no image, so it is not used as the guestfs image: {value}; give the '
                        f'digest-pinned image to extract with as --guestfs-image or BSOD_DET__GUEST_FS__CTR_IMG, or unset '
                        f'{name}')
            for how in ('variable', 'option'):
                with self.subTest(name=name, given=how):
                    case = self.NewCase()
                    case.env[name] = legacy
                    result = case.RunRecovery() if how == 'variable' else case.RunWithOption(fixtureImg)
                    case.AssertRefusedBeforeAnyCall(
                        result, f'Deprecated {name} selects no image and differs from the given guestfs image '
                                f'({fixtureImg}): {legacy}; unset {name}')
                with self.subTest(name=name, given=f'same {how}'):
                    case = self.NewCase()
                    case.env[name] = fixtureImg
                    if how == 'option':
                        case.env.pop('BSOD_DET__GUEST_FS__CTR_IMG')
                    result = case.RunRecovery() if how == 'variable' else case.RunWithOption(fixtureImg)
                    case.AssertRunsImage(result, fixtureImg, 'the image preflight probed and recorded for this run')
                    self.assertIn(f'Deprecated {name} names the given guestfs image, so it is accepted; unset it.',
                                  result.stderr)
            with self.subTest(name=name, given='empty legacy'):
                case = self.NewCase()
                case.env[name] = ''
                result = case.RunRecovery()
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn('Deprecated', result.stderr)

    def AssertRefusedWithoutOutput(self, case, result, message):
        # The output directory does not exist yet, so a refusal before any file change leaves it missing.
        case.AssertRefusedBeforeAnyCall(result, message)
        self.assertFalse(case.out.exists())

    def NewCaseWithoutOutput(self):
        case = self.NewCase()
        case.out = case.root / 'not-created'
        case.metadata['outputDir'] = str(case.out)
        return case

    def test_standalone_selection_is_explicit_against_the_recorded_image(self):
        other = 'registry.test/other@sha256:' + '7' * 64
        recorded = ("The preflight of this run probed and recorded the guestfs image {} (metadata .recoveryImage), not {} "
                    "(from {}): export BSOD_DET__GUEST_FS__CTR_IMG with the recorded image to extract as the pipeline "
                    "does, or choose another image explicitly with --guestfs-image")
        # Neither the pinned default nor an inherited variable silently replaces the image a v2 preflight recorded:
        #   refused before any call or file change, naming both images and both ways out.
        case = self.NewCaseWithoutOutput()
        case.env.pop('BSOD_DET__GUEST_FS__CTR_IMG')
        self.AssertRefusedWithoutOutput(case, case.RunRecovery(), recorded.format(
            fixtureImg, dfltImg, f'the pinned default of {fixtures.hostDir}/../../data/guestfs-image.json'))
        case = self.NewCaseWithoutOutput()
        case.env['BSOD_DET__GUEST_FS__CTR_IMG'] = other
        self.AssertRefusedWithoutOutput(case, case.RunRecovery(),
                                        recorded.format(fixtureImg, other, 'BSOD_DET__GUEST_FS__CTR_IMG'))
        # The recorded image, as the watcher exports it, extracts exactly as the pipeline does.
        case = self.NewCase()
        result = case.RunRecovery()
        case.AssertRunsImage(result, fixtureImg, 'the image preflight probed and recorded for this run')
        self.assertIn('(from BSOD_DET__GUEST_FS__CTR_IMG; ', result.stderr)
        # Another image only through --guestfs-image: run exactly, with a warning that preflight did not probe it.
        case = self.NewCase()
        case.env.pop('BSOD_DET__GUEST_FS__CTR_IMG')
        result = case.RunWithOption(other)
        case.AssertRunsImage(result, other,
                             f'explicitly chosen, not the image preflight probed for this run ({fixtureImg})')
        self.assertIn(f'extract--guest-os--crash-info: WARN: --guestfs-image {other} is not the guestfs image preflight '
                      f'probed for this run ({fixtureImg}); extracting with it as chosen\n', result.stderr)
        # The option and the variable naming different images is a conflict, even when one is the recorded image.
        case = self.NewCaseWithoutOutput()
        self.AssertRefusedWithoutOutput(
            case, case.RunWithOption(other),
            f'Option --guestfs-image {other} differs from BSOD_DET__GUEST_FS__CTR_IMG {fixtureImg}: give one image')
        # v2 metadata must record a digest-pinned image: a missing or invalid one is not taken for "nothing recorded".
        for value in (None, '', 7, 'registry.test/guestfs:latest', 'drop'):
            with self.subTest(recoveryImage=value):
                case = self.NewCaseWithoutOutput()
                case.env.pop('BSOD_DET__GUEST_FS__CTR_IMG')
                if value == 'drop':
                    del case.metadata['recoveryImage']
                else:
                    case.metadata['recoveryImage'] = value
                shown = value if isinstance(value, str) and value not in ('', 'drop') else '<none>'
                self.AssertRefusedWithoutOutput(
                    case, case.RunRecovery(), 'Metadata of contract bash+guestfish-v2 must record a digest-pinned guestfs '
                                              f'image (.recoveryImage): {shown}')
        # Older metadata records no extraction image: its recoveryImage was only probed and is never used or compared,
        #   so the default (or an exported image) applies as before, and the output says the image is not validated.
        for metadata in ({'recoveryImageContract': 'bash+guestfish-v1'}, {'recoveryImageContract': None},
                         {'recoveryImageContract': None, 'recoveryImage': None}):
            for exported in (None, other):
                with self.subTest(metadata=metadata, exported=exported):
                    case = self.NewCase()
                    case.env.pop('BSOD_DET__GUEST_FS__CTR_IMG')
                    if exported:
                        case.env['BSOD_DET__GUEST_FS__CTR_IMG'] = exported
                    case.metadata.update(metadata)
                    case.metadata = {key: value for key, value in case.metadata.items() if value is not None}
                    result = case.RunRecovery()
                    case.AssertRunsImage(result, exported or dfltImg,
                                         'the metadata records no image preflight validated for the extraction')
                    argv, = case.VirtctlArgv()
                    self.assertNotIn(fixtureImg, ' '.join(argv))

    def test_missing_or_unpinned_default_is_refused_before_any_call(self):
        # An extractor copy in a tree of the repository's layout, whose src/data/guestfs-image.json the cases replace.
        tree = self.root / 'app'
        script = tree / 'src' / 'scripts' / 'host' / fixtures.recovery.name
        script.parent.mkdir(parents=True)
        script.write_bytes(fixtures.recovery.read_bytes())
        script.chmod(0o755)
        data = tree / 'src' / 'data'
        data.mkdir()
        self.env.pop('BSOD_DET__GUEST_FS__CTR_IMG')
        for content, message in ((None, 'Cannot read the default guestfs image (.image) of: '),
                                 ('{}', 'Cannot read the default guestfs image (.image) of: '),
                                 ('{"image": "registry.test/guestfs:latest"}',
                                  'The guestfs image must be digest-pinned')):
            with self.subTest(content=content):
                (data / 'guestfs-image.json').unlink(missing_ok=True)
                if content is not None:
                    (data / 'guestfs-image.json').write_text(content)
                result = self.RunRecovery(script=script)
                self.AssertRefusedBeforeAnyCall(result, message)

    def test_preexisting_helper_is_not_adopted_or_deleted(self):
        (self.root / 'helper-pod').write_text('foreign')
        result = self.RunRecovery()
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('Pre-existing helper Pod: ' + helperRef, result.stderr)
        self.assertEqual([call[0] for call in self.Calls()], ['get', 'get'])
        self.assertFalse(self.VirtctlArgv())
        self.AssertNoChildCleanup(result)
        self.assertEqual((self.root / 'helper-pod').read_text(), 'foreign')
        self.AssertNoExec()

    def test_failure_before_launch_has_no_child_to_clean(self):
        result = self.RunRecovery('vm-status-Running')
        self.assertNotEqual(result.returncode, 0, result.stderr)
        self.assertEqual([call[0] for call in self.Calls()], ['get'])
        self.assertFalse(self.VirtctlArgv())
        self.AssertNoChildCleanup(result)

    def test_virtctl_exit_before_creation_returns_its_status(self):
        result = self.RunRecovery('virtctl-error')
        self.assertEqual(result.returncode, 41, result.stderr)
        self.assertIn('mock PVC is used by another pod', result.stderr)
        self.assertEqual(self.Waits(), [createWait])
        self.assertFalse(self.Deletes())
        self.AssertReaped(result, 41)
        self.AssertNoExec()

    def test_virtctl_exit_after_creation_stops_before_exec(self):
        result = self.RunRecovery('virtctl-attach-error')
        self.assertEqual(result.returncode, 42, result.stderr)
        self.assertEqual(self.Waits(), [createWait, readyWait])
        self.assertIn('virtctl removePod', self.Labels())
        self.assertFalse(self.Deletes())
        self.AssertReaped(result, 42)
        self.AssertNoExec()

    def test_foreign_pod_seen_during_launch_is_not_deleted(self):
        result = self.RunRecovery('virtctl-foreign-race')
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertFalse(self.Deletes())
        self.assertEqual((self.root / 'helper-pod').read_text(), 'foreign')
        self.AssertReaped(result, 1)
        self.AssertNoExec()

    def test_pending_helper_is_deleted_first_and_child_status_wins(self):
        result = self.RunRecovery('virtctl-pending')
        self.assertEqual(result.returncode, 44, result.stderr)
        self.assertIn('mock startup timeout', result.stderr)
        self.assertIn('mock pod is not in running state', result.stderr)
        self.assertEqual(self.Deletes(), [deleteCall])
        self.AssertCleanupOrder(result, reapFirst=False)
        self.AssertReaped(result, 44)
        self.AssertNoExec()

    def test_create_timeout_deletes_while_child_runs(self):
        result = self.RunRecovery('create-timeout')
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('timed out waiting for the condition', result.stderr)
        self.assertEqual(self.Waits(), [createWait])
        self.assertEqual(self.Labels().count('oc get pod'), 1)
        self.assertEqual(self.Deletes(), [deleteCall])
        self.AssertCleanupOrder(result, reapFirst=False)
        self.AssertReaped(result, 0)
        self.AssertNoExec()

    def test_unattached_success_is_reaped_before_delete(self):
        # A clean exit without an archive (every listed partition fails its probe) before virtctl attached.
        self.env['VIRTCTL_ATTACH_DELAY'] = '1.5'
        result = self.RunRecovery('exec-error')
        self.assertEqual(result.returncode, 0, result.stderr)
        labels = self.Labels()
        self.assertLess(labels.index('virtctl eof'), labels.index('oc delete'))
        self.AssertCleanupOrder(result, reapFirst=True)
        self.AssertReaped(result, 0)

    def test_virtctl_exit_during_extraction_fails(self):
        result = self.RunRecovery('virtctl-drop')
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertTrue([call for call in self.Calls()
                         if call[0] == 'exec'])
        self.assertFalse(self.Deletes())
        self.AssertReaped(result, 0)

    def test_exit_status_precedence_delete_then_child_then_original(self):
        for overrides, status in (({}, 35),
                                  ({'VIRTCTL_EOF_STATUS': '45'}, 45),
                                  ({'VIRTCTL_EOF_STATUS': '45',
                                    'MOCK_DELETE_STATUS': '25'}, 25),
                                  ({'MOCK_DELETE_STATUS': '25'}, 25)):
            with self.subTest(overrides=overrides):
                case = GuestfsLifecycleTests(
                    'test_success_waits_for_create_and_ready_then_eof_reap')
                case.setUp()
                self.addCleanup(case.doCleanups)
                case.env.update(overrides)
                result = case.RunRecovery('tar-error')
                self.assertEqual(result.returncode, status, result.stderr)
                self.assertEqual(case.Deletes(), [deleteCall])
                case.AssertCleanupOrder(result, reapFirst=False)
                case.AssertReaped(
                    result, int(overrides.get('VIRTCTL_EOF_STATUS', 0)))

    def test_child_failure_replaces_a_success_status(self):
        self.env['VIRTCTL_EOF_STATUS'] = '45'
        result = self.RunRecovery()
        self.assertEqual(result.returncode, 45, result.stderr)
        self.assertEqual(len(self.Contents()), 3)
        self.assertEqual(self.Deletes(), [deleteCall])
        self.AssertCleanupOrder(result, reapFirst=True)
        self.AssertReaped(result, 45)

    def test_delete_failure_still_reaps_and_replaces_status(self):
        result = self.RunRecovery('cleanup-error')
        self.assertEqual(result.returncode, 25, result.stderr)
        self.assertIn('mock delete failure', result.stderr)
        self.AssertCleanupOrder(result, reapFirst=True)
        self.AssertReaped(result, 0)
        self.assertTrue((self.root / 'helper-pod').exists())

    def test_group_sigterm_reaps_virtctl_and_keeps_signal(self):
        # Bash re-raises a terminating signal after the EXIT trap, so the
        # child status cannot replace it.
        self.meta.write_text(json.dumps(self.metadata))
        result = subprocess.run(
            [str(fixtures.recovery), '--metadata', str(self.meta)],
            env=dict(self.env, SCENARIO='signal-group'), text=True,
            capture_output=True, timeout=10, start_new_session=True,
            check=False)
        self.assertEqual(result.returncode, -15, result.stderr)
        self.assertIn('virtctl sigterm', self.Labels())
        self.AssertReaped(result, 1)
        self.AssertNoExec()

    def test_sigterm_closes_stdin_reaps_and_keeps_signal(self):
        # The trap sees the last completed command's status (0 here), so
        # cleanup takes the clean-exit order: reap virtctl, then delete.
        result = self.RunRecovery('signal')
        self.assertEqual(result.returncode, -15, result.stderr)
        self.assertIn('\n++ Cleanup 0 ', result.stderr)
        self.assertIn('virtctl eof', self.Labels())
        self.assertEqual(self.Deletes(), [deleteCall])
        self.AssertCleanupOrder(result, reapFirst=True)
        self.AssertReaped(result, 0)
        self.AssertNoExec()


if __name__ == '__main__':
    unittest.main()
