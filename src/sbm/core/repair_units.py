"""Opt-in repair scheduler. Call enable/disable under the manager lock.

This scheduler is independent of the read-only renewal checker. Only the
timer is started or stopped. In particular, never stop the calling service.
"""
import json
import os
import subprocess

from . import watch_install as system
from .storage import sync_directory

SERVICE = 'sbm-cert-repair.service'
TIMER = 'sbm-cert-repair.timer'
STATE = 'var/lib/singbox-manager/cert-repair'
SYSTEM = 'etc/systemd/system'
UNIT = """[Unit]
Description=Repair managed sing-box certificates if explicitly authorized
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/sbm cert auto
TimeoutStartSec=12min
TimeoutStopSec=30s
KillMode=control-group
Restart=no
UMask=0077
"""
SCHEDULE = """[Unit]
Description=Check whether managed sing-box certificates need repair

[Timer]
OnCalendar=*-*-* *:05:00
Persistent=true
RandomizedDelaySec=60s
Unit=sbm-cert-repair.service

[Install]
WantedBy=timers.target
"""
PAYLOAD = ((0o644, UNIT), (0o644, SCHEDULE))
MARKER = system._record({'version': 1, 'sha256': [system._digest(x) for x in PAYLOAD]})
FULL = (True,) * 5
EMPTY = (False,) * 5
CONFLICT = '证书自动修复组件存在外部文件、覆盖配置或不安全路径，已拒绝改动。'
FAILED = '证书自动修复定时器操作失败，请检查管理器副本、文件权限及 systemd。'
RECOVER = '自动修复组件未完全回滚，已保留恢复记录，请核查后重试。'


def _require(condition, message=CONFLICT):
    if not condition:
        raise ValueError(message)


def _paths():
    units = system.ROOT / SYSTEM
    return (units / SERVICE, units / TIMER, units / 'timers.target.wants' / TIMER,
            system.ROOT / STATE / 'units.json')


def _manager():
    shortcut = system._read(system.ROOT / 'usr/local/bin/sbm')
    script = system._read(system.ROOT / 'root/singbox-manager.sh')
    _require(shortcut and shortcut[0] & 0o100 and script and shortcut[1] == script[1], FAILED)


def _files():
    service, timer, link, marker = _paths()
    files = [system._read(p) for p in (service, timer, marker)]
    for item, expected in zip(files, (*PAYLOAD, MARKER)):
        _require(item in (None, expected))
    system._safe_parent(link)
    linked = os.path.lexists(link)
    if linked:
        _require(link.is_symlink() and link.lstat().st_uid == os.geteuid()
                 and os.readlink(link) == '../' + TIMER)
    return bool(files[0]), bool(files[1]), linked, bool(files[2])


def _inspect():
    """Read timer state and reject overrides, including dangling dependencies."""
    present = _files()
    link = _paths()[2]
    for base in (SYSTEM, 'run/systemd/system'):
        folder = system.ROOT / base
        for unit in (SERVICE, TIMER):
            _require(not os.path.lexists(folder / (unit + '.d')))
        for kind in ('wants', 'requires'):
            for dependency in folder.glob('*.' + kind):
                for unit in (SERVICE, TIMER):
                    entry = dependency / unit
                    _require(entry == link or not os.path.lexists(entry))
    stale = False
    props = 'FragmentPath,LoadState,DropInPaths,ActiveState,UnitFileState,NeedDaemonReload'
    for i, unit in enumerate((SERVICE, TIMER)):
        lines = system._ctl('show', '-p', props, unit).stdout.splitlines()
        fields = dict(line.split('=', 1) for line in lines if '=' in line)
        _require(fields.get('LoadState') in ('loaded', 'not-found'))
        _require(not fields.get('DropInPaths', '').strip())
        loaded = fields['LoadState'] == 'loaded'
        expected = '/' + SYSTEM + '/' + unit if loaded else ''
        _require(fields.get('FragmentPath', '') == expected)
        stale |= loaded != present[i] or fields.get('NeedDaemonReload') == 'yes'
    _require(fields.get('ActiveState') in ('inactive', 'active', 'failed'))
    stale |= (fields.get('UnitFileState') == 'enabled') != present[2]
    return present + (fields['ActiveState'] == 'active',), stale


def _apply(target):
    before, _ = _inspect()
    if before[4]:
        system._ctl('stop', TIMER)
    paths = _paths()
    link = paths[2]
    _require(_files() == before[:4])
    # Managing this one link avoids systemctl disable removing unrelated aliases.
    if before[2] and not target[2]:
        link.unlink()
        sync_directory(link.parent)
    for i, payload in ((0, PAYLOAD[0]), (1, PAYLOAD[1]), (3, MARKER)):
        system._write(paths[i], payload if target[i] else None)
    if not before[2] and target[2]:
        link.parent.mkdir(mode=0o755, exist_ok=True)
        link.symlink_to('../' + TIMER)
        sync_directory(link.parent)
    system._ctl('daemon-reload')
    if target[4]:
        state, stale = _inspect()
        _require(state[:4] == target[:4] and not stale, FAILED)
        system._ctl('start', TIMER)
    state, stale = _inspect()
    _require(state == target and (target != FULL or not stale), FAILED)


def _pending():
    return system.ROOT / STATE / 'units-pending.json'


def _restore():
    item = system._read(_pending())
    _require(item and item[0] == 0o600)
    old = json.loads(item[1])
    _require(isinstance(old, list) and len(old) == 5 and all(type(x) is bool for x in old))
    _require(tuple(old) == EMPTY or old[3])
    _apply(tuple(old))
    system._write(_pending(), None)


def _change(target):
    if system._read(_pending()):
        _restore()
    if target == FULL:
        _manager()
    elif not any(_files()):
        return
    old, stale = _inspect()
    # Even identical files without our proof of ownership are not ours to adopt.
    _require((old == EMPTY and not stale) or old[3])
    if old == target and not stale:
        return
    folder = _pending().parent
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    system._write(_pending(), system._record(old))
    try:
        _apply(target)
    except BaseException:
        try:
            _restore()
        except Exception:
            raise ValueError(RECOVER) from None
        raise
    system._write(_pending(), None)


def _set(target):
    try:
        _change(target)
    except (ValueError, OSError, subprocess.SubprocessError) as exc:
        if str(exc) in (CONFLICT, system.CONFLICT):
            raise ValueError(CONFLICT) from None
        if str(exc) == RECOVER:
            raise ValueError(RECOVER) from None
        raise ValueError(FAILED) from None


def enable():
    _set(FULL)


def disable():
    _set(EMPTY)


def operational():
    """Status is read-only. Any ambiguity must prevent automatic action."""
    try:
        if system._read(_pending()) or _files() != FULL[:4]:
            return False
        _manager()
        return _inspect() == (FULL, False)
    except (ValueError, OSError, subprocess.SubprocessError):
        return False
