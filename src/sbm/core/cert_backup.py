"""Private CertMagic snapshots and narrowly scoped replacements.

The caller holds manager.lock, verifies TLS material and journals the backup
ID before quiescing the runtime and changing files. No service calls here.
"""
import functools
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import stat
import tempfile
import time

from .cert_watch import ISSUERS
from .storage import sync_directory


ID = re.compile(r'[0-9]{19}-[0-9a-f]{12}')
_TREES = ('acme', 'certificates')
_LIMIT = 4 * 1024 * 1024


class _Invalid(ValueError):
    pass


def _require(ok, message='证书资料路径、类型或权限异常，已拒绝操作'):
    if not ok:
        raise _Invalid(message)


def _sanitized(func):
    @functools.wraps(func)
    def wrapped(*args, **kwargs):
        try:
            return func(*args, **kwargs)
        except _Invalid:
            raise
        except (OSError, ValueError, TypeError, AttributeError, KeyError, RuntimeError):
            raise ValueError('无法处理证书备份，请核对资料、权限与磁盘空间') from None
    return wrapped


def _scope(provider):
    issuer = ISSUERS[provider['provider']][0]
    domains = provider['domain']
    _require(isinstance(domains, list) and len(domains) == 1)
    host = domains[0].lower()
    _require(re.fullmatch(r'[a-z0-9-]+(?:\.[a-z0-9-]+)+', host))
    email = provider['email'].strip().lower()
    _require(re.fullmatch(r'[^\s/@]+@[^\s/@]+\.[^\s/@]+', email))
    # Same CertMagic path normalization as cert_watch.account_check.
    name = email.replace('+', '_plus_').replace('*', 'wildcard_').replace(':', '-')
    name = re.sub('[^a-z0-9_@.-]', '', name).replace('..', '')
    identity = hashlib.sha256(json.dumps([issuer, host, email]).encode()).hexdigest()
    return identity, Path('certificates', issuer, host), Path('acme', issuer, 'users', name)


def _directory(path, *, create=False, private=False, optional=False):
    """Never follow a symlink, including one in an ancestor."""
    _require(path.is_absolute() and '..' not in path.parts and len(path.parts) > 1)
    uid = os.geteuid()
    for part in (*reversed(path.parents), path):
        try:
            meta = part.lstat()
        except FileNotFoundError:
            if not create:
                if optional:
                    return False
                raise
            part.mkdir(mode=0o700)
            sync_directory(part.parent)
            meta = part.lstat()
        _require(stat.S_ISDIR(meta.st_mode))
        if part == path:
            _require(meta.st_uid == uid and not meta.st_mode & 0o022)
            if private:
                _require(stat.S_IMODE(meta.st_mode) == 0o700)
        else:
            _require(meta.st_uid in (0, uid) and
                     (not meta.st_mode & 0o022 or meta.st_uid == 0 and meta.st_mode & stat.S_ISVTX))
    return True


def _read(path, private=False):
    info = path.lstat()
    _require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_uid == os.geteuid()
             and not info.st_mode & 0o7022 and info.st_size <= _LIMIT)
    if private:
        _require(stat.S_IMODE(info.st_mode) == 0o600)
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as f:
        _require(os.path.samestat(info, os.fstat(f.fileno())))
        data = f.read(_LIMIT + 1)
        after = os.fstat(f.fileno())
        _require(len(data) == info.st_size and after.st_ctime_ns == info.st_ctime_ns)
    return data


def _collect(cache, private=False):
    """Capture bounded byte values, not paths that might change after checking."""
    _directory(cache, private=private)
    pending = [cache / tree for tree in _TREES if os.path.lexists(cache / tree)]
    files, total, count = {}, 0, 0
    while pending:
        folder = pending.pop()
        _directory(folder, private=private)
        for path in folder.iterdir():
            count += 1
            relative = path.relative_to(cache)
            _require(count <= 4096 and len(relative.parts) <= 16, '证书缓存条目过多或层级异常')
            if stat.S_ISDIR(path.lstat().st_mode):
                pending.append(path)
            else:
                files[relative] = _read(path, private)
                total += len(files[relative])
                _require(total <= 32 * 1024 * 1024, '证书缓存过大，请人工核查')
    return files


def _hash(files):
    inventory = {str(path): hashlib.sha256(data).hexdigest() for path, data in files.items()}
    return hashlib.sha256(json.dumps(inventory, sort_keys=True).encode()).hexdigest()


@_sanitized
def digest(cache):
    return _hash(_collect(cache))


def _write(path, data):
    _directory(path.parent, create=True)
    if os.path.lexists(path):
        _read(path)
    fd, name = tempfile.mkstemp(prefix='.sbm-', dir=path.parent)
    try:
        with os.fdopen(fd, 'wb') as f:
            os.fchmod(fd, 0o600)
            f.write(data)
            f.flush()
            os.fsync(fd)
        os.replace(name, path)
        sync_directory(path.parent)
    finally:
        Path(name).unlink(missing_ok=True)


def _metadata(identifier, provider, files):
    return {'format': 1, 'id': identifier, 'scope': _scope(provider)[0], 'sha256': _hash(files)}


@_sanitized
def snapshot(cache, provider, base):
    """Publish by renaming the fully synced, verified staging directory."""
    _require(cache != base and cache not in base.parents and base not in cache.parents)
    _directory(base, create=True, private=True)
    files = _collect(cache)
    identifier = f'{time.time_ns():019d}-' + secrets.token_hex(6)
    metadata = _metadata(identifier, provider, files)
    with tempfile.TemporaryDirectory(dir=base, prefix='.stage-') as tmp:
        folder = Path(tmp)
        dest = folder / 'cache'
        for tree in _TREES:
            _directory(dest / tree, create=True, private=True)
        for relative, data in files.items():
            _write(dest / relative, data)
        _write(folder / 'manifest.json', json.dumps(metadata, sort_keys=True).encode())
        _require(_collect(dest, True) == files and digest(cache) == metadata['sha256'],
                 '备份期间证书缓存发生变化或校验失败，请稍后重试')
        _require(not os.path.lexists(base / identifier))
        folder.rename(base / identifier)
        sync_directory(base)
    return identifier


@_sanitized
def backups(base):
    if not _directory(base, private=True, optional=True):
        return []
    return sorted((p.name for p in base.iterdir()
                   if ID.fullmatch(p.name) and stat.S_ISDIR(p.lstat().st_mode)), reverse=True)


def _verified(base, identifier, provider):
    _require(ID.fullmatch(identifier), '证书备份编号无效')
    folder = base / identifier
    cache = folder / 'cache'
    for path, entries in ((base, None), (folder, ('manifest.json', 'cache')), (cache, _TREES)):
        _directory(path, private=True)
        if entries:
            _require({p.name for p in path.iterdir()} == set(entries))
    files = _collect(cache, True)
    manifest = json.loads(_read(folder / 'manifest.json', True))
    _require(manifest == _metadata(identifier, provider, files),
             '证书备份摘要或签发机构、域名、账户不匹配，拒绝恢复')
    return cache, files


@_sanitized
def verified(base, id, provider):
    return _verified(base, id, provider)[0]


def _apply(cache, files, provider, account, rollback):
    """Only touch a single enabled domain and optionally its single account."""
    _, cert, user = _scope(provider)
    current = _collect(cache)
    selected = [cert / (cert.name + ext) for ext in ('.crt', '.key', '.json')]
    if account:
        stems = {p.stem for tree in (files, current) for p in tree
                 if p.parent == user and p.suffix in ('.json', '.key')}
        _require(len(stems) <= 1, '签发账户记录不唯一，拒绝覆盖')
        if stems:
            stem, = stems
            selected.extend(user / (stem + ext) for ext in ('.json', '.key'))
        else:
            _require(rollback, '缺少签发账户备份')
    if not rollback:
        _require(all(files.get(path) for path in selected), '缺少完整的证书或账户资料')
    # Catch a directory in place of a file or an obstructed account path
    # before changing any part of the certificate.
    for path in selected:
        target = cache / path
        if _directory(target.parent, optional=True) and os.path.lexists(target):
            _require(path in current and _read(target) == current[path])
        else:
            _require(path not in current)
    for path in selected:
        if current.get(path) == files.get(path):
            continue
        target = cache / path
        if path in files:
            _write(target, files[path])
        else:
            # Only rollback may remove a file absent before the failed swap.
            _require(rollback and _read(target) == current[path])
            target.unlink()
            sync_directory(target.parent)
    actual = _collect(cache)
    _require(all(actual.get(path) == files.get(path) for path in selected),
             '部署后的证书或账户文件未通过校验')


@_sanitized
def deploy(cache, source, provider, *, account=False):
    _apply(cache, _collect(source), provider, account, False)


@_sanitized
def restore(cache, base, id, provider):
    _, files = _verified(base, id, provider)
    _apply(cache, files, provider, True, True)
