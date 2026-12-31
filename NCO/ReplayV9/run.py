"""Linux reproduction of the v8/v9 admission comparison. See V9.ja.md."""
from pathlib import Path
import argparse
import os
import subprocess
import tempfile
import sys

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
PLAYER = REPO / 'Shirox/Views/Player'
BASE = '55f5e9a5ab294f388c1d63e24a6b390aaa370610'
SHARED = HERE.parent / 'ReplayV8'
args = argparse.ArgumentParser()
args.add_argument('json', type=Path)
args.add_argument('--transitions', type=float, metavar='DENSE_SECOND',
                  help='Only test seek, resize, PiP scene and clock transitions')
args.add_argument('--handoff', action='store_true',
                  help='Only run the v10 inline/PiP render comparison for the reference episode')
config = args.parse_args()
parts = 'Client Match Programs Store Timeline Archive Boost Features Placement PC Performance'
sources = [PLAYER/('NCO' + name + '.swift') for name in parts.split()]
with tempfile.TemporaryDirectory(prefix='nco-') as work:
    root = Path(work)
    inc = Path(os.environ.get('SQLITE_INCLUDE', '/usr/include')).resolve()
    if not (inc/'sqlite3.h').is_file():
        args.error('Set SQLITE_INCLUDE to the directory containing sqlite3.h')
    (root/'module.modulemap').write_text(
        'module SQLite3 [system] { header "' + str(inc/'sqlite3.h') + '" link "sqlite3" export * }\n')
    link = ['-L', os.environ['SQLITE_LIB']] if 'SQLITE_LIB' in os.environ else []
    subprocess.run(['node', SHARED/'layout.cjs', config.json.resolve()],
                   check=True, cwd=root, stdout=sys.stderr)
    def compile_replay(stream, harness):
        subprocess.run(['swiftc', '-I', work, *link, '-O', '-whole-module-optimization',
                        '-num-threads', '4', '-D', 'NCO_REPLAY', *sources, SHARED/'Headless.swift',
                        stream, HERE/harness, '-o', root/'coverage'], check=True, cwd=root)

    if config.handoff:
        compile_replay(PLAYER/'NCOPCStream.swift', HERE.parent/'ReplayV10/Swap.swift')
        subprocess.run([root/'coverage'], check=True, cwd=root)
        sys.exit(0)

    if config.transitions is not None:
        compile_replay(PLAYER/'NCOPCStream.swift', 'Transition.swift')
        subprocess.run([root/'coverage', str(config.transitions)], check=True, cwd=root)
        sys.exit(0)

    old = subprocess.check_output(
        ['git', 'show', BASE + ':Shirox/Views/Player/NCOPCStream.swift'], cwd=REPO)
    (root/'V8.swift').write_bytes(old)
    print('version,trace,rate,cap,samples,eligible_peak,drawn_peak,starts,late_starts,late_scroll,'
          'duplicate,early_exit,jump,above_cap,blank,exact50of76,refresh,mean_ms,max_ms,drawn_sum,min_effective',
          flush=True)
    for stream, options in [(root/'V8.swift', ['baseline']), (PLAYER/'NCOPCStream.swift', [])]:
        compile_replay(stream, 'Coverage.swift')
        for mode in ['dense', 'full', 'adaptive']:
            subprocess.run([root/'coverage', mode, *options], check=True, cwd=root)
