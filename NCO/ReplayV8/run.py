"""Linux reproduction of the full-window scheduler benchmark. See V8.ja.md."""
from pathlib import Path
import argparse
import os
import subprocess
import tempfile
from verify import verify

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
PLAYER = REPO / 'Shirox/Views/Player'
BASE = '5436322871eb7c76c9103f669250df68a4864035'
args = argparse.ArgumentParser()
args.add_argument('json', type=Path)
args.add_argument('duration', type=float)
config = args.parse_args()
if not 1 <= config.duration <= 86400:
    args.error('Duration in seconds must be between 1 and 86400')
old = subprocess.check_output(
    ['git', 'show', BASE + ':Shirox/Views/Player/NCOPC.swift'], cwd=REPO, text=True)
old = old[old.index('#if os(iOS)'):]
old = old.replace('#if os(iOS)', '#if NCO_REPLAY').replace('import UIKit', 'import Foundation')
old = old.replace('NCOPCScene', 'V7PCScene')
parts = 'Client Match Programs Store Timeline Archive Boost Features Placement PC Performance PCStream'
sources = [PLAYER/('NCO' + name + '.swift') for name in parts.split()]
with tempfile.TemporaryDirectory(prefix='nco-') as work:
    root = Path(work)
    (root/'V7.swift').write_text(old + '\n' + (HERE/'Accounting.swift').read_text())
    inc = Path(os.environ.get('SQLITE_INCLUDE', '/usr/include')).resolve()
    if not (inc/'sqlite3.h').is_file():
        args.error('Set SQLITE_INCLUDE to the directory containing sqlite3.h')
    (root/'module.modulemap').write_text(
        'module SQLite3 [system] { header "' + str(inc/'sqlite3.h') + '" link "sqlite3" export * }\n')
    link = ['-L', os.environ['SQLITE_LIB']] if 'SQLITE_LIB' in os.environ else []
    subprocess.run(['swiftc', '-I', work, *link, '-O', '-whole-module-optimization',
                    '-num-threads', '4', '-D', 'NCO_REPLAY', *sources, HERE/'Headless.swift',
                    root/'V7.swift', HERE/'Replay.swift', '-o', root/'replay'], check=True, cwd=root)
    subprocess.run(['node', HERE/'layout.cjs', config.json.resolve()], check=True, cwd=root)
    result = subprocess.run([root/'replay', str(config.duration)], check=True, cwd=root,
                            stdout=subprocess.PIPE, text=True)
    print(result.stdout)
    verify(root/'plans', result.stdout)
