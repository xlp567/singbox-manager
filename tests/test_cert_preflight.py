"""ACME order prerequisites. No live networking, services, or journal reads."""
import datetime as dt
import ipaddress
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from common import engine, model
from sbm.core import cert_preflight as pre


class Preflight(unittest.TestCase):
    def mock(self, target, name, **kw):
        p = patch.object(target, name, **kw)
        self.addCleanup(p.stop)
        return p.start()

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.cache = Path(folder.name).resolve()
        self.provider = engine.compile_config(model())['certificate_providers'][0]
        self.calls = self.mock(pre.subprocess, 'run', side_effect=self.output)
        self.disk = self.mock(pre.shutil, 'disk_usage')
        self.disk.return_value.free = 128 * 1024 * 1024
        self.server = '192.0.2.1'
        self.other = '2001:db8::1'
        self.confirmed = self.mock(pre.network_policy, 'confirmed_load', return_value=[])
        self.mock(pre.network_policy, 'is_public', side_effect=lambda a: str(a) in (self.server, self.other))
        self.v4 = 'node.example.com. 12 IN A ' + self.server
        self.v6 = 'node.example.com. 12 IN AAAA ' + self.other
        self.header = ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 42\n'
        self.links = [{'flags': ['UP'], 'operstate': 'UP', 'addr_info': [
            {'scope': 'global', 'local': self.server}, {'scope': 'global', 'local': self.other}]}]
        self.answers = {'timedatectl': 'yes', 'ss': '', 'journalctl': ''}

    def output(self, args, **kw):
        self.assertGreater(kw['timeout'], 0)
        self.assertTrue(kw['capture_output'])
        self.assertNotIn('node.example.com', ' '.join(args))
        if args[0] == 'ip':
            text = json.dumps(self.links)
        elif args[0] == 'dig':
            family = kw['input'].decode().split()[1]
            text = self.header + {'A': self.v4, 'AAAA': self.v6}[family]
        else:
            text = self.answers[args[0]]
        return subprocess.CompletedProcess(args, 0, text.encode(), b'')

    def blocked(self, reason):
        with self.assertRaisesRegex(ValueError, reason) as error:
            pre.check(self.provider, self.cache)
        for value in (self.server, self.other, 'node.example.com', str(self.cache)):
            self.assertNotIn(value, str(error.exception))

    def test_dual_stack_and_challenge_ports(self):
        for tls, port in ((False, 80), (True, 443)):
            self.provider.update(disable_http_challenge=tls, disable_tls_alpn_challenge=not tls)
            pre.check(self.provider, self.cache)
            calls = [c.args[0] for c in self.calls.call_args_list]
            self.assertEqual([a[0] for a in calls], ['timedatectl', 'ss', 'dig', 'dig', 'ip'])
            self.assertEqual(calls[1][-1], ':' + str(port))
            self.calls.reset_mock()

    def test_single_stack_and_cname(self):
        self.v6 = ''
        self.v4 = 'www.example.com. 12 IN CNAME node.example.com.\n' + self.v4
        pre.check(self.provider, self.cache)
        self.v4 = ''
        self.blocked('DNS')

    def test_all_answers_must_match_even_if_one_family_already_matches(self):
        self.links[0]['addr_info'].pop()
        self.blocked('本机公网')
        self.confirmed.return_value = [ipaddress.ip_address(self.other)]
        pre.check(self.provider, self.cache)
        self.v4 += '\nnode.example.com. 12 IN A 127.0.0.1'
        self.blocked('本机公网')

    def test_down_or_tentative_address_does_not_count(self):
        self.links[0]['operstate'] = 'DOWN'
        self.blocked('本机公网')
        self.links[0]['operstate'] = 'UP'
        self.links[0]['addr_info'][0]['tentative'] = True
        self.blocked('本机公网')

    def test_dns_error_is_not_nodata(self):
        self.header = self.header.replace('NOERROR', 'SERVFAIL')
        self.blocked('DNS')
        def timeout(args, **kw):
            if args[0] == 'dig':
                raise subprocess.TimeoutExpired(['dig', 'node.example.com'], 15)
            return self.output(args, **kw)
        self.calls.side_effect = timeout
        self.blocked('DNS')

    def test_missing_host_tools_and_bad_interface_data_are_sanitized(self):
        self.links = [{'flags': ['UP'], 'addr_info': [{'scope': 'global', 'local': 'not-an-address'}]}]
        self.blocked('本机公网')
        self.calls.side_effect = FileNotFoundError('node.example.com')
        self.blocked('时间同步')

    def test_no_ambiguous_challenge_or_invalid_host(self):
        for extra in ({'domain': []}, {'domain': ['a.example.com', 'b.example.com']},
                      {'domain': ['-f.example.com']}, {'domain': ['a.example.com\n@bad']},
                      {'disable_tls_alpn_challenge': False}, {'disable_http_challenge': True},
                      {'disable_tls_alpn_challenge': 1}, {'alternative_http_port': 8080}):
            with self.subTest(extra=extra), self.assertRaises(ValueError):
                pre.check(dict(self.provider, **extra), self.cache)
        self.calls.assert_not_called()

    def test_port_conflict_disk_and_ntp(self):
        self.answers['ss'] = 'LISTEN ' + self.server
        self.blocked('TCP 80')
        self.answers['timedatectl'] = 'no'
        self.blocked('时间同步')
        self.disk.return_value.free = 0
        self.blocked('空间')

    def test_locks_and_unsafe_paths_are_left_untouched(self):
        folder = self.cache / 'locks'
        folder.mkdir()
        pre.check_idle(self.cache)
        item = folder / 'issuance.lock'
        item.write_text('held')
        self.blocked('锁目录')
        self.assertEqual(item.read_text(), 'held')
        folder.rename(self.cache / 'aside')
        folder.symlink_to(self.cache / 'aside')
        with self.assertRaises(ValueError):
            pre.check_idle(self.cache)
        self.assertTrue(folder.is_symlink())

    def test_retry_after_formats_and_most_restrictive(self):
        stamp = dt.datetime(2030, 1, 1, tzinfo=dt.timezone.utc).timestamp()
        for value in ('60', 'Tue, 01 Jan 2030 00:01:00 GMT', '2030-01-01 00:01:00 UTC',
                      '2030-01-01T00:01:00Z', '2030-01-01T01:01:00+01:00'):
            self.assertEqual(pre.retry_after('Retry-After: 12, retry after ' + value, stamp), stamp + 60)
        self.assertEqual(pre.retry_after('retry after 2030-02-31 00:00:00 UTC', stamp), 0)
        self.assertEqual(pre.retry_after('not specified', stamp), 0)
        self.assertEqual(pre.retry_after('retry after 2030-01-01T00:01:00.000001Z', stamp), stamp + 61)

    def test_retry_window_uses_event_timestamp_and_current_invocation(self):
        invocation = 'a' * 32
        clock = self.mock(pre.time, 'time', return_value=150)
        rows = [{'MESSAGE': 'HTTP 429 retry-after: 180', '__REALTIME_TIMESTAMP': '100000000'},
                {'MESSAGE': 'ACME rateLimited retry after 60', '__REALTIME_TIMESTAMP': '140000000'}]
        self.answers['journalctl'] = '\n'.join(map(json.dumps, rows))
        self.assertEqual(pre.retry_delay(invocation), 130)
        self.assertIn('_SYSTEMD_INVOCATION_ID=' + invocation, self.calls.call_args.args[0])
        clock.return_value = 300
        self.assertEqual(pre.retry_delay(invocation), 0)
        rows[0]['MESSAGE'] = 'ACME rateLimited'
        self.answers['journalctl'] = json.dumps(rows[0])
        self.assertEqual(pre.retry_delay(invocation), 7 * 86400 - 200)

    def test_rate_limit_formats_and_oversized_journal(self):
        self.mock(pre.time, 'time', return_value=101)
        for message in ('ACME too many failed authorizations', 'rate_limited', 'HTTP/2 429', 'Status: 429'):
            self.answers['journalctl'] = json.dumps({'MESSAGE': message, '__REALTIME_TIMESTAMP': '100000000'})
            self.assertEqual(pre.retry_delay('a' * 32), 7 * 86400 - 1)
        self.answers['journalctl'] = (self.answers['journalctl'] + '\n') * 65
        with self.assertRaises(ValueError):
            pre.retry_delay('a' * 32)

    def test_unreadable_journal_is_not_a_clean_result(self):
        invocation = 'a' * 32
        self.assertEqual(pre.retry_delay(invocation), 0)
        self.answers['journalctl'] = 'malformed'
        with self.assertRaises(ValueError):
            pre.retry_delay(invocation)
        self.calls.side_effect = None
        self.calls.return_value = subprocess.CompletedProcess([], 1, b'', b'')
        self.assertEqual(pre.retry_delay(invocation), 0)
        self.calls.return_value = subprocess.CompletedProcess([], 1, b'', b'node.example.com')
        with self.assertRaisesRegex(ValueError, '日志') as error:
            pre.retry_delay(invocation)
        self.assertNotIn('node.example.com', str(error.exception))
        with self.assertRaises(ValueError):
            pre.retry_delay('invalid')
