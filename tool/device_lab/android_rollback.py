"""Reversible standard Debug lab trial. No command, device or path interface.

The trusted caller supplies the result of android_upgrade.compare and the
independently approved APK and profile digests. The private adapter holds an
exclusive lock for the trial, limits each callback and stream by a deadline,
and rechecks the approved target and immutable inputs at each mutation.
Recovery material stays in that adapter, including after any exception.

A successful round trip proves package identity and profile files, modes and
bytes. Application-level access to the restored data is a separate check.
"""
from contextlib import contextmanager
from dataclasses import InitVar, dataclass, field
import hashlib
import re
from typing import BinaryIO, ContextManager, Protocol

if __package__:
    from . import android_snapshot as snapshot, android_upgrade as upgrade
else:
    import android_snapshot as snapshot
    import android_upgrade as upgrade


class RollbackError(RuntimeError):
    """Fixed diagnostics. Never propagate paths or device output."""


def _require(ok, reason):
    if not ok:
        raise RollbackError(reason)


def _digest(value):
    return type(value) is str and re.fullmatch('[a-f0-9]{64}', value) is not None


def _number(value, minimum=0):
    return type(value) is int and minimum <= value <= 0x7fffffff


@dataclass(frozen=True, repr=False)
class Plan:
    report: InitVar[dict]
    original_sha256: str
    proposed_sha256: str
    user_id: int
    profile_id: str
    signer_sha256: str = field(init=False)
    version_code: int = field(init=False)
    revision_code: int = field(init=False)

    @classmethod
    def from_report(cls, report, *, original_sha256, proposed_sha256, user_id, profile_id):
        return cls(report, original_sha256, proposed_sha256, user_id, profile_id)

    def __post_init__(self, report):
        _require(_number(self.user_id) and _digest(self.profile_id), 'invalid approved profile')
        _require(_digest(self.original_sha256) and _digest(self.proposed_sha256)
                 and self.original_sha256 != self.proposed_sha256, 'invalid APK bindings')
        try:
            _require(report['scope'] == 'standard-debug-apk-metadata'
                     and report['reversible'] is True
                     and report['upgrade']['possible'] is True
                     and report['restore']['possible'] is True, 'not a reversible upgrade')
            old, new = report['original'], report['proposed']
            for apk, digest in ((old, self.original_sha256), (new, self.proposed_sha256)):
                _require(apk['package'] == upgrade.PACKAGE and apk['debuggable'] is True
                         and apk['arm64'] is True and apk['sha256'] == digest
                         and _digest(apk['signerSha256']) and _number(apk['minSdk'], 1)
                         and _number(apk['versionCode'], 1) and _number(apk['revisionCode'])
                         and _number(apk['versionCodeMajor']) and apk['versionCodeMajor'] == 0,
                         'invalid standard Debug APK evidence')
            _require(old['signerSha256'] == new['signerSha256']
                     and old['minSdk'] == new['minSdk']
                     and upgrade._direction(old, new)['possible']
                     and upgrade._direction(new, old)['possible'], 'incompatible APK pair')
            object.__setattr__(self, 'signer_sha256', old['signerSha256'])
            object.__setattr__(self, 'version_code', old['versionCode'])
            object.__setattr__(self, 'revision_code', old['revisionCode'])
        except (KeyError, TypeError):
            raise RollbackError('incomplete APK evidence') from None


@dataclass(frozen=True, repr=False)
class State:
    """Fresh observation. Bind profile_id to the target, user and app UID."""
    profile_id: str
    users: tuple[int, ...]
    current_user: int
    package: str
    apk_sha256: str
    signer_sha256: str
    version_code: int  # Installed long version code, including its high bits.
    revision_code: int
    active: bool
    dedicated: bool


class Adapter(Protocol):
    """Implement privately. Never uninstall, downgrade or discard recovery data."""

    def state(self) -> State: ...

    def backup(self) -> str:
        """Durably retain original APK, plan binding and full tar, return tar SHA-256."""
        ...

    def open_backup(self, sha256: str) -> ContextManager[BinaryIO]:
        """Only the retained, immutable checkpoint for this approved trial."""
        ...

    def snapshot(self) -> ContextManager[BinaryIO]:
        """Independent full live app-root tar. Surface any producer failure on exit."""
        ...

    def replace_apk(self, sha256: str) -> bool: ...
    def restore_data(self, backup_sha256: str) -> bool: ...
    def quiesce(self) -> bool: ...


def _call(callback, *args):
    try:
        return callback(*args)
    except Exception:
        raise RollbackError('adapter operation failed') from None


def _state(plan, adapter, expected=None, *, allow_active_candidate=False):
    state = _call(adapter.state)
    _require(type(state) is State and state.dedicated is True
             and state.profile_id == plan.profile_id and state.package == upgrade.PACKAGE
             and _number(state.current_user) and state.current_user == plan.user_id
             and state.users == (plan.user_id,) and _number(state.users[0]),
             'unapproved user or profile')
    _require(state.apk_sha256 in (plan.original_sha256, plan.proposed_sha256)
             and (expected is None or state.apk_sha256 == expected)
             and state.signer_sha256 == plan.signer_sha256
             and _number(state.version_code) and state.version_code == plan.version_code
             and _number(state.revision_code) and state.revision_code == plan.revision_code,
             'unexpected installed APK')
    _require(state.active is False or (state.active is True and allow_active_candidate
                                      and state.apk_sha256 == plan.proposed_sha256),
             'app not inactive')
    return state


class _HashingStream:
    def __init__(self, stream):
        self.stream = stream
        self.sha = hashlib.sha256()

    def read(self, size):
        data = self.stream.read(size)
        self.sha.update(data)
        return data


def _inspect(adapter, backup=None):
    result = None
    try:
        source = adapter.snapshot() if backup is None else adapter.open_backup(backup)
        with source as stream:
            reader = _HashingStream(stream) if backup is not None else stream
            result = snapshot.inspect_archive(reader)
    except Exception:
        raise RollbackError('profile archive unavailable or invalid') from None
    _require(result is not None and b'' in result._entries, 'full app directory required')
    if backup is not None:
        _require(reader.sha.hexdigest() == backup, 'backup digest mismatch')
    return result


def _replace(adapter, digest):
    _require(_call(adapter.replace_apk, digest) is True, 'APK replacement unconfirmed')


def recover(plan: Plan, adapter: Adapter, backup_sha256: str):
    """Retry a retained checkpoint after interruption. No implicit retries."""
    _require(type(plan) is Plan and _digest(backup_sha256), 'invalid recovery binding')
    observed = _state(plan, adapter, allow_active_candidate=True)
    saved = _inspect(adapter, backup_sha256)
    current = _state(plan, adapter, observed.apk_sha256, allow_active_candidate=True)
    if current.active:
        _require(_call(adapter.quiesce) is True, 'candidate did not stop')
        _state(plan, adapter, plan.proposed_sha256)
    if current.apk_sha256 == plan.proposed_sha256:
        _replace(adapter, plan.original_sha256)
    _state(plan, adapter, plan.original_sha256)
    # A failed or interrupted replacement may have left everything intact.
    # Avoid rewriting a profile that already matches the durable checkpoint.
    live = _inspect(adapter)
    _state(plan, adapter, plan.original_sha256)
    if not snapshot.compare(saved, live)['identical']:
        # A replacement or capture may take a long time. Validate the
        # retained archive again before permitting any profile write.
        del saved, live
        saved = _inspect(adapter, backup_sha256)
        _state(plan, adapter, plan.original_sha256)
        _require(_call(adapter.restore_data, backup_sha256) is True, 'data restoration unconfirmed')
        _state(plan, adapter, plan.original_sha256)
        live = _inspect(adapter)
        _state(plan, adapter, plan.original_sha256)
        _require(snapshot.compare(saved, live)['identical'], 'restored profile mismatch')
    return saved.summary()


@contextmanager
def trial(plan: Plan, adapter: Adapter):
    """Yield the private checkpoint digest only while the proposed APK is installed."""
    _require(type(plan) is Plan, 'invalid upgrade plan')
    _state(plan, adapter, plan.original_sha256)
    backup = _call(adapter.backup)
    _require(_digest(backup), 'invalid backup binding')
    _state(plan, adapter, plan.original_sha256)
    live = _inspect(adapter)
    # Read back the retained archive last, after the independent capture.
    saved = _inspect(adapter, backup)
    _require(snapshot.compare(saved, live)['identical'], 'backup differs from live profile')
    del saved, live
    _state(plan, adapter, plan.original_sha256)
    try:
        # Even a callback that fails can have changed the installed package.
        _replace(adapter, plan.proposed_sha256)
        _state(plan, adapter, plan.proposed_sha256)
        yield backup
    finally:
        recover(plan, adapter, backup)
