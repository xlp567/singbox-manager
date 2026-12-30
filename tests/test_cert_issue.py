"""Exercise issuance entirely with disposable fixtures, without dialing a CA."""
import datetime as dt
import json
import os
from pathlib import Path
import shutil
import ssl
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

from common import engine, model
from sbm.core import cert_issue as issue, cert_watch as watch


class AttemptTests(unittest.TestCase):
    def test_rate_limit_delay_and_fallback_are_sanitized(self):
        with patch.object(issue.time, 'time', return_value=1893456000):
            for line, seconds in [
                    (b'HTTP 429 retry after 2030-01-01 01:00:00 UTC', 3600),
                    (b'HTTP 429 Retry-After: Tue, 01 Jan 2030 02:00:00 GMT', 7200),
                    (b'ERROR Retry-After: 123', 123),
                    (b'urn:ietf:params:acme:error:rateLimited', 7 * 86400)]:
                with self.assertRaises(issue.IssueError) as ex:
                    issue._check_output(line + b' node.example.com')
                self.assertEqual(ex.exception.retry_after, seconds)
                self.assertNotIn('example.com', str(ex.exception))

    def test_child_stopped_on_timeout_or_auth_failure(self):
        with patch.object(subprocess, 'run') as run, patch.object(subprocess, 'Popen') as start:
            run.return_value.returncode = 0
            proc = start.return_value.__enter__.return_value
            proc.poll.return_value = None
            proc.wait.side_effect = [subprocess.TimeoutExpired('run', 5), 0]
            with patch.object(issue, '_wait', side_effect=issue.IssueError('超时')), self.assertRaises(issue.IssueError):
                issue._run('binary', 'config', Path('/tmp'), {}, 0)
            proc.terminate.assert_called_once()
            proc.kill.assert_called_once()
            with self.assertRaisesRegex(issue.IssueError, '签发失败'):
                issue._check_output(b'HTTP 403 unauthorized node.example.com')

    def test_no_start_after_failed_config_check(self):
        with patch.object(subprocess, 'run') as run, patch.object(subprocess, 'Popen') as start:
            run.return_value.returncode = 1
            with self.assertRaisesRegex(issue.IssueError, '配置检查'):
                issue._run('binary', 'config', Path('/tmp'), {}, 0)
            start.assert_not_called()

    def test_production_provider_shape(self):
        pr = engine.compile_config(model())['certificate_providers'][0]
        for name in watch.ISSUERS:
            self.assertEqual(issue._provider(dict(pr, provider=name)), 'node.example.com')
        for changed in [dict(provider='https://acme.example.com/'), dict(domain=['one', 'two']),
                        dict(email='../../a@example.com'), dict(disable_http_challenge=True),
                        dict(dns01_challenge={}), dict(alternative_http_port=8080), dict(headers={})]:
            with self.assertRaises(issue.IssueError):
                issue._provider(dict(pr, **changed))


class StagingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.openssl = shutil.which('openssl')
        if not cls.openssl or b'-ext ' not in subprocess.run(
                [cls.openssl, 'x509', '-help'], capture_output=True).stderr:
            raise unittest.SkipTest('OpenSSL 1.1.1+ required')
        temp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(temp.cleanup)
        cls.assets = Path(temp.name).resolve()
        cls.pem = cls.assets / 'leaf.pem'
        cls.key = cls.assets / 'leaf.key'
        cls.account = cls.assets / 'account.key'
        subprocess.run([cls.openssl, 'req', '-x509', '-newkey', 'rsa:2048', '-nodes',
                        '-keyout', str(cls.key), '-days', '60', '-subj', '/CN=node.example.com',
                        '-addext', 'subjectAltName=DNS:node.example.com', '-out', str(cls.pem)],
                       check=True, capture_output=True)
        subprocess.run([cls.openssl, 'genpkey', '-algorithm', 'EC', '-pkeyopt', 'ec_paramgen_curve:prime256v1',
                        '-out', str(cls.account)], check=True, capture_output=True)

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.stage = Path(tmp.name).resolve()
        self.pr = engine.compile_config(model())['certificate_providers'][0]
        self.pr['email'] = 'Admin+Ops@example.com'
        issuer, authority = watch.ISSUERS['letsencrypt']
        self.url = 'https://' + authority + '/acme/acct/123'
        home = self.stage / 'acme' / issuer / 'users' / 'admin_plus_ops@example.com'
        home.mkdir(parents=True)
        self.owner = home / 'admin_plus_ops.json'
        self.owner.write_text(json.dumps({'status': 'valid', 'location': self.url}))
        shutil.copy(self.account, self.owner.with_suffix('.key'))
        self.certdir = self.stage / 'certificates' / issuer / 'node.example.com'
        for context in [patch.object(watch, 'OPENSSL', self.openssl),
                        patch.dict(os.environ, SSL_CERT_FILE=str(self.pem))]:
            context.start()
            self.addCleanup(context.stop)

    def signed(self):
        self.certdir.mkdir(parents=True)
        meta = self.certdir / 'node.example.com.json'
        meta.write_text(json.dumps({'issuer_data': {'account': self.url}}))
        shutil.copy(self.pem, meta.with_suffix('.crt'))
        shutil.copy(self.key, meta.with_suffix('.key'))
        return ssl.PEM_cert_to_DER_cert(self.pem.read_text())

    def order(self):
        issue.issue(Path(sys.executable), self.pr, self.stage)

    def test_disk_validation_with_openssl(self):
        leaf = self.signed()
        actual, end = issue.validate(self.stage, self.pr)
        self.assertEqual(actual, leaf)
        self.assertGreater(end, dt.datetime.now(watch.UTC))
        with self.assertRaisesRegex(issue.IssueError, '有效期'):
            issue.validate(self.stage, self.pr, min_days=61)
        bad = self.certdir / 'node.example.com.key'
        shutil.copy(self.account, bad)
        with self.assertRaisesRegex(issue.IssueError, '私钥'):
            issue.validate(self.stage, self.pr)

    def test_bad_metadata_unknown_account_or_unsafe_keys_refused(self):
        self.signed()
        meta = self.certdir / 'node.example.com.json'
        meta.write_text(json.dumps({'issuer_data': {'account': self.url + '9'}}))
        with self.assertRaisesRegex(issue.IssueError, '账户'):
            issue.validate(self.stage, self.pr)
        with self.assertRaisesRegex(issue.IssueError, '隔离目录'):
            self.order()

    def test_probe_requires_staged_material_and_exits_on_first_ca_failure(self):
        with tempfile.TemporaryFile() as stream:
            stream.write(b'HTTP 429 Retry-After: 3600')
            stream.seek(0)
            proc = Mock(stdout=stream)
            proc.poll.return_value = None
            with patch.object(watch, 'tls_leaf') as tls, self.assertRaises(issue.IssueError) as ex:
                issue._wait(proc, self.stage, self.pr, 8080)
            self.assertEqual(ex.exception.retry_after, 3600)
            tls.assert_not_called()

    def test_probe_retries_only_the_loopback_handshake(self):
        leaf = self.signed()
        proc = Mock()
        proc.poll.return_value = None
        with patch.object(issue.select, 'select', return_value=([], [], [])), \
             patch.object(watch, 'tls_leaf', side_effect=[watch.Problem('not ready'), leaf]) as tls, \
             patch.object(issue.time, 'sleep'):
            self.assertEqual(issue._wait(proc, self.stage, self.pr, 8080), leaf)
            self.assertEqual(tls.call_count, 2)
            tls.assert_called_with('node.example.com', {'type': 'anytls', 'listen_port': 8080})

    def test_live_cache_and_shared_staging_are_refused(self):
        with patch.object(issue, '_run') as runtime:
            self.stage.chmod(0o755)
            with self.assertRaises(issue.IssueError):
                self.order()
            self.stage.chmod(0o700)
            self.pr['data_directory'] = str(self.stage)
            with self.assertRaises(issue.IssueError):
                self.order()
            runtime.assert_not_called()

    def test_issued_leaf_bound_to_isolated_probe(self):
        def run(binary, config, cache, pr, port):
            self.assertEqual(cache, self.stage)
            self.assertFalse(Path(config).stat().st_mode & 0o077)
            data = json.loads(Path(config).read_text())
            self.assertEqual(data['certificate_providers'], [dict(pr, data_directory=str(self.stage))])
            node, = data['inbounds']
            self.assertEqual((node['listen'], node['listen_port'], node['type']), ('127.0.0.1', port, 'anytls'))
            return self.signed()
        with patch.object(issue, '_run', side_effect=run) as runtime:
            self.order()
        runtime.assert_called_once()
        self.assertFalse(list(self.stage.glob('*.json')))

    def test_untrusted_probe_cannot_install(self):
        def run(*args):
            self.signed()
            return b'other leaf'
        with patch.object(issue, '_run', side_effect=run), self.assertRaisesRegex(issue.IssueError, '握手'):
            self.order()

    def test_account_or_key_replacement_refused(self):
        def run(*args):
            shutil.copy(self.key, self.owner.with_suffix('.key'))
            return self.signed()
        with patch.object(issue, '_run', side_effect=run), self.assertRaisesRegex(issue.IssueError, '账户发生变化'):
            self.order()

    def test_missing_ambiguous_invalid_or_linked_account_no_order(self):
        key = self.owner.with_suffix('.key')
        with patch.object(issue, '_run') as runtime:
            alias = self.owner.with_name('duplicate.json')
            shutil.copy(self.owner, alias)
            with self.assertRaises(issue.IssueError):
                self.order()
            alias.unlink()
            key.write_bytes(b'invalid')
            with self.assertRaises(issue.IssueError):
                self.order()
            key.unlink()
            with self.assertRaises(issue.IssueError):
                self.order()
            key.symlink_to(self.account)
            with self.assertRaises(issue.IssueError):
                self.order()
            runtime.assert_not_called()

    def test_failed_run_never_prints_sensitive_paths(self):
        with patch.object(issue, '_run', side_effect=OSError(str(self.owner))), self.assertRaises(issue.IssueError) as ex:
            self.order()
        self.assertNotIn(str(self.stage), str(ex.exception))
        self.assertNotIn('example.com', str(ex.exception))
        self.assertFalse(list(self.stage.glob('*.json')))
