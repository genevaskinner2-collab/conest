"""Local Linux native provenance. Loaded by the coordinator's locked runner."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import time

HISTORY = 'test/messenger_controller_shard_10.dart'
ATTACHMENTS = 'test/native_attachment_crypto_test.dart'
# Full qualification must select native-only assertions on the same image
# as the controller probe. Compatibility probes use their own explicit runs.
# A test may require one flag or a tuple of flags for independent backends.
BACKENDS = {
    'test/attachment_block_protocol_test.dart': 'CONEST_REQUIRE_ATTACHMENT_BLOCK_V2',
    'test/ratchet_test.dart': 'CONEST_REQUIRE_NATIVE_RATCHET',
    'test/vault_cipher_test.dart': 'CONEST_VAULT_ACCELERATION',
    'test/storage_test.dart': 'CONEST_VALIDATION_NATIVE',
    'test/saved_deletion_store_test.dart': 'CONEST_SAVED_RECOVERY_NATIVE',
    'test/scheduled_handoff_test.dart': 'CONEST_SCHEDULED_RECOVERY_NATIVE',
    'test/vault_envelope_test.dart': 'CONEST_ENVELOPE_NATIVE',
    'test/group_owner_projection_test.dart': 'CONEST_OWNER_PROJECTION_NATIVE',
    'test/block_schedule_test.dart': 'CONEST_BLOCK_SCHEDULE_NATIVE',
    'test/receipt_core_test.dart': 'CONEST_RECEIPT_NATIVE',
    'test/history_order_test.dart': 'CONEST_HISTORY_ORDER_NATIVE',
    'test/history_service_test.dart': 'CONEST_SERVICE_NATIVE',
    'test/history_window_test.dart': 'CONEST_HISTORY_WINDOW_NATIVE',
    'test/energy_budget_test.dart': 'CONEST_ENERGY_NATIVE',
    'test/route_lifecycle_test.dart': 'CONEST_ROUTE_LIFECYCLE_NATIVE',
    'test/group_file_recovery_test.dart': 'CONEST_GROUP_NATIVE',
    'test/group_schedule_core_test.dart': 'CONEST_SCHEDULE_NATIVE',
    'test/cache_inventory_test.dart': 'CONEST_CACHE_INVENTORY_NATIVE',
    'test/conversation_cache_candidates_test.dart': 'CONEST_CACHE_CANDIDATES_NATIVE',
    'test/conversation_deliveries_test.dart': 'CONEST_CONVERSATION_DELIVERIES_NATIVE',
    'test/conversation_outbox_test.dart': 'CONEST_CONVERSATION_OUTBOX_NATIVE',
    'test/conversation_parked_queue_test.dart': 'CONEST_CONVERSATION_PARKED_NATIVE',
    'test/conversation_read_queue_test.dart': 'CONEST_CONVERSATION_READ_QUEUE_NATIVE',
    'test/conversation_read_rows_test.dart': 'CONEST_CONVERSATION_READ_ROWS_NATIVE',
    'test/conversation_text_retry_test.dart': 'CONEST_CONVERSATION_TEXT_RETRY_NATIVE',
    'test/conversation_ordered_read_test.dart': 'CONEST_CONVERSATION_ORDERED_READ_NATIVE',
    'test/conversation_rewrite_test.dart': 'CONEST_CONVERSATION_REWRITE_NATIVE',
    'test/conversation_restore_test.dart': 'CONEST_CONVERSATION_RESTORE_NATIVE',
    'test/conversation_import_test.dart': 'CONEST_CONVERSATION_IMPORT_NATIVE',
    'test/conversation_direct_test.dart': 'CONEST_CONVERSATION_DIRECT_NATIVE',
    'test/conversation_attachment_offer_test.dart': 'CONEST_CONVERSATION_OFFER_NATIVE',
    'test/automatic_downloads_test.dart': 'CONEST_CONVERSATION_DOWNLOAD_NATIVE',
    'test/conversation_album_test.dart': 'CONEST_CONVERSATION_ALBUM_NATIVE',
    'test/conversation_attachment_cancel_test.dart': 'CONEST_CONVERSATION_ATTACHMENT_CANCEL_NATIVE',
    'test/conversation_attachment_manual_test.dart': 'CONEST_CONVERSATION_ATTACHMENT_MANUAL_NATIVE',
    'test/conversation_attachment_restore_test.dart': 'CONEST_CONVERSATION_ATTACHMENT_RESTORE_NATIVE',
    'test/conversation_attachment_send_test.dart': 'CONEST_CONVERSATION_ATTACHMENT_SEND_NATIVE',
    'test/conversation_attachment_journal_test.dart': 'CONEST_CONVERSATION_ATTACHMENT_JOURNAL_NATIVE',
    'test/conversation_attachment_live_test.dart': 'CONEST_CONVERSATION_ATTACHMENT_LIVE_NATIVE',
    'test/private_path_test.dart': 'CONEST_MESH_PATH_NATIVE',
    'test/radio_sessions_test.dart': 'CONEST_MESH_RADIO_NATIVE',
    'test/conversation_transfer_test.dart': 'CONEST_CONVERSATION_TRANSFERS_NATIVE',
    'test/conversation_notice_window_test.dart': 'CONEST_NOTIFICATION_WINDOW_NATIVE',
    'test/contact_core_test.dart': 'CONEST_CONTACT_NATIVE',
    'test/sync_quota_test.dart': 'CONEST_QUOTA_NATIVE',
    'test/sync_policy_core_test.dart': 'CONEST_SYNC_POLICY_NATIVE',
    'test/settings_core_test.dart': 'CONEST_SETTINGS_NATIVE',
    'test/group_authority_core_test.dart': 'CONEST_AUTHORITY_NATIVE',
    'test/group_departure_test.dart': 'CONEST_DEPARTURE_NATIVE',
    'test/group_signed_accounts_test.dart': 'CONEST_SIGNED_ACCOUNTS_NATIVE',
    'test/forwarding_core_test.dart': 'CONEST_FORWARD_NATIVE',
    'test/holder_plan_test.dart': 'CONEST_HOLDER_NATIVE',
    'test/transfer/file_providers/provider_coordinator_test.dart': (
        'CONEST_PROVIDER_NATIVE',
        'CONEST_PROVIDER_XMPP_NATIVE',
        'CONEST_PROVIDER_ATTEMPT_NATIVE',
        'CONEST_PROVIDER_MAIL_NATIVE',
        'CONEST_PROVIDER_READ_NATIVE',
        'CONEST_PROVIDER_REGISTRATION_NATIVE',
        'CONEST_PROVIDER_RECOVERY_NATIVE',
        'CONEST_PROVIDER_DISPATCH_NATIVE',
        'CONEST_PROVIDER_DISPATCH_AFTER_NATIVE',
        'CONEST_PROVIDER_CLAIM_NATIVE',
        'CONEST_PROVIDER_PAIR_NATIVE',
        'CONEST_PROVIDER_DESTINATIONS_NATIVE',
        'CONEST_PROVIDER_SHARED_PAIR_NATIVE',
        'CONEST_PROVIDER_RESUME_PAIR_NATIVE',
        'CONEST_PROVIDER_SESSION_NATIVE',
    ),
}
NATIVE_TESTS = [ATTACHMENTS, 'test/native_ed25519_test.dart', *BACKENDS]
PROBE = 'M33 loaded library identity'
EXECUTION = 'M33 encrypted page benchmark'
BUILD = ['cargo', 'build', '--frozen', '--release', '-p', 'conest_native',
         '--message-format=json-render-diagnostics']


def digest(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError(f'not a regular input: {path}')
    with path.open('rb') as f:
        return hashlib.file_digest(f, 'sha256').hexdigest()


def source(root, head, *, archive=None):
    def run(*cmd):
        return subprocess.check_output(cmd, cwd=root, text=True).strip()
    if archive is None:
        if run('git', 'rev-parse', 'HEAD') != head or run(
                'git', 'status', '--porcelain', '--untracked-files=all'):
            raise ValueError('candidate revision or working tree changed')
        paths = run('git', 'ls-files', '-z', '--', 'Cargo.toml', 'Cargo.lock', 'native').split('\0')
    else:
        tracked = archive.verify(root, head)
        paths = [p for p in tracked if p.startswith('native/') or p in ('Cargo.toml', 'Cargo.lock')]
    files = {f: digest(root / f) for f in paths if f}
    if not {'Cargo.toml', 'Cargo.lock', 'native/conest_native/Cargo.toml'} <= files.keys():
        raise ValueError('missing workspace inputs')
    flags = {k: v for k, v in os.environ.items() if k.startswith(
        ('CARGO_PROFILE_', 'CARGO_TARGET_', 'CARGO_BUILD_', 'RUSTFLAGS',
         'CARGO_ENCODED_RUSTFLAGS', 'RUSTUP_TOOLCHAIN')) or k in
        ('CC', 'CXX', 'CFLAGS', 'CXXFLAGS', 'LDFLAGS', 'CARGO_INCREMENTAL')}
    if any(os.getenv(k) for k in ('RUSTC_WRAPPER', 'RUSTC_WORKSPACE_WRAPPER',
                                   'RUSTC', 'LD_PRELOAD', 'RUSTC_BOOTSTRAP')):
        raise ValueError('unexpected build or loader override')
    for base in [root, *root.parents, Path(os.getenv('CARGO_HOME', Path.home()/'.cargo'))]:
        for name in ('config', 'config.toml'):
            file = base / '.cargo' / name if base in (root, *root.parents) else base / name
            if file.exists():
                files[str(file)] = digest(file)
    return dict(head=head, files=files, flags=flags, command=BUILD,
                rustc=run('rustc', '-Vv'), cargo=run('cargo', '-Vv'))


def identity(inputs):
    return hashlib.sha256(json.dumps(inputs, sort_keys=True).encode()).hexdigest()


def build(root, head, deadline, run, *, archive=None):
    inputs = source(root, head, archive=archive)
    stamp = identity(inputs)
    env = dict(os.environ, CONEST_BUILD_ID=stamp)
    log = run / 'cargo.jsonl'
    with log.open('w') as stream, (run / 'cargo.log').open('w') as errors:
        subprocess.run(BUILD, cwd=root, env=env, stdout=stream, stderr=errors,
                       check=True, timeout=max(0, deadline - time.monotonic()))
    libs = []
    with log.open() as stream:
        for line in stream:
            event = json.loads(line)
            if (event['reason'] == 'compiler-artifact' and
                    event['target']['name'] == 'conest_native' and
                    'cdylib' in event['target']['crate_types']):
                libs.extend(Path(p) for p in event['filenames'] if p.endswith('/libconest_native.so'))
    if len(libs) != 1:
        raise ValueError('missing or ambiguous native output')
    lib = libs[0]
    proof = dict(inputs=inputs, stamp=stamp, path=str(lib), sha256=digest(lib))
    verify(root, head, proof, archive=archive)
    return lib, proof


def verify(root, head, proof, *, archive=None):
    inputs = source(root, head, archive=archive)
    if proof['inputs'] != inputs or proof['stamp'] != identity(inputs):
        raise ValueError('candidate input mismatch')
    if digest(Path(proof['path'])) != proof['sha256']:
        raise ValueError('candidate native library changed')


def partition(paths, mode, native):
    if not {native, HISTORY, ATTACHMENTS} <= set(paths):
        raise ValueError('missing native or M33 tests')
    if len(set(paths)) != len(paths):
        raise ValueError('duplicate test file')
    if mode == 'full':
        backed = [native, HISTORY, *NATIVE_TESTS]
        if not set(backed) <= set(paths):
            raise ValueError('incomplete native test set')
        return {'ordinary': [p for p in paths if p not in backed], 'native': backed}
    return {mode: [HISTORY]}


def phase_environment(phase, paths):
    if phase != 'native':
        return {}
    flags = {flag: '1' for path, required in BACKENDS.items() if path in paths
             for flag in ((required,) if isinstance(required, str) else required)}
    if 'CONEST_CONTACT_NATIVE' in flags:
        flags['CONEST_CONTACT_LINK_NATIVE'] = '1'
        flags['CONEST_CONTACT_HELD_NATIVE'] = '1'
        flags['CONEST_CONTACT_SPACE_NATIVE'] = '1'
        flags['CONEST_CONTACT_ROSTER_NATIVE'] = '1'
        flags['CONEST_CONTACT_ADMISSION_NATIVE'] = '1'
    if 'CONEST_HISTORY_WINDOW_NATIVE' in flags:
        flags['CONEST_HISTORY_DIGEST_NATIVE'] = '1'
    if 'CONEST_SYNC_POLICY_NATIVE' in flags:
        flags['CONEST_SYNC_PACING_NATIVE'] = '1'
    if 'CONEST_REQUIRE_ATTACHMENT_BLOCK_V2' in flags:
        flags['CONEST_REQUIRE_ATTACHMENT_OWNED_OUTPUT'] = '1'
    return flags


def check_probe(events):
    probes = {}
    missing = {PROBE, EXECUTION}
    with events.open() as stream:
        for line in stream:
            item = json.loads(line)
            if item['type'] == 'testStart':
                name = item['test']['name']
                for label in missing:
                    if name == label or name.endswith(' ' + label):
                        probes[item['test']['id']] = label
            if (item['type'] == 'testDone' and item['testID'] in probes and
                    not item['skipped'] and not item['hidden'] and item['result'] == 'success'):
                missing.discard(probes[item['testID']])
    if missing:
        raise ValueError('no successful in-process proof for ' + ', '.join(sorted(missing)))
