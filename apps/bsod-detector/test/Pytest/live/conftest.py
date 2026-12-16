'''
The opt-in live passive watch: registers fxtBSODdet and configures it from the command line only. Run it only with
pytest--live.ini next to this file (see ../README.md, "Live passive watch").

Nothing runs at import or collection. The target and the evidence directory come only from --bsod-target and
--bsod-evidence-dir typed on the command line, never from the environment (PYTEST_ADDOPTS included) or an ini file;
without them, the session stops with a usage error before anything is collected. Watch() then refuses to start
anything unless the operator's opt-in, BSOD_DET__FXT__WATCH_TARGET, names exactly the same target.
'''
import pytest

from fixtures.BSODdet import fxtBSODdet  # noqa: F401 (registers the fixture for this directory)

TARGET_OPTION = '--bsod-target'
EVIDENCE_DIR_OPTION = '--bsod-evidence-dir'
ARMED_TIMEOUT_OPTION = '--bsod-armed-timeout-sec'


def pytest_addoption(parser):
    group = parser.getgroup('bsod-live', 'opt-in live passive watch with fxtBSODdet')
    group.addoption(TARGET_OPTION, default=None, metavar='NAMESPACE/VM',
                    help='the one authorized test VM; BSOD_DET__FXT__WATCH_TARGET must name the same target')
    group.addoption(EVIDENCE_DIR_OPTION, default=None, metavar='DIR',
                    help='existing absolute, writable, non-symlink evidence directory')
    group.addoption(ARMED_TIMEOUT_OPTION, type=int, default=None, metavar='SECONDS',
                    help='watch deadline in seconds (default: the fixture default, 3600)')


def IsTyped(args, option: str) -> bool:
    '''Whether `option` is among `args`, the arguments typed on the command line, as `--opt value` or `--opt=value`.'''
    return any(arg == option or arg.startswith(f'{option}=') for arg in args)


def LiveWatchCfg(config) -> dict:
    '''
    The Fixture Configuration from the command line. Raises pytest.UsageError when the target or the evidence
    directory is missing or was not typed on the command line, or the target is not <namespace>/<vm>; the fixture
    checks every value again before a start.
    '''
    args = tuple(config.invocation_params.args)
    (target, evidenceDir) = (config.getoption(TARGET_OPTION), config.getoption(EVIDENCE_DIR_OPTION))
    if not (target and evidenceDir and IsTyped(args, TARGET_OPTION) and IsTyped(args, EVIDENCE_DIR_OPTION)):
        raise pytest.UsageError(f'the live watch needs {TARGET_OPTION} <namespace>/<vm> and {EVIDENCE_DIR_OPTION} '
                                '<dir>, typed on the command line')
    (ns, separator, vmName) = target.partition('/')
    if not (ns and separator and vmName) or '/' in vmName:
        raise pytest.UsageError(f'{TARGET_OPTION} must be <namespace>/<vm> (got: {target!r})')
    cfg = {'ns': ns, 'vmName': vmName, 'evidenceDir': evidenceDir}
    armedTimeoutSec = config.getoption(ARMED_TIMEOUT_OPTION)
    if armedTimeoutSec is not None and IsTyped(args, ARMED_TIMEOUT_OPTION):
        cfg['armedTimeoutSec'] = armedTimeoutSec
    return cfg


def pytest_sessionstart(session):
    # A missing or malformed target stops the session with a usage error before anything is collected.
    LiveWatchCfg(session.config)


def pytest_generate_tests(metafunc):
    # Indirect parametrization of fxtBSODdet, as the fixture expects; tests without it are left alone.
    if 'fxtBSODdet' in metafunc.fixturenames:
        metafunc.parametrize('fxtBSODdet', [LiveWatchCfg(metafunc.config)], indirect=True)
