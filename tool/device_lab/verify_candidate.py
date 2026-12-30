"""Inspect a standard Debug artifacts kit offline without loading its code.

python3 tool/device_lab/verify_candidate.py KIT --build-id debug-N-SHA \
    --artifacts-sha256 HEX

KIT holds GitHub REST run.json, artifacts.json and the three original
NAME.github.zip (or NAME-github.zip) downloads. Supply the trusted SHA-256
of artifacts.json and expected Debug tag independently of the kit. The JSON
report covers packaging only. Debug CI embeds the tag in Flutter, while
the Rust build identity stamp is reserved for offline native qualification.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import stat
import struct
import zipfile
import zlib


REPOSITORY = 'glitch-228/conest'
PLATFORMS = {'android': 'android-arm64', 'linux': 'linux-x64', 'windows': 'windows-x64'}
MAX_PACKAGE = 512 * 1024**2
MAX_MEMBER = 192 * 1024**2
MAX_EXPANDED = 1024**3

# Keep these in sync with the production Dart adapters. Older libraries can
# trigger compatibility fallbacks and invalidate native performance evidence.
CORE = {'conest_' + name for name in """
    build_identity_v1 tor_send_frame_v1 vault_envelope_v1 vault_validation_v1 vault_append_rows_v1 vault_append_rows_v2 saved_recovery_v1 saved_supplement_v1 saved_creation_v1 saved_revision_v1
    scheduled_recovery_v1 scheduled_action_v1 scheduled_window_v1 cache_candidates_v1 cache_inventory_v1 cache_retention_v1 cache_startup_v1 energy_plan_v1 cold_deadline_v1 cold_route_v1 poll_cadence_v1 relay_timing_v1 relay_watch_v1 relay_retry_v1 route_retry_ms_v1 route_sample_us_v1 delivery_routes_v1 relay_preference_v1 relay_refusal_v1 probe_order_v1 relay_aliases_v1 delivery_pass_v1 adapter_pass_v1 delivery_paths_v1 route_evidence_new_v1 route_evidence_free_v1 route_evidence_v1 route_evidence_v2 transport_order_v1 path_feedback_v1 content_routes_v1 transport_plan_v1 block_schedule_v1 block_schedule_v2 block_backup_v1 block_feedback_v1
    block_choice_v1 block_hedge_v1 block_route_v1 block_route_v2 block_relay_v1 cable_probe_v1 cable_endpoint_v1 cable_outcome_v1 cable_recovery_v1 cable_hints_v1 cable_admit_v1 cable_proof_v1 cable_change_v1 cable_file_v1 cable_contact_file_v1
    conversation_search_v1 conversation_preview_v1 conversation_attachment_preview_v1 conversation_preview_request_v1 conversation_append_v1 conversation_compose_v1 notification_action_v1 discord_directory_v1 discord_http_open_v1 discord_http_call_v1 discord_http_close_v1 discord_export_v1 telegram_message_update_v1 telegram_deletions_v1 telegram_positions_v1 telegram_retry_v1 telegram_failed_row_v1 telegram_download_budget_v1 telegram_directory_v1 telegram_history_v1 telegram_history_page_v1 telegram_dialogs_v1 telegram_dialog_filter_v1 telegram_delivery_v1 telegram_waveform_v1 telegram_unread_v1 telegram_unread_context_v1 telegram_recovery_v1 telegram_sessions_v1 telegram_draft_resume_v1 telegram_inbox_v1 telegram_invites_v1 telegram_invite_review_v1 telegram_bridge_v1 telegram_bridge_batches_v1 telegram_rules_v1 telegram_photo_v1 telegram_photo_album_v1 telegram_notices_v1 telegram_search_v1 telegram_members_v1 telegram_invite_limit_v1 telegram_video_v1 telegram_outbox_v1 telegram_posting_v2 telegram_reviewed_group_v1 telegram_schedule_action_v1 telegram_poll_v1 telegram_poll_create_v1 telegram_context_v1 telegram_date_context_v1 telegram_history_media_v1 telegram_history_media_v2 telegram_history_media_v3 telegram_spoilers_v1 telegram_spoiler_create_v1 telegram_files_new_v1 telegram_files_replace_v1 telegram_files_lookup_v1 telegram_files_free_v1 telegram_schedule_v1 telegram_eviction_v1 telegram_content_v1 telegram_cursor_v1 telegram_activity_v1 telegram_reactions_v1 telegram_document_v1 telegram_view_suffix_v1 telegram_audio_v1 telegram_discussion_v1
    conversation_control_v1 conversation_restore_v1 conversation_import_v1 conversation_direct_v1 conversation_offer_v1 conversation_offer_row_v1 conversation_attachment_cancel_v1 conversation_attachment_manual_v1 conversation_attachment_restore_v1 conversation_attachment_send_v1 conversation_attachment_journal_v1 conversation_attachment_live_v1 conversation_download_v1 conversation_album_v1 conversation_transfer_v1 conversation_transfer_row_v1 conversation_text_retry_v1 conversation_text_due_v1 conversation_ordered_read_v1 conversation_rewrite_v1 conversation_read_queue_v1 conversation_read_rows_v1 conversation_parked_v1 conversation_outbox_v1 conversation_deliveries_v1 conversation_delivery_v1 conversation_transition_v1 conversation_aggregate_v1 conversation_admit_receipt_v1 conversation_receipt_scope_v1 conversation_route_trace_v1 conversation_overlap_cost_v1 conversation_ingress_v1 conversation_inbound_v1 conversation_call_v1 conversation_batch_v1 conversation_save_v1 conversation_edit_v1 conversation_reaction_v1 plain_matrix_v1 conversation_json_v1 lobby_json_v1 lobby_accept_v1 group_projection_v1 group_inventory_v1 group_notice_v1 quiet_hours_v1 notification_v1 notification_tail_v1 notification_tail_v2 chat_preferences_v1 folder_action_v1 folder_members_v1
    history_digest_v1 history_read_v1 history_read_boundary_v1 history_write_v1 history_order_v1 history_timeline_v1 history_ties_v1 history_service_v1 history_step_v1 history_window_v1 history_wait_v1 history_backlog_v1 history_metadata_v1 history_inbound_v1 history_progress_v1 history_late_v1 history_cursor_v1 history_restore_v1 history_clock_v1 history_control_v1 history_join_v1 history_row_v1 direct_deletion_v1 seen_observation_v1
    contact_cursor_v1 contact_held_v1 contact_inbox_space_v1 contact_link_v1 contact_lifecycle_v1 contact_notice_v1 contact_receipt_v1 contact_source_v1
    contact_page_v1 contact_page_v2 contact_projection_v1 contact_withdrawals_v1 contact_invitation_v1 contact_exchange_v1 contact_exchange_fields_v1 contact_route_v1 contact_route_edit_v1 contact_refusal_time_v1 contact_heartbeat_v1 contact_presence_v1 contact_clock_v1 contact_cold_update_v1 contact_cold_route_v1 contact_link_status_v1 contact_link_report_v1 contact_refresh_v1 contact_profile_v1 contact_profile_batch_v1 contact_profile_window_v1 contact_pending_requests_v1 contact_roster_v1 contact_turn_v1 contact_wake_v1 contact_first_wake_v1 sibling_protocols_v1 sibling_protocols_v2
    settings_merge_v1 settings_next_v1 settings_projection_v1 sync_pace_v1 sync_quota_permit_v1
    sync_accounting_merge_v1 sync_quota_settle_v1 sync_accounting_recover_v1 sync_quota_v1 sync_quota_v2 sync_quota_day_v1 sync_quota_pull_v1 sync_quota_pull_v2 sync_resources_v1 sync_scope_v1 sync_preferences_v1 sync_queue_v1 sync_linked_receipt_v1 sync_queue_retire_v1 sync_queue_received_v1 sync_queue_slot_v1 sync_file_recovery_v1 sync_file_scope_v1 sync_categories_v1 sync_consent_v1
    receipt_next_v1 receipt_retry_v1 receipt_settle_v1 text_retry_v1 duplicate_receipt_v1 parked_admission_v1 membership_retry_v1 group_access_v1 group_leave_ticket_v1 membership_change_v1 read_through_v1 forward_batch_v1 forward_order_v1 holder_plan_v1 mesh_quota_change_v1 mesh_budget_v1 mesh_forward_v1 mesh_forward_frame_v1 mesh_owner_v1 mesh_reach_v1 mesh_radio_session_v1 mesh_private_path_v1 mesh_turn_v1 mesh_turn_v2 mesh_window_v1 mesh_bytes_v1 mesh_layout_v1 mesh_bindings_v1 mesh_bindings_v2 mesh_bindings_v3 mesh_gateway_v1 mesh_retire_v1 mesh_withdraw_v1 mesh_ingress_v1 mesh_peer_v1 mesh_session_v1 provider_claim_v1 provider_registration_v1
    provider_plan_v1 provider_prefix_v1 provider_mail_v1 provider_session_v1 provider_attempt_v1 provider_xmpp_v1 provider_read_v1 provider_mutation_us_v1 provider_pair_v1 provider_resume_pair_v1 provider_pair_v2 provider_retry_v1 provider_dispatch_v1 provider_dispatch_v2 provider_resume_v1 provider_destinations_v1 provider_recovery_v1 group_recipient_v1 group_recipient_identity_v1 group_owner_projection_v1 group_schedule_v1
    group_admin_v1 group_deputy_v1 group_deputy_change_v1 group_device_admission_v1 group_delivery_v1 group_pending_envelopes_v1 group_sibling_replay_v1 group_missing_checkpoints_v1 group_resolution_v1 group_effective_heads_v1 group_mutations_v1 group_effective_rows_v1 group_epoch_v1 group_departure_v1 group_signed_accounts_v1 group_account_change_v1 group_merge_account_v1 group_merge_devices_v1
    transfer_piece_v1 transfer_coverage_v1 transfer_progress_v1 transfer_offer_v1 transfer_block_bytes_v1 transfer_window_v1 transfer_sources_v1 transfer_checkpoint_us_v1
    attachment_block_apply_v2 attachment_source_release_v2 attachment_source_reserve_v2
    attachment_verified_source_v1 attachment_verified_prepare_v1 attachment_verified_read_v1
    sealed_output_apply_v1 sealed_output_release_v1 sealed_output_reserve_v1
    sealed_output_take_v1 iroh_send_v3 iroh_start_v2 matrix_call matrix_next_event matrix_accounts_v1
    tor_call tor_next_event ratchet_call string_free last_error
    voice_audio_open voice_audio_set_muted voice_audio_set_noise_suppression
    voice_audio_set_network_congested voice_audio_is_healthy voice_audio_next_packet
    voice_audio_push_packet voice_audio_set_participant voice_audio_push_participant_packet
    voice_audio_participant_level voice_audio_close voice_audio_output_devices
    voice_audio_set_output_device voice_message_recording_start
    voice_message_recording_stop voice_message_recording_cancel
""".split()}
# Older libraries can omit these settings and stats. Current qualification
# builds ship them on all targets except for desktop-only open_with.
CORE.update('conest_voice_audio_' + name for name in """
    stats input_devices set_input_device tune input_level set_participant_volume
""".split())
DESKTOP_CORE = CORE | {'conest_voice_audio_open_with'}
TDLIB = {'td_create_client_id', 'td_send', 'td_receive', 'td_execute'}
# The verifier can travel alone with a kit. Its test checks this pin against
# the shared Android, Linux and Windows build input in tool/build_tdlib.sh.
TDLIB_REVISION = '4c6377aa7386c39217878a9a56d581922ad37ca4'

DESKTOP = {'data/icudtl.dat': 'data', 'data/flutter_assets/AssetManifest.bin': 'data'}
REQUIRED = {
    'android': {
        'AndroidManifest.xml': 'manifest', 'classes.dex': 'dex',
        'assets/flutter_assets/AssetManifest.bin': 'data',
        'assets/flutter_assets/kernel_blob.bin': 'app',
        'assets/flutter_assets/vm_snapshot_data': 'data',
        'assets/flutter_assets/isolate_snapshot_data': 'data',
        'lib/arm64-v8a/libconest_native.so': 'native',
        'lib/arm64-v8a/libflutter.so': 'engine',
        'lib/arm64-v8a/liblyrebird.so': 'bridge',
        'lib/arm64-v8a/libtdjson.so': 'tdlib', 'assets/tdjson-NOTICES.txt': 'td_notice',
    },
    'linux': {
        **DESKTOP, 'conest': 'runner', 'conest_updater': 'updater',
        'lyrebird': 'bridge', 'lib/libapp.so': 'app',
        'lib/libflutter_linux_gtk.so': 'engine', 'lib/libtdjson.so': 'tdlib',
        'lib/libconest_native.so': 'native', 'lib/tdjson-NOTICES.txt': 'td_notice',
    },
    'windows': {
        **DESKTOP, 'conest.exe': 'runner', 'conest_updater.exe': 'updater',
        'lyrebird.exe': 'bridge', 'data/app.so': 'app',
        'flutter_windows.dll': 'engine', 'conest_native.dll': 'native',
        'tdjson.dll': 'tdlib', 'tdjson-NOTICES.txt': 'td_notice',
    },
}


# Android profile builds use AOT code with the same Debug sandbox. Require
# that layout explicitly. Runtime reports establish the actual Flutter mode.
ANDROID_JIT = frozenset(f'assets/flutter_assets/{name}' for name in (
    'kernel_blob.bin', 'vm_snapshot_data', 'isolate_snapshot_data'))
ANDROID_AOT = 'lib/arm64-v8a/libapp.so'


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def _cstring(data, offset, end):
    stop = data.find(b'\0', offset, min(end, offset + 128))
    return data[offset:stop].decode('ascii', 'replace') if stop >= 0 else ''


def _elf(data, machine, executable, exports):
    require(data[:7] == b'\x7fELF\x02\x01\x01', 'expected little-endian ELF64')
    kind, arch, _, entry, ph, sh = struct.unpack_from('<HHIQQQ', data, 16)
    require(arch == machine and kind in ((2, 3) if executable else (3,)),
            'wrong ELF architecture or file type')
    psize, count, ssize, sections = struct.unpack_from('<HHHH', data, 54)
    require(psize == 56 and 0 < count <= 128 and ph + count * psize <= len(data),
            'invalid ELF program headers')
    segments = [struct.unpack_from('<II', data, ph + i * psize) for i in range(count)]
    require(any(t == 1 and flags & 1 for t, flags in segments), 'no ELF executable segment')
    if executable:
        require(entry, 'no ELF entry point')
    else:
        kinds = {t for t, _ in segments}
        require(2 in kinds and 3 not in kinds, 'expected a shared library')
    if not exports:
        return set()

    # Only defined global/weak functions in .dynsym count. Debug strings
    # and unresolved imports cannot satisfy a DynamicLibrary lookup.
    require(ssize == 64 and sh + sections * ssize <= len(data), 'invalid ELF sections')
    rows = [struct.unpack_from('<IIQQQQIIQQ', data, sh + i * ssize) for i in range(sections)]
    symbols, = [s for s in rows if s[1] == 11]
    offset, size, link = symbols[4:7]
    require(symbols[9] == 24 and size % 24 == 0 and size <= 24 * 100000
            and offset + size <= len(data) and link < sections, 'invalid dynamic symbols')
    strings = rows[link]
    start, length = strings[4:6]
    require(strings[1] == 3 and start + length <= len(data), 'invalid ELF string table')
    names = set()
    for pos in range(offset, offset + size, 24):
        name, info, other, section, address = struct.unpack_from('<IBBHQ', data, pos)
        if (info in (0x12, 0x22) and other & 3 in (0, 3) and 0 < section < sections
                and rows[section][2] & 4 and name < length
                and rows[section][3] <= address < rows[section][3] + rows[section][5]):
            names.add(_cstring(data, start + name, start + length))
    return names


def _pe(data, executable, exports):
    require(data[:2] == b'MZ', 'expected PE executable')
    pe, = struct.unpack_from('<I', data, 60)
    magic, machine, count, _, _, _, size, flags, kind = struct.unpack_from(
        '<4sHHIIIHHH', data, pe)
    require(magic == b'PE\0\0' and machine == 0x8664 and kind == 0x20b and flags & 2
            and bool(flags & 0x2000) != executable, 'wrong PE architecture or file type')
    table = pe + 24 + size
    require(size >= 120 and 0 < count <= 96 and table + count * 40 <= len(data),
            'invalid PE sections')
    sections = [struct.unpack_from('<IIII12xI', data, table + i * 40 + 8)
                for i in range(count)]
    require(any(flags & 0x20000000 for *_, flags in sections), 'no PE executable section')
    if not exports:
        return set()

    def locate(rva, length, code=False):
        for _, base, stored, raw, attributes in sections:
            if (base <= rva and rva + length <= base + stored and raw + stored <= len(data)
                    and (not code or attributes & 0x20000000)):
                return raw + rva - base
        raise ValueError('invalid PE export address')

    directories, export, size = struct.unpack_from('<III', data, pe + 24 + 108)
    require(directories and export and size >= 40, 'missing PE exports')
    functions, count, addrs, names, ordinals = struct.unpack_from(
        '<IIIII', data, locate(export, 40) + 20)
    require(0 < count <= 100000 and 0 < functions <= 100000, 'invalid PE export count')
    addresses = locate(addrs, functions * 4)
    pointers = locate(names, count * 4)
    indices = locate(ordinals, count * 2)
    result = set()
    for i in range(count):
        ordinal, = struct.unpack_from('<H', data, indices + i * 2)
        require(ordinal < functions, 'invalid PE ordinal')
        address, = struct.unpack_from('<I', data, addresses + ordinal * 4)
        if export <= address < export + size:  # forwarded export
            continue
        locate(address, 1, code=True)
        name, = struct.unpack_from('<I', data, pointers + i * 4)
        result.add(_cstring(data, locate(name, 1), len(data)))
    return result


def _inspect(data, platform, role, tag):
    if role == 'data':
        return
    if role == 'manifest':
        package = 'dev.conest.conest.debug\0'
        encodings = ('utf-8', 'utf-16le')
        require(data.startswith(b'\x03\0\x08\0')
                and any(package.encode(enc) in data for enc in encodings)
                and not any('dev.conest.conest.debug.transportlab'.encode(enc) in data
                            for enc in encodings),
            'expected standard Android debug manifest')
        return
    if role == 'dex':
        require(data.startswith(b'dex\n'), 'missing Android bytecode')
        return
    executable = role in ('runner', 'updater', 'bridge')
    needed = TDLIB if role == 'tdlib' else set()
    if role == 'native':
        needed = CORE if platform == 'android' else DESKTOP_CORE
    if platform == 'android' and role == 'app':
        require(data.startswith(b'\x90\xab\xcd\xef'), 'expected Dart kernel')
    elif platform == 'windows' and role != 'app':
        found = _pe(data, executable, needed)
    else:
        # Windows Flutter also uses an ELF AOT image for data/app.so.
        found = _elf(data, 183 if platform == 'android' else 62, executable, needed)
    if needed and needed - found:
        raise ValueError('missing exports ' + ', '.join(sorted(needed - found)))
    if role in ('app', 'android_aot'):
        tags = set(re.findall(rb'debug-[0-9]{1,14}-[a-f0-9]{40}', data))
        require(tags == {tag.encode()}, 'missing or conflicting Flutter build ID')
    if role == 'bridge':
        arch = 'arm64' if platform == 'android' else 'amd64'
        for key, value in [('GOARCH', arch), ('GOOS', platform)]:
            targets = re.findall(b'build\t' + key.encode() + rb'=([a-z0-9]+)', data)
            require(set(targets) == {value.encode()}, 'wrong or missing bridge target')


def _td_notice(data, platform):
    source = rb'TDLib https://github\.com/tdlib/td/tree/' + TDLIB_REVISION.encode() + rb'\n'
    if platform == 'linux':
        head = re.match(rb'libtdjson\.so SHA256 ([a-f0-9]{64})\n' + source +
                        rb'LICENSE_1_0\.txt SHA256 ([a-f0-9]{64})\n\n\[TDLib\]\n', data)
        require(head is not None, 'invalid TDLib provenance')
        license_text = data[head.end():]
        require(license_text.strip() and hashlib.sha256(license_text).hexdigest() == head[2].decode(),
                'missing or stale TDLib license')
        return head[1].decode()
    if platform == 'windows':
        head = re.match(rb'tdjson\.dll SHA256 ([a-f0-9]{64})\n' + source +
                        rb'Dependencies https://github\.com/microsoft/vcpkg/tree/[a-f0-9]{40}\n', data)
        require(head is not None, 'invalid TDLib provenance')
        parts = (rb'TDLib', rb'OpenSSL', rb'zlib')
    else:
        parts = (b'TDLib ' + TDLIB_REVISION.encode(), rb'OpenSSL [0-9.]+', rb'Android NDK [0-9.]+', rb'LLVM')
        require(data.startswith(b'\n[' + parts[0] + b']\n'), 'invalid TDLib provenance')
    start = None
    for part in parts:
        marker = re.compile(rb'\n\[' + part + rb'\]\n').search(data, start or 0)
        require(marker and (start is None or data[start:marker.start()].strip()),
                'incomplete TDLib notices')
        start = marker.end()
    require(data[start:].strip(), 'empty TDLib notice')
    return head[1].decode() if platform == 'windows' else None


def inspect_package(stream, platform, tag, *, android_aot=False):
    td_digest = None
    root = '' if platform == 'android' else f'conest-debug-{PLATFORMS[platform]}/'
    required = REQUIRED[platform]
    if platform == 'android' and android_aot:
        required = {name: role for name, role in required.items() if name not in ANDROID_JIT}
        required[ANDROID_AOT] = 'android_aot'
    seen, report = set(), {}
    with zipfile.ZipFile(stream) as archive:
        entries = archive.infolist()
        expanded = sum(i.file_size for i in entries)
        require(len(entries) <= 8192 and expanded <= MAX_EXPANDED, 'oversized package')
        for info in entries:
            path = info.orig_filename.replace('\\', '/')
            if platform != 'windows':
                require(path == info.orig_filename, 'unexpected path separator')
            key = path.rstrip('/').casefold()
            require(path.startswith(root) and key not in seen and ':' not in path
                    and '\0' not in path and all(p not in ('', '.', '..') and not p.endswith((' ', '.'))
                                               for p in path.removesuffix('/').split('/')),
                    'unsafe, duplicate or unexpected package path')
            seen.add(key)
            mode = info.external_attr >> 16
            require(stat.S_IFMT(mode) in (0, stat.S_IFREG, stat.S_IFDIR)
                    and info.file_size <= MAX_MEMBER and not info.flag_bits & 1
                    and info.compress_type in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED),
                    'unsupported package member')
            if path.endswith('/'):
                continue
            name = path.removeprefix(root)
            if platform == 'android':
                require(name not in ANDROID_JIT if android_aot else name != ANDROID_AOT,
                        'unexpected Android Flutter mode')
            if platform == 'android' and name.startswith('lib/'):
                require(name.startswith('lib/arm64-v8a/'), 'unexpected Android ABI')
            with archive.open(info) as source:
                if name not in required:
                    # Consume every member so a failed CRC anywhere rejects the package.
                    while source.read(1024**2):
                        pass
                    continue
                require(info.file_size > 0 and not stat.S_ISDIR(mode), 'empty component')
                role = required[name]
                if platform == 'linux' and role in ('runner', 'bridge', 'updater'):
                    require(mode & stat.S_IXUSR, f'{name} lacks execute permission')
                # Avoid a second full-size allocation during decompression.
                data = bytearray(info.file_size)
                for start in range(0, len(data), 1024**2):
                    chunk = memoryview(data)[start:start + 1024**2]
                    require(source.readinto(chunk) == len(chunk), 'truncated component')
                    del chunk
                if role == 'td_notice':
                    td_digest = _td_notice(data, platform)
                else:
                    _inspect(data, platform, role, tag)
                report[name] = dict(bytes=len(data), sha256=hashlib.sha256(data).hexdigest())
                del data
    missing = required.keys() - report.keys()
    require(not missing, 'missing components ' + ', '.join(sorted(missing)))
    if platform in ('linux', 'windows'):
        library = 'lib/libtdjson.so' if platform == 'linux' else 'tdjson.dll'
        require(td_digest == report[library]['sha256'], 'stale TDLib notices')
    return dict(expanded=expanded, components=report)


def _metadata(path):
    require(not path.is_symlink() and path.is_file() and path.stat().st_size <= 1024**2,
            'missing or invalid CI metadata')
    return path.read_bytes()


def _artifact(folder, item, platform, tag, *, android_aot=False):
    name = item['name']
    choices = [folder / f'{name}{suffix}' for suffix in ('.github.zip', '-github.zip')]
    paths = [p for p in choices if p.exists()]
    require(len(paths) == 1 and paths[0].is_file() and not paths[0].is_symlink(),
            'missing or ambiguous GitHub artifact')
    path = paths[0]
    size = path.stat().st_size
    require(0 < size <= MAX_PACKAGE and size == item['size_in_bytes'], 'artifact size mismatch')
    with path.open('rb') as raw:
        digest = hashlib.file_digest(raw, 'sha256').hexdigest()
        require(item['digest'] == 'sha256:' + digest, 'artifact digest mismatch')
        payload = name + ('.apk' if platform == 'android' else '.zip')
        with zipfile.ZipFile(raw) as wrapper:
            entry, = wrapper.infolist()
            require(entry.orig_filename == payload and entry.compress_type == zipfile.ZIP_STORED
                    and not entry.flag_bits & 1 and not stat.S_ISLNK(entry.external_attr >> 16)
                    and 0 < entry.file_size == entry.compress_size <= MAX_PACKAGE,
                    'unexpected artifact payload')
            with wrapper.open(entry) as source:
                sha = hashlib.file_digest(source, 'sha256').hexdigest()
                source.seek(0)
                details = inspect_package(source, platform, tag, android_aot=android_aot)
    return dict(id=item['id'], artifactSha256=digest, artifactBytes=size,
                name=payload, sha256=sha, bytes=entry.file_size, **details)


def verify(folder, build_id, artifacts_sha256, *, android_aot=False):
    try:
        return _verify(folder, build_id, artifacts_sha256, android_aot=android_aot)
    except (OSError, KeyError, TypeError, RuntimeError, EOFError) as error:
        raise ValueError('missing or unreadable CI input') from error


def _verify(folder, build_id, artifacts_sha256, *, android_aot=False):
    metadata = _metadata(folder / 'artifacts.json')
    require(hashlib.sha256(metadata).hexdigest() == artifacts_sha256, 'metadata digest mismatch')
    run = json.loads(_metadata(folder / 'run.json'))
    records = json.loads(metadata)
    number, head = run['run_number'], run['head_sha']
    require(type(number) is int and number > 0 and type(run['id']) is int and run['id'] > 0
            and re.fullmatch('[a-f0-9]{40}', head) and build_id == f'debug-{number}-{head}',
            'CI build ID mismatch')
    require(run['repository']['full_name'] == run['head_repository']['full_name'] == REPOSITORY
            and run['path'] == '.github/workflows/debug.yml' and run['event'] == 'workflow_dispatch'
            and run['status'] == 'completed' and run['conclusion'] == 'success',
            'expected successful Debug workflow')
    entries = records['artifacts']
    by_name = {item['name']: item for item in entries}
    require(records['total_count'] == len(entries) == len(by_name) == 3
            and len({item['id'] for item in entries}) == 3, 'expected three distinct artifacts')
    packages = {}
    for platform, target in PLATFORMS.items():
        name = f'conest-debug-{target}-{number}'
        require(name in by_name, f'missing standard {platform} artifact')
        item = by_name[name]
        origin = item['workflow_run']
        require(type(item['id']) is int and item['id'] > 0 and item['expired'] is False
                and origin['id'] == run['id'] and origin['head_sha'] == head
                and origin['head_branch'] == run['head_branch'], 'artifact run mismatch')
        try:
            packages[platform] = _artifact(folder, item, platform, build_id,
                                           android_aot=android_aot)
        except (ValueError, struct.error, zipfile.BadZipFile, zlib.error) as error:
            raise ValueError(f'{platform} package rejected: {error}') from error
    return dict(scope='debug-packaging', buildId=build_id, protocolId=f'{build_id}@{head}',
                run=run['id'], head=head, artifactsSha256=artifacts_sha256, packages=packages)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kit', type=Path)
    parser.add_argument('--build-id', required=True)
    parser.add_argument('--artifacts-sha256', required=True)
    parser.add_argument('--android-aot', action='store_true',
                        help='Require an Android AOT image for a profile-mode Debug run')
    args = parser.parse_args()
    try:
        report = verify(args.kit, args.build_id, args.artifacts_sha256,
                        android_aot=args.android_aot)
    except ValueError as error:
        parser.error(str(error))
    print(json.dumps(report, sort_keys=True, indent=2))


if __name__ == '__main__':
    main()
