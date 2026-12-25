#!/usr/bin/env bats
# Offline tests for Pytest/setup--fxt--BSODdet.sh.0, run on a copy of the script, the checked-in
# requirements--pytest.txt and the real run-tests--pytest.sh in a temporary directory. python3 and the virtualenv's
# Python (pip and pytest) are local stand-ins; cluster, network, privilege, container and pipeline commands are
# tripwires that record any call and fail. Runs use a cleared environment with an empty HOME and no kubeconfig. Nothing
# is installed or downloaded, and the checkout is not changed.
# test/run-tests.sh runs it with the other suites; to run it alone:
#   bats apps/bsod-detector/test/test-pytest-setup.bats

bats_require_minimum_version 1.5.0

load test-helper

setup() {
  setup_temp
  mockBin="$BATS_TMPDIR/mockbin"
  callLog="$BATS_TMPDIR/calls.log"
  homeDir="$BATS_TMPDIR/home"
  # A space in the path checks the quoting; resolved, so the paths match the script's even when TMPDIR is a symlink.
  checkout="$BATS_TMPDIR/check out"
  venvPythonStub="$BATS_TMPDIR/venv-python"
  mkdir -p "$mockBin" "$homeDir" "$checkout/apps/bsod-detector/test/Pytest"
  checkout="$(cd "$checkout" && pwd -P)"
  suite="$checkout/apps/bsod-detector/test/Pytest"
  setupScript="$suite/setup--fxt--BSODdet.sh.0"
  cp -p "$TESTS_DIR/Pytest/setup--fxt--BSODdet.sh.0" "$TESTS_DIR/Pytest/requirements--pytest.txt" \
    "$TESTS_DIR/Pytest/run-tests--pytest.sh" "$suite/"
  : > "$callLog"
  stubEnvArr=()
  MakeStubs
}

teardown() { teardown_temp; }

MakeStubs() {
  # python3 on PATH: the version check, and `-m venv <dir>` laying out a virtualenv whose Python is the stand-in below.
  #   mkdir without -p fails when the directory exists, so a venv call on an existing .venv cannot pass unnoticed.
  cat > "$mockBin/python3" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  '-c import sys; sys.exit(sys.version_info < (3, 10))')
    printf 'python3 version-check\n' >> "$CALL_LOG"; exit "${PY_TOO_OLD:-0}" ;;
  '-m venv '*)
    printf 'python3 %s\n' "$*" >> "$CALL_LOG"
    mkdir "$3" "$3/bin"
    printf 'home = /stand-in\n' > "$3/pyvenv.cfg"
    cp "$VENV_PYTHON_STUB" "$3/bin/python"
    ln -s python "$3/bin/python3"
    : > "$3/bin/activate"
    exit 0 ;;
esac
printf 'unexpected python3 %s\n' "$*" >> "$CALL_LOG"; exit 94
EOF
  # The virtualenv's Python: pip install, the runner's pytest import check and its collection-only pytest run.
  cat > "$venvPythonStub" <<'EOF'
#!/usr/bin/env bash
printf 'venv-python %s\n' "$*" >> "$CALL_LOG"
case "$*" in
  '-m pip install -r '*) exit "${PIP_STATUS:-0}" ;;
  '-c import pytest') exit 0 ;;
  '-m pytest -c pytest--offline.ini --collect-only -qq')
    printf 'pytest-cwd %s PYTHONDONTWRITEBYTECODE=%s PYTEST_ADDOPTS=%s PYTEST_PLUGINS=%s\n' "$PWD" \
      "${PYTHONDONTWRITEBYTECODE:-}" "${PYTEST_ADDOPTS-<unset>}" "${PYTEST_PLUGINS-<unset>}" >> "$CALL_LOG"
    exit "${PYTEST_STATUS:-0}" ;;
esac
printf 'unexpected venv-python %s\n' "$*" >> "$CALL_LOG"; exit 95
EOF
  # Tripwires: no cluster, network, privilege, container or pipeline command may run.
  cat > "$BATS_TMPDIR/tripwire" <<'EOF'
#!/usr/bin/env bash
printf 'blocked %s %s\n' "${0##*/}" "$*" >> "$CALL_LOG"
exit 97
EOF
  typeset name=''
  for name in oc kubectl virtctl curl wget git ssh scp sudo su doas skopeo podman docker \
    bsod-runner.sh bsod-watcher.sh preflight-rhov.sh; do
    cp "$BATS_TMPDIR/tripwire" "$mockBin/$name"
  done
  chmod +x "$mockBin"/* "$venvPythonStub"
}

RunSetup() {
  run --separate-stderr env -i HOME="$homeDir" PATH="$mockBin:/usr/bin:/bin" \
    KUBECONFIG="$BATS_TMPDIR/no-kubeconfig" CALL_LOG="$callLog" VENV_PYTHON_STUB="$venvPythonStub" \
    "${stubEnvArr[@]}" bash "$setupScript" "$@"
}

# Every path under the given roots (symlinks not followed) with its type and mode, and for anything but a directory its
#   size and modification time (a directory's own size and time follow its entries, which are listed themselves).
Snapshot() {
  find "$@" \( -type d -printf '%p %y %m\n' \) -o -printf '%p %y %m %s %T@\n' | sort
}

# The checkout apart from .venv.
SnapshotCheckout() {
  find "$checkout" -path "$suite/.venv" -prune -o \( -type d -printf '%p %y %m\n' \) -o -printf '%p %y %m %s %T@\n' |
    sort
}

ExpectedCalls() {
  typeset withVenv="$1"
  printf '%s\n' 'python3 version-check'
  [ "$withVenv" = 0 ] || printf '%s\n' "python3 -m venv $suite/.venv"
  printf '%s\n' "venv-python -m pip install -r $suite/requirements--pytest.txt" 'venv-python -c import pytest' \
    'venv-python -m pytest -c pytest--offline.ini --collect-only -qq' \
    "pytest-cwd $suite PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS=<unset> PYTEST_PLUGINS=<unset>"
}

@test "setup: -h and --help print the usage on stdout and change nothing" {
  before="$(Snapshot "$checkout" "$homeDir")"
  for arg in -h --help; do
    RunSetup "$arg"
    [ "$status" -eq 0 ]
    [[ "$output" == *'Usage:'*'bash setup--fxt--BSODdet.sh.0 [-h | --help]'* ]]
    [[ "$output" == *'neither bsod-runner.sh nor the watcher is'* ]]
    [[ "$output" == *'. apps/bsod-detector/test/Pytest/.venv/bin/activate'* ]]
    # Printed with xtrace off: the usage does not appear again as a trace line.
    [[ "$stderr" != *'Usage:'* ]]
  done
  [ ! -s "$callLog" ]
  [ "$(Snapshot "$checkout" "$homeDir")" == "$before" ]
}

@test "setup: any other argument prints the usage on stderr, exits 1 and changes nothing" {
  before="$(Snapshot "$checkout" "$homeDir")"
  for args in '--force' '1' '-1' '' '-h extra' '--venv /tmp/elsewhere'; do
    read -ra argArr <<< "$args"
    [ -n "$args" ] || argArr=('')
    RunSetup "${argArr[@]}"
    [ "$status" -eq 1 ]
    [ -z "$output" ]
    [[ "$stderr" == *'Usage:'*'bash setup--fxt--BSODdet.sh.0 [-h | --help]'* ]]
  done
  [ ! -s "$callLog" ]
  [ "$(Snapshot "$checkout" "$homeDir")" == "$before" ]
}

@test "setup: a fresh run creates only .venv, installs the checked-in requirements and lists the suite" {
  before="$(SnapshotCheckout)"
  RunSetup
  [ "$status" -eq 0 ]
  [ "$(cat "$callLog")" == "$(ExpectedCalls 1)" ]
  [ -f "$suite/.venv/pyvenv.cfg" ]
  [ "$(SnapshotCheckout)" == "$before" ]
  # The script itself writes nothing to HOME (pip, a stand-in here, keeps its usual cache in a real run).
  [ -z "$(find "$homeDir" -mindepth 1 -print -quit)" ]
  [ ! -e "$BATS_TMPDIR/no-kubeconfig" ]
}

@test "setup: ambient PYTEST_ADDOPTS and PYTEST_PLUGINS do not reach the listing, also not through BASH_ENV" {
  # Either would change what the listing collects or loads (here: no conftest, other test paths, a plugin). A BASH_ENV
  #   file that exports them again would do so for the runner's bash.
  printf 'export PYTEST_ADDOPTS=--noconftest PYTEST_PLUGINS=ambient_plugin\n' > "$BATS_TMPDIR/bash-env"
  stubEnvArr=(PYTEST_ADDOPTS='--noconftest -o testpaths=..' PYTEST_PLUGINS='ambient_plugin'
    BASH_ENV="$BATS_TMPDIR/bash-env")
  RunSetup
  [ "$status" -eq 0 ]
  [ "$(cat "$callLog")" == "$(ExpectedCalls 1)" ]
}

@test "setup: the README's relative call from the repository root ignores CDPATH" {
  # A decoy with the same relative path: a cd that searched CDPATH would set up the decoy instead.
  decoy="$BATS_TMPDIR/decoy"
  mkdir -p "$decoy/apps/bsod-detector/test/Pytest"
  cp -p "$suite/requirements--pytest.txt" "$suite/run-tests--pytest.sh" "$decoy/apps/bsod-detector/test/Pytest/"
  before="$(Snapshot "$decoy")"
  stubEnvArr=(CDPATH="$decoy")
  setupScript='apps/bsod-detector/test/Pytest/setup--fxt--BSODdet.sh.0'
  cd "$checkout"
  RunSetup
  [ "$status" -eq 0 ]
  [ "$(cat "$callLog")" == "$(ExpectedCalls 1)" ]
  [ "$(Snapshot "$decoy")" == "$before" ]
}

@test "setup: a second run reuses the virtualenv and recreates nothing" {
  RunSetup
  [ "$status" -eq 0 ]
  printf 'kept\n' > "$suite/.venv/marker"
  before="$(Snapshot "$checkout")"
  : > "$callLog"
  RunSetup
  [ "$status" -eq 0 ]
  [ "$(cat "$callLog")" == "$(ExpectedCalls 0)" ]
  [ "$(Snapshot "$checkout")" == "$before" ]
}

@test "setup: a .venv that is a symlink or not a complete virtualenv is refused and left as it is" {
  outside="$BATS_TMPDIR/outside-venv"
  for kind in symlink file plain-dir no-python no-activate; do
    rm -rf "$suite/.venv" "$outside"
    mkdir -p "$outside/bin"
    printf 'home = /elsewhere\n' > "$outside/pyvenv.cfg"
    cp "$venvPythonStub" "$outside/bin/python"
    : > "$outside/bin/activate"
    case "$kind" in
      symlink) ln -s "$outside" "$suite/.venv" ;;    # Even a complete virtualenv behind a symlink.
      file) printf 'not a directory\n' > "$suite/.venv" ;;
      plain-dir) mkdir "$suite/.venv"; printf 'user data\n' > "$suite/.venv/notes.txt" ;;
      no-python) mkdir "$suite/.venv"; printf 'home = /elsewhere\n' > "$suite/.venv/pyvenv.cfg" ;;
      # Interrupted before venv wrote its scripts (it writes bin/activate last, after pip).
      no-activate) cp -pR "$outside" "$suite/.venv"; rm "$suite/.venv/bin/activate" ;;
    esac
    before="$(Snapshot "$checkout" "$outside" "$homeDir")"
    : > "$callLog"
    RunSetup
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"$suite/.venv is a symlink or not a complete virtualenv; it is left as it is"* ]]
    [ "$(cat "$callLog")" == 'python3 version-check' ]
    [ "$(Snapshot "$checkout" "$outside" "$homeDir")" == "$before" ]
  done
}

@test "setup: Python older than 3.10 stops the run before anything is created" {
  stubEnvArr=(PY_TOO_OLD=1)
  before="$(Snapshot "$checkout")"
  RunSetup
  [ "$status" -eq 1 ]
  [[ "$stderr" == *'ERROR: the suite needs Python 3.10 or later as python3'* ]]
  [ "$(cat "$callLog")" == 'python3 version-check' ]
  [ "$(Snapshot "$checkout")" == "$before" ]
}

@test "setup: a failed install exits with its status before the listing and keeps .venv for the next run" {
  stubEnvArr=(PIP_STATUS=3)
  RunSetup
  [ "$status" -eq 3 ]
  [ "$(cat "$callLog")" == "$(ExpectedCalls 1 | head -n 3)" ]
  [ -f "$suite/.venv/pyvenv.cfg" ]
  stubEnvArr=()
  : > "$callLog"
  RunSetup
  [ "$status" -eq 0 ]
  [ "$(cat "$callLog")" == "$(ExpectedCalls 0)" ]
}

@test "setup: a failed listing fails the setup with pytest's status and keeps the virtualenv" {
  stubEnvArr=(PYTEST_STATUS=2)
  RunSetup
  [ "$status" -eq 2 ]
  [ "$(cat "$callLog")" == "$(ExpectedCalls 1)" ]
  [ -f "$suite/.venv/pyvenv.cfg" ]
}

@test "setup: without the checked-in requirements or runner next to it, it stops before calling python3" {
  for missing in requirements--pytest.txt run-tests--pytest.sh both; do
    elsewhere="$BATS_TMPDIR/elsewhere-$missing"
    mkdir -p "$elsewhere"
    cp -p "$suite/setup--fxt--BSODdet.sh.0" "$suite/requirements--pytest.txt" "$suite/run-tests--pytest.sh" \
      "$elsewhere/"
    case "$missing" in
      both) rm "$elsewhere/requirements--pytest.txt" "$elsewhere/run-tests--pytest.sh" ;;
      *) rm "$elsewhere/$missing" ;;
    esac
    before="$(Snapshot "$elsewhere")"
    setupScript="$elsewhere/setup--fxt--BSODdet.sh.0"
    RunSetup
    [ "$status" -eq 1 ]
    [[ "$stderr" == *'run this script from its place in the checkout'* ]]
    [ ! -s "$callLog" ]
    [ "$(Snapshot "$elsewhere")" == "$before" ]
  done
}
