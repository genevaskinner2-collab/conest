"""Read-only comparison of two local, standalone Conest Debug APKs.

Supply independent SHA-256 digests of the APK files, not their outer archives.
Exit 0 only for distinct packages compatible in both replacement directions.
This checks APK metadata. Device policy, the installed profile, app data and
the ability to reopen a migrated vault still require separate qualification.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess


PACKAGE = 'dev.conest.conest.debug'
MAX_APK = 512 * 1024**2
HEX = r'[0-9a-fA-F]{64}'


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def _run(*command):
    try:
        result = subprocess.run(
            command, check=True, stdin=subprocess.DEVNULL, capture_output=True,
            encoding='utf-8', timeout=60, env={**os.environ, 'LC_ALL': 'C'},
        )
    except (OSError, UnicodeError, subprocess.SubprocessError) as error:
        # Never pass through paths, certificate subjects or tool diagnostics.
        raise ValueError(f'{command[0]} inspection failed') from error
    return result.stdout


def _one(pattern, text, label):
    values = re.findall(pattern, text, re.MULTILINE)
    require(len(values) == 1, f'missing or ambiguous {label}')
    return values[0]


def _signer(report):
    require(report.splitlines().count('Verifies') == 1 and
            _one(r'^Number of signers: (\d+)$', report, 'signer count') == '1',
            'expected a single verified signer')
    schemes = re.findall(r'^Verified using (\S+) scheme .*: true$', report, re.MULTILINE)
    require('v2' in schemes and set(schemes) <= {'v1', 'v2', 'v3'},
            'unverified or rotated signing scheme')
    # Build Tools 37 uses scheme labels. Earlier releases use signer numbers.
    label, digest = _one(r'^(.+) certificate SHA-256 digest: (\S+)$', report, 'certificate')
    expected = 'V3.0 Signer:' if 'v3' in schemes else 'V2 Signer:'
    require(label in ('Signer #1', expected) and re.fullmatch(HEX, digest),
            'unknown signer or certificate digest')
    return digest.lower(), 'v3' in schemes


def _certificate(path):
    command = ('apksigner', 'verify', '--verbose', '--print-certs')
    digest, v3 = _signer(_run(*command, '-Werr', path))
    if v3:
        # A rotated key may differ from the v2 identity on Android 7/8. The
        # complete verification above treats all warnings as fatal. Limiting
        # the SDK here can itself warn about the higher v3 scheme.
        old, unexpected_v3 = _signer(_run(*command, '--max-sdk-version', '27', path))
        require(not unexpected_v3 and old == digest, 'signer differs across Android versions')
    return digest


def _number(tree, attribute, optional=False):
    # Badging omits versionCodeMajor and revisionCode on current build tools.
    prefix = rf'^ +A: android:{attribute}(?=[(=])'
    fields = re.findall(prefix + r'.*$', tree, re.MULTILINE)
    if optional and not fields:
        return 0
    require(len(fields) == 1, f'missing or ambiguous {attribute}')
    match = re.search(r'\(0x[0-9a-f]+\)=\(type 0x10\)(0x[0-9a-f]+)$', fields[0])
    require(match is not None, f'invalid {attribute}')
    number = int(match[1], 16)
    require(0 <= number <= 0x7fffffff, f'unsupported {attribute}')
    return number


def _manifest(badging, tree):
    package, code = _one(r"^package: name='([\w.]+)' versionCode='(\d+)'",
                         badging, 'package and version')
    require(_one(r'^ +A: package="([\w.]+)"', tree, 'manifest package') == package,
            'inconsistent package identity')
    version = _number(tree, 'versionCode')
    require(version > 0 and str(version) == code, 'inconsistent version code')
    require(not re.search(r'^ +A: (?:split|android:(?:sharedUserId|isSplitRequired|'
                          r'isFeatureSplit|testOnly))[(=]', tree, re.MULTILINE),
            'unsupported split, test-only or shared identity APK')
    debug = 'application-debuggable' in badging.splitlines()
    require(debug == bool(re.search(
        r'^ +A: android:debuggable\(0x[0-9a-f]+\)=\(type 0x12\)0xffffffff$',
        tree, re.MULTILINE)), 'inconsistent debug flag')
    abis = _one(r'^native-code: (.+)$', badging, 'native ABIs')
    minimum = int(_one(r"^sdkVersion:'(\d+)'$", badging, 'minimum SDK'))
    require(minimum > 0, 'invalid minimum SDK')
    return dict(package=package, debuggable=debug, versionCode=version,
                versionCodeMajor=_number(tree, 'versionCodeMajor', optional=True),
                revisionCode=_number(tree, 'revisionCode', optional=True),
                minSdk=minimum, arm64="'arm64-v8a'" in abis.split())


def _stamp(path):
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and 0 < info.st_size <= MAX_APK,
            'expected a regular APK within the package size limit')
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def _inspect(path, expected):
    require(re.fullmatch(HEX, expected), 'expected an independent APK SHA-256')
    path = Path(path).absolute()
    before = _stamp(path)
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(chunk)
    require(digest.hexdigest() == expected.lower(), 'APK digest mismatch')
    signer = _certificate(path)
    metadata = _manifest(_run('aapt', 'dump', 'badging', path),
                         _run('aapt', 'dump', 'xmltree', path, 'AndroidManifest.xml'))
    require(_stamp(path) == before, 'APK changed during inspection')
    return dict(**metadata, sha256=digest.hexdigest(), signerSha256=signer)


def _direction(current, incoming):
    def rank(apk):
        return apk['versionCode'], apk['revisionCode']

    if rank(incoming) < rank(current):
        return dict(possible=False, reason='downgrade requires an explicit request and device verification')
    return dict(possible=True, reason='higher version' if rank(incoming) > rank(current)
                else 'same version replacement')


def compare(original, proposed, original_sha256, proposed_sha256):
    report = dict(scope='standard-debug-apk-metadata', deviceVerified=False,
                  dataRestoreVerified=False)
    problems = []
    for role, path, digest in [('original', original, original_sha256),
                               ('proposed', proposed, proposed_sha256)]:
        try:
            apk = report[role] = _inspect(path, digest)
        except (ValueError, OSError) as error:
            reason = str(error) if isinstance(error, ValueError) else 'APK unavailable'
            problems.append(f'{role}: {reason}')
            continue
        if apk['package'] != PACKAGE or not apk['debuggable'] or not apk['arm64']:
            problems.append(f'{role}: expected standard arm64 Debug package')
        if apk['versionCodeMajor']:
            problems.append(f'{role}: versionCodeMajor needs platform-specific review')
    if not problems:
        first, second = report['original'], report['proposed']
        if first['signerSha256'] != second['signerSha256']:
            problems.append('signing certificates differ')
        if first['minSdk'] != second['minSdk']:
            problems.append('minimum SDK changed, device support unknown')
        if first['sha256'] == second['sha256']:
            problems.append('identical APKs cannot qualify a replacement')
    if problems:
        report['upgrade'] = report['restore'] = dict(possible=False, reason='; '.join(problems))
    else:
        report['upgrade'] = _direction(first, second)
        report['restore'] = _direction(second, first)
    report['reversible'] = report['upgrade']['possible'] and report['restore']['possible']
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('original', type=Path)
    parser.add_argument('proposed', type=Path)
    parser.add_argument('--original-sha256', required=True)
    parser.add_argument('--proposed-sha256', required=True)
    report = compare(**vars(parser.parse_args()))
    print(json.dumps(report, sort_keys=True, indent=2))
    return 0 if report['reversible'] else 1


if __name__ == '__main__':
    raise SystemExit(main())
