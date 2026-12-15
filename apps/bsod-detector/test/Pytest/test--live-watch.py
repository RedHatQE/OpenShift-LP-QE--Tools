'''
The opt-in live watch package in live/ (pytest--live.ini, conftest.py, watch--BSODdet.py), offline: its files are read
as text or loaded as fresh module copies and driven with stand-ins only. Nothing is started, the suite's guard refuses
a real start, and live/ itself is never collected by this suite.
'''
import configparser
import fnmatch
import inspect
import types
from pathlib import Path

import pytest

from bsod_fixture.libs import GUARD_FIXTURES
from bsod_fixture.libs.components import LoadModule
from fixtures import BSODdet

pytestmark = pytest.mark.usefixtures(*GUARD_FIXTURES)

SUITE_DIR = Path(__file__).resolve().parent
LIVE_DIR = SUITE_DIR / 'live'
OFFLINE_CONFIG = SUITE_DIR / 'pytest--offline.ini'
LIVE_CONFIG = LIVE_DIR / 'pytest--live.ini'
TARGET_CFG = {'ns': 'bsod-test', 'vmName': 'win-test-vm', 'evidenceDir': '/srv/bsod-evidence'}
TARGET_OPTIONS = {'--bsod-target': 'bsod-test/win-test-vm', '--bsod-evidence-dir': '/srv/bsod-evidence'}
# File name patterns of every other collector: pytest's defaults and unittest discovery's default.
OTHER_PATTERNS = ('test_*.py', '*_test.py', 'test*.py')


class StandInConfig:
    '''
    What the live conftest.py and the suite's ignore hook read from a pytest config: option values, the arguments
    typed on the command line (by default exactly the given options) and the ini path.
    '''

    def __init__(self, options: dict | None = None, args: list[str] | None = None, inipath: Path | None = None) -> None:
        self.options = options or {}
        typed = [part for (name, value) in self.options.items() if value is not None for part in (name, str(value))]
        self.invocation_params = types.SimpleNamespace(args=tuple(typed if args is None else args))
        self.inipath = inipath

    def getoption(self, name):
        return self.options.get(name)


def IniValues(path: Path) -> dict[str, str]:
    '''The [pytest] section of an ini file, read as text.'''
    parser = configparser.ConfigParser(interpolation=None)
    parser.read(path, encoding='utf-8')
    return dict(parser['pytest'])


@pytest.fixture(scope='module')
def fxtLiveConftest():
    '''A fresh copy of live/conftest.py; loading it registers nothing with pytest.'''
    return LoadModule(LIVE_DIR / 'conftest.py', 'bsod_detector_live_conftest_copy')


@pytest.fixture(scope='module')
def fxtOfflineConftest():
    '''A fresh copy of this suite's conftest.py, for its collection hook.'''
    return LoadModule(SUITE_DIR / 'conftest.py', 'bsod_detector_offline_conftest_copy')


@pytest.mark.parametrize('inipath', [OFFLINE_CONFIG, None], ids=['suite-run', 'parent-run'])
@pytest.mark.parametrize('name', ['', 'conftest.py', 'watch--BSODdet.py', 'pytest--live.ini'],
                         ids=['live-dir', 'conftest', 'watch-module', 'live-ini'])
def test_LiveWatch_IsNeverCollectedByThisSuiteOrAParentRun(fxtOfflineConftest, inipath, name):
    config = StandInConfig(inipath=inipath)
    assert fxtOfflineConftest.pytest_ignore_collect(collection_path=LIVE_DIR / name, config=config) is True
    # The hook still leaves the suite's own files alone.
    suiteFile = SUITE_DIR / 'test--decisions.py'
    assert fxtOfflineConftest.pytest_ignore_collect(collection_path=suiteFile, config=config) is None


def test_LiveWatch_UsesItsOwnConfigurationAndAFileNameNoOtherSuiteCollects():
    (offline, live) = (IniValues(OFFLINE_CONFIG), IniValues(LIVE_CONFIG))
    assert (live['python_files'], live['pythonpath'], live['testpaths']) == ('watch--*.py', '.. ../..', '.')
    for option in ('-p no:cacheprovider', '--strict-markers', '--strict-config', '--import-mode=importlib'):
        assert option in live['addopts'].split('\n'), option
    liveFiles = sorted(path.name for path in LIVE_DIR.glob('*.py') if path.name != 'conftest.py')
    assert liveFiles == ['watch--BSODdet.py']
    for pattern in [*offline['python_files'].split(), *OTHER_PATTERNS]:
        assert not fnmatch.fnmatch(liveFiles[0], pattern), pattern


def test_LiveWatch_DefinesOnlyTheFixtureItsThreeOptionsAndThreeHooks(fxtLiveConftest):
    names = vars(fxtLiveConftest)
    assert {name for name in names if name.startswith('pytest_')} == {
        'pytest_addoption', 'pytest_sessionstart', 'pytest_generate_tests',
    }
    assert {name for name in names if name.startswith('fxt')} == {'fxtBSODdet'}
    assert fxtLiveConftest.fxtBSODdet is BSODdet.fxtBSODdet
    added = []
    group = types.SimpleNamespace(addoption=lambda name, **kwargs: added.append((name, kwargs)))
    fxtLiveConftest.pytest_addoption(types.SimpleNamespace(getgroup=lambda *args: group))
    # No option has a default target or evidence directory, and the deadline is an int.
    assert [(name, kwargs['default']) for (name, kwargs) in added] == [
        ('--bsod-target', None), ('--bsod-evidence-dir', None), ('--bsod-armed-timeout-sec', None),
    ]
    assert added[2][1]['type'] is int


def test_LiveWatchCfg_TakesTheTargetAndEvidenceOnlyFromTheCommandLine(fxtLiveConftest, monkeypatch):
    # Ambient settings, the opt-in included, never become the configuration.
    for (name, value) in {'BSOD_DET__FXT__WATCH_TARGET': 'other-ns/other-vm', 'BSOD_DET__NAMESPACE': 'other-ns',
                          'BSOD_DET__VM__NAME': 'other-vm', 'BSOD_DET__EVIDENCE__DIR': '/synthetic/other'}.items():
        monkeypatch.setenv(name, value)
    assert fxtLiveConftest.LiveWatchCfg(StandInConfig(TARGET_OPTIONS)) == TARGET_CFG
    withDeadline = fxtLiveConftest.LiveWatchCfg(StandInConfig({**TARGET_OPTIONS, '--bsod-armed-timeout-sec': 900}))
    assert withDeadline == {**TARGET_CFG, 'armedTimeoutSec': 900}
    # Every key is one the fixture accepts; `--opt=value` counts as typed too.
    assert BSODdet.CfgBSODdet(**withDeadline) == BSODdet.CfgBSODdet(**TARGET_CFG, armedTimeoutSec=900)
    equalsForm = ['--bsod-target=bsod-test/win-test-vm', '--bsod-evidence-dir=/srv/bsod-evidence']
    assert fxtLiveConftest.LiveWatchCfg(StandInConfig(TARGET_OPTIONS, args=equalsForm)) == TARGET_CFG


@pytest.mark.parametrize(('option', 'value'), [
    pytest.param('--bsod-target', None, id='no-target'),
    pytest.param('--bsod-target', '', id='empty-target'),
    pytest.param('--bsod-evidence-dir', None, id='no-evidence-dir'),
    pytest.param('--bsod-target', 'win-test-vm', id='no-namespace'),
    pytest.param('--bsod-target', 'bsod-test/', id='no-vm'),
    pytest.param('--bsod-target', '/win-test-vm', id='empty-namespace'),
    pytest.param('--bsod-target', 'bsod-test/win-test-vm/extra', id='extra-part'),
])
def test_LiveWatchCfg_RefusesAMissingOrMalformedTargetOrEvidenceDirectory(fxtLiveConftest, option, value):
    with pytest.raises(pytest.UsageError):
        fxtLiveConftest.LiveWatchCfg(StandInConfig({**TARGET_OPTIONS, option: value}))


@pytest.mark.parametrize('typed', [
    pytest.param([], id='both-from-elsewhere'),
    pytest.param(['--bsod-target', 'bsod-test/win-test-vm'], id='evidence-from-elsewhere'),
    pytest.param(['--bsod-evidence-dir', '/srv/bsod-evidence'], id='target-from-elsewhere'),
])
def test_LiveWatchCfg_RefusesOptionsThatWereNotTypedOnTheCommandLine(fxtLiveConftest, typed):
    # Values that arrive through PYTEST_ADDOPTS or an ini file are not part of the typed arguments.
    with pytest.raises(pytest.UsageError, match='typed on the command line'):
        fxtLiveConftest.LiveWatchCfg(StandInConfig(TARGET_OPTIONS, args=typed))


def test_LiveWatch_SessionStartStopsWithoutATargetBeforeCollection(fxtLiveConftest):
    with pytest.raises(pytest.UsageError):
        fxtLiveConftest.pytest_sessionstart(types.SimpleNamespace(config=StandInConfig()))
    assert fxtLiveConftest.pytest_sessionstart(types.SimpleNamespace(config=StandInConfig(TARGET_OPTIONS))) is None


def test_LiveWatch_ParametrizesOnlyTheFixtureIndirectly(fxtLiveConftest):
    calls = []

    def Parametrize(*args, **kwargs):
        calls.append((args, kwargs))

    fxtLiveConftest.pytest_generate_tests(types.SimpleNamespace(
        fixturenames=['fxtBSODdet', 'request'], config=StandInConfig(TARGET_OPTIONS), parametrize=Parametrize))
    assert calls == [(('fxtBSODdet', [TARGET_CFG]), {'indirect': True})]
    # A test without the fixture is left alone, and its options are not read (here they are missing).
    fxtLiveConftest.pytest_generate_tests(types.SimpleNamespace(
        fixturenames=['request'], config=StandInConfig(), parametrize=Parametrize))
    assert len(calls) == 1


@pytest.mark.parametrize(('exitCode', 'summary', 'isPassed'), [
    pytest.param(0, {'ok': True, 'runId': 'run-1'}, True, id='passed'),
    pytest.param(1, None, False, id='failed'),
])
def test_LiveWatch_TestCallsWatchOnceAndAssertsTheResult(capsys, tmp_path, exitCode, summary, isPassed):
    module = LoadModule(LIVE_DIR / 'watch--BSODdet.py', 'bsod_detector_live_watch_copy')
    tests = [name for name in vars(module) if name.startswith('test_')]
    assert tests == ['test_WatchAuthorizedVm']
    assert list(inspect.signature(module.test_WatchAuthorizedVm).parameters) == ['fxtBSODdet']
    (outDir, logPath) = (tmp_path / 'run-1', tmp_path / 'runner.log')
    result = BSODdet.WatchResultBSODdet(exitCode=exitCode, isTimedOut=False, isKilled=False, runId='run-1',
                                        outDir=outDir, summary=summary, logPath=logPath)
    calls = []

    def Watch(**overrides):
        calls.append(overrides)
        return result

    standIn = types.SimpleNamespace(bsodDet=types.SimpleNamespace(Watch=Watch))
    if isPassed:
        module.test_WatchAuthorizedVm(standIn)
    else:
        with pytest.raises(AssertionError):
            module.test_WatchAuthorizedVm(standIn)
    assert calls == [{}]
    assert capsys.readouterr().out == f'exitCode={exitCode} outDir={outDir} logPath={logPath}\n'
