"""Public fixtures only. Never invoke a host service or contact an ACME endpoint."""
import contextlib
import datetime as dt
import io
import json
import os
from pathlib import Path
import shutil
import ssl
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from common import engine, model
from sbm.core import cert_watch as watch


class WatchTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        self.conf = self.root / 'config.json'
        self.cache = self.root / 'acme'
        self.status = self.root / 'results'
        self.now = dt.datetime(2030, 1, 1, tzinfo=watch.UTC)
        self.m = model()
        self.expiry = self.now + dt.timedelta(days=45)
        self.options = dict(config=self.conf, cache=self.cache, now=self.now)

    def mock(self, name, **kwargs):
        p = patch.object(watch, name, **kwargs)
        self.addCleanup(p.stop)
        return p.start()

    def prepare(self, kinds=None, provider='letsencrypt'):
        if kinds is not None:
            self.m['nodes'] = [n for n in self.m['nodes'] if n['kind'] in kinds]
        self.m['acme'].update(provider=provider, email='Admin+notify@example.com')
        engine.save(self.root / 'manager.json', self.m)
        self.cfg = engine.compile_config(self.m)
        for pr in self.cfg.get('certificate_providers', []):
            pr['data_directory'] = str(self.cache)
        engine.save(self.conf, self.cfg)
        issuer, authority = watch.ISSUERS[provider]
        self.cert_dir = self.cache / 'certificates' / issuer / 'node.example.com'
        self.cert_dir.mkdir(parents=True)
        self.user_dir = self.cache / 'acme' / issuer / 'users' / 'admin_plus_notify@example.com'
        self.user_dir.mkdir(parents=True)
        self.owner = 'https://' + authority + '/acme/acct/123'
        self.user_record = self.user_dir / 'admin_plus_notify.json'
        engine.save(self.user_record, {'location': self.owner, 'status': 'valid'})
        self.user_record.with_suffix('.key').write_bytes(b'fixture')
        self.metadata = self.cert_dir / 'node.example.com.json'
        engine.save(self.metadata, {'issuer_data': {'account': self.owner}})
        self.metadata.with_suffix('.crt').write_bytes(b'fixture')
        self.metadata.with_suffix('.key').write_bytes(b'fixture')
        self.active = self.mock('service_state', return_value='a'*32)
        self.log = self.mock('recent_failure', return_value=False)
        self.mock('certificate', return_value=(b'leaf', self.expiry))
        self.handshake = self.mock('tls_leaf', return_value=b'leaf')
        self.verify = self.mock('verify_cached_chain')

    def check(self, prefix):
        line = watch.evaluate(**self.options)
        self.assertTrue(line.startswith(prefix + ' '), line)
        for raw in ('node.example.com', '@example.com', str(self.root), '/acct/', 'fixture'):
            self.assertNotIn(raw, line)
        self.assertEqual(len(line.splitlines()), 1)
        return line

    def test_empty_install_and_unmanaged_config_are_skipped(self):
        self.check('SKIP')
        self.conf.write_text('not ours')
        self.check('SKIP')

    def test_disabled_and_non_acme_builtin_nodes_are_skipped(self):
        for n in self.m['nodes']:
            n['enabled'] = n['kind'] in ('reality', 'shadowsocks')
        self.prepare()
        self.check('SKIP')
        self.active.assert_not_called()

    def test_all_tcp_protocols_and_both_udp_types(self):
        self.prepare()
        result = self.check('OK')
        self.assertIn('未实测', result)
        self.assertIn('暂无 ARI', result)
        self.assertCountEqual([call.args[1]['type'] for call in self.handshake.call_args_list],
                              ['anytls', 'trojan', 'vless', 'vmess', 'naive'])
        self.log.assert_called_once_with('a'*32)

    def test_udp_only_checks_cached_chain_without_claiming_handshake(self):
        self.prepare(['hysteria2', 'tuic'])
        self.assertIn('未实测入口握手', self.check('OK'))
        self.handshake.assert_not_called()
        self.verify.assert_called_once_with(b'fixture')
        self.verify.side_effect = watch.Problem('磁盘证书链校验失败')
        self.check('ALERT')

    def test_zerossl_does_not_reuse_unrelated_cache(self):
        self.prepare(['trojan'], provider='zerossl')
        self.check('OK')
        self.user_record.unlink()
        other = self.cache / 'acme' / watch.ISSUERS['letsencrypt'][0] / 'users' / self.user_dir.name
        other.mkdir(parents=True)
        engine.save(other / 'old.json', {'location': self.owner, 'status': 'valid'})
        self.check('ALERT')

    def test_older_account_cannot_be_mistaken_for_current_production_owner(self):
        self.prepare()
        engine.save(self.metadata, {'issuer_data': {'account': self.owner + '-old'}})
        self.assertIn('账户不一致', self.check('ALERT'))
        self.handshake.assert_not_called()
        engine.save(self.metadata, {'issuer_data': {}})
        self.assertIn('缺少签发账户', self.check('ALERT'))

    def test_missing_account_key_or_cert_key(self):
        self.prepare()
        for f in (self.user_record.with_suffix('.key'), self.metadata.with_suffix('.key')):
            f.unlink()
            self.assertIn('密钥缺失', self.check('ALERT'))
            f.write_bytes(b'fixture')

    def test_no_key_contents_are_read(self):
        self.prepare()
        read = watch.read_bytes
        with patch.object(watch, 'read_bytes', wraps=read) as reads:
            self.check('OK')
        self.assertFalse(any(item.args[0].suffix == '.key' for item in reads.call_args_list))

    def test_no_nonlocal_probes_on_bespoke_bind(self):
        self.prepare(['trojan'])
        self.cfg['inbounds'][0]['listen'] = '192.0.2.1'
        engine.save(self.conf, self.cfg)
        self.assertIn('未实测', self.check('OK'))
        self.handshake.assert_not_called()

    def test_detects_missing_or_divergent_config(self):
        self.prepare()
        self.conf.unlink()
        self.check('ALERT')
        for key, value in [('email', 'other@example.com'), ('domain', ['other.example.com']),
                           ('data_directory', '/tmp'), ('tag', 'changed')]:
            config = engine.compile_config(self.m)
            config['certificate_providers'][0][key] = value
            engine.save(self.conf, config)
            self.check('ALERT')
        self.cfg.pop('certificate_providers')
        engine.save(self.conf, self.cfg)
        self.check('ALERT')
        self.handshake.assert_not_called()

    def test_malformed_records_dont_disclose_values(self):
        self.prepare()
        self.metadata.write_text('fixture')
        self.check('ALERT')
        self.conf.write_text('fixture')
        self.check('ALERT')

    def test_inactive_service_does_not_raise_an_alarm(self):
        self.prepare()
        self.active.return_value = None
        self.check('SKIP')
        self.handshake.assert_not_called()
        self.active.side_effect = watch.Problem('服务异常')
        self.check('ALERT')

    def test_mismatched_live_certificate_and_log_errors(self):
        self.prepare()
        self.handshake.return_value = b'old leaf'
        self.assertIn('磁盘证书不一致', self.check('ALERT'))
        self.log.return_value = True
        self.assertIn('75 分钟', self.check('ALERT'))

    def test_ari_deadline_utc_with_nanoseconds(self):
        self.prepare()
        def put(selected):
            engine.save(self.metadata, {'issuer_data': {'account': self.owner, 'renewal_info': {'_selectedTime':selected}}})
        put('2029-12-31T08:00:00.000000000+08:00')
        self.assertIn('预计续期 2029-12-31 00:00 UTC', self.check('OK'))
        put('2029-12-30T23:59:59.9Z')
        self.assertIn('24 小时', self.check('ALERT'))
        put('0001-01-01T00:00:00Z')
        self.assertIn('暂无 ARI', self.check('OK'))
        put('2030-03-01T00:00:00Z')
        self.check('ALERT')

    def test_expiration_thresholds(self):
        self.prepare()
        for days, warning in [(21, '21 天'), (0, '过期'), (-1, '过期')]:
            self.options['now'] = self.expiry - dt.timedelta(days=days)
            self.assertIn(warning, self.check('ALERT'))

    def test_status_persists_and_recovers(self):
        self.prepare()
        self.assertTrue(watch.read_status(self.status).startswith('ALERT '))
        self.handshake.side_effect = OSError('fixture')
        text = watch.record(self.status, **self.options)
        self.assertNotIn('fixture', text)
        self.assertEqual(watch.read_status(self.status), text)
        self.handshake.side_effect = None
        watch.record(self.status, **self.options)
        self.assertTrue(watch.read_status(self.status).startswith('OK '))
        self.assertEqual((self.status / 'status').stat().st_mode & 0o777, 0o644)
        dt_now = dt.datetime.now(watch.UTC) + dt.timedelta(hours=4)
        self.assertTrue(watch.read_status(self.status, dt_now).startswith('ALERT '))

    def test_status_refuses_symlink_and_does_not_clobber_target(self):
        self.status.mkdir()
        dest = self.root / 'target'
        dest.write_text('fixture')
        (self.status / 'status').symlink_to(dest)
        with self.assertRaises(watch.Problem):
            watch.record(self.status, **self.options)
        self.assertTrue(watch.read_status(self.status).startswith('ALERT '))
        self.assertEqual(dest.read_text(), 'fixture')
        alias = self.root / 'alias'
        alias.symlink_to(self.status)
        with self.assertRaises(watch.Problem):
            watch.record(alias, **self.options)

    def test_status_atomic_failure_preserves_previous_and_cleans_temp(self):
        self.status.mkdir()
        dest = self.status / 'status'
        dest.write_text('OK previous\n')
        with patch.object(watch.os, 'replace', side_effect=OSError('disk full')), self.assertRaises(OSError):
            watch.record(self.status, **self.options)
        self.assertEqual(dest.read_text(), 'OK previous\n')
        self.assertEqual(list(self.status.iterdir()), [dest])

    def test_missing_current_invocation_and_journal_no_match(self):
        with patch.object(subprocess, 'run') as run:
            run.return_value = subprocess.CompletedProcess([], 0, b'LoadState=loaded\nActiveState=inactive\n', b'')
            self.assertIsNone(watch.service_state())
            run.return_value = subprocess.CompletedProcess([], 0, b'LoadState=loaded\nActiveState=failed\n', b'')
            with self.assertRaises(watch.Problem):
                watch.service_state()
            run.return_value = subprocess.CompletedProcess([], 0, b'LoadState=loaded\nActiveState=active\nInvocationID=' + b'c'*32, b'')
            self.assertEqual(watch.service_state(), 'c'*32)
            run.return_value = subprocess.CompletedProcess([], 1, b'', b'')
            self.assertFalse(watch.recent_failure('c'*32))
            self.assertIn('_SYSTEMD_INVOCATION_ID='+'c'*32, run.call_args.args[0])
            run.return_value = subprocess.CompletedProcess([], 1, b'', b'error')
            with self.assertRaises(watch.Problem):
                watch.recent_failure('c'*32)

    def test_missing_masked_or_unknown_unit_is_not_a_deliberate_stop(self):
        with patch.object(subprocess, 'run') as run:
            for load in (b'LoadState=masked\n', b'LoadState=not-found\n', b''):
                run.return_value = subprocess.CompletedProcess([], 0, load + b'ActiveState=inactive\n', b'')
                with self.assertRaisesRegex(watch.Problem, '未加载'):
                    watch.service_state()
                self.assertIn('LoadState', run.call_args.args[0])

    def test_unmerged_usr_systemd_commands(self):
        loaded = subprocess.CompletedProcess([], 0, b'LoadState=loaded\nActiveState=inactive\n', b'')
        empty = subprocess.CompletedProcess([], 1, b'', b'')
        with patch.object(subprocess, 'run', side_effect=[FileNotFoundError(), loaded, FileNotFoundError(), empty]) as run:
            self.assertIsNone(watch.service_state())
            self.assertFalse(watch.recent_failure('a'*32))
            self.assertEqual([call.args[0][0] for call in run.call_args_list],
                             ['/usr/bin/systemctl', '/bin/systemctl', '/usr/bin/journalctl', '/bin/journalctl'])

    def test_probe_budget_exhaustion_writes_alert_instead_of_partial_success(self):
        self.prepare()
        with patch.object(watch, 'monotonic', side_effect=[0, 65, 70]):
            text = watch.record(self.status, **self.options)
        self.assertTrue(text.startswith('ALERT 巡检超时'))
        self.assertEqual(watch.read_status(self.status), text)
        self.handshake.assert_called_once()

    def test_naive_uses_h2_and_ipv6_loopback(self):
        with patch.object(watch.socket, 'create_connection') as connect, patch.object(ssl, 'create_default_context') as ctx:
            watch.tls_leaf('node.example.com', {'type':'naive','listen':'::','listen_port':443})
            connect.assert_called_once_with(('::1',443), timeout=5)
            ctx.return_value.set_alpn_protocols.assert_called_once_with(['h2'])
            connect.side_effect = ssl.SSLCertVerificationError()
            with self.assertRaisesRegex(watch.Problem, '证书校验失败'):
                watch.tls_leaf('node.example.com', {'type':'naive','listen':'::','listen_port':443})

    def test_real_openssl_reading_and_untrusted_chain(self):
        binary = shutil.which('openssl')
        if not binary or b'-ext ' not in subprocess.run([binary, 'x509', '-help'], capture_output=True).stderr:
            self.skipTest('OpenSSL 1.1.1+ needed')
        pem = subprocess.check_output([binary, 'req', '-x509', '-newkey', 'rsa:2048', '-nodes',
            '-keyout', os.devnull, '-days', '60', '-subj', '/CN=node.example.com', '-addext',
            'subjectAltName=DNS:node.example.com'], stderr=subprocess.DEVNULL)
        with patch.object(watch,'OPENSSL',binary):
            der, expiry = watch.certificate('node.example.com', pem)
            self.assertGreater(expiry, dt.datetime.now(watch.UTC))
            self.assertEqual(der, ssl.PEM_cert_to_DER_cert(pem.decode('ascii')))
            with self.assertRaisesRegex(watch.Problem, '域名'):
                watch.certificate('other.example.com', pem)
            with self.assertRaisesRegex(watch.Problem, '证书链'):
                watch.verify_cached_chain(pem)
            path = self.root / 'ca.pem'
            path.write_bytes(pem)
            with patch.dict(os.environ, SSL_CERT_FILE=str(path)):
                watch.verify_cached_chain(pem)

    def test_cli_codes_are_returned_and_failures_sanitized(self):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            with patch.object(watch, 'read_status', return_value='SKIP empty'):
                self.assertEqual(watch.main(['status']), 0)
            with patch.object(watch, 'record', side_effect=OSError('fixture')):
                self.assertEqual(watch.main(['run']), 1)
        self.assertNotIn('fixture', output.getvalue())
