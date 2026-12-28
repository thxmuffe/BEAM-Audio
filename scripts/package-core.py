"""Pack only reusable runtime inputs. No build caches or saved Device settings."""
from pathlib import Path
import hashlib
import subprocess
import sys
import tarfile

root = Path(__file__).resolve().parents[1]
platform = sys.argv[1]
arch = {'common':'otp29','linux':'x86_64','mac':'arm64','windows':'x86_64','ios':'arm64','android':'arm64'}[platform]
out = root/'builds/packages'
out.mkdir(parents=True, exist_ok=True)
name = f'beam-audio-{platform}-{arch}'
archive = out/(name+'.tar.gz')
revision = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=root, text=True).strip()
(out/'commit.txt').write_text(revision+'\n')
(out/'platform.txt').write_text(platform+'\n')
(out/'system.device.config').write_text('%% Start without a saved Session.\n{open_sessions,[]}.\n')
with tarfile.open(archive, 'w:gz', dereference=True) as tar:
    def add(path, target=None):
        tar.add(root/path, arcname=target or path, filter=lambda entry:
                None if Path(entry.name).name in ('.DS_Store','__pycache__') else entry)
    add('builds/packages/commit.txt', 'commit.txt' if platform=='common' else 'adapter-commit.txt')
    if platform != 'common':
        add('builds/packages/platform.txt','platform.txt')
    if platform == 'common':
        for path in ['LICENSE','rebar.config','src/Apps/webapp/shared','src/Apps/styles','scripts/check-runtime-calls.escript','scripts/manual.escript']:
            add(path)
        add('builds/packages/system.device.config','src/Swarm/base/configuration/system.device.config')
        for folder in ['builds/intermediates/control/default/lib','builds/Apps/webapp/default/lib']:
            for lib in sorted((root/folder).iterdir()):
                for part in ['ebin','priv',*lib.glob('LICENSE*'),*lib.glob('NOTICE*')]:
                    path = lib/part
                    if path.exists():
                        add(path.relative_to(root).as_posix())
        for path in ['scripts/cli','scripts/session-report','src/Apps/cli/beamaudio.escript','builds/Apps/webapp/assets']:
            add(path)
        add('builds/packages/system.device.config','builds/Apps/CLI/system.device.config')
    elif platform in ('ios','android'):
        osname, target = ('iOS','device') if platform=='ios' else ('Android','arm64')
        prefix = 'builds/intermediates/'+osname+'/'
        add(prefix+'otp-'+target)
        add(prefix+'Resources-'+target)
        if platform=='ios':
            for f in ['libba_audio_engine.a','libba_audio_engine_broadcast.a']:
                add(prefix+'engine-device/'+f)
            add('src/Apps/bridge/platforms/iOS')
            add('src/Apps/bridge/platforms/Apple')
            add('src/Audio/native/audio_engine/adapters/iOS')
    else:
        for exe in ['ba_audio_engine','ba_synth','ba_analysis']:
            add('builds/Audio/'+exe+('.exe' if platform=='windows' else ''))
        if platform=='mac':
            add('src/Apps/bridge/platforms/Apple')
        if platform=='windows':
            for f in ['src/Apps/bridge/platforms/Windows','scripts/platforms/Windows/setup.py',
                      'builds/intermediates/Windows/otp','builds/Audio/ba_audio_engine.pdb']:
                add(f)
with archive.open('rb') as f:
    digest = hashlib.file_digest(f,'sha256').hexdigest()
(out/(archive.name+'.sha256')).write_text(f'{digest}  {archive.name}\n')
print(archive)
