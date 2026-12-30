"""Consent and order policy tests. Only temporary state is persisted."""
import contextlib
import datetime as dt
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from common import engine, model
from sbm.core import cert_repair as repair


class RepairPolicy(unittest.TestCase):
    def mock(self, owner, name, *args, **kwargs):
        item = patch.object(owner, name, *args, **kwargs)
        self.addCleanup(item.stop)
        return item.start()

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        self.root = self.mock(repair, 'ROOT', self.home / 'repair')
        self.root.mkdir(mode=0o700)
        self.cache = self.mock(repair, 'CACHE', self.home / 'cache')
        self.cache.mkdir()
        self.original = self.home / 'saved'
        (self.original / 'acme').mkdir(parents=True)
        self.mock(repair, 'BINARY', self.home / 'absent')
        self.clock = self.mock(repair.time, 'time', return_value=2_000_000_000)
        self.now = dt.datetime.now(repair.watch.UTC)
        self.expiry = self.now + dt.timedelta(days=60)
        self.metadata = {'issuer_data': {}}
        self.token = 'f' * 32
        self.identity = 'a' * 64
        self.identifier = '1' * 19 + '-' + 'a' * 12
        self.provider = engine.compile_config(model())['certificate_providers'][0]
        self.ctx = self.provider, [{'type': 'anytls'}], 'config'
        self.cfg = dict(repair.DEFAULT, enabled=True, scope=repair._hash(self.provider), identity=self.identity)
        self.mock(repair, '_provider', return_value=self.ctx)
        self.mock(repair, '_runtime')
        self.mock(repair, '_owns_tcp')
        self.mock(repair, '_account', return_value=('owner', self.identity))
        self.mock(repair, '_trusted_account', return_value=None)
        self.mock(repair, '_snapshot', return_value=(self.identifier, self.original))
        self.mock(repair, '_commit')
        self.mock(repair.repair_units, 'enable')
        self.mock(repair.repair_units, 'disable')
        self.mock(repair.repair_units, 'operational', return_value=True)
        self.mock(repair.preflight, 'check_idle')
        self.mock(repair.preflight, 'check')
        self.mock(repair.preflight, 'retry_delay', return_value=0)
        self.mock(repair.backup, 'digest', return_value='before')
        self.mock(repair.watch, 'service_state', return_value=self.token)
        self.mock(repair.watch, 'tls_leaf', return_value=b'old')
        self.mock(repair.watch, 'read_json', return_value=self.metadata)
        self.mock(repair.watch, 'recent_failure', return_value=False)
        self.mock(repair.issuer, 'issue')
        self.mock(repair.issuer, 'validate', side_effect=self.validate)
        self.mock(repair.subprocess, 'run', side_effect=AssertionError('host command not permitted'))

    def validate(self, folder, provider, min_days=0):
        self.assertEqual(provider, self.provider)
        if folder.name == 'staged':
            return b'new', self.now + dt.timedelta(days=90)
        if self.expiry is None:
            raise repair.issuer.IssueError('证书无效')
        return b'old', self.expiry

    def manage(self, mode, arg=''):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            repair._manage(mode, arg)
        return output.getvalue()

    def advance(self, seconds):
        self.clock.return_value += seconds

    def no_changes(self):
        repair._commit.assert_not_called()
        repair.issuer.issue.assert_not_called()

    def test_new_install_disabled_without_implicit_authorization(self):
        self.root.rmdir()
        self.assertFalse(repair.policy()['enabled'])
        self.manage('auto')
        self.assertFalse(self.root.exists())
        repair.watch.service_state.assert_not_called()
        self.manage('policy', '7')
        self.assertEqual(repair.policy(), dict(repair.DEFAULT, days=7))
        for invalid in ('0', '8', '28', '-1'):
            with self.assertRaises(ValueError):
                self.manage('policy', invalid)
        repair.repair_units.enable.assert_not_called()
        self.no_changes()

    def test_enable_binds_account_and_scope_disable_clears_observations(self):
        self.manage('policy', '21')
        self.manage('enable')
        repair._snapshot.assert_called_once_with(self.provider)
        repair.repair_units.enable.assert_called_once()
        self.assertEqual(repair.policy(), dict(self.cfg, days=21))
        self.assertNotIn(self.provider['email'], repair._read('policy.json').decode())
        self.assertEqual((self.root / 'policy.json').stat().st_mode & 0o777, 0o600)
        repair._observe('fault')
        self.manage('disable')
        self.assertEqual(repair.policy(), dict(repair.DEFAULT, days=21))
        self.assertIsNone(repair._read('observed.json'))
        repair.repair_units.disable.assert_called_once()
        self.no_changes()

    def test_enable_rejects_missing_account_and_failed_snapshot(self):
        repair._account.return_value = (None, None)
        with self.assertRaises(ValueError):
            self.manage('enable')
        repair._account.return_value = ('owner', self.identity)
        repair._snapshot.side_effect = ValueError('备份失败')
        with self.assertRaises(ValueError):
            self.manage('enable')
        repair.repair_units.enable.assert_not_called()
        self.assertFalse(repair.policy()['enabled'])
        self.no_changes()

    def test_timer_or_consent_persistence_failure_does_not_activate(self):
        repair.repair_units.enable.side_effect = ValueError('定时器异常')
        with self.assertRaises(ValueError):
            self.manage('enable')
        self.assertFalse(repair.policy()['enabled'])
        repair.repair_units.enable.side_effect = None
        write = repair._write

        def fail_consent(name, data):
            if name == 'policy.json' and data.get('enabled'):
                raise OSError('disk full')
            write(name, data)

        with patch.object(repair, '_write', side_effect=fail_consent), self.assertRaises(OSError):
            self.manage('enable')
        self.assertFalse(repair.policy()['enabled'])
        repair.repair_units.disable.assert_called()
        self.no_changes()

    def test_corrupt_policy_and_state_permissions_fail_closed(self):
        for obj in (None, {}, dict(self.cfg, enabled=1), dict(self.cfg, scope=''), dict(self.cfg, days=14.0)):
            repair._write('policy.json', obj)
            with self.assertRaises(ValueError):
                self.manage('auto')
        path = self.root / 'policy.json'
        path.write_text('{')
        with self.assertRaises(ValueError):
            self.manage('auto')
        path.write_text(json.dumps(self.cfg))
        path.chmod(0o644)
        with self.assertRaises(ValueError):
            self.manage('auto')
        path.chmod(0o600)
        self.root.chmod(0o755)
        with self.assertRaises(ValueError):
            self.manage('auto')
        self.no_changes()

    def test_symlink_and_hardlink_state_never_overwritten(self):
        target = self.home / 'untouched'
        target.write_text('original')
        target.chmod(0o600)
        state = self.root / 'policy.json'
        for link in (os.symlink, os.link):
            link(target, state)
            with self.assertRaises(ValueError):
                self.manage('enable')
            self.assertEqual(target.read_text(), 'original')
            state.unlink()
        self.no_changes()

    def test_order_budget_reserves_before_attempt_and_rolling_limits(self):
        t = self.clock.return_value
        repair._order_budget(self.token)
        self.assertIsNone(repair._read('orders.json'))
        repair._order_budget(self.token, reserve=True)
        self.assertEqual(repair._load('orders.json')['attempts'], [t])
        self.advance(repair.DAY - 1)
        with self.assertRaises(ValueError):
            repair._order_budget(self.token, reserve=True)
        self.advance(1)
        repair._order_budget(self.token, reserve=True)
        self.advance(6 * repair.DAY - 1)
        with self.assertRaises(ValueError):
            repair._order_budget(self.token)
        self.advance(1)
        repair._order_budget(self.token, reserve=True)
        self.assertEqual(repair._load('orders.json')['attempts'], [t + repair.DAY, t + 7 * repair.DAY])

    def test_rate_limit_survives_journal_rotation_and_service_restart(self):
        repair.preflight.retry_delay.return_value = 7200
        with self.assertRaises(ValueError):
            repair._order_budget(self.token)
        self.assertEqual(repair._load('orders.json')['attempts'], [])
        repair.preflight.retry_delay.return_value = 0
        self.advance(7199)
        with self.assertRaises(ValueError):
            repair._order_budget('e' * 32)
        self.advance(1)
        repair._order_budget('e' * 32)

    def test_future_attempt_and_invalid_cooldown_cannot_bypass_budget(self):
        for attempts, until in (([self.clock.return_value + 1], 0), ([True], 0), ([], -1)):
            repair._write('orders.json', dict(attempts=attempts, until=until))
            with self.assertRaises(ValueError):
                self.manage('reissue')
        self.no_changes()

    def test_independent_observations_reset_on_change_timeout_or_clock_jump(self):
        self.assertFalse(repair._observe('first'))
        self.advance(1799)
        self.assertFalse(repair._observe('first'))
        self.advance(1)
        self.assertTrue(repair._observe('first'))
        self.assertFalse(repair._observe('changed'))
        self.advance(10801)
        self.assertFalse(repair._observe('changed'))
        self.advance(-1)
        self.assertFalse(repair._observe('changed'))

    def test_due_distinguishes_invalid_threshold_and_overdue_ari(self):
        def due():
            return repair._due(self.cache, self.provider, 14)
        self.assertEqual(due(), ('healthy', b'old'))
        info = self.metadata['issuer_data']['renewal_info'] = {}
        info['_selectedTime'] = (self.now - dt.timedelta(hours=23)).isoformat()
        self.assertEqual(due()[0], 'healthy')
        info['_selectedTime'] = (self.now - dt.timedelta(hours=25)).strftime('%Y-%m-%dT%H:%M:%S.123456789Z')
        self.assertEqual(due()[0], 'overdue')
        info['_selectedTime'] = self.expiry.isoformat()
        with self.assertRaises(ValueError):
            due()
        info.clear()
        self.expiry = self.now + dt.timedelta(days=13)
        self.assertEqual(due()[0], 'near')
        self.expiry = None
        self.assertEqual(due(), ('invalid', None))

    def test_scheduled_run_rejects_timer_scope_or_account_drift(self):
        repair._write('policy.json', self.cfg)
        repair.repair_units.operational.return_value = False
        with self.assertRaises(ValueError):
            self.manage('auto')
        repair.repair_units.operational.return_value = True
        repair._write('policy.json', dict(self.cfg, scope='c' * 64))
        with self.assertRaises(ValueError):
            self.manage('auto')
        repair._write('policy.json', self.cfg)
        repair._account.return_value = ('changed', 'b' * 64)
        with self.assertRaises(ValueError):
            self.manage('auto')
        self.no_changes()

    def test_explicit_stop_respected_even_when_certificate_invalid(self):
        repair._write('policy.json', self.cfg)
        self.expiry = None
        repair.watch.service_state.return_value = None
        self.manage('auto')
        with self.assertRaises(ValueError):
            self.manage('repair')
        repair._runtime.assert_not_called()
        self.no_changes()

    def test_recent_log_warning_alone_does_not_trigger_order(self):
        repair._write('policy.json', self.cfg)
        repair.watch.recent_failure.return_value = True
        repair._observe('previous')
        self.manage('auto')
        self.assertIsNone(repair._read('observed.json'))
        repair._snapshot.assert_not_called()
        self.no_changes()

    def test_disk_and_live_certificate_mismatch_reloads_without_issuing(self):
        repair.watch.tls_leaf.return_value = b'older'
        self.manage('repair')
        repair._commit.assert_called_once_with(self.ctx, self.original, False, self.identifier,
                                               self.original, self.token, reload_only=True)
        repair.issuer.issue.assert_not_called()
        self.assertIsNone(repair._read('orders.json'))

    def test_scheduled_repair_requires_recheck_and_revalidates_staged_certificate(self):
        repair._write('policy.json', self.cfg)
        self.expiry = self.now + dt.timedelta(days=3)
        self.manage('auto')
        self.no_changes()
        self.advance(3600)
        self.manage('auto')
        repair.issuer.issue.assert_called_once()
        stage = repair.issuer.issue.call_args.args[2]
        self.assertFalse(stage.exists())
        repair._commit.assert_called_once_with(self.ctx, stage, False, self.identifier, self.original, self.token)
        self.assertIsNone(repair._read('observed.json'))

    def test_manual_reissue_bypasses_observation_but_never_cooldown(self):
        self.manage('repair')
        self.no_changes()
        self.manage('reissue')
        repair.issuer.issue.assert_called_once()
        with self.assertRaises(ValueError):
            self.manage('reissue')
        repair.issuer.issue.assert_called_once()
        repair._commit.assert_called_once()

    def test_failed_order_persists_longer_ca_delay_and_keeps_original(self):
        repair.issuer.issue.side_effect = repair.issuer.IssueError('限流', 3 * repair.DAY)
        with self.assertRaises(ValueError):
            self.manage('reissue')
        self.assertGreaterEqual(repair._load('orders.json')['until'], self.clock.return_value + 3 * repair.DAY)
        self.advance(2 * repair.DAY)
        with self.assertRaises(ValueError):
            self.manage('reissue')
        repair.issuer.issue.assert_called_once()
        repair._commit.assert_not_called()

    def test_shorter_or_repeated_leaf_never_deployed(self):
        for leaf, days in ((b'old', 90), (b'new', 40)):
            def validate(folder, provider, min_days=0):
                if folder.name == 'staged':
                    return leaf, self.now + dt.timedelta(days=days)
                return self.validate(folder, provider, min_days)
            repair.issuer.validate.side_effect = validate
            with self.assertRaises(ValueError):
                self.manage('reissue')
            self.advance(8 * repair.DAY)
        self.assertEqual(repair.issuer.issue.call_count, 2)
        repair._commit.assert_not_called()

    def test_history_is_bounded_and_rejects_untrusted_display_data(self):
        path = self.root / 'history.jsonl'
        row = dict(at=1000, event='记录', backup='')
        repair.atomic_bytes(path, (json.dumps(row).encode() + b'\n') * 200, 0o600)
        repair._log('操作完成', self.identifier)
        self.assertEqual(len(path.read_bytes().splitlines()), 200)
        output = self.manage('history').splitlines()
        self.assertEqual(len(output), 30)
        self.assertIn(self.identifier, output[0])
        repair._log('node.example.com')
        with self.assertRaises(ValueError):
            self.manage('history')

    def test_invalid_during_cooldown_does_not_create_extra_snapshots(self):
        self.expiry = None
        self.manage('reissue')
        repair._snapshot.reset_mock()
        with self.assertRaisesRegex(ValueError, '冷却'):
            self.manage('repair')
        repair._snapshot.assert_not_called()

    def test_expired_served_leaf_requires_owned_listener_and_guarded_reload(self):
        repair.watch.tls_leaf.side_effect = repair.watch.BadCertificate('证书过期')
        self.manage('repair')
        repair._owns_tcp.assert_called_once()
        self.assertTrue(repair._commit.call_args.kwargs['reload_only'])
        repair.issuer.issue.assert_not_called()

    def test_inaccessible_listener_does_not_trigger_restart(self):
        repair.watch.tls_leaf.side_effect = repair.watch.Problem('握手故障')
        with self.assertRaises(repair.watch.Problem):
            self.manage('repair')
        self.no_changes()

    def test_automatic_switch_cooldown_also_covers_failed_reload(self):
        repair._write('policy.json', self.cfg)
        repair.watch.tls_leaf.return_value = b'older'
        self.manage('auto')
        self.advance(3600)
        repair._commit.side_effect = ValueError('rollback')
        with self.assertRaisesRegex(ValueError, 'rollback'):
            self.manage('auto')
        self.advance(3600)
        with self.assertRaisesRegex(ValueError, '冷却'):
            self.manage('auto')
        self.assertEqual(repair._commit.call_count, 1)

    def test_corrupt_policy_can_be_disabled(self):
        repair.atomic_bytes(self.root/'policy.json', b'{', 0o600)
        self.manage('disable')
        self.assertFalse(repair.policy()['enabled'])
        repair.repair_units.disable.assert_called_once()

    def test_bad_ari_cannot_block_explicit_reissue(self):
        self.metadata['issuer_data'] = {'renewal_info': {'_selectedTime': 'bad'}}
        with self.assertRaises(ValueError):
            self.manage('repair')
        self.manage('reissue')
        repair.issuer.issue.assert_called_once()
