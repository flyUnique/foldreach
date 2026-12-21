#!/usr/bin/env python3
"""Inspect packaged artifacts without extracting them. Hash only the named distribution files."""

import argparse
import hashlib
import io
import subprocess
import tempfile
import json
from pathlib import Path, PurePosixPath
import plistlib
import struct
import tarfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
DIST = ROOT / 'dist'
DESKTOP = ROOT / 'desktop/src'
VERSION = json.loads((DESKTOP/'package.json').read_text())['version']
BASE = f'Foldreach-{VERSION}'
BUILD = json.loads((DESKTOP/'package.json').read_text())['build']
WEB = {name: (ROOT/'web/build'/name).read_bytes() for name in
       ['index.html', 'app.css', 'app.js', 'NOTICE.txt', 'icon.png']}
TARGETS = set()


def public_config():
    with tempfile.TemporaryDirectory() as folder:
        output = Path(folder) / 'update.json'
        subprocess.run(['node', ROOT/'scripts/update-config.cjs', output], check=True)
        return output.read_bytes()


CONFIG = public_config()


def file(relative):
    target = DIST / relative
    assert target.is_file() and not target.is_symlink() and target.stat().st_size, relative
    TARGETS.add(relative)
    return target


def safe(name):
    path = PurePosixPath(name)
    assert not path.is_absolute() and '..' not in path.parts and '\\' not in name, name
    assert path.suffix not in {'.pem', '.key', '.jks', '.p12', '.p7b', '.cer', '.fr', '.dmp', '.pfx', '.mobileprovision', '.keystore', '.db', '.sqlite', '.frbk'}, name
    assert path.name not in {'.env', 'project.private.config.json', 'local.properties', 'devices-v2.json'}, name


def archive(relative):
    bundle = zipfile.ZipFile(file(relative))
    assert bundle.testzip() is None, relative
    entries = bundle.namelist()
    assert len(set(entries)) == len(entries), relative
    for item in entries:
        safe(item)
    return bundle


def executable(prefix, os, cpu):
    if os == 'windows':
        assert prefix[:2] == b'MZ'
        offset = struct.unpack_from('<I',prefix,60)[0]
        assert prefix[offset:offset+4] == b'PE\0\0'
        machine = struct.unpack_from('<H',prefix,offset+4)[0]
        assert machine == {'arm64':0xaa64, 'amd64':0x8664}[cpu]
    elif os == 'linux':
        assert prefix[:6] == b'\x7fELF\x02\x01'
        assert struct.unpack_from('<H',prefix,18)[0] == {'arm64':183,'amd64':62}[cpu]
    else:
        assert prefix[:4] == b'\xcf\xfa\xed\xfe'
        assert struct.unpack_from('<I',prefix,4)[0] == {'arm64':0x100000c,'amd64':0x1000007}[cpu]


def compare_web(bundle, prefix):
    for name, content in WEB.items():
        assert bundle.read(prefix+name) == content, (bundle.filename,name)


def compare_legal(bundle, prefix):
    for name in ['LICENSE', 'NOTICE']:
        assert bundle.read(prefix + name) == (ROOT / name).read_bytes(), (bundle.filename, name)


def desktop_files():
    source = {'resources/app/'+p.name: p.read_bytes() for p in [*DESKTOP.glob('*.cjs'),DESKTOP/'package.json']}
    source['resources/app/client/tap.js'] = (DESKTOP/'tap.js').read_bytes()
    source['resources/app/update.cjs'] = (ROOT/'release/update.cjs').read_bytes()
    source['resources/app/update-config.json'] = CONFIG
    source['USAGE.txt'] = (ROOT/'desktop/USAGE.txt').read_bytes()
    source.update({'resources/app/client/'+k:v for k,v in WEB.items()})
    return source


def windows(arch,cpu):
    with archive(f'windows/{BASE}-windows-{arch}.zip') as package:
        for name,data in desktop_files().items():
            assert package.read('Foldreach/'+name) == data, name
        for name in ['Foldreach.exe','resources/app/native/foldreach-input.exe']:
            with package.open('Foldreach/'+name) as reader:
                executable(reader.read(4096),'windows',cpu)
        compare_legal(package, 'Foldreach/')
        assert all(package.getinfo('Foldreach/'+n).file_size > 0 for n in
                   ['ELECTRON-LICENSE.txt','LICENSES.chromium.html','NATIVE-NOTICE.txt'])
        assert 'Foldreach/resources/default_app.asar' not in package.namelist()


    with file(f'windows/{BASE}-windows-{arch}.msi').open('rb') as package:
        assert package.read(8)==bytes.fromhex('D0CF11E0A1B11AE1'), 'MSI container'
    # release/windows.py --verify-only checks the installer database and every expanded file.


def linux_tree(stream,cpu,deb):
    files = desktop_files()
    required = set(files) | {'foldreach','resources/app/native/foldreach-input','chrome-sandbox',
                             'LICENSE','NOTICE','ELECTRON-LICENSE.txt','LICENSES.chromium.html','NATIVE-NOTICE.txt'}
    prefix = 'opt/foldreach/' if deb else 'Foldreach/'
    desktop = {'usr/share/applications/foldreach.desktop','usr/share/icons/hicolor/256x256/apps/foldreach.png'}
    with tarfile.open(fileobj=stream,mode='r|gz') as tf:
        for entry in tf:
            safe(entry.name)
            assert entry.uid == entry.gid == 0 and entry.mode & 0o022 == 0, entry.name
            assert entry.isdir() or entry.isfile(), entry.name
            path = entry.name.removeprefix('./')
            if entry.isdir():
                continue
            if path in desktop and deb:
                desktop.remove(path)
                continue
            assert path.startswith(prefix), path
            name = path[len(prefix):]
            assert name != 'resources/default_app.asar'
            assert entry.mode & 0o6000 == (0o4000 if name == 'chrome-sandbox' and deb else 0), path
            if name not in required:
                continue
            assert entry.size > 0, path
            required.remove(name)
            if name in files:
                assert tf.extractfile(entry).read() == files[name], name
            if name in {'LICENSE', 'NOTICE'}:
                assert tf.extractfile(entry).read() == (ROOT / name).read_bytes(), name
            if name in {'foldreach','resources/app/native/foldreach-input'}:
                assert entry.mode & 0o111 == 0o111, name
                executable(tf.extractfile(entry).read(4096),'linux',cpu)
    assert not required and not (deb and desktop), (required,desktop)


def debian(cpu):
    with file(f'linux/foldreach_{VERSION}_{cpu}.deb').open('rb') as stream:
        assert stream.read(8) == b'!<arch>\n'
        found = set()
        while True:
            record = stream.read(60)
            if not record:
                break
            assert len(record)==60 and record[58:]==b'`\n'
            name = record[:16].strip().decode().rstrip('/')
            size = int(record[48:58])
            end = stream.tell()+size+(size%2)
            if name == 'debian-binary':
                assert stream.read(size) == b'2.0\n'
            elif name == 'control.tar.gz':
                with tarfile.open(fileobj=stream,mode='r|gz') as tf:
                    for entry in tf:
                        if entry.name.removeprefix('./')=='control':
                            fields = tf.extractfile(entry).read().decode().splitlines()
                            assert {f'Architecture: {cpu}',f'Version: {VERSION}','Package: foldreach'} <= set(fields)
                            found.add('control')
            elif name=='data.tar.gz':
                linux_tree(stream,cpu,True)
            else:
                raise ValueError('Unexpected deb member '+name)
            stream.seek(end)
            found.add(name)
        assert found == {'debian-binary','control','control.tar.gz','data.tar.gz'}


def mobile():
    for variant in ('preview','unsigned'):
        with archive(f'android/{BASE}-{variant}.apk') as apk:
            compare_web(apk,'assets/')
            compare_legal(apk,'assets/')
            app = apk.read('classes.dex')
            assert b'postMessage' in app and b'FoldreachNative' in app
            assert all(word not in app for word in [b'10.0.2.2',b'desk.example.org',b'.relayqa',b'relay_ca'])
    with archive(f'harmonyos/{BASE}-unsigned.hap') as hap:
        compare_web(hap,'resources/rawfile/client/')
        compare_legal(hap,'resources/rawfile/')
        app = json.loads(hap.read('module.json'))['app']
        assert app['bundleName']=='org.foldreach.controller' and app['versionName']==VERSION
        assert not app['debug'] and len(hap.read('ets/modules.abc'))>0
    for os, suffix in [('android','apk'),('harmonyos','hap')]:
        staged=file(f'{os}/release/{BASE}-{os}-unsigned.{suffix}')
        assert digest(staged)==digest(DIST/f'{os}/{BASE}-unsigned.{suffix}')
    with archive(f'android/release/{BASE}-android-unsigned.aab') as aab:
        compare_web(aab,'base/assets/')
        assert aab.read('base/dex/classes.dex')[:4]==b'dex\n'
    with archive(f'harmonyos/release/{BASE}-harmonyos-unsigned.app') as app:
        with zipfile.ZipFile(io.BytesIO(app.read('entry-default.hap'))) as embedded:
            compare_web(embedded,'resources/rawfile/client/')
            with zipfile.ZipFile(DIST/f'harmonyos/{BASE}-unsigned.hap') as hap:
                assert embedded.read('ets/modules.abc')==hap.read('ets/modules.abc')
    with archive(f'wechat/{BASE}-wechat.zip') as package:
        compare_legal(package,'')
        assert json.loads(package.read('project.config.json'))['appid']=='touristappid'
        assert 'miniprogram/pages/controller/index.wxml' in package.namelist()
        for name in package.namelist():
            if name.startswith('miniprogram/'):
                assert package.read(name)==(ROOT/'wechat'/name).read_bytes(), name


def gateway():
    with archive('gateway/Foldreach-web.zip') as package:
        assert set(package.namelist())==set(WEB)|{'LICENSE','NOTICE'}
        compare_web(package,'')
        compare_legal(package,'')
    for license_name in ['GO-LICENSE.txt','WEBSOCKET-LICENSE.txt','CLIENT-NOTICE.txt']:
        file('gateway/'+license_name)
    assert (DIST/'gateway/CLIENT-NOTICE.txt').read_bytes()==WEB['NOTICE.txt']
    for os in ['darwin','linux','windows']:
        for cpu in ['amd64','arm64']:
            name=f'gateway/foldreach-gateway-{os}-{cpu}'+('.exe' if os=='windows' else '')
            binary=file(name).read_bytes()
            executable(binary[:4096],os,cpu)
            assert all(content in binary for content in WEB.values()), name


def digest(path):
    value=hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda:stream.read(1<<20),b''):
            value.update(chunk)
    return value.hexdigest()


def verify_apple_privacy(bundle):
    for entry in bundle.namelist():
        parts = PurePosixPath(entry).parts
        assert not {'dSYMs', '__MACOSX'} & set(parts) and not any(p.startswith('._') for p in parts), entry
        data = bundle.read(entry)
        assert b'/Users/' not in data and b'/private/var/folders/' not in data, entry


def apple():
    for name in ('Foldreach-macOS.zip',f'macos/{BASE}-macOS-local.zip'):
        with archive(name) as mac:
            verify_apple_privacy(mac)
            info=plistlib.loads(mac.read('Foldreach.app/Contents/Info.plist'))
            assert info['CFBundleShortVersionString']==VERSION and info['CFBundleVersion']==str(BUILD)
            root='Foldreach.app/Contents/'
            for path in ['MacOS/Foldreach','Frameworks/WebRTC.framework/Versions/A/WebRTC']:
                assert mac.read(root+path)==(DIST/(root+path)).read_bytes()
            assert mac.read(root+'Resources/update-config.json')==CONFIG
            for name in ['LICENSE', 'NOTICE']:
                assert mac.read(root+'Resources/'+name)==(ROOT/name).read_bytes()
    with file(f'macos/{BASE}-macOS-local.dmg').open('rb') as dmg:
        dmg.seek(-512,2)
        assert dmg.read(4)==b'koly'
    root=f'{BASE}-iOS-unsigned.xcarchive/'
    with archive('ios/'+root[:-1]+'.zip') as ios:
        verify_apple_privacy(ios)
        info=plistlib.loads(ios.read(root+'Info.plist'))['ApplicationProperties']
        assert info['Architectures']==['arm64'] and info['CFBundleIdentifier']=='app.foldreach.ios'
        assert info['CFBundleShortVersionString']==VERSION and info['CFBundleVersion']==str(BUILD)
        assert not info.get('SigningIdentity') and not info.get('Team')
        for name in ['Foldreach','Frameworks/WebRTC.framework/WebRTC']:
            path=root+'Products/'+info['ApplicationPath']+'/'+name
            assert ios.read(path)==(DIST/'ios'/path).read_bytes()
    print('PASS Mac local ZIPs, DMG, app, embedded framework and unsigned iOS archive')


def packaged(relative):
    with archive(relative) as package:
        prefix=Path(relative).stem+'/'
        manifest=package.read(prefix+'CONTENTS.sha256').decode()
        indexes={}
        for line in manifest.splitlines():
            sha,name=line.split('  ',1)
            safe(name)
            item=prefix+name
            assert item not in indexes
            indexes[item]=sha
        assert set(package.namelist())==set(indexes)|{prefix+'CONTENTS.sha256'}
        for item,sha in indexes.items():
            assert hashlib.sha256(package.read(item)).hexdigest()==sha
            assert package.getinfo(item).external_attr >> 16 in (0o100644,0o100755)
        return {name[len(prefix):]:sha for name,sha in indexes.items()}


def deployment():
    name=f'{BASE}-source.zip'
    sources=packaged(name)
    if (ROOT/'.git').exists():
        tracked=set(subprocess.check_output(['git','ls-files','--cached','-z'],cwd=ROOT).decode().strip('\0').split('\0'))-{''}
        if not tracked:
            tracked=set(subprocess.check_output(['git','ls-files','--others','--exclude-standard','-z'],cwd=ROOT)
                        .decode().strip('\0').split('\0'))
    else:
        tracked={line.split('  ',1)[1] for line in (ROOT/'CONTENTS.sha256').read_text().splitlines()}
    assert tracked <= set(sources), 'Missing source files'
    for item,sha in sources.items():
        assert digest(ROOT/item)==sha, item
    runtime=packaged(f'self-host/{BASE}-selfhost.zip')
    assert runtime[name]==digest(DIST/name)
    for item,sha in runtime.items():
        if item.startswith('runtime/'):
            assert item=='runtime/'+sha
        elif item.startswith('dist/'):
            assert item[5:] in TARGETS and digest(ROOT/item)==sha
        elif item=='START-HERE.md':
            assert sources['release/selfhost.md']==sha
        elif item not in [name,'Relay/runtime.sha256']:
            assert item in sources and sources[item]==sha, item
    assert {'Relay/images.py','Relay/doctor.py','Relay/deploy/compose.gateway-ca.yaml','Relay/server.py','Relay/ops.py','release/preflight.py','release/verify.py',
            'Relay/bundle.py','release/delivery.py','START-HERE.md'} <= set(runtime)
    print('PASS source and self-host bundles, content manifests and nested client artifacts')


def main():
    if not __debug__:
        raise RuntimeError('Run without -O to enable validation')
    parser=argparse.ArgumentParser()
    parser.add_argument('--write-checksums',action='store_true')
    parser.add_argument('--delivery',action='store_true',help='Require all local release and deployment outputs')
    args=parser.parse_args()
    for arch,cpu in [('arm64','arm64'),('x64','amd64')]:
        windows(arch,cpu)
        with file(f'linux/{BASE}-linux-{arch}.tar.gz').open('rb') as stream:
            linux_tree(stream,cpu,False)
        debian(cpu)
        print('PASS',arch,'Windows PE, Linux ELF, tar, deb, file modes, sandbox and client assets')
    mobile()
    gateway()
    print('PASS APKs, HAP, WeChat import bundle, browser client and all six standalone gateways')
    if args.delivery or (DIST/'macos'/f'{BASE}-macOS-local.zip').exists():
        apple()
    if args.delivery or (DIST/'self-host'/f'{BASE}-selfhost.zip').exists():
        deployment()
    sums=''.join(f'{digest(DIST/name)}  {name}\n' for name in sorted(TARGETS))
    if args.write_checksums:
        (DIST/'SHA256SUMS').write_text(sums)
    else:
        assert sums==(DIST/'SHA256SUMS').read_text(), 'checksums changed'
    print('PASS SHA-256 for',len(TARGETS),'artifacts')


if __name__=='__main__':
    main()
