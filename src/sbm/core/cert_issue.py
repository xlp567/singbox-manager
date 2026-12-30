"""One bounded, isolated ACME attempt. Activation is a separate transaction."""
import datetime as dt
import json
import os
from pathlib import Path
import re
import secrets
import select
import socket
import ssl
import subprocess
import tempfile
import time

from . import cert_backup, cert_preflight, cert_watch as watch


class IssueError(ValueError):
    """Only safe messages and delay hints cross this boundary."""

    def __init__(self, message, retry_after=None):
        super().__init__(message)
        self.retry_after = retry_after


def _require(condition, message):
    if not condition:
        raise IssueError(message)


def _provider(pr):
    # Keep this in sync with ConfigurationCompiler. Never forward custom CA
    # endpoints, challenge hooks, DNS credentials, proxies or extra options.
    fields = {'type', 'tag', 'domain', 'default_server_name', 'data_directory', 'email',
              'provider', 'key_type', 'disable_http_challenge', 'disable_tls_alpn_challenge'}
    invalid = '仅支持管理器生成的单域名正式 ACME 配置'
    _require(type(pr) is dict and set(pr) == fields and pr['type'] == 'acme'
             and pr['tag'] == 'acme-main' and pr['provider'] in watch.ISSUERS
             and pr['key_type'] in ('p256', 'rsa2048'), invalid)
    http, tls = pr['disable_http_challenge'], pr['disable_tls_alpn_challenge']
    _require(type(http) is bool and type(tls) is bool and http != tls, invalid)
    host = pr['default_server_name']
    _require(pr['domain'] == [host] and len(host) <= 253 and '.' in host and not re.fullmatch('[0-9.]+', host)
             and all(re.fullmatch('[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?', part)
                     for part in host.split('.')), invalid)
    _require(re.fullmatch(r'[a-zA-Z0-9_+.-]+@[a-zA-Z0-9.-]+\.[a-zA-Z0-9-]+', pr['email'])
             and '..' not in pr['email'] and not pr['email'].startswith('.'), invalid)
    _require(Path(pr['data_directory']).is_absolute() and '..' not in Path(pr['data_directory']).parts, invalid)
    return host


def _account(cache, pr):
    issuer, authority = watch.ISSUERS[pr['provider']]
    name = pr['email'].lower().replace('+', '_plus_')
    home = cache / 'acme' / issuer / 'users' / name
    record = home / (name.split('@')[0] + '.json')
    url = watch.read_json(record)['location']
    watch.account_check(cache, pr, {'account': url})
    _require(re.fullmatch('https://' + re.escape(authority) + r'/[a-zA-Z0-9._~/-]+', url),
             '签发账户地址不符合当前签发机构')
    # Return only the public part. Pass neither email nor key in argv.
    key = subprocess.run([watch.OPENSSL, 'pkey', '-passin', 'pass:', '-pubout'],
                         input=watch.read_bytes(record.with_suffix('.key')), capture_output=True,
                         timeout=6, env={'LC_ALL': 'C'})
    _require(key.returncode == 0 and key.stdout, '签发账户密钥不可用，请核对可信备份')
    return url, key.stdout


def _base(cache, pr, host):
    return cache / 'certificates' / watch.ISSUERS[pr['provider']][0] / host / host


def validate(cache: Path, provider: dict, min_days: int = 0):
    """Return (leaf DER, expiry UTC) only after key, account and trust verification."""
    try:
        host = _provider(provider)
        _require(type(min_days) is int and min_days >= 0, '有效期要求无效')
        base = _base(Path(cache), provider, host)

        def file(ext):
            path = Path(str(base) + ext)
            watch.regular(path, '证书资料不完整')
            _require(path.stat().st_nlink == 1, '证书资料存在外部链接')
            return path

        meta = watch.read_json(file('.json'))['issuer_data']
        _require(meta['account'] == _account(Path(cache), provider)[0], '证书签发账户与当前账户不一致')
        cert, key = file('.crt'), file('.key')
        chain = watch.read_bytes(cert)
        der, end = watch.certificate(host, chain)
        _require(end > dt.datetime.now(watch.UTC) + dt.timedelta(days=min_days), '证书已过期或剩余有效期不足')
        watch.verify_cached_chain(chain)
        try:
            # This checks public/private key correspondence without exporting the key.
            ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain(cert, key, password=b'')
        except ssl.SSLError:
            raise IssueError('证书与私钥不匹配或私钥损坏') from None
        return der, end
    except IssueError:
        raise
    except watch.Problem as exc:
        raise IssueError(str(exc)) from None
    except Exception:
        raise IssueError('证书或签发账户资料校验失败') from None


def _check_output(data):
    # Inspect bounded, in-memory output only. Stop on the first failure
    # instead of inheriting a second background retry loop.
    text = data.decode('utf8', 'replace')
    now = int(time.time())
    delay = max(0, cert_preflight.retry_after(text, now) - now)
    if delay or re.search(r'(?i)rate[-_ ]?limit|too many (?:requests|certificates|failed)|(?:http|status)[: ]+429', text):
        raise IssueError('签发机构限流，请等待冷却结束', delay or cert_preflight.RATE_FALLBACK)
    if re.search(r'(?i)failed to (?:obtain|renew)|failed authorization|unauthorized|challenge failed|'
                 r'could not get certificate|will retry|validating authorization|\b(?:ERROR|FATAL)\b', text):
        raise IssueError('隔离签发失败，请检查签发账户、域名解析和验证端口')


def _wait(proc, cache, pr, port):
    host = pr['default_server_name']
    base = _base(cache, pr, host)
    tail = b''
    deadline = time.monotonic() + 120
    while time.monotonic() < deadline:
        if select.select([proc.stdout], [], [], 0.25)[0]:
            chunk = os.read(proc.stdout.fileno(), 8192)
            tail = (tail + chunk)[-16384:]
            _check_output(tail)
            _require(chunk, '隔离签发进程已退出')
        _require(proc.poll() is None, '隔离签发进程已退出')
        if all(Path(str(base) + ext).is_file() for ext in ('.json', '.crt', '.key')):
            # The leaf may be persisted shortly before CertMagic updates memory.
            for _ in range(5):
                if proc.poll() is not None or time.monotonic() >= deadline:
                    break
                try:
                    return watch.tls_leaf(host, {'type': 'anytls', 'listen_port': port})
                except watch.Problem:
                    time.sleep(0.35)
            raise IssueError('隔离签发后本机 TLS 握手未通过')
    raise IssueError('隔离签发已超时，请检查验证条件')


def _run(binary, config, cache, pr, port):
    args = ['-c', config]
    options = dict(stdin=subprocess.DEVNULL, cwd=cache,
                   env={'HOME': str(cache), 'PATH': '/usr/sbin:/usr/bin:/sbin:/bin', 'LC_ALL': 'C'})
    check = subprocess.run([binary, 'check', *args], timeout=20, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, **options)
    _require(check.returncode == 0, '当前 sing-box 未通过隔离签发配置检查')
    with subprocess.Popen([binary, 'run', *args], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          **options) as proc:
        try:
            return _wait(proc, cache, pr, port)
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=5)


def issue(binary: Path, provider: dict, staging: Path) -> None:
    """Obtain in a private account-only workspace. Never deploy or restart."""
    try:
        host = _provider(provider)
        cache = Path(staging)
        watch.safe_path(cache)
        live = Path(provider['data_directory']).resolve()
        _require(cache != live and live not in cache.parents and cache not in live.parents
                 and cache.stat().st_uid == os.geteuid() and not cache.stat().st_mode & 0o077
                 and {f.name for f in cache.iterdir()} == {'acme'}, '请使用仅含账户副本的私有隔离目录')
        # Bound size and depth, reject unsafe owners, special files and links.
        cert_backup.digest(cache)
        original = _account(cache, provider)
        accounts = set((cache / 'acme').rglob('*.json'))
        with socket.socket() as sock:
            sock.bind(('127.0.0.1', 0))
            port = sock.getsockname()[1]
        isolated = dict(provider, data_directory=str(cache))
        config = {'log': {'level': 'warn'}, 'certificate_providers': [isolated],
                  'inbounds': [{'type': 'anytls', 'listen': '127.0.0.1', 'listen_port': port,
                                'users': [{'password': secrets.token_urlsafe(32)}],
                                'tls': {'enabled': True, 'certificate_provider': isolated['tag'],
                                        'server_name': host}}],
                  'outbounds': [{'type': 'direct'}]}
        with tempfile.NamedTemporaryFile('w', dir=cache, suffix='.json') as f:
            json.dump(config, f)
            f.flush()
            leaf = _run(str(Path(binary).resolve(strict=True)), f.name, cache, provider, port)
        cert_backup.digest(cache)
        _require(_account(cache, provider) == original and set((cache / 'acme').rglob('*.json')) == accounts,
                 '隔离签发期间账户发生变化，拒绝部署')
        der, _ = validate(cache, provider, min_days=7)
        _require(leaf == der, '隔离握手证书与候选证书不一致')
    except IssueError:
        raise
    except watch.Problem as exc:
        raise IssueError(str(exc)) from None
    except Exception:
        raise IssueError('无法安全完成隔离签发，请核对账户与运行环境') from None
