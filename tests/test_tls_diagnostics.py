import contextlib
import io
import subprocess
import unittest
from unittest import mock

from common import engine
from sbm.protocols.reality import ADAPTER


class TlsDiagnostics(unittest.TestCase):
    def check_target(self, output, rc=0):
        node = dict(target='www.example.com', target_port=443, sni='www.example.com')
        result = subprocess.CompletedProcess([], rc, stdout=output)
        with mock.patch.object(engine.subprocess, 'run', return_value=result) as call, \
                contextlib.redirect_stdout(io.StringIO()) as status:
            ADAPTER.netcheck(node, engine)
        args = call.call_args[0][0]
        self.assertEqual(args[args.index('-alpn') + 1], 'h2,http/1.1')
        self.assertIn('-verify_return_error', args)
        self.assertEqual(args[args.index('-verify_hostname') + 1], node['sni'])
        return status.getvalue()

    def test_http_alpn_without_warning(self):
        for proto in ('h2', 'http/1.1'):
            self.assertNotIn('警告', self.check_target('ALPN protocol: ' + proto + '\n'))

    def test_missing_alpn_warns_without_rejecting_older_servers(self):
        self.assertIn('警告', self.check_target('No ALPN negotiated\n'))

    def test_untrusted_target_still_fails(self):
        with self.assertRaisesRegex(ValueError, '验证失败'):
            self.check_target('ALPN protocol: h2\n', 1)

    def test_expired_cert_has_explicit_warning(self):
        with mock.patch.object(engine.pathlib.Path, 'glob', return_value=['test.crt']), \
                mock.patch.object(engine, 'run_text', return_value='notAfter=Jan  1 00:00:00 2001 GMT'):
            result = engine.cert_status('node.example.com')
        self.assertIn('已过期', result)
        self.assertNotIn('剩余 -', result)
        self.assertIn('ACME', result)

    def test_unreadable_cert_is_not_reported_as_expired(self):
        with mock.patch.object(engine.pathlib.Path, 'glob', return_value=['test.crt']), \
                mock.patch.object(engine, 'run_text', return_value=''):
            self.assertIn('无法解析', engine.cert_status('node.example.com'))

    def test_dashboard_uses_current_issuer_not_an_old_cache(self):
        for ca,part in (('letsencrypt','acme-v02.api.letsencrypt.org-directory'),
                        ('zerossl','acme.zerossl.com-v2-dv90')):
            with mock.patch.object(engine.pathlib.Path,'is_file',return_value=True), \
                    mock.patch.object(engine,'run_text',return_value='notAfter=Jan  1 00:00:00 2001 GMT') as query:
                engine.cert_status('node.example.com',ca)
                self.assertIn(part,query.call_args[0][0][-1])
