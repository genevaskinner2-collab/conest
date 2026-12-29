"""Check the selected Debug sandbox and Flutter layout before upload.

Pipe apkanalyzer manifest print for the same APK into this command.
The profile layout establishes AOT packaging. Runtime reports establish
profile execution, and android_upgrade checks signing compatibility.
"""
import argparse
import stat
import struct
import sys
import xml.etree.ElementTree as ET
import zipfile
import zlib

if __package__:
    from .android_upgrade import PACKAGE
    from .verify_candidate import ANDROID_AOT, ANDROID_JIT, MAX_MEMBER
else:
    from android_upgrade import PACKAGE
    from verify_candidate import ANDROID_AOT, ANDROID_JIT, MAX_MEMBER


ANDROID = '{http://schemas.android.com/apk/res/android}'
MAX_XML = 1024 * 1024
ENGINE = 'lib/arm64-v8a/libflutter.so'
HEADERS = {'AndroidManifest.xml': b'\x03\0\x08\0', 'classes.dex': b'dex\n',
           'assets/flutter_assets/kernel_blob.bin': b'\x90\xab\xcd\xef'}


class Rejected(ValueError):
    """Fixed diagnostics only. Inputs may contain private paths or values."""


def _launch_filter(intent):
    return (any(a.get(ANDROID + 'name') == 'android.intent.action.MAIN'
                for a in intent.findall('action')) and
            any(c.get(ANDROID + 'name') == 'android.intent.category.LAUNCHER'
                for c in intent.findall('category')))


def _manifest(xml, raw_canary=False):
    package = PACKAGE + '.raw' if raw_canary else PACKAGE
    if len(xml) > MAX_XML or b'<!DOCTYPE' in xml:
        raise Rejected('Invalid merged manifest')
    root = ET.fromstring(xml.decode('utf-8-sig'))
    if (root.tag != 'manifest' or root.get('package') != package or
            ANDROID + 'sharedUserId' in root.attrib or 'split' in root.attrib or
            root.find('uses-split') is not None or
            root.get(ANDROID + 'isFeatureSplit', 'false') != 'false' or
            root.get(ANDROID + 'isSplitRequired', 'false') != 'false'):
        raise Rejected('Expected selected standalone Debug package')
    if not any(p.get(ANDROID + 'name') == 'android.permission.INTERNET'
               and ANDROID + 'maxSdkVersion' not in p.attrib
               for p in root.findall('uses-permission')):
        raise Rejected('Missing network permission')
    app, = root.findall('application')
    if (app.get(ANDROID + 'name') != 'dev.conest.conest.ConestApplication'
            or app.get(ANDROID + 'debuggable') != 'true'
            or app.get(ANDROID + 'testOnly', 'false') != 'false'
            or app.get(ANDROID + 'enabled', 'true') != 'true'
            or app.get(ANDROID + 'hasCode', 'true') != 'true'
            or app.get(ANDROID + 'isSplitRequired', 'false') != 'false'
            or app.get(ANDROID + 'permission')):
        raise Rejected('Expected enabled, debuggable Conest application')
    main, = [a for a in app.findall('activity')
             if a.get(ANDROID + 'name') == 'dev.conest.conest.MainActivity']
    if (main.get(ANDROID + 'exported') != 'true'
            or main.get(ANDROID + 'enabled', 'true') != 'true'
            or main.get(ANDROID + 'permission')
            or not any(map(_launch_filter, main.findall('intent-filter')))):
        raise Rejected('Expected exported MainActivity launcher')


def _layout(apk, mode):
    if mode not in ('debug', 'profile'):
        raise Rejected('Expected debug or profile mode')
    with zipfile.ZipFile(apk) as archive:
        required = {ENGINE, 'AndroidManifest.xml', 'classes.dex'}
        required.update(ANDROID_JIT if mode == 'debug' else {ANDROID_AOT})
        markers = required | ANDROID_JIT | {ANDROID_AOT}
        for entry in archive.infolist():
            name = entry.orig_filename
            if name != entry.filename:
                raise Rejected('Invalid APK entry')
            if name not in markers:
                continue
            if (name not in required or not 0 < entry.file_size <= MAX_MEMBER
                    or entry.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED)
                    or stat.S_IFMT(entry.external_attr >> 16) not in (0, stat.S_IFREG)):
                raise Rejected('Unexpected or invalid Flutter layout')
            required.remove(name)
            with archive.open(entry) as stream:
                header = stream.read(20)
            if name in (ENGINE, ANDROID_AOT):
                # Little-endian ELF64, ET_DYN, AArch64.
                if (header[:7] != b'\x7fELF\x02\x01\x01'
                        or header[16:20] != b'\x03\0\xb7\0'):
                    raise Rejected('Expected arm64 Flutter library')
            elif name in HEADERS and not header.startswith(HEADERS[name]):
                raise Rejected('Invalid APK component')
        if required:
            raise Rejected('Incomplete APK or Flutter layout')


def verify(xml, apk, mode, *, raw_canary=False):
    if raw_canary and mode != 'debug':
        raise Rejected('Experimental sandbox requires a debug APK')
    try:
        _manifest(xml, raw_canary)
        _layout(apk, mode)
    except Rejected:
        raise
    except (ValueError, LookupError, OSError, RuntimeError, EOFError, ET.ParseError,
            struct.error, zipfile.BadZipFile, zlib.error):
        raise Rejected('Unreadable merged manifest or APK') from None


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('apk')
    parser.add_argument('--mode', action='append', required=True, metavar='{debug,profile}')
    parser.add_argument('--raw-canary', choices=('true', 'false'), default='false')
    args, extra = parser.parse_known_args()
    if extra or len(args.mode) != 1:
        parser.error('Expected one APK and one mode')
    try:
        verify(sys.stdin.buffer.read(MAX_XML + 1), args.apk, args.mode[0],
               raw_canary=args.raw_canary == 'true')
    except Rejected as error:
        print(error, file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
