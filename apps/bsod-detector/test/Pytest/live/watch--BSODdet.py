'''
The packaged opt-in live passive watch: one fxtBSODdet Watch() of the target named on the command line (conftest.py).
Run it only with pytest--live.ini and the operator's opt-in; see ../README.md, "Live passive watch".
'''


def test_WatchAuthorizedVm(fxtBSODdet):
    result = fxtBSODdet.bsodDet.Watch()
    print(f'exitCode={result.exitCode} outDir={result.outDir} logPath={result.logPath}')
    assert result.isPassed, result.logPath
