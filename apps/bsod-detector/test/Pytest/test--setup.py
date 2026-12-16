'''
The checkout-local setup script setup--fxt--BSODdet.sh.0 and the fixture registration of both pytest roots, read as
text or parsed only: nothing here runs the script, pip or pytest. The script's behaviour (help, refusals, reuse and the
exact calls it makes) is tested with stand-ins in ../test-pytest-setup.bats, which starts processes and so is not part
of this suite.
'''
import ast
import collections
import configparser
import importlib.util
import re
from pathlib import Path

import pytest

from bsod_fixture.libs import FIXTURE_MODULES, GUARD_FIXTURES
from bsod_fixture.libs.components import APP_DIR, REPO_DIR

pytestmark = pytest.mark.usefixtures(*GUARD_FIXTURES)

SUITE_DIR = Path(__file__).resolve().parent
SETUP_SCRIPT = SUITE_DIR / 'setup--fxt--BSODdet.sh.0'
REQUIREMENTS = SUITE_DIR / 'requirements--pytest.txt'
OFFLINE_CONFTEST = SUITE_DIR / 'conftest.py'
LIVE_CONFTEST = SUITE_DIR / 'live' / 'conftest.py'
# The setup's git-ignored virtualenv: third-party packages, not this tool's code.
SETUP_VENV = SUITE_DIR / '.venv'
INI_FILES = (SUITE_DIR / 'pytest--offline.ini', SUITE_DIR / 'live' / 'pytest--live.ini')
# Commands the setup never runs, also by absolute path: cluster, network, version control, privilege and container
#   tools, and anything that deletes, moves, copies, links or changes permissions, unpacks or evaluates.
FORBIDDEN_COMMANDS = ('oc', 'kubectl', 'virtctl', 'curl', 'wget', 'git', 'ssh', 'scp', 'sudo', 'su', 'doas', 'skopeo',
                      'podman', 'docker', 'rm', 'mv', 'cp', 'ln', 'chmod', 'chown', 'tar', 'eval', 'source')
# Names it never uses: the detector's pipeline and live watch, crash tooling, and pip or venv options that would clear,
#   upgrade or widen an environment or install a local package.
FORBIDDEN_NAMES = ('bsod-runner', 'bsod-watcher', 'preflight-rhov', 'extract--guest-os', 'live/', 'pytest--live.ini',
                   'BSOD_DET', 'krkn', 'crash-injector', '--clear', '--upgrade', '--system-site-packages', '--user',
                   '--editable')
# Top-level names of this tool's own test modules and packages, as a conftest file would import them.
PROJECT_PACKAGES = frozenset({'fixtures', 'bsod_fixture', 'conftest', 'live'})


@pytest.fixture(scope='module')
def fxtSetupSource() -> str:
    '''The setup script as text (never run).'''
    return SETUP_SCRIPT.read_text(encoding='ascii')


def SetupCode(script: str) -> str:
    '''The setup script after its usage text, without comment lines: the part that runs.'''
    code = script.split('\n_useMsg-EOF\n', 1)[1]
    return '\n'.join(line for line in code.splitlines() if not line.lstrip().startswith('#'))


def PythonFiles(root: Path) -> list[Path]:
    '''The Python files under `root`, apart from those in the setup's .venv.'''
    return sorted(path for path in root.rglob('*.py') if not path.is_relative_to(SETUP_VENV))


def DefinedFixtures(path: Path) -> list[str]:
    '''The `fxt*` functions defined at the top level of a Python file.'''
    return [node.name for node in ast.parse(path.read_text(encoding='utf-8')).body
            if isinstance(node, ast.FunctionDef) and node.name.startswith('fxt')]


def UsesPluginList(path: Path) -> bool:
    '''Whether a Python file names `pytest_plugins` in code (strings and comments do not count).'''
    return any(
        (isinstance(node, ast.Name) and node.id == 'pytest_plugins') or
        (isinstance(node, ast.Attribute) and node.attr == 'pytest_plugins')
        for node in ast.walk(ast.parse(path.read_text(encoding='utf-8')))
    )


def ProjectImports(path: Path) -> set[str]:
    '''The modules of this tool's tests that a Python file imports at any level; relative imports count as `.`.'''
    names = set()
    for node in ast.walk(ast.parse(path.read_text(encoding='utf-8'))):
        if isinstance(node, ast.Import):
            names.update(alias.name for alias in node.names)
        elif isinstance(node, ast.ImportFrom):
            names.add('.' if node.level else node.module)
    return {name for name in names if name == '.' or name.split('.')[0] in PROJECT_PACKAGES}


def test_Setup_IsTheExecutableBashScriptOfThisSuite(fxtSetupSource):
    assert SETUP_SCRIPT.is_file() and not SETUP_SCRIPT.is_symlink()
    assert SETUP_SCRIPT.stat().st_mode & 0o111 == 0o111
    script = fxtSetupSource
    assert script.startswith('#!/bin/bash\n')
    assert '\nset -euxo pipefail; shopt -s inherit_errexit\n' in script
    assert script.endswith('\ntrue\n')
    # It takes no argument but -h or --help.
    assert re.search(r'\n\s*\(0:\)\s*;;\n', script)
    assert re.search(r'\n\s*\(1:-h\|1:--help\)\s*set \+x; echo "\$\{_useMsg\}"; exit 0;;\n', script)
    assert re.search(r'\n\s*\(\*\)\s*set \+x; echo "\$\{_useMsg\}" 1>&2; exit 1;;\n', script)


def test_Setup_InstallsOnlyTheCheckedInRequirementsIntoItsCheckoutLocalVirtualenv(fxtSetupSource):
    code = SetupCode(fxtSetupSource)
    assert 'typeset venvDir="${suiteDir}/.venv"\n' in code
    assert 'typeset reqFile="${suiteDir}/requirements--pytest.txt"\n' in code
    # A virtualenv is created only where nothing exists yet; an existing one is reused, never cleared or replaced.
    assert re.findall(r'.*-m venv\b.*', code) == ['[ -e "${venvDir}" ] || python3 -m venv "${venvDir}"']
    assert re.findall(r'.*\bpip\b.*', code) == ['"${venvDir}/bin/python" -m pip install -r "${reqFile}"']
    # The requirements name packages from the configured index only: no option, local path, URL or editable install,
    #   so neither the detector nor a local plugin can be installed through them.
    requirements = [line.strip() for line in REQUIREMENTS.read_text(encoding='utf-8').splitlines()
                    if line.strip() and not line.lstrip().startswith('#')]
    assert requirements
    for requirement in requirements:
        assert re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]*\s*(?:[=<>!~]=?[0-9A-Za-z.*]+\s*,?\s*)*', requirement), (
            requirement)
    assert '\n/test/Pytest/.venv/\n' in (APP_DIR / '.gitignore').read_text(encoding='utf-8')


def test_Setup_RunsNoClusterNetworkPrivilegeOrPipelineCommand(fxtSetupSource):
    code = SetupCode(fxtSetupSource)
    for command in FORBIDDEN_COMMANDS:
        assert not re.search(rf'(?<![\w.${{-]){re.escape(command)}(?![\w.-])', code), command
    for name in FORBIDDEN_NAMES:
        assert name.lower() not in code.lower(), name
    # Besides python3 and pip, it starts only the existing offline runner, listing the suite without running a test and
    #   without ambient pytest options or plugins, which could load the live conftest (BASH_ENV could set them again).
    assert re.findall(r'.*\bbash\b.*', code) == [
        'PATH="${venvDir}/bin:${PATH}" bash "${suiteRunner}" --collect-only -qq']
    assert code.index('\nunset PYTEST_ADDOPTS PYTEST_PLUGINS BASH_ENV\n') < code.index(' bash "${suiteRunner}"')
    assert 'typeset suiteRunner="${suiteDir}/run-tests--pytest.sh"\n' in code


def test_PythonFiles_SkipsOnlyTheSetupVirtualenv(monkeypatch, tmp_path):
    # Any other hidden directory stays in the scans below, so a tracked hidden path cannot be masked.
    monkeypatch.setitem(globals(), 'SETUP_VENV', tmp_path / '.venv')
    for name in ('conftest.py', '.hidden/conftest.py', '.venv/lib/conftest.py', '.venv2/conftest.py'):
        (tmp_path / name).parent.mkdir(parents=True, exist_ok=True)
        (tmp_path / name).write_text('', encoding='utf-8')
    assert [str(path.relative_to(tmp_path)) for path in PythonFiles(tmp_path)] == [
        '.hidden/conftest.py', '.venv2/conftest.py', 'conftest.py']


def test_Fixtures_HaveOneDefinitionAndOneRegistrationPerPytestRoot():
    # Exactly two conftest files in the tool: the offline suite's and the live watch's.
    conftestFiles = [path for path in PythonFiles(APP_DIR) if path.name == 'conftest.py']
    assert conftestFiles == [OFFLINE_CONFTEST, LIVE_CONFTEST]
    # No plugin list or plugin option anywhere: every fixture reaches pytest through one of the two conftest files.
    testFiles = PythonFiles(APP_DIR / 'test')
    assert [path for path in testFiles if UsesPluginList(path)] == []
    for path in INI_FILES:
        parser = configparser.ConfigParser(interpolation=None)
        parser.read(path, encoding='utf-8')
        assert re.findall(r'(?m)^\s*-p\s*(\S+)', parser['pytest']['addopts']) == ['no:cacheprovider'], path
    # Each registered fixture is defined once, in one fixture module, and no other file defines one of the same name.
    moduleFiles = [Path(importlib.util.find_spec(name).origin).resolve() for name in FIXTURE_MODULES]
    assert set(moduleFiles) <= set(testFiles)
    registered = collections.Counter(name for path in moduleFiles for name in DefinedFixtures(path))
    assert 'fxtBSODdet' in registered
    assert [name for (name, count) in registered.items() if count > 1] == []
    for path in testFiles:
        if path not in moduleFiles:
            assert set(DefinedFixtures(path)).isdisjoint(registered), path
    # The offline conftest registers through FIXTURE_MODULES only, which holds nothing of live/; the live conftest
    #   imports only fxtBSODdet's module. Neither imports the other, and neither defines a fixture of its own.
    assert ProjectImports(OFFLINE_CONFTEST) == set()
    assert ProjectImports(LIVE_CONFTEST) == {'fixtures.BSODdet'}
    assert FIXTURE_MODULES.count('fixtures.BSODdet') == 1
    assert not any('live' in name.split('.') for name in FIXTURE_MODULES)
    assert DefinedFixtures(OFFLINE_CONFTEST) == DefinedFixtures(LIVE_CONFTEST) == []


def test_Readme_NamesTheExactPathsOfTheSetupAndBothConftestFiles():
    readme = (SUITE_DIR / 'README.md').read_text(encoding='utf-8')
    for path in (SETUP_SCRIPT, OFFLINE_CONFTEST, LIVE_CONFTEST, *INI_FILES):
        assert path.is_file(), path
        assert f'`{path.relative_to(REPO_DIR)}`' in readme, path
    # The live watch keeps its own virtualenv per run: neither terminal uses the setup or its .venv.
    terminals = readme.split('### Terminal 1: run the watch', 1)[1].split('### Handoff between the terminals', 1)[0]
    assert 'python3 -m venv "${runDir}/venv"' in terminals
    assert 'setup--fxt--BSODdet' not in terminals and '.venv' not in terminals
