"""Standalone, read-only ACME inspector. The only write is an atomic status file."""
import datetime as dt
import json
import os
from pathlib import Path
import re
import socket
import ssl
import stat
import subprocess
import sys
import tempfile
from time import monotonic

CONFIG = Path('/etc/sing-box/config.json')
CACHE = Path('/var/lib/sing-box/acme')
STATE = Path('/var/lib/sbm-renewal-check')
SERVICE = 'sing-box.service'
OPENSSL = '/usr/bin/openssl'
UTC = dt.timezone.utc
# CertMagic storage keys are the lower-cased issuer host and directory path.
ISSUERS = {
    'letsencrypt': ('acme-v02.api.letsencrypt.org-directory', 'acme-v02.api.letsencrypt.org'),
    'zerossl': ('acme.zerossl.com-v2-dv90', 'acme.zerossl.com'),
}
TLS_TCP = {'anytls', 'vless', 'vmess', 'trojan', 'naive'}
TLS_UDP = {'hysteria2', 'tuic'}


class Problem(Exception):
    """Only constant, sanitized messages may leave this module."""


class BadCertificate(Problem):
    """A listener is reachable but the certificate was rejected."""


def need(value, message):
    if not value:
        raise Problem(message)


def safe_path(path):
    need(path.is_absolute() and path.resolve() == path, '目录或文件路径异常，请检查符号链接')


def regular(path, message, limit=4 * 1024 * 1024):
    safe_path(path)
    try:
        mode = path.lstat()
    except FileNotFoundError:
        raise Problem(message) from None
    need(stat.S_ISREG(mode.st_mode) and 0 < mode.st_size <= limit, message)


def read_bytes(path, limit=4 * 1024 * 1024):
    regular(path, '缺少或无法读取证书资料，请检查签发日志及 ACME 缓存', limit)
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as f:
        need(stat.S_ISREG(os.fstat(fd).st_mode), '请检查证书巡检文件类型')
        data = f.read(limit + 1)
    need(len(data) <= limit, '巡检输入过大，请检查配置')
    return data


def read_json(path):
    result = json.loads(read_bytes(path))
    need(isinstance(result, dict), '请检查配置及 ACME 缓存格式')
    return result


def account_check(cache, provider, cert):
    issuer, authority = ISSUERS[provider['provider']]
    email = provider['email'].strip().lower()
    need(re.fullmatch(r'[^\s/@]+@[^\s/@]+\.[^\s/@]+', email), '请检查 ACME 账户邮箱')
    # Match CertMagic Safe() for email aliases, e.g. operator+vps.
    name = email.replace('+', '_plus_').replace('*', 'wildcard_').replace(':', '-')
    name = re.sub('[^a-z0-9_@.-]', '', name).replace('..', '')
    home = cache / 'acme' / issuer / 'users' / name
    safe_path(home)
    records = list(home.glob('*.json'))
    need(len(records) == 1, '找不到唯一的当前生产账户，请检查签发邮箱及账户备份')
    record, = records
    account = read_json(record)
    url = account.get('location', '')
    need(account.get('status') == 'valid' and url.startswith('https://' + authority + '/'),
         '当前生产账户记录无效，请检查签发机构和账户')
    regular(record.with_suffix('.key'), '生产账户密钥缺失，请核对可信备份')
    need(cert.get('account'), '证书缺少签发账户记录，请核对原始签发资料')
    need(cert['account'] == url,
         '证书签发账户与当前 ACME 账户不一致，请核对原账户与邮箱，勿删除缓存')


def systemd_command(args, timeout):
    # Never inherit PATH for privileged calls. Older Debian images may not use merged /usr.
    for prefix in ('/usr/bin/', '/bin/'):
        try:
            return subprocess.run([prefix + args[0], *args[1:]], capture_output=True, timeout=timeout)
        except FileNotFoundError:
            continue
    raise Problem('找不到 systemd 命令，请检查系统环境')


def service_state():
    result = systemd_command(['systemctl', 'show', SERVICE, '-p', 'LoadState',
                              '-p', 'ActiveState', '-p', 'InvocationID'], 8)
    need(result.returncode == 0, '请检查 systemd 与 sing-box 服务状态')
    fields = dict(line.split('=', 1) for line in result.stdout.decode('ascii').splitlines() if '=' in line)
    need(fields.get('LoadState') == 'loaded', 'sing-box 服务未加载，请检查服务文件及屏蔽状态')
    if fields.get('ActiveState') == 'inactive':
        return None
    need(fields.get('ActiveState') == 'active', 'sing-box 状态异常，请检查服务日志')
    invocation = fields.get('InvocationID', '')
    need(re.fullmatch('[a-f0-9]{32}', invocation), '无法确定当前服务实例，请检查 systemd')
    return invocation


def recent_failure(invocation):
    # Scope to this invocation so a successful restart does not replay old failures.
    pattern = ('(?i)(requester account did not request|could not validate ARI|'
               'could not renew certificate|failed to renew certificate|certificate renewal failed|'
               'could not get certificate from issuer|acme.*(unauthorized|rateLimited|too many failed authorizations))')
    result = systemd_command(['journalctl', '-q', '--no-pager', '-u', SERVICE, '--since=-75min',
                              '-n', '1', '--grep', pattern, '-o', 'cat', '_SYSTEMD_INVOCATION_ID=' + invocation], 12)
    if result.returncode == 1 and not result.stdout and not result.stderr:
        return False  # No --grep match on systemd versions returning 1.
    need(result.returncode == 0, '无法读取续期日志，请检查 journalctl')
    return bool(result.stdout.strip())


def tls_leaf(host, node):
    address = '::1' if node.get('listen') in ('::', '::1') else '127.0.0.1'
    context = ssl.create_default_context()
    if node['type'] == 'naive':
        context.set_alpn_protocols(['h2'])
    try:
        with socket.create_connection((address, node['listen_port']), timeout=5) as conn:
            with context.wrap_socket(conn, server_hostname=host) as tls:
                return tls.getpeercert(True)
    except ssl.SSLCertVerificationError:
        raise BadCertificate('实际服务证书校验失败，请检查有效期、域名与证书链') from None
    except OSError:
        raise Problem('本机 TLS 握手失败，请检查监听和服务日志') from None


def certificate(host, chain):
    # Pass the certificate via stdin. No hostname, private path or key on the command line.
    leaf = chain.split(b'-----END CERTIFICATE-----', 1)[0] + b'-----END CERTIFICATE-----\n'
    result = subprocess.run([OPENSSL, 'x509', '-noout', '-enddate', '-ext', 'subjectAltName'],
                            input=leaf, capture_output=True, timeout=6, env={'LC_ALL': 'C'})
    need(result.returncode == 0, '无法解析证书，请检查 ACME 证书缓存')
    text = result.stdout.decode('ascii', 'replace')
    names = re.findall(r'DNS:([^,\s]+)', text.lower(), re.I)
    need(host in names, '证书域名不符，请核对签发资料')
    expiry = re.search(r'^notAfter=(.+)$', text, re.M)
    need(expiry, '请检查证书到期时间')
    end = dt.datetime.fromtimestamp(ssl.cert_time_to_seconds(expiry[1]), UTC)
    return ssl.PEM_cert_to_DER_cert(leaf.decode('ascii')), end


def verify_cached_chain(chain):
    # For QUIC-only nodes, validate the on-disk TLS chain without pretending to probe UDP.
    with tempfile.TemporaryFile() as f:
        f.write(chain)
        f.seek(0)
        result = subprocess.run([OPENSSL, 'verify', '-purpose', 'sslserver', '-untrusted', '/dev/fd/' + str(f.fileno())],
                                pass_fds=(f.fileno(),), input=chain, capture_output=True, timeout=6)
    need(result.returncode == 0, '磁盘证书链校验失败，请检查中间证书及系统信任库')


def schedule(cert, end, now):
    need(end > now, '证书已过期，请立即检查签发账户和验证端口')
    need(end - now > dt.timedelta(days=21), '证书剩余不超过 21 天，请检查续期日志和验证端口')
    selected = (cert.get('renewal_info') or {}).get('_selectedTime')
    if not selected or selected.startswith('0001-'):
        return '暂无 ARI 计划时间'
    # Python 3.8 requires fractional seconds to have 3 or 6 digits. Go may write nanoseconds.
    selected = re.sub(r'\.(\d+)(?=Z|[+-])', lambda m: '.' + m[1][:6].ljust(6, '0'), selected)
    when = dt.datetime.fromisoformat(selected.replace('Z', '+00:00'))
    need(when.tzinfo is not None and when < end, '计划续期时间异常，请核对 ACME 记录')
    need(now <= when + dt.timedelta(hours=24), '已超过计划续期时间 24 小时，请检查续期日志及签发账户')
    return f'预计续期 {when.astimezone(UTC):%Y-%m-%d %H:%M} UTC'


def managed_targets(model, config):
    nodes = {n['id']: n for n in model['nodes'] if n['enabled']}
    expected = {key for key, n in nodes.items() if n['kind'] in TLS_TCP | TLS_UDP}
    providers = [p for p in config.get('certificate_providers', []) if p.get('type') == 'acme']
    targets = [n for n in config.get('inbounds', []) if n.get('tls', {}).get('certificate_provider')]
    mismatch = '托管配置与实际证书设置不一致，请运行 sbm validate'
    if not providers and not targets and not expected:
        return None, []
    need(len(providers) == 1 and targets, mismatch)
    pr = providers[0]
    acme = model.get('acme') or {}
    need(pr.get('tag') == 'acme-main' and pr.get('provider') in ISSUERS
         and pr['provider'] == acme.get('provider') and pr.get('domain') == [acme.get('domain')]
         and pr.get('email') == acme.get('email'), mismatch)
    need(expected <= {n.get('tag') for n in targets}, mismatch)
    for entry in targets:
        n = nodes.get(entry.get('tag'))
        tls = entry['tls']
        need(n and entry.get('listen_port') == n['port'] and type(n['port']) is int and 0 < n['port'] <= 65535
             and tls.get('certificate_provider') == pr['tag'] and tls.get('enabled') is True
             and tls.get('server_name') == acme['domain'], mismatch)
        if n['kind'] in TLS_TCP | TLS_UDP:
            need(n['kind'] == entry.get('type'), mismatch)
    return pr, targets


def inspect(config=CONFIG, cache=CACHE, now=None):
    # Leave 20s of the 90s systemd timeout for one connect + handshake (5s each)
    # and writing an actionable warning instead of losing the report to a timeout.
    deadline = monotonic() + 70
    now = now or dt.datetime.now(UTC)
    manager = config.with_name('manager.json')
    if not os.path.lexists(manager):
        return 'SKIP 尚无托管配置'
    model = read_json(manager)
    need(model.get('schema') == 2, '请检查管理配置版本')
    need(os.path.lexists(config), '配置文件缺失，请运行 sbm validate')
    pr, targets = managed_targets(model, read_json(config))
    if not pr:
        return 'SKIP 没有启用托管 ACME 的节点'
    invocation = service_state()
    if invocation is None:
        return 'SKIP 服务已停止，运行期间才会自动续期'
    host = pr['domain'][0].lower()
    need(re.fullmatch(r'[a-z0-9-]+(?:\.[a-z0-9-]+)+', host) and Path(pr['data_directory']) == cache,
         '请检查域名及证书缓存目录')
    base = cache / 'certificates' / ISSUERS[pr['provider']][0] / host
    cert = read_json(base / (host + '.json'))['issuer_data']
    account_check(cache, pr, cert)
    regular(base / (host + '.key'), '服务证书密钥缺失，请核对备份')
    chain = read_bytes(base / (host + '.crt'))
    der, end = certificate(host, chain)
    plan = schedule(cert, end, now)
    need(not recent_failure(invocation), '当前服务最近 75 分钟有续期错误，请检查 ACME 日志')
    checked = 0
    for node in targets:
        if node['type'] in TLS_TCP and node.get('listen') in ('0.0.0.0', '127.0.0.1', '::', '::1'):
            need(monotonic() < deadline, '巡检超时，未完成全部 TLS 握手，请检查监听与系统负载')
            need(tls_leaf(host, node) == der, '实际服务与磁盘证书不一致，请检查证书加载')
            checked += 1
    if checked:
        scope = f'本机 TCP 握手通过 {checked} 项'
        if checked < len(targets):
            scope += '，其余入口未实测握手'
    else:
        verify_cached_chain(chain)
        scope = '仅校验磁盘证书，未实测入口握手'
    return f'OK 签发账户一致，{scope}，到期 {end:%Y-%m-%d %H:%M} UTC，{plan}'


def evaluate(**kwargs):
    try:
        return inspect(**kwargs)
    except Problem as ex:
        return 'ALERT ' + str(ex)
    except Exception:
        return 'ALERT 巡检未完成，请核对配置、服务状态及证书缓存'


def read_status(folder=STATE, now=None):
    try:
        path = folder / 'status'
        line = read_bytes(path, 2048).decode('utf8').rstrip('\n')
        need(line.startswith(('OK ', 'SKIP ', 'ALERT ')) and line.isprintable(), '巡检记录格式异常')
        age = (now or dt.datetime.now(UTC)).timestamp() - path.stat().st_mtime
        need(-60 <= age <= 3 * 3600, '巡检记录过期或时钟异常，请检查巡检定时器')
        return line
    except Problem as ex:
        if not os.path.lexists(folder / 'status'):
            return 'ALERT 暂无巡检记录，请检查巡检定时器'
        return 'ALERT ' + str(ex)
    except Exception:
        return 'ALERT 无法读取巡检结果，请检查巡检定时器'


def record(folder=STATE, **kwargs):
    safe_path(folder)
    folder.mkdir(mode=0o755, exist_ok=True)
    info = folder.stat()
    need(info.st_uid == os.geteuid() and not info.st_mode & 0o022, '请检查巡检目录权限')
    target = folder / 'status'
    if os.path.lexists(target):
        regular(target, '巡检文件异常，请检查路径', 2048)
    text = evaluate(**kwargs)
    tmp = None
    try:
        with tempfile.NamedTemporaryFile(mode='w', encoding='utf8', dir=folder, delete=False) as f:
            tmp = f.name
            f.write(text + '\n')
            f.flush()
            os.fchmod(f.fileno(), 0o644)
            os.fsync(f.fileno())
        os.replace(tmp, target)
    finally:
        if tmp and os.path.exists(tmp):
            os.unlink(tmp)
    return text


def main(argv=None):
    args = sys.argv[1:] if argv is None else argv
    if args == ['status']:
        text = read_status()
    elif args == ['run']:
        try:
            text = record()
        except Exception:
            text = 'ALERT 巡检状态写入失败，请检查磁盘空间及目录权限'
    else:
        print('用法：cert_watch.py run|status', file=sys.stderr)
        return 2
    print(text)
    return int(text.startswith('ALERT '))


if __name__ == '__main__':
    sys.exit(main())
