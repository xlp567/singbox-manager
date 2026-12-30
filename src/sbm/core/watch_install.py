"""Manage the independent, read-only certificate checker under manager.lock."""
import hashlib
import importlib.resources
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import time

from .self_update import atomic_bytes
from .storage import sync_directory

ROOT = Path('/')
NAME = 'sbm-renewal-check'
SERVICE = NAME + '.service'
TIMER = NAME + '.timer'
STATE = 'var/lib/' + NAME
FILES = ('usr/local/libexec/' + NAME, 'etc/systemd/system/' + SERVICE,
         'etc/systemd/system/' + TIMER, 'etc/update-motd.d/92-' + NAME)
# An existing standalone checker may be adopted only as this exact set.
STANDALONE = [
    '9d1e530965d6eb08d890c81a1659762166b9edd3a233d7aae1aee2b8b466f073',
    '39e63e24eef353fe505f3150d0c8114849f6a2794fbab4b95bcaf10c439c96e1',
    '71fef2b79add5c23163e09357c09381ac2ec6d9d4dbb200acc648df0ce22b8a3',
    '31c61618c906f585c0b33eaa2b3a529db1c29b313137ee8130f5b890e8336040',
]
UNIT = """[Unit]
Description=Check local sing-box ACME ownership, renewal and served certificate
After=network-online.target sing-box.service

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 -I -B /usr/local/libexec/sbm-renewal-check run
TimeoutStartSec=90
UMask=0077
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
CapabilityBoundingSet=
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
IPAddressDeny=any
IPAddressAllow=localhost
StateDirectory=sbm-renewal-check
StateDirectoryMode=0755
"""
SCHEDULE = """[Unit]
Description=Hourly sing-box renewal health check

[Timer]
OnCalendar=hourly
OnActiveSec=15s
Persistent=true
RandomizedDelaySec=120
Unit=sbm-renewal-check.service

[Install]
WantedBy=timers.target
"""
BANNER = r"""#!/bin/sh
# Never print the contents of the status file on login.
state=/var/lib/sbm-renewal-check/status
marker=/var/lib/sbm-renewal-check/managed.json
if [ -L "$state" ] || [ -L "$marker" ] || [ ! -f "$marker" ]; then
    printf '%s\n' '[sing-box] 证书巡检文件异常，请检查菜单 32。'
elif [ ! -f "$state" ] || [ -n "$(find "$marker" -newer "$state" -print -quit 2>/dev/null)" ]; then
    if [ -z "$(find "$marker" -mmin -5 -print -quit 2>/dev/null)" ]; then
        printf '%s\n' '[sing-box] 证书巡检未生成新记录，请检查 sbm-renewal-check.timer。'
    fi
elif [ ! -r "$state" ] || [ -n "$(find "$state" -mmin +180 -print -quit 2>/dev/null)" ]; then
    printf '%s\n' '[sing-box] 证书巡检记录缺失或已超过 3 小时，请检查 sbm-renewal-check.timer。'
elif ! grep -Eq '^(OK|SKIP) ' "$state"; then
    printf '%s\n' '[sing-box] 证书续期异常，请执行 cat /var/lib/sbm-renewal-check/status 查看。'
fi
exit 0
"""
CONFLICT = '证书巡检组件存在同名外部文件、配置覆盖或不安全路径，已拒绝改动。'


def _payload():
    module = importlib.resources.read_binary('sbm.core', 'cert_watch.py')
    compile(module, 'cert_watch.py', 'exec')
    return [(0o700, module.decode()), (0o644, UNIT), (0o644, SCHEDULE), (0o755, BANNER)]


def _need(condition, message=CONFLICT):
    if not condition:
        raise ValueError(message)


def _digest(item):
    return None if item is None else hashlib.sha256(item[1].encode()).hexdigest()


def _safe_parent(path):
    parent = path.parent
    while parent != ROOT:
        _need(ROOT in parent.parents)
        if parent.is_symlink():
            raise ValueError(CONFLICT)
        if parent.exists():
            meta = parent.lstat()
            _need(stat.S_ISDIR(meta.st_mode) and meta.st_uid == os.geteuid() and not meta.st_mode & 0o022)
        parent = parent.parent


def _read(path):
    _safe_parent(path)
    try:
        meta = path.lstat()
    except FileNotFoundError:
        return None
    _need(stat.S_ISREG(meta.st_mode) and meta.st_nlink == 1 and meta.st_uid == os.geteuid()
          and not meta.st_mode & 0o7022 and meta.st_size <= 1024 * 1024)
    try:
        return stat.S_IMODE(meta.st_mode), path.read_bytes().decode()
    except UnicodeError:
        raise ValueError(CONFLICT) from None


def _write(path, item):
    if _read(path) == item:
        return
    if item is None:
        path.unlink()
        sync_directory(path.parent)
    else:
        if not path.parent.exists():
            path.parent.mkdir(parents=True, mode=0o755)
            path.parent.chmod(0o755)
        atomic_bytes(path, item[1].encode(), item[0])


def _record(data):
    return 0o600, json.dumps(data, sort_keys=True) + '\n'


def _systemctl():
    return next((str(p) for p in (ROOT / 'usr/bin/systemctl', ROOT / 'bin/systemctl')
                 if p.is_file() and os.access(p, os.X_OK)), None)


def _ctl(*args, check=True):
    executable = _systemctl()
    _need(executable, '未找到系统的 systemctl。')
    r = subprocess.run([executable, *args], capture_output=True, text=True, timeout=105,
                       env={'PATH': os.defpath, 'LC_ALL': 'C'})
    if check:
        absent = args[0] == 'show' and r.returncode == 4 and 'LoadState=not-found' in r.stdout.splitlines()
        _need(r.returncode == 0 or absent, 'systemd 证书巡检操作失败：' + args[0])
    return r


def _units():
    """Reject masked units, external fragments and unit-specific overrides."""
    link = ROOT / 'etc/systemd/system/timers.target.wants' / TIMER
    _safe_parent(link)
    if os.path.lexists(link):
        _need(link.is_symlink() and os.readlink(link) in ('/etc/systemd/system/' + TIMER, '../' + TIMER))
        _need((ROOT / FILES[2]).is_file())
    for base in ('etc/systemd/system', 'run/systemd/system'):
        for kind in ('wants', 'requires'):
            for folder in (ROOT / base).glob('*.' + kind):
                for unit in (SERVICE, TIMER):
                    entry = folder / unit
                    _need(entry == link or not os.path.lexists(entry))
    stale = False
    for unit in (SERVICE, TIMER):
        lines = _ctl('show', '-p', 'FragmentPath,LoadState,DropInPaths,ActiveState,UnitFileState,NeedDaemonReload', unit).stdout
        fields = dict(line.split('=', 1) for line in lines.splitlines() if '=' in line)
        _need(fields.get('LoadState') in ('loaded', 'not-found'))
        _need(not fields.get('DropInPaths', '').strip())
        fragment = fields.get('FragmentPath')
        if fields['LoadState'] == 'loaded':
            _need(fragment == '/etc/systemd/system/' + unit)
            stale |= fields.get('NeedDaemonReload') == 'yes'
        else:
            _need(not fragment)
            stale |= (ROOT / 'etc/systemd/system' / unit).exists()
    return fields.get('UnitFileState') == 'enabled', fields.get('ActiveState') == 'active', stale


def _timer(enabled, active):
    now_enabled, now_active, _ = _units()
    if now_active and not active:
        _ctl('stop', TIMER)
    if enabled != now_enabled:
        _ctl('enable' if enabled else 'disable', TIMER)
    if active and not now_active:
        _ctl('start', TIMER)
    _need(_units()[:2] == (enabled, active), '未能确认巡检定时器状态。')


def _report_path():
    return ROOT / STATE / 'status'


def _stamp():
    path = _report_path()
    _safe_parent(path)
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    _need(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid() and info.st_nlink == 1
          and not info.st_mode & 0o022)
    return info.st_ino, info.st_mtime_ns


def _run():
    from . import cert_watch
    before = _stamp()
    result = _ctl('start', SERVICE, check=False)
    _need(_stamp() not in (None, before), '此次巡检未产生新报告，请检查巡检服务日志。')
    status = cert_watch.main(['status'])
    _need(not result.returncode and not status, '证书巡检发现异常，请按以上提示处理。')


def _ownership(files, marker, payload):
    digests = [_digest(i) for i in files]
    if marker is None:
        if not any(files):
            return '未安装'
        _need(digests == STANDALONE or files == payload)
        return '独立版'
    info = json.loads(marker[1])
    _need(info.get('version') == 1)
    if info.get('removed') is True:
        _need(not any(files))
        return '已卸载'
    hashes = info.get('sha256')
    _need(isinstance(hashes, list) and len(hashes) == len(files))
    _need(all(not actual or expected == actual for expected, actual in zip(hashes, digests)))
    return '受管' if files == payload else '待修复或升级'


def _restore(paths, pending):
    # Only fixed target paths are writable. Refuse unrelated edits after a crash.
    _units()
    tx = json.loads(_read(pending)[1])
    old = tx['old']
    _need(len(old) == len(paths) == len(tx['next']))
    for path, item, new in zip(paths, old, tx['next']):
        _need(_digest(_read(path)) in (_digest(item), new))
    if not tx['enabled']:
        _ctl('disable', '--now', TIMER, check=False)
    for path, item in zip(paths, old):
        _write(path, tuple(item) if item is not None else None)
    _ctl('daemon-reload')
    _timer(tx['enabled'], tx['active'])
    pending.unlink()
    sync_directory(pending.parent)


def _manage(action):
    paths = [ROOT / path for path in FILES] + [ROOT / STATE / 'managed.json']
    pending = ROOT / STATE / 'pending.json'
    if _read(pending):
        _need(action in ('install', 'ensure', 'remove'), '巡检组件更新中断，请先重新安装巡检。')
        _restore(paths, pending)
    old = [_read(path) for path in paths]
    payload = _payload()
    owner = _ownership(old[:-1], old[-1], payload)
    if owner == '已卸载' and action in ('ensure', 'remove'):
        return
    if owner == '已卸载' and action in ('status', 'report'):
        print('证书巡检：已卸载，如需启用请使用菜单 32 → 2。')
        return 0
    enabled, active, stale = _units()
    if action in ('status', 'report'):
        print('证书巡检：' + owner + '｜每小时定时器：' + ('运行中' if active else '未运行')
              + '｜开机自启：' + ('是' if enabled else '否') + ('｜待重载' if stale else ''))
        if action == 'status':
            return 0
        if owner != '受管' or not enabled or not active or stale:
            print('请使用菜单 32 → 2 安装或修复证书巡检。')
            return 1
        stamp = _stamp()
        marker = paths[-1].stat()
        if stamp is None or stamp[1] < marker.st_mtime_ns:
            if 0 <= time.time() - marker.st_mtime < 300:
                print('证书巡检待首检，可使用菜单 32 → 1 立即检查。')
                return 0
            print('证书巡检未生成新报告，请使用菜单 32 → 1 立即检查。')
            return 1
        from . import cert_watch
        return cert_watch.main(['status'])
    if action == 'run':
        _need(owner == '受管' and not stale, '请先安装或更新证书巡检。')
        return _run()
    _stamp()
    installing = action != 'remove'
    if not installing:
        _need(owner != '独立版', '未接管独立版巡检，保留原文件。')
    target = payload if installing else [None] * len(FILES)
    target = target + [_record({'version': 1, 'removed': not installing, 'sha256': [_digest(i) for i in target]})]
    if old == target and active == enabled == installing and not stale:
        if action == 'install':
            print('证书巡检已启用，组件为当前版本。')
        return
    if owner == '未安装':
        _need(not enabled and not active)
        if not installing:
            _write(paths[-1], target[-1])
            return
    tx = {'old': old, 'next': [_digest(i) for i in target], 'enabled': enabled, 'active': active}
    _write(pending, _record(tx))
    try:
        if old[2] is not None:
            _timer(enabled if installing else False, False)
        if old[1] is not None:
            _ctl('stop', SERVICE)
        for path, item, expected in zip(paths, target, old):
            _need(_read(path) == expected)
            _write(path, item)
        _ctl('daemon-reload')
        _timer(installing, installing)
        _need([_read(path) for path in paths] == target, '巡检文件安装后核验失败。')
    except BaseException:
        try:
            _restore(paths, pending)
        except Exception:
            raise ValueError('巡检组件回滚未完成，已保留恢复记录，请重新执行安装。') from None
        raise
    pending.unlink()
    sync_directory(pending.parent)
    print('证书巡检已启用，按小时运行。' if installing else '已移除证书巡检，保留检查记录。')


def main(args):
    _need(len(args) == 1 and args[0] in ('install', 'ensure', 'remove', 'status', 'run', 'report'), '无效的巡检操作。')
    if sys.platform != 'linux' or not (ROOT / 'run/systemd/system').is_dir() or not _systemctl():
        if args[0] in ('ensure', 'remove'):
            return 0
        raise ValueError('证书巡检需要运行中的 systemd。')
    _need(os.geteuid() == 0, '请使用管理员权限管理证书巡检。')
    try:
        return _manage(args[0]) or 0
    except (OSError, subprocess.SubprocessError, SyntaxError, KeyError, AttributeError, TypeError, json.JSONDecodeError):
        raise ValueError('无法完成证书巡检操作，请核查组件文件、权限与 systemd。') from None
    except ValueError as exc:
        if args[0] != 'report':
            raise
        print('证书巡检状态异常：' + str(exc))
        return 1
