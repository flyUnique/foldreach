#!/usr/bin/env python3
"""Produce native desktop bundles from checksum-locked Electron archives and the shared web build."""

import argparse
import gzip
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import zipfile

from portable import EPOCH, portable_zip

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / '.build' / 'desktop'
DIST = ROOT / 'dist'
SRC = ROOT / 'desktop' / 'src'
VERSION = json.loads((SRC / 'package.json').read_text())['version']
TARGETS = ['linux-arm64', 'linux-x64', 'win32-x64', 'win32-arm64']


def run(args, directory=ROOT, **kwargs):
    subprocess.run(args, cwd=directory, check=True, **kwargs)


def assets(target, executable, extension, system, cpu):
    app = target / 'resources/app'
    (app / 'native').mkdir(parents=True)
    (app / 'client').mkdir()
    # Electron ships its own root LICENSE. Keep that attribution under a distinct
    # name so the installed bundle can expose Foldreach's license and notice too.
    electron_license = target / 'LICENSE'
    if electron_license.is_file():
        electron_license.rename(target / 'ELECTRON-LICENSE.txt')
    shutil.copyfile(ROOT / 'LICENSE', target / 'LICENSE')
    shutil.copyfile(ROOT / 'NOTICE', target / 'NOTICE')
    shutil.copyfile(ROOT / 'desktop/USAGE.txt', target / 'USAGE.txt')
    for file in [*SRC.glob('*.cjs'), SRC / 'package.json']:
        shutil.copy2(file, app / file.name)
    shutil.copyfile(ROOT / 'release/update.cjs', app / 'update.cjs')
    run(['node', 'scripts/update-config.cjs', app / 'update-config.json'])
    shutil.copyfile(SRC / 'tap.js', app / 'client/tap.js')
    for name in ['index.html', 'app.css', 'app.js', 'NOTICE.txt', 'icon.png']:
        shutil.copy2(ROOT / 'web/build' / name, app / 'client' / name)
    env = dict(os.environ, CGO_ENABLED='0', GOOS=system, GOARCH=cpu)
    helper = app / 'native' / ('foldreach-input' + extension)
    run(['go', 'build', '-buildvcs=false', '-trimpath', '-ldflags', '-s -w', '-o', helper, './cmd/input'], ROOT / 'native', env=env)
    modules = ['github.com/godbus/dbus/v5', 'github.com/jezek/xgb'] if system == 'linux' else ['golang.org/x/sys']
    notices = []
    for module in modules:
        folder = subprocess.check_output(['go', 'list', '-m', '-f', '{{.Dir}}', module], cwd=ROOT / 'native', text=True)
        notices.append(module + '\n' + (Path(folder.strip()) / 'LICENSE').read_text())
    goroot = Path(subprocess.check_output(['go', 'env', 'GOROOT'], text=True).strip())
    license_path = next(folder / 'LICENSE' for folder in [goroot, goroot.parent] if (folder / 'LICENSE').is_file())
    notices.append('Go\n' + license_path.read_text())
    (target / 'NATIVE-NOTICE.txt').write_text('\n\n'.join(notices))
    (target / ('electron' + extension)).rename(target / executable)


def deb(target, cpu, output):
    package = target.parents[1]
    meta = package / 'DEBIAN'
    meta.mkdir()
    (meta / 'control').write_text(f"""Package: foldreach
Version: {VERSION}
Architecture: {cpu}
Section: net
Priority: optional
Maintainer: Foldreach <maintainer@foldreach.invalid>
Depends: libgtk-3-0t64 | libgtk-3-0, libnss3, libasound2t64 | libasound2, libgbm1, libxss1, libxtst6, libxkbcommon0, libatspi2.0-0t64 | libatspi2.0-0, libdrm2, libnotify4, libsecret-1-0
Recommends: libayatana-appindicator3-1, fonts-noto-cjk, pulseaudio-utils
Description: Foldreach encrypted remote desktop
 Control paired devices or share an active X11 desktop.
""")
    desktop = package / 'usr/share/applications/foldreach.desktop'
    desktop.parent.mkdir(parents=True)
    desktop.write_text("""[Desktop Entry]
Type=Application
Name=Foldreach
Name[zh_CN]=Foldreach 远程桌面
Exec=/opt/foldreach/foldreach %u
Icon=foldreach
Terminal=false
Categories=Network;RemoteAccess;
MimeType=x-scheme-handler/foldreach;
StartupWMClass=Foldreach
""")
    icon = package / 'usr/share/icons/hicolor/256x256/apps/foldreach.png'
    icon.parent.mkdir(parents=True)
    shutil.copyfile(ROOT / 'web/build/icon.png', icon)
    # Keep the sandbox helper's packaging permissions inside this disposable build container.
    run(['docker', 'run', '--rm', '--network', 'none', '-v', str(package)+':/source:ro',
         '-v', str(output.parent)+':/dest', '-e', f'SOURCE_DATE_EPOCH={EPOCH}', 'ubuntu:24.04', 'bash', '-euc',
         'cp -a /source /tmp/pkg && chmod -R go-w /tmp/pkg && chmod 4755 /tmp/pkg/opt/foldreach/chrome-sandbox && '
         'find /tmp/pkg -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} + && '
         'dpkg-deb --root-owner-group -Zgzip -z6 --build /tmp/pkg "/dest/$1"', '--', output.name])


def portable_metadata(entry):
    entry.uid = entry.gid = 0
    entry.uname = entry.gname = 'root'
    entry.mode = 0o755 if entry.isdir() or entry.mode & 0o111 else 0o644
    entry.mtime = EPOCH
    entry.pax_headers = {}
    return entry


def build(target, stage):
    run(['bash', 'scripts/fetch-desktop.sh', target])
    platform, arch = target.split('-')
    cpu = 'amd64' if arch == 'x64' else 'arm64'
    win = platform == 'win32'
    name = 'windows' if win else 'linux'
    folder = BUILD / target
    if folder.exists():
        shutil.rmtree(folder)
    bundle = folder / ('Foldreach' if win else 'package/opt/foldreach')
    bundle.mkdir(parents=True)
    files = [s.split('*')[1] for s in (ROOT/'desktop/runtime.sha256').read_text().splitlines() if s.endswith('-'+target+'.zip')]
    assert len(files) == 1
    with zipfile.ZipFile(ROOT / '.build/electron' / files[0]) as archive:
        for entry in archive.infolist():
            if entry.filename == 'resources/default_app.asar':
                continue
            file = Path(archive.extract(entry,bundle))
            mode = entry.external_attr >> 16
            if mode:
                file.chmod(mode & 0o755)
    assets(bundle, 'Foldreach.exe' if win else 'foldreach', '.exe' if win else '', name, cpu)
    print('Staged', target, flush=True)
    if stage:
        return
    output = DIST / name
    output.mkdir(exist_ok=True,parents=True)
    if win:
        target_zip = output / f'Foldreach-{VERSION}-windows-{arch}.zip'
        portable_zip(folder, target_zip, [p.relative_to(folder).as_posix() for p in bundle.rglob('*') if p.is_file()])
    else:
        with (output / f'Foldreach-{VERSION}-linux-{arch}.tar.gz').open('wb') as target_stream:
            with gzip.GzipFile(filename='', mode='wb', fileobj=target_stream, compresslevel=6, mtime=EPOCH) as compressed:
                with tarfile.open(fileobj=compressed, mode='w') as archive:
                    archive.add(bundle, arcname='Foldreach', filter=portable_metadata)
        deb(bundle, cpu, output / f'foldreach_{VERSION}_{cpu}.deb')
    print('Packaged',target,flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--stage-only',action='store_true')
    parser.add_argument('platforms',nargs='*')
    args = parser.parse_args()
    if not set(args.platforms) <= set(TARGETS):
        parser.error('Choose from '+', '.join(TARGETS))
    run(['pnpm', 'check'], ROOT / 'web')
    run(['pnpm', 'build'], ROOT / 'web')
    run(['node', '--test', *sorted((ROOT / 'desktop/tests').glob('*.test.cjs'))])
    for item in args.platforms or TARGETS:
        build(item,args.stage_only)
