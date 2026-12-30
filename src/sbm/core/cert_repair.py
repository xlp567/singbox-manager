"""Opt-in repair under manager.lock. Never run with the read-only inspector's authority."""
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import tempfile
import time

from . import cert_backup as backup, cert_issue as issuer, cert_preflight as preflight
from . import cert_watch as watch, network_policy, repair_units
from .self_update import atomic_bytes
from .storage import sync_directory

ROOT = Path('/var/lib/singbox-manager/cert-repair')
CONFIG = watch.CONFIG
CACHE = watch.CACHE
BINARY = Path('/opt/singbox-manager/current/sing-box')
DROP = Path('/etc/systemd/system/sing-box.service.d/90-singbox-manager.conf')
DAY = 86400
DEFAULT = {'enabled': False, 'days': 14, 'scope': '', 'identity': ''}
PENDING = 'pending.json'


class Refused(ValueError):
    pass


def require(ok, message):
    if not ok:
        raise Refused(message)


def _check_root(create=False):
    for p in (ROOT, *ROOT.parents):
        if not os.path.lexists(p):
            continue
        s = p.lstat()
        require(stat.S_ISDIR(s.st_mode) and s.st_uid in (0, os.geteuid())
                and (not s.st_mode & 0o022 or (s.st_uid == 0 and s.st_mode & stat.S_ISVTX)),
                '证书修复工作目录权限或路径异常')
    if create and not ROOT.exists():
        ROOT.mkdir(mode=0o700)
        sync_directory(ROOT.parent)
    if ROOT.exists():
        require(ROOT.stat().st_uid == os.geteuid() and not ROOT.stat().st_mode & 0o077,
                '证书修复目录必须由管理员独占')


def _read(name):
    _check_root()
    path = ROOT / name
    if not os.path.lexists(path):
        return None
    s = path.lstat()
    require(stat.S_ISREG(s.st_mode) and s.st_uid == os.geteuid() and not s.st_mode & 0o077
            and s.st_nlink == 1 and 0 < s.st_size <= 1024 * 1024, '修复状态文件不安全或损坏')
    return path.read_bytes()


def _load(name, default=None):
    data = _read(name)
    if data is None:
        return default
    try:
        return json.loads(data)
    except (ValueError, UnicodeError):
        raise Refused('证书修复记录损坏，已停止自动操作') from None


def _write(name, obj):
    _check_root(True)
    _read(name)
    atomic_bytes(ROOT / name, (json.dumps(obj, sort_keys=True) + '\n').encode(), 0o600)


def _clear(name):
    if _read(name) is not None:
        (ROOT / name).unlink()
        sync_directory(ROOT)


def policy():
    cfg = _load('policy.json', DEFAULT.copy())
    require(type(cfg) is dict and set(cfg) == set(DEFAULT) and type(cfg['enabled']) is bool
            and cfg['days'] in (7, 14, 21) and type(cfg['days']) is int
            and all(re.fullmatch(r'[0-9a-f]{64}' if cfg['enabled'] else '', cfg[k])
                    for k in ('scope', 'identity')), '自动修复策略损坏，请先核查')
    return cfg


def _log(event, identifier=''):
    # A bounded display log. Cooldown and crash recovery use separate durable records.
    try:
        _check_root(True)
        path = ROOT / 'history.jsonl'
        lines = (_read(path.name) or b'').splitlines()[-199:]
        row = {'at': int(time.time()), 'event': event, 'backup': identifier}
        lines.append(json.dumps(row, ensure_ascii=False).encode())
        atomic_bytes(path, b'\n'.join(lines) + b'\n', 0o600)
    except Exception:
        print('警告：修复历史不可写，请检查磁盘与文件权限。')


def _date(ts):
    return dt.datetime.fromtimestamp(ts, watch.UTC).strftime('%Y-%m-%d %H:%M UTC')


def _history():
    rows = (_read('history.jsonl') or b'').splitlines()
    if not rows:
        print('暂无修复记录。')
    for line in reversed(rows[-30:]):
        row = json.loads(line)
        require(re.fullmatch('[一-龥0-9 ]{1,72}', row['event']) and
                (not row['backup'] or backup.ID.fullmatch(row['backup'])), '修复历史记录异常')
        print(_date(row['at']), row['event'], row['backup'])


def _hash(obj):
    return hashlib.sha256(json.dumps(obj, sort_keys=True).encode()).hexdigest()


def _account(cache, provider):
    try:
        url, public = issuer._account(cache, provider)
        return url, _hash([url, public.hex()])
    except (watch.Problem, OSError, KeyError, ValueError, subprocess.SubprocessError):
        return None, None


def _provider():
    from .. import engine
    try:
        model = watch.read_json(CONFIG.with_name('manager.json'))
        config = watch.read_json(CONFIG)
        pr, targets = watch.managed_targets(model, config)
        require(pr is not None and targets, '请先配置并启用托管 ACME 节点')
        issuer._provider(pr)
        require(Path(pr['data_directory']) == CACHE and model.get('schema') == 2
                and network_policy.matches(model, config, engine.compile_config(model)),
                '配置存在外部改动，已停止证书操作')
        require(all(node['type'] in watch.TLS_TCP | watch.TLS_UDP for node in targets),
                '存在尚不支持换证复测的入口，请先人工核查')
        return pr, targets, _hash([config, model])
    except Refused:
        raise
    except Exception:
        raise Refused('请先运行 sbm validate 核对托管节点和 ACME 配置') from None


def _system(*args, timeout=40):
    result = watch.systemd_command(['systemctl', *args, watch.SERVICE], timeout)
    require(result.returncode == 0, 'sing-box 服务操作失败，请检查服务日志')
    return result.stdout.decode().strip()


def _runtime(active=True):
    drop = watch.read_bytes(DROP).decode().splitlines()
    require(drop[0] == '# Managed by singbox-manager.sh' and
            'ExecStart=' + str(BINARY) + ' -D /var/lib/sing-box -c /etc/sing-box/config.json run' in drop
            and _system('show', '-p', 'DropInPaths', '--value') == str(DROP)
            and _system('show', '-p', 'NeedDaemonReload', '--value') == 'no',
            '运行服务存在外部修改或待重载配置，暂停证书操作')
    if active:
        pid = _system('show', '-p', 'MainPID', '--value')
        require(pid.isdigit() and int(pid) > 1 and (Path('/proc') / pid / 'exe').samefile(BINARY),
                '当前进程与托管运行程序不一致')
    result = subprocess.run([str(BINARY), 'check', '-c', str(CONFIG)], capture_output=True, timeout=25)
    require(result.returncode == 0, '当前运行配置未通过官方核心检查')


def _stop():
    _system('stop')
    require(_system('show', '-p', 'MainPID', '--value') == '0' and
            _system('show', '-p', 'ActiveState', '--value') in ('inactive', 'failed'),
            '无法确认 sing-box 已停止，未切换证书')


def _owns_tcp(node):
    pid = _system('show', '-p', 'MainPID', '--value')
    check = subprocess.run(['ss', '-H', '-lntp', 'sport = :' + str(node['listen_port'])],
                           capture_output=True, timeout=6)
    require(check.returncode == 0 and check.stdout.strip() and
            all(('pid=' + pid + ',').encode() in row for row in check.stdout.splitlines()),
            '未确认本机 TCP 入口归属，未重新加载证书')


def _listeners(targets, expected):
    deadline = time.monotonic() + 60
    for node in targets:
        require(time.monotonic() < deadline, '入口检查超时')
        if node['type'] in watch.TLS_TCP:
            require(watch.tls_leaf(node['tls']['server_name'], node) == expected, '入口证书与新证书不一致')
        else:
            # Check actual UDP listener ownership, never claim a QUIC handshake.
            require(node['type'] in watch.TLS_UDP, '未知入口，无法自动确认换证结果')
            pid = _system('show', '-p', 'MainPID', '--value')
            result = subprocess.run(['ss', '-H', '-lnup', 'sport = :' + str(node['listen_port'])],
                                    capture_output=True, timeout=6)
            require(result.returncode == 0 and ('pid=' + pid + ',').encode() in result.stdout,
                    '未确认 sing-box 的 UDP 入口监听')


def _start(pr, targets, expected=None):
    _system('start')
    token = watch.service_state()
    require(token, '服务启动失败')
    for _ in range(5):
        time.sleep(2)
        require(token == watch.service_state(), '服务启动后不稳定')
    if expected is not None:
        require(issuer.validate(CACHE, pr)[0] == expected, '已部署证书校验失败')
        _listeners(targets, expected)
        require(token == watch.service_state(), '复测期间服务状态变化')


def _snapshot(pr):
    require(shutil.disk_usage(ROOT.parent).free >= 128 * 1024 * 1024, '证书备份可用空间不足')
    _check_root(True)
    preflight.check_idle(CACHE)
    identifier = backup.snapshot(CACHE, pr, ROOT / 'backups')
    path = backup.verified(ROOT / 'backups', identifier, pr)
    _log('已校验证书与账户备份', identifier)
    print('已备份并校验：' + identifier)
    return identifier, path


def recover():
    tx = _load(PENDING)
    if tx is None:
        require(not os.path.lexists(ROOT / PENDING), '恢复标记损坏')
        return
    pr, targets, config = _provider()
    require(tx['config'] == config and tx['phase'] in ('stop', 'swap'), '事务配置已变化，请人工检查')
    previous = backup.verified(ROOT / 'backups', tx['backup'], pr)
    require(backup.digest(previous) == tx['digest'], '证书事务备份已变化')
    _runtime(False)
    if tx['phase'] == 'swap' and backup.digest(CACHE) != tx['digest']:
        _stop()
        backup.restore(CACHE, ROOT / 'backups', tx['backup'], pr)
        require(backup.digest(CACHE) == tx['digest'], '回滚摘要不符，请立即核查')
    try:
        expected = issuer.validate(CACHE, pr)[0]
    except issuer.IssueError:
        expected = None
    _start(pr, targets, expected)
    if expected is None:
        print('原证书未通过校验，仅恢复了文件和服务，仍需修复证书。')
    _clear(PENDING)
    _log('已恢复事务前文件和服务', tx['backup'])
    print('已回滚，原服务已稳定运行。请检查原证书有效期。')


def _commit(ctx, candidate, account, identifier, original, token, reload_only=False):
    pr, targets, config = ctx
    leaf, _ = issuer.validate(candidate, pr)
    tx = dict(phase='stop', config=config, backup=identifier, digest=backup.digest(original))
    preflight.check_idle(CACHE)
    require(backup.digest(CACHE) == tx['digest'] and watch.service_state() == token and
            _provider()[2] == config, '准备期间缓存、服务或配置已变化，已取消换证')
    _runtime()
    require(watch.service_state() == token, '服务实例已变化，取消切换')
    require(backup.verified(ROOT / 'backups', identifier, pr) == original
            and backup.digest(original) == tx['digest'], '待回滚的备份已变化')
    _write(PENDING, tx)
    try:
        _stop()
        preflight.check_idle(CACHE)
        require(backup.digest(CACHE) == tx['digest'] and _provider()[2] == config,
                '原服务退出时缓存或配置变化，已取消换证')
        if not reload_only:
            tx['phase'] = 'swap'
            _write(PENDING, tx)
            backup.deploy(CACHE, candidate, pr, account=account)
        _start(pr, targets, leaf)
        _clear(PENDING)
    except BaseException:
        try:
            recover()
        except BaseException:
            raise Refused('恢复未完成，已保留恢复记录。请立即运行 sbm 继续恢复') from None
        raise Refused('切换未通过检查，已执行回滚，请核对原证书') from None
    _log('换证后服务和入口检查通过', identifier)
    print('证书部署通过，服务已稳定运行。UDP 仅核验本机监听，建议用客户端复测。')
    try:
        if watch.main(['run']):
            print('最新巡检仍有告警，请查菜单 32。')
    except Exception:
        print('未刷新巡检报告，请使用菜单 32 → 1。')


def _order_budget(token, reserve=False):
    now = int(time.time())
    record = _load('orders.json', {'attempts': [], 'until': 0})
    stamps = record['attempts']
    require(type(stamps) is list and all(type(t) is int and 0 <= t <= now for t in stamps)
            and type(record['until']) is int and record['until'] >= 0, '申请记录或系统时间异常')
    recent = sorted(t for t in stamps if now - t < 7 * DAY)
    until = max(record['until'], recent[-1] + DAY if recent else 0,
                recent[-2] + 7 * DAY if len(recent) >= 2 else 0)
    if until <= now:
        wait = preflight.retry_delay(token)
        if wait:
            until = now + wait
            _write('orders.json', dict(attempts=recent, until=until))
    if until > now:
        raise Refused('申请冷却中，最早可于 ' + _date(until) + ' 后复核。')
    if reserve:
        _write('orders.json', dict(attempts=recent + [now], until=now + DAY))


def _due(cache, pr, days):
    try:
        der, end = issuer.validate(cache, pr)
    except issuer.IssueError:
        return 'invalid', None
    now = dt.datetime.now(watch.UTC)
    if end <= now + dt.timedelta(days=days):
        return 'near', der
    host = pr['domain'][0]
    meta = watch.read_json(cache / 'certificates' / watch.ISSUERS[pr['provider']][0]
                           / host / (host + '.json'))['issuer_data']
    selected = (meta.get('renewal_info') or {}).get('_selectedTime')
    if selected and not selected.startswith('0001-'):
        stamp = re.sub(r'\.(\d+)(?=Z|[+-])', lambda m: '.' + m[1][:6].ljust(6, '0'), selected)
        when = dt.datetime.fromisoformat(stamp.replace('Z', '+00:00'))
        require(when.tzinfo is not None and when < end, '计划时间不可信，暂停自动申请')
        if now > when + dt.timedelta(hours=24):
            return 'overdue', der
    return 'healthy', der


def _observe(key):
    now = int(time.time())
    observation = _load('observed.json', {})
    if observation.get('key') != key or not 0 <= now - observation['since'] <= 3 * 3600:
        _write('observed.json', {'key': key, 'since': now})
        _log('发现异常等待下次独立复核')
        return False
    return now - observation['since'] >= 1800


def _trusted_account(pr, required, original, folder):
    """Recover an already authorized account only if it owns this exact leaf."""
    if not required:
        return None
    for ident in backup.backups(ROOT / 'backups')[:32]:
        try:
            saved = backup.verified(ROOT / 'backups', ident, pr)
            if _account(saved, pr)[1] != required:
                continue
            candidate = folder / 'recovered'
            shutil.copytree(saved / 'acme', candidate / 'acme')
            backup.deploy(candidate, original, pr)
            issuer.validate(candidate, pr)
            return candidate
        except (ValueError, OSError):
            if (folder / 'recovered').exists():
                shutil.rmtree(folder / 'recovered')
    return None


def _run(mode, cfg, ident=''):
    auto = mode == 'auto'
    if auto:
        if not cfg['enabled']:
            print('自动修复未启用，已跳过。')
            return
        require(repair_units.operational(), '自动修复组件状态不一致，请先核查菜单 32')
    token = watch.service_state()
    if not token and auto:
        print('服务已停止，跳过自动修复。')
        return
    require(token, '服务未运行，不会自动启动已停用的服务')
    ctx = _provider()
    pr, targets, config = ctx
    if auto:
        require(_hash(pr) == cfg['scope'], '证书设置已变化，请在菜单 32 重新授权')
    _runtime()
    preflight.check_idle(CACHE)
    initial = backup.digest(CACHE)
    _, identity = _account(CACHE, pr)
    required = cfg['identity'] if cfg['enabled'] and _hash(pr) == cfg['scope'] else ''
    changed = required and identity != required
    reason, leaf = 'manual', None
    if mode not in ('reissue', 'restore'):
        reason, leaf = _due(CACHE, pr, cfg['days'])
    if mode == 'restore':
        source = backup.verified(ROOT / 'backups', ident, pr)
        issuer.validate(source, pr)
        if initial == backup.digest(source):
            print('当前证书资料与备份一致，无需恢复。')
            return
    elif mode != 'reissue':
        if reason == 'healthy':
            if auto and changed:
                raise Refused('签发账户已变化，暂停自动操作，请核对后重新授权')
            # A valid newer disk certificate can be loaded without another CA order.
            mismatched = False
            for node in targets:
                if node['type'] in watch.TLS_TCP:
                    try:
                        mismatch = watch.tls_leaf(pr['domain'][0], node) != leaf
                    except watch.BadCertificate:
                        mismatch = True
                    if mismatch:
                        _owns_tcp(node)
                        mismatched = True
            if not mismatched:
                _clear('observed.json')
                if watch.recent_failure(token):
                    print('发现近期错误，但证书有效且未达到修复条件，保留原证书并继续复查。')
                else:
                    print('证书正常，无需重新申请或重启。')
                return
            reason = 'reload'
        if auto and not _observe(_hash([initial, config, reason])):
            print('等待下次复核，避免与内置续期同时操作。')
            return
    if auto:
        last = _load('activation.json', {})
        require(last.get('until', 0) <= time.time(), '自动切换冷却中，保留当前服务')
    _check_root(True)
    with tempfile.TemporaryDirectory(dir=ROOT, prefix='.order-') as work:
        restored = None
        if reason == 'invalid' and changed:
            restored = _trusted_account(pr, required, CACHE, Path(work))
        if mode != 'restore' and reason != 'reload' and not restored:
            require(identity and not (auto and changed), '签发账户缺失或已变更，请先核对原账户和可信备份')
            _order_budget(token)
            preflight.check(pr, CACHE)
        identifier, original = _snapshot(pr)
        require(backup.digest(original) == initial, '巡检后缓存发生变化，请重新检查')
        if auto:
            _write('activation.json', {'until': int(time.time()) + DAY})
        if mode == 'restore':
            _commit(ctx, backup.verified(ROOT / 'backups', ident, pr), True, identifier, original, token)
        elif reason == 'reload':
            _commit(ctx, original, False, identifier, original, token, reload_only=True)
        else:
            if restored:
                _commit(ctx, restored, True, identifier, original, token)
            else:
                stage = Path(work) / 'staged'
                stage.mkdir(mode=0o700)
                shutil.copytree(original / 'acme', stage / 'acme')
                require(_account(stage, pr)[1] == identity and _provider()[2] == config
                        and watch.service_state() == token and backup.digest(CACHE) == initial,
                        '申请前账户或运行环境已变化')
                preflight.check_idle(CACHE)
                _order_budget(token, reserve=True)
                _log('开始隔离申请', identifier)
                try:
                    issuer.issue(BINARY, pr, stage)
                except issuer.IssueError as exc:
                    if exc.retry_after:
                        budget = _load('orders.json')
                        budget['until'] = max(budget['until'], int(time.time()) + exc.retry_after + 1)
                        _write('orders.json', budget)
                    raise
                new, expiry = issuer.validate(stage, pr, 7)
                try:
                    old, end = issuer.validate(original, pr)
                except issuer.IssueError:
                    old, end = None, None
                require(new != old and _account(stage, pr)[1] == identity,
                        '新证书或账户与预期不符，保留原证书')
                if end:
                    require(expiry > end, '新证书未延长有效期，保留原证书')
                _commit(ctx, stage, False, identifier, original, token)
    _clear('observed.json')


def _manage(mode, arg):
    _check_root()
    if mode == 'recover':
        recover()
        return
    if os.path.lexists(ROOT / PENDING) and mode == 'auto':
        recover()
        return
    require(not os.path.lexists(ROOT / PENDING), '证书事务尚未完成，请先用 sbm 恢复')
    if mode == 'history':
        _history()
        return
    if mode == 'backups':
        ids = backup.backups(ROOT / 'backups')
        if not ids:
            print('暂无证书备份。')
        for ident in ids:
            print(ident, _date(int(ident.split('-')[0]) / 1e9))
        return
    if mode == 'disable':
        try:
            if os.path.lexists(ROOT / 'policy.json'):
                try:
                    days = policy()['days']
                except (ValueError, TypeError, KeyError):
                    days = DEFAULT['days']
                _write('policy.json', dict(DEFAULT, days=days))
        finally:
            repair_units.disable()
        _clear('observed.json')
        if ROOT.exists():
            _log('已关闭自动修复')
        print('已关闭自动修复，保留只读巡检。')
        return
    cfg = policy()
    if mode in ('policy', 'status'):
        if arg:
            require(mode == 'policy' and arg in ('7','14','21'), '请使用 7、14 或 21 天')
            cfg['days'] = int(arg)
            _write('policy.json', cfg)
            _clear('observed.json')
            _log('已更新临期阈值')
        label = '关闭'
        if cfg['enabled']:
            label = '已授权，定时器异常'
            if repair_units.operational():
                try:
                    pr, _, _ = _provider()
                    label = ('已开启' if _hash(pr) == cfg['scope'] and _account(CACHE, pr)[1] == cfg['identity']
                             else '账户或配置变化，需核查')
                except Exception:
                    label = '托管配置不可用，需核查'
        print(f"自动修复：{label}｜临期阈值 {cfg['days']} 天｜申请上限 24 小时 1 次、7 天 2 次")
        return
    if mode == 'enabled':
        return 0 if cfg['enabled'] else 3
    if mode == 'backup':
        _snapshot(_provider()[0])
        return
    if mode == 'enable':
        pr, _, _ = _provider()
        require(watch.service_state(), '服务未运行，请先核对服务状态')
        _runtime()
        _, identity = _account(CACHE, pr)
        require(identity, '没有有效的现有签发账户，请先核对原账户')
        _, saved = _snapshot(pr)
        require(_account(saved, pr)[1] == identity and _account(CACHE, pr)[1] == identity,
                '备份时账户发生变化，未启用自动修复')
        _write('policy.json', dict(DEFAULT, days=cfg['days']))
        _clear('observed.json')
        repair_units.enable()
        try:
            _write('policy.json', dict(cfg, enabled=True, scope=_hash(pr), identity=identity))
        except BaseException:
            repair_units.disable()
            raise
        _log('已授权自动修复')
        print('已开启自动修复，授权仅适用于本次确认的配置和账户。')
        return
    require(mode in ('repair', 'reissue', 'restore', 'auto'), '未知的证书操作')
    _run(mode, cfg, arg)


def main(args):
    # Roll back an interrupted switch even when the controlling SSH terminal goes away.
    def interrupt(*_):
        raise InterruptedError
    old = {s: signal.signal(s, interrupt) for s in (signal.SIGTERM, signal.SIGHUP)}
    try:
        return _manage(args[0], args[1] if len(args) == 2 else '') or 0
    except Exception as exc:
        if args and args[0] in ('auto','repair','reissue','restore','enable','recover'):
            _log('证书操作异常请核查')
        # Keep raw decoder errors, command lines and private paths out of the journal.
        if isinstance(exc, (Refused, issuer.IssueError, watch.Problem)):
            raise ValueError(str(exc)) from None
        if isinstance(exc, ValueError) and re.match('[一-龥]', str(exc)) and re.fullmatch(
                r'[一-龥 ，。；、与（）/0-9A-Za-z-]{2,130}', str(exc)):
            raise ValueError(str(exc)) from None
        raise ValueError('证书操作未完成，请核对账户、权限、备份和服务状态') from None
    finally:
        for sig, handler in old.items():
            signal.signal(sig, handler)
