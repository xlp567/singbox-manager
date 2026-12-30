"""Read-only checks before a managed ACME order. Never print DNS or journal data."""
import datetime as dt
import email.utils
import ipaddress
import json
import math
from pathlib import Path
import re
import shutil
import stat
import subprocess
import time

from . import cert_watch, network_policy

STATE = Path('/var/lib/singbox-manager')
RATE_FALLBACK = 7 * 86400
_DOMAIN = re.compile(r'(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,62}', re.I | re.ASCII)
_RATE = (r'rate[-_ ]?limit(?:ed| exceeded)|too many (?:failed|certificates|new|requests)|'
         r'retry[-_ ]after|(?:http(?:/[0-9.]+)?|status)[: ]+429')
_AFTER = re.compile(r'retry[-_ ]after["\s:=]+(\d{4}-\d\d-\d\d[ T]\d\d:\d\d:\d\d(?:\.\d+)?(?: UTC|Z|[+-]\d\d:\d\d)|'
                    r'[a-z]{3}, \d{1,2} [a-z]{3} \d{4} \d\d:\d\d:\d\d GMT|\d{1,10}(?![\d-]))', re.I)


def _require(condition, message):
    if not condition:
        raise ValueError(message)


def _command(args, *, data=None):
    result = subprocess.run(args, input=data, capture_output=True, timeout=15,
                            env={'PATH': '/usr/sbin:/usr/bin:/sbin:/bin', 'LC_ALL': 'C'})
    if args[0] == 'journalctl' and result.returncode == 1 and not result.stdout and not result.stderr:
        return ''  # no --grep matches on some systemd versions
    if result.returncode or result.stderr:
        raise ValueError
    return result.stdout.decode('utf-8')


def check_idle(cache: Path) -> None:
    """Do not remove seemingly stale locks. Only CertMagic can reclaim its locks."""
    try:
        locks = cache / 'locks'
        if not cache.is_absolute() or cache.resolve(strict=True) != cache or not cache.is_dir():
            raise ValueError
        try:
            info = locks.lstat()
        except FileNotFoundError:
            return
        if not stat.S_ISDIR(info.st_mode) or any(locks.iterdir()):
            raise ValueError
    except (ValueError, OSError, RuntimeError, AttributeError, TypeError):
        raise ValueError('无法确认 ACME 缓存空闲，请等待内置续期完成并检查锁目录，勿删除锁文件') from None


def _dns(host):
    # Query both families independently. An empty NOERROR answer is different
    # from a SERVFAIL or timeout. Feed the FQDN via stdin, not process arguments.
    answers = set()
    for kind, version in (('A', 4), ('AAAA', 6)):
        output = _command(['dig', '-r', '+time=3', '+tries=1', '+noall', '+comments',
                           '+answer', '-f', '-'], data=(host + '. ' + kind + '\n').encode('ascii'))
        if re.findall(r'\bstatus: (\w+),', output) != ['NOERROR']:
            raise ValueError
        for line in output.splitlines():
            if not line.strip() or line.startswith(';'):
                continue
            _, _, rr_class, record, value = line.split()
            if record == 'CNAME':
                continue
            address = ipaddress.ip_address(value)
            if rr_class != 'IN' or record != kind or address.version != version:
                raise ValueError
            answers.add(address)
    return answers


def _local_addresses():
    links = json.loads(_command(['ip', '-j', 'address', 'show', 'up']))
    addresses = set(network_policy.confirmed_load(STATE))
    for link in links:
        if 'UP' not in link.get('flags', []) or link.get('operstate') == 'DOWN':
            continue
        for info in link.get('addr_info', []):
            if info.get('scope') == 'global' and not info.get('tentative') and not info.get('dadfailed'):
                addresses.add(ipaddress.ip_address(info['local']))
    return addresses


def check(provider: dict, cache: Path) -> None:
    """Check local prerequisites, without claiming to probe the public firewall."""
    message = '证书验证方式或域名不受支持，请核对托管配置'
    try:
        names = provider['domain']
        _require(isinstance(names, list) and len(names) == 1 and len(names[0]) <= 253
                 and _DOMAIN.fullmatch(names[0]) and not names[0].endswith('-')
                 and provider['provider'] in cert_watch.ISSUERS, message)
        http_off, tls_off = provider['disable_http_challenge'], provider['disable_tls_alpn_challenge']
        _require(type(http_off) is bool and type(tls_off) is bool and http_off != tls_off
                 and not any(provider.get(k) for k in ('alternative_http_port', 'alternative_tls_port',
                                                       'dns01_challenge')), message)
        message = '无法确认 ACME 缓存空闲，请检查锁目录，勿删除锁文件'
        check_idle(cache)
        message = '证书存储空间不足或无法读取，请检查磁盘空间'
        _require(shutil.disk_usage(cache).free >= 64 * 1024 * 1024, message)
        message = '未确认系统时间已同步，请检查时间同步服务'
        _require(_command(['timedatectl', 'show', '-p', 'NTPSynchronized', '--value']).strip() == 'yes', message)
        port = 443 if http_off else 80
        message = f'验证端口 TCP {port} 被占用或无法检查，已停止申请，未修改其他服务'
        _require(not _command(['ss', '-H', '-ltn', 'sport', '=', ':' + str(port)]).strip(), message)
        message = '无法可靠获取域名 A 和 AAAA 记录，请检查 DNS'
        addresses = _dns(names[0])
        _require(addresses, message)
        message = '域名解析未全部指向本机公网地址，请核对 A、AAAA、CDN 及已确认的 NAT 地址'
        _require(all(network_policy.is_public(a) for a in addresses)
                 and addresses <= _local_addresses(), message)
    except (ValueError, KeyError, TypeError, OSError, AttributeError, subprocess.SubprocessError):
        raise ValueError(message) from None


def retry_after(text: str, timestamp: float) -> int:
    """Absolute UNIX deadline from a Retry-After header or ACME error, else 0."""
    deadline = 0
    for match in _AFTER.finditer(text):
        value = match[1]
        try:
            if value.isdigit():
                target = timestamp + int(value)
            elif ',' in value:
                target = email.utils.parsedate_to_datetime(value).timestamp()
            else:
                value = re.sub(r' UTC$|Z$', '+00:00', value, flags=re.I)
                fractional = re.search(r'\.\d*[1-9]', value)
                value = re.sub(r'\.\d+(?=[+-])', '', value)
                target = dt.datetime.fromisoformat(value).timestamp() + int(bool(fractional))
            deadline = max(deadline, math.ceil(target))
        except (ValueError, OverflowError, OSError):
            continue
    return deadline


def retry_delay(invocation: str) -> int:
    """Respect the latest deadline, anchored to the event, never the next poll."""
    try:
        if not re.fullmatch('[a-f0-9]{32}', invocation):
            raise ValueError
        rows = _command(['journalctl', '-q', '--no-pager', '-u', cert_watch.SERVICE,
                         '--since=-8days', '-n', '65', '--grep', '(?i)' + _RATE, '-o', 'json',
                         '--output-fields=MESSAGE', '_SYSTEMD_INVOCATION_ID=' + invocation]).splitlines()
        if len(rows) >= 65:
            raise ValueError
        deadline = 0
        for row in rows:
            event = json.loads(row)
            timestamp = int(event['__REALTIME_TIMESTAMP']) / 1_000_000
            if timestamp <= 0:
                raise ValueError
            message = event['MESSAGE']
            # The issuer may omit a deadline in logs. Avoid immediate reorders.
            if re.search(_RATE, message, re.I):
                deadline = max(deadline, retry_after(message, timestamp) or timestamp + RATE_FALLBACK)
        return max(0, math.ceil(deadline - time.time()))
    except (ValueError, KeyError, TypeError, OverflowError, OSError, subprocess.SubprocessError):
        raise ValueError('无法确认签发机构的重试时间，请先检查续期日志') from None
