"""Small offline fixtures for python3 -m unittest tool/device_lab/test_verify_candidate.py."""
import hashlib
from io import BytesIO
import json
from pathlib import Path
import re
import struct
import sys
import tempfile
import unittest
import zipfile

sys.path.insert(0, str(Path(__file__).parent))
import verify_candidate as vc  # noqa: E402


HEAD = 'a' * 40
TAG = 'debug-17-' + HEAD
RUN = dict(id=221, run_number=17, head_sha=HEAD, head_branch='fixture',
           repository=dict(full_name=vc.REPOSITORY), head_repository=dict(full_name=vc.REPOSITORY),
           path='.github/workflows/debug.yml', event='workflow_dispatch',
           status='completed', conclusion='success')


def sha(data):
    return hashlib.sha256(data).hexdigest()


def elf(machine, executable, names):
    # Minimal ELF64 with a dynamic symbol table, string table and code section.
    data = bytearray(512)
    data[:7] = b'\x7fELF\x02\x01\x01'
    struct.pack_into('<HHIQQQ', data, 16, 3, machine, 1, int(executable), 64, 192)
    struct.pack_into('<HHHHH', data, 52, 64, 56, 2, 64, 4)
    struct.pack_into('<II', data, 64, 1, 5)
    struct.pack_into('<II', data, 120, 2, 4)
    strings = bytearray(b'\0')
    for name in sorted(names):
        data += struct.pack('<IBBHQQ', len(strings), 0x12, 0, 3, 448, 1)
        strings += name.encode() + b'\0'
    struct.pack_into('<IIQQQQIIQQ', data, 256, 0, 11, 0, 0, 512, len(data) - 512, 2, 0, 8, 24)
    struct.pack_into('<IIQQQQIIQQ', data, 320, 0, 3, 0, 0, len(data), len(strings), 0, 0, 1, 0)
    struct.pack_into('<IIQQQQIIQQ', data, 384, 0, 1, 6, 448, 448, 1, 0, 0, 1, 0)
    return bytes(data + strings)


def pe(executable, names):
    # PE32+ with one code section and one section for named exports.
    count = len(names)
    addresses = 1100
    pointers = addresses + count * 4
    ordinals = pointers + count * 4
    start = ordinals + count * 2
    end = start + sum(len(name.encode()) + 1 for name in names)
    data = bytearray((end + 511) & ~511)
    section_size = len(data) - 1024
    data[:2] = b'MZ'
    struct.pack_into('<I', data, 60, 128)
    struct.pack_into('<4sHHIIIHHH', data, 128, b'PE\0\0', 0x8664, 2, 0, 0, 0,
                     240, 2 if executable else 0x2002, 0x20b)
    struct.pack_into('<III', data, 260, 16, 1024, section_size)
    struct.pack_into('<IIII12xI', data, 400, 512, 512, 512, 512, 0x60000020)
    struct.pack_into('<IIII12xI', data, 440, section_size, 1024, section_size, 1024, 0x40000040)
    struct.pack_into('<IIIII', data, 1044, count, count, addresses, pointers, ordinals)
    for i, name in enumerate(sorted(names)):
        struct.pack_into('<I', data, addresses + i * 4, 512)
        struct.pack_into('<I', data, pointers + i * 4, start)
        struct.pack_into('<H', data, ordinals + i * 2, i)
        data[start:start + len(name)] = name.encode()
        start += len(name) + 1
    return bytes(data)


def component(platform, role):
    if role == 'data':
        return b'fixture'
    if role == 'td_notice':
        if platform == 'linux':
            digest = sha(component(platform, 'tdlib'))
            license_text = b'fixture TDLib license\n'
            return (f'libtdjson.so SHA256 {digest}\n'
                    f'TDLib https://github.com/tdlib/td/tree/{vc.TDLIB_REVISION}\n'
                    f'LICENSE_1_0.txt SHA256 {sha(license_text)}\n\n[TDLib]\n').encode() + license_text
        if platform == 'windows':
            digest = sha(component(platform, 'tdlib'))
            return (f'tdjson.dll SHA256 {digest}\n'
                    f'TDLib https://github.com/tdlib/td/tree/{vc.TDLIB_REVISION}\n'
                    f'Dependencies https://github.com/microsoft/vcpkg/tree/{HEAD}\n'
                    '\n[TDLib]\ntd\n[OpenSSL]\nssl\n[zlib]\nzlib\n').encode()
        return (f'\n[TDLib {vc.TDLIB_REVISION}]\ntd\n[OpenSSL 3.5.10]\nssl\n'
                '[Android NDK 28.2.13676358]\nndk\n[LLVM]\nllvm\n').encode()
    if role == 'manifest':
        return b'\x03\0\x08\0' + 'dev.conest.conest.debug\0'.encode('utf-16le')
    if role == 'dex':
        return b'dex\n035\0'
    if platform == 'android' and role == 'app':
        return b'\x90\xab\xcd\xef' + TAG.encode()
    names = vc.TDLIB if role == 'tdlib' else set()
    if role == 'native':
        names = vc.CORE if platform == 'android' else vc.DESKTOP_CORE
    executable = role in ('runner', 'bridge', 'updater')
    if platform == 'windows' and role != 'app':
        image = pe(executable, names)
    else:
        image = elf(183 if platform == 'android' else 62, executable, names)
    if role == 'app':
        image += TAG.encode()
    if role == 'bridge':
        arch = 'arm64' if platform == 'android' else 'amd64'
        image += f'build\tGOOS={platform}\nbuild\tGOARCH={arch}\n'.encode()
    return image


def package(platform, **overrides):
    prefix = '' if platform == 'android' else f'conest-debug-{vc.PLATFORMS[platform]}/'
    out = BytesIO()
    with zipfile.ZipFile(out, 'w') as archive:
        for path, role in vc.REQUIRED[platform].items():
            data = overrides.get(role, component(platform, role))
            if data is None:
                continue
            name = prefix + path
            info = zipfile.ZipInfo(name.replace('/', '\\') if platform == 'windows' else name)
            info.external_attr = (0o100644 if overrides.get('noexec') else 0o100755) << 16
            archive.writestr(info, data, compress_type=zipfile.ZIP_DEFLATED)
        if 'extra' in overrides:
            archive.writestr(prefix + overrides['extra'], b'other')
    return out.getvalue()


class VerifyCandidateTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        (self.root / 'run.json').write_text(json.dumps(RUN))
        self.records = []
        self.inner = {}
        for i, (platform, target) in enumerate(vc.PLATFORMS.items(), 1):
            name = f'conest-debug-{target}-17'
            payload = name + ('.apk' if platform == 'android' else '.zip')
            raw = self.root / (name + ('-github.zip' if platform == 'linux' else '.github.zip'))
            self.inner[platform] = package(platform)
            with zipfile.ZipFile(raw, 'w') as archive:
                archive.writestr(payload, self.inner[platform])
            self.records.append(dict(
                id=i, name=name, digest='sha256:' + sha(raw.read_bytes()),
                size_in_bytes=raw.stat().st_size, expired=False,
                workflow_run=dict(id=221, head_sha=HEAD, head_branch='fixture')))

    def metadata(self):
        data = json.dumps(dict(total_count=3, artifacts=self.records)).encode()
        (self.root / 'artifacts.json').write_bytes(data)
        return sha(data)

    def test_exact_kit_reports_components_payloads_and_provenance(self):
        digest = self.metadata()
        result = vc.verify(self.root, TAG, digest)
        self.assertEqual(result['protocolId'], TAG + '@' + HEAD)
        self.assertEqual(result['artifactsSha256'], digest)
        self.assertEqual(set(result['packages']), {'android', 'linux', 'windows'})
        for platform, item in result['packages'].items():
            self.assertEqual(item['sha256'], sha(self.inner[platform]))
            self.assertEqual(item['bytes'], len(self.inner[platform]))
            for path, role in vc.REQUIRED[platform].items():
                data = component(platform, role)
                self.assertEqual(item['components'][path], dict(bytes=len(data), sha256=sha(data)))
        self.assertNotIn(str(self.root), json.dumps(result))

    def android_aot(self, image, *, extra=None, omit=None):
        data = BytesIO()
        with zipfile.ZipFile(BytesIO(self.inner['android'])) as src, zipfile.ZipFile(data, 'w') as dst:
            for name in src.namelist():
                if name not in vc.ANDROID_JIT and name != omit:
                    dst.writestr(name, src.read(name))
            dst.writestr(vc.ANDROID_AOT, image)
            if extra:
                dst.writestr(extra, b'unexpected')
        return data.getvalue()

    def test_aot_requires_explicit_mode_and_full_package_proof(self):
        with self.assertRaises(ValueError):
            vc.verify(self.root, TAG, self.metadata(), android_aot=True)
        item, = [r for r in self.records if 'android-arm64' in r['name']]
        raw = self.root / (item['name'] + '.github.zip')
        image = elf(183, False, set()) + TAG.encode()
        with zipfile.ZipFile(raw, 'w') as z:
            z.writestr(item['name'] + '.apk', self.android_aot(image))
        item.update(digest='sha256:' + sha(raw.read_bytes()), size_in_bytes=raw.stat().st_size)
        digest = self.metadata()
        with self.assertRaisesRegex(ValueError, 'Flutter mode'):
            vc.verify(self.root, TAG, digest)
        report = vc.verify(self.root, TAG, digest, android_aot=True)
        components = report['packages']['android']['components']
        self.assertEqual(components[vc.ANDROID_AOT]['sha256'], sha(image))
        self.assertFalse(vc.ANDROID_JIT.intersection(components))

    def test_aot_rejects_mixed_modes_wrong_tag_abi_or_missing_dependencies(self):
        good = elf(183, False, set()) + TAG.encode()
        for data in [
            self.android_aot(elf(62, False, set()) + TAG.encode()),
            self.android_aot(elf(183, False, set()) + TAG[:-1].encode()),
            self.android_aot(component('android', 'app')),
            self.android_aot(good, omit='lib/arm64-v8a/libtdjson.so'),
            *(self.android_aot(good, extra=name) for name in vc.ANDROID_JIT),
        ]:
            with self.assertRaises(ValueError):
                vc.inspect_package(BytesIO(data), 'android', TAG, android_aot=True)

    def test_metadata_digest_build_head_and_run_required(self):
        digest = self.metadata()
        with self.assertRaisesRegex(ValueError, 'metadata digest'):
            vc.verify(self.root, TAG, '0' * 64)
        with self.assertRaisesRegex(ValueError, 'build ID'):
            vc.verify(self.root, TAG[:-1] + 'b', digest)
        for key, value in [('head_sha', 'b' * 40), ('id', 333)]:
            with self.subTest(key=key):
                self.records[0]['workflow_run'][key] = value
                with self.assertRaisesRegex(ValueError, 'run mismatch'):
                    vc.verify(self.root, TAG, self.metadata())
                self.records[0]['workflow_run'][key] = RUN[key]
        (self.root / 'run.json').unlink()
        with self.assertRaisesRegex(ValueError, 'metadata'):
            vc.verify(self.root, TAG, digest)

    def test_refuses_missing_wrong_or_isolated_artifacts(self):
        for key, value in [('digest', 'sha256:' + '0' * 64), ('size_in_bytes', 1),
                           ('name', 'lab-' + self.records[0]['name']), ('expired', True)]:
            with self.subTest(key=key):
                old = self.records[0][key]
                self.records[0][key] = value
                with self.assertRaises(ValueError):
                    vc.verify(self.root, TAG, self.metadata())
                self.records[0][key] = old
        self.records.pop()
        with self.assertRaises(ValueError):
            vc.verify(self.root, TAG, self.metadata())

    def test_incomplete_or_failed_ci_run_cannot_supply_a_kit(self):
        digest = self.metadata()
        for key in ('head_sha', 'run_number', 'repository', 'id'):
            run = RUN.copy()
            del run[key]
            (self.root / 'run.json').write_text(json.dumps(run))
            with self.assertRaises(ValueError):
                vc.verify(self.root, TAG, digest)
        (self.root / 'run.json').write_text(json.dumps(dict(RUN, conclusion='failure')))
        with self.assertRaises(ValueError):
            vc.verify(self.root, TAG, digest)

    def test_external_client_runtime_and_notices_must_ship_together(self):
        for platform in vc.PLATFORMS:
            wrong_arch = 'android' if platform == 'linux' else 'linux'
            for changes in (dict(tdlib=None), dict(td_notice=None),
                            dict(td_notice=component(platform, 'td_notice').rsplit(b'[', 1)[0]),
                            dict(tdlib=component(wrong_arch, 'tdlib'))):
                with self.subTest(platform=platform, changes=list(changes)):
                    with self.assertRaises(ValueError):
                        vc.inspect_package(BytesIO(package(platform, **changes)), platform, TAG)
        for platform in ('linux', 'windows'):
            changed = component(platform, 'tdlib') + b'new build'
            with self.assertRaisesRegex(ValueError, 'stale TDLib notices'):
                vc.inspect_package(BytesIO(package(platform, tdlib=changed)), platform, TAG)

    def test_tdlib_revision_matches_shared_source_and_license_digest(self):
        helper = Path(__file__).resolve().parents[1] / 'build_tdlib.sh'
        pins = re.findall(r'^COMMIT=([a-f0-9]{40})$', helper.read_text(), re.M)
        self.assertEqual(pins, [vc.TDLIB_REVISION])
        for platform in vc.PLATFORMS:
            notice = component(platform, 'td_notice')
            stale = notice.replace(vc.TDLIB_REVISION.encode(), b'0' * 40)
            with self.assertRaisesRegex(ValueError, 'invalid TDLib provenance'):
                vc.inspect_package(BytesIO(package(platform, td_notice=stale)), platform, TAG)
        notice = component('linux', 'td_notice')
        for stale in (notice.rstrip(), notice + b'changed', notice.split(b'[TDLib]\n')[0] + b'[TDLib]\n'):
            with self.assertRaisesRegex(ValueError, 'stale TDLib license'):
                vc.inspect_package(BytesIO(package('linux', td_notice=stale)), 'linux', TAG)

    def test_native_architecture_and_export_tables_are_required(self):
        for platform in vc.PLATFORMS:
            wrong = bytearray(component(platform, 'native'))
            index = 132 if platform == 'windows' else 18
            struct.pack_into('<H', wrong, index, 0x14c)
            # Keep the symbol name in the file but make it undefined or forwarded.
            undefined = bytearray(component(platform, 'native'))
            if platform == 'windows':
                struct.pack_into('<I', undefined, 1100, 1200)
            else:
                struct.pack_into('<H', undefined, 512 + 6, 0)
            for image in [wrong, undefined, b'truncated']:
                with self.subTest(platform=platform, size=len(image)):
                    with self.assertRaises(ValueError):
                        vc.inspect_package(BytesIO(package(platform, native=image)), platform, TAG)

    def test_native_quota_checkpoint_required_even_with_v2_admission(self):
        missing = 'conest_sync_quota_day_v1'
        for platform in vc.PLATFORMS:
            with self.subTest(platform=platform):
                names = (vc.CORE if platform == 'android' else vc.DESKTOP_CORE) - {missing}
                self.assertTrue({'conest_sync_quota_v2', 'conest_sync_quota_permit_v1'} <= names)
                image = (pe(False, names) if platform == 'windows'
                         else elf(183 if platform == 'android' else 62, False, names))
                self.inner[platform] = package(platform, native=image)
                with self.assertRaisesRegex(ValueError, '^missing exports ' + missing + '$'):
                    vc.inspect_package(BytesIO(self.inner[platform]), platform, TAG)
                if platform == 'android':
                    aot = self.android_aot(elf(183, False, set()) + TAG.encode())
                    with self.assertRaisesRegex(ValueError, '^missing exports ' + missing + '$'):
                        vc.inspect_package(BytesIO(aot), platform, TAG, android_aot=True)

    def test_voice_bindings_are_required_for_their_target(self):
        root = Path(__file__).resolve().parents[2]
        dart = (root / 'lib/src/voice_audio_ffi.dart').read_text(encoding='utf-8')
        voice = set(re.findall(r"'(conest_voice_\w+)'", dart))
        desktop_only = 'conest_voice_audio_open_with'
        self.assertIn(desktop_only, voice)
        # Android's recording entry points are stubs, but the Dart constructor
        # still looks up all three before enabling voice calls.
        self.assertIn('conest_voice_message_recording_start', voice)
        for platform in vc.PLATFORMS:
            image = component(platform, 'native')
            expected = voice - {desktop_only} if platform == 'android' else voice
            self.assertEqual(desktop_only.encode() in image, platform != 'android')
            vc._inspect(image, platform, 'native', TAG)
            for name in sorted(expected):
                with self.subTest(platform=platform, missing=name):
                    symbol = name.encode() + b'\0'
                    self.assertIn(symbol, image)
                    broken = image.replace(symbol, b'X' + symbol[1:])
                    with self.assertRaisesRegex(ValueError, 'missing exports ' + name):
                        vc._inspect(broken, platform, 'native', TAG)

    def test_required_runtimes_identity_and_paths(self):
        for platform, changes in [
                ('android', dict(bridge=None)), ('android', dict(extra='lib/x86/libflutter.so')),
                ('android', dict(manifest=b'\x03\0\x08\0dev.conest.conest.debug.transportlab\0')),
                ('linux', dict(tdlib=elf(62, False, {'td_receive'}))),
                ('linux', dict(noexec=True)), ('linux', dict(extra='../escape')),
                ('windows', dict(extra='CONEST_NATIVE.dll')), ('windows', dict(updater=None)),
                ('windows', dict(bridge=pe(True, set()))), ('windows', dict(engine=None))]:
            with self.subTest(platform=platform, roles=tuple(changes)):
                with self.assertRaises(ValueError):
                    vc.inspect_package(BytesIO(package(platform, **changes)), platform, TAG)
        for platform in vc.PLATFORMS:
            with self.assertRaisesRegex(ValueError, 'Flutter build ID'):
                vc.inspect_package(BytesIO(self.inner[platform]), platform, TAG[:-1] + 'b')

    def test_required_symbols_follow_production_adapters(self):
        root = Path(__file__).resolve().parents[2]
        native = {s for f in (root / 'native/conest_native/src').rglob('*.rs')
                  for s in re.findall(r'extern "C" fn (conest_\w+)\(', f.read_text())}
        adapters = {s for f in (root / 'lib/src').rglob('*.dart')
                    for s in re.findall(r"'(conest_\w+_v\d+)'", f.read_text())}
        self.assertFalse(vc.DESKTOP_CORE - native)
        self.assertTrue(adapters)
        self.assertEqual({s for s in vc.CORE if re.search(r'_v\d+$', s)},
                         adapters | {'conest_build_identity_v1'})


if __name__ == '__main__':
    unittest.main()
