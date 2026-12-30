"""Real ACME snapshot and journal I/O, synthetic TLS inputs and service boundary."""
import contextlib
import io
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from common import engine, model
from sbm.core import cert_repair as repair


class RepairTransactions(unittest.TestCase):
    def setUp(self):
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        self.work = Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve()
        self.out = stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
        self.cache = self.work / 'live'
        self.stage = self.work / 'staged'
        self.root = self.work / 'state'
        self.pending = self.root / repair.PENDING
        self.pr = engine.compile_config(model())['certificate_providers'][0]
        self.pr['data_directory'] = str(self.cache)
        self.targets = [{'type': 'anytls', 'tls': {'server_name': 'node.example.com'}}]
        self.config = 'a' * 64
        self.ctx = (self.pr, self.targets, self.config)
        self.token = 'b' * 32
        self.active = True
        self.actions = []
        self.on_stop = None
        self.issuer = repair.watch.ISSUERS[self.pr['provider']][0]
        self.leaf = Path('certificates', self.issuer, 'node.example.com', 'node.example.com.crt')
        self.account = Path('acme', self.issuer, 'users', 'admin@example.com', 'admin.key')
        for folder, version in ((self.cache, b'previous'), (self.stage, b'new')):
            for file, extensions in ((self.leaf, ('.crt', '.key', '.json')),
                                     (self.account, ('.key', '.json'))):
                (folder / file).parent.mkdir(parents=True)
                for ext in extensions:
                    (folder / file.with_suffix(ext)).write_bytes(version)
        self.before = repair.backup.digest(self.cache)

        def mock(obj, name, *args, **kwargs):
            return stack.enter_context(patch.object(obj, name, *args, **kwargs))
        mock(repair, 'ROOT', self.root)
        mock(repair, 'CACHE', self.cache)
        mock(repair, '_system', self.system)
        self.runtime = mock(repair, '_runtime')
        self.provider = mock(repair, '_provider', return_value=self.ctx)
        mock(repair.time, 'sleep')
        self.space = mock(repair.shutil, 'disk_usage')
        self.space.return_value.free = 1024 ** 3
        self.state = mock(repair.watch, 'service_state', side_effect=lambda: self.token if self.active else None)
        self.probe = mock(repair.watch, 'tls_leaf', side_effect=lambda *_: (self.cache / self.leaf).read_bytes())
        self.report = mock(repair.watch, 'main', return_value=0)
        self.validate = mock(repair.issuer, 'validate',
                             side_effect=lambda path, _: ((path / self.leaf).read_bytes(), None))
        self.order = mock(repair.issuer, 'issue', side_effect=AssertionError('unexpected ACME order'))

    def system(self, *args):
        if args[0] == 'show':
            return {'MainPID': '123' if self.active else '0',
                    'ActiveState': 'active' if self.active else 'inactive'}[args[2]]
        self.assertIn(args[0], ('stop', 'start'))
        self.actions.append(args[0])
        self.active = args[0] == 'start'
        if not self.active and self.on_stop:
            callback, self.on_stop = self.on_stop, None
            callback()
        return ''

    def save(self):
        self.identifier, self.saved = repair._snapshot(self.pr)

    def commit(self, reload_only=False):
        repair._commit(self.ctx, self.saved if reload_only else self.stage, True, self.identifier,
                       self.saved, 'b' * 32, reload_only=reload_only)

    def marker(self, phase, **changes):
        tx = dict(phase=phase, config=self.config, digest=self.before, backup=self.identifier)
        repair._write(repair.PENDING, dict(tx, **changes))

    def assert_recovered(self):
        self.assertTrue(self.active)
        self.assertFalse(self.pending.exists())
        self.assertEqual(repair.backup.digest(self.cache), self.before)
        self.order.assert_not_called()

    def test_snapshot_and_commit_confirm_served_leaf_before_clearing_marker(self):
        self.save()
        def probe(*_):
            self.assertEqual(repair._load(repair.PENDING)['phase'], 'swap')
            self.assertTrue(self.active)
            return (self.cache / self.leaf).read_bytes()
        self.probe.side_effect = probe
        self.commit()
        self.assertEqual(self.actions, ['stop', 'start'])
        self.assertEqual(repair.backup.digest(self.cache), repair.backup.digest(self.stage))
        self.assertEqual(repair.backup.digest(self.saved), self.before)
        self.assertFalse(self.pending.exists())
        self.probe.assert_called_once()
        self.report.assert_called_once_with(['run'])
        self.assertNotIn('example.com', self.out.getvalue())

    def test_reload_only_never_deploys(self):
        self.save()
        with patch.object(repair.backup, 'deploy') as deploy:
            self.commit(reload_only=True)
            deploy.assert_not_called()
        self.assertEqual(self.actions, ['stop', 'start'])
        self.assert_recovered()

    def test_snapshot_low_space_or_active_acme_lock(self):
        self.space.return_value.free = 1024
        with self.assertRaises(ValueError):
            self.save()
        self.space.return_value.free = 1024 ** 3
        (self.cache / 'locks').mkdir()
        (self.cache / 'locks' / 'renew').touch()
        with self.assertRaises(ValueError):
            self.save()
        self.assertFalse(repair.backup.backups(self.root / 'backups'))
        self.assert_recovered()

    def test_stale_cache_service_or_configuration_rejected_before_stop(self):
        self.save()
        for bad_token, config, data in (('c' * 32, self.config, b'previous'),
                                        (self.token, 'c' * 64, b'previous'),
                                        (self.token, self.config, b'concurrent')):
            self.token = bad_token
            self.provider.return_value = (self.pr, self.targets, config)
            (self.cache / self.leaf).write_bytes(data)
            with self.assertRaises(ValueError):
                self.commit()
            self.assertFalse(self.actions)
            self.assertFalse(self.pending.exists())
            self.assertEqual((self.cache / self.leaf).read_bytes(), data)

    def test_changed_while_stopping_preserves_concurrent_cache(self):
        self.save()
        self.on_stop = lambda: (self.cache / self.leaf).write_bytes(b'concurrent')
        with self.assertRaises(ValueError):
            self.commit()
        self.assertTrue(self.active)
        self.assertEqual(self.actions, ['stop', 'start'])
        self.assertEqual((self.cache / self.leaf).read_bytes(), b'concurrent')
        self.assertFalse(self.pending.exists())

    def test_configuration_drift_after_stop_blocks_both_deploy_and_blind_recovery(self):
        self.save()
        def external_edit():
            self.provider.return_value = (self.pr, self.targets, 'd' * 64)
        self.on_stop = external_edit
        with self.assertRaises(ValueError):
            self.commit()
        self.assertEqual(self.actions, ['stop'])
        self.assertEqual(repair.backup.digest(self.cache), self.before)
        self.assertEqual(repair._load(repair.PENDING)['phase'], 'stop')
        self.provider.return_value = self.ctx
        repair.recover()
        self.assert_recovered()

    def test_bad_snapshot_before_commit_does_not_stop_service(self):
        self.save()
        (self.saved.parent / 'manifest.json').write_bytes(b'{')
        with self.assertRaises(ValueError):
            self.commit()
        self.assertFalse(self.actions)
        self.assert_recovered()

    def test_rejected_staged_leaf_and_failed_journal_write_are_non_destructive(self):
        self.save()
        with patch.object(repair.issuer, 'validate', side_effect=repair.issuer.IssueError('无效证书')):
            with self.assertRaises(ValueError):
                self.commit()
        with patch.object(repair, 'atomic_bytes', side_effect=OSError('full')):
            with self.assertRaises((OSError, ValueError)):
                self.commit()
        self.assertFalse(self.actions)
        self.assert_recovered()

    def test_bad_online_certificate_rolls_back_account_and_certificate(self):
        self.save()
        self.probe.side_effect = lambda *_: (b'unexpected' if (self.cache / self.leaf).read_bytes() == b'new'
                                            else b'previous')
        with self.assertRaises(ValueError):
            self.commit()
        self.assertEqual(self.actions, ['stop', 'start', 'stop', 'start'])
        self.assertGreaterEqual(self.probe.call_count, 2)
        self.assert_recovered()

    def test_persistent_listener_failure_keeps_marker_until_original_service_verified(self):
        self.save()
        self.probe.side_effect = OSError('unreachable')
        with self.assertRaises(ValueError):
            self.commit()
        self.assertEqual(repair.backup.digest(self.cache), self.before)
        self.assertTrue(self.pending.is_file())
        self.assertEqual(repair._load(repair.PENDING)['phase'], 'swap')
        self.assertGreaterEqual(self.probe.call_count, 2)
        self.probe.side_effect = lambda *_: (self.cache / self.leaf).read_bytes()
        repair.recover()
        self.assert_recovered()

    def test_process_change_after_activation_fails_health_gate_and_restores_service(self):
        self.save()
        def unstable():
            if self.actions == ['stop', 'start']:
                self.token = 'd' * 32 if self.token == 'b' * 32 else 'b' * 32
            return self.token
        self.state.side_effect = unstable
        with self.assertRaises(ValueError):
            self.commit()
        self.assertEqual(self.actions, ['stop', 'start', 'stop', 'start'])
        self.assert_recovered()

    def test_interruption_after_partial_swap_rolls_back(self):
        self.save()
        def interrupt(*args, **kwargs):
            self.assertEqual(repair._load(repair.PENDING)['phase'], 'swap')
            (self.cache / self.leaf).write_bytes(b'new')
            (self.cache / self.account).unlink()
            raise KeyboardInterrupt
        with patch.object(repair.backup, 'deploy', side_effect=interrupt):
            with self.assertRaises(ValueError):
                self.commit()
        self.assert_recovered()

    def test_interrupted_stop_phase_recovers_without_overwriting_cache(self):
        self.save()
        self.marker('stop')
        self.active = False
        with patch.object(repair.backup, 'restore') as restore:
            repair.recover()
            repair.recover()
            restore.assert_not_called()
        self.assertEqual(self.actions, ['start'])
        self.assert_recovered()

    def test_interruption_immediately_after_stopping_restarts_original_service(self):
        self.save()
        def interrupt():
            self.assertEqual(repair._load(repair.PENDING)['phase'], 'stop')
            raise InterruptedError
        self.on_stop = interrupt
        with self.assertRaises(ValueError):
            self.commit()
        self.assertEqual(self.actions, ['stop', 'start'])
        self.assert_recovered()

    def test_failed_restore_retains_marker_for_next_recovery(self):
        self.save()
        self.probe.side_effect = OSError('unreachable')
        with patch.object(repair.backup, 'restore', side_effect=OSError('full')):
            with self.assertRaises(ValueError):
                self.commit()
        self.assertEqual(repair._load(repair.PENDING)['phase'], 'swap')
        self.probe.side_effect = lambda *_: (self.cache / self.leaf).read_bytes()
        repair.recover()
        self.assert_recovered()

    def test_restore_without_matching_cache_digest_does_not_clear_marker(self):
        self.save()
        self.marker('swap')
        (self.cache / self.account).write_bytes(b'incomplete')
        with patch.object(repair.backup, 'restore'):
            with self.assertRaises(ValueError):
                repair.recover()
        self.assertTrue(self.pending.is_file())
        repair.recover()
        self.assert_recovered()

    def test_previously_invalid_leaf_restored_with_explicit_warning(self):
        self.save()
        self.marker('swap')
        (self.cache / self.leaf).write_bytes(b'unconfirmed')
        self.validate.side_effect = repair.issuer.IssueError('已过期')
        repair.recover()
        self.assertIn('原证书未通过校验', self.out.getvalue())
        self.probe.assert_not_called()
        self.assert_recovered()

    def test_malformed_or_stale_journal_does_not_touch_service_or_discard_evidence(self):
        self.save()
        for value in (None, [], {}, {'phase': 'swap'}, {'config': self.config, 'phase': 'bad'}):
            repair._write(repair.PENDING, value)
            with self.assertRaises(ValueError):
                repair.main(['recover'])
            self.assertTrue(self.pending.is_file())
        for override in ({'config': '0' * 64}, {'digest': '0' * 64}, {'backup': '../invalid'}):
            self.marker('swap', **override)
            with self.assertRaises(ValueError):
                repair.recover()
            self.assertTrue(self.pending.is_file())
        self.marker('swap')
        (self.saved / self.leaf).write_bytes(b'damaged')
        with self.assertRaises(ValueError):
            repair.recover()
        self.pending.write_text('{')
        with self.assertRaises(ValueError):
            repair.recover()
        self.assertTrue(self.pending.is_file())
        self.assertFalse(self.actions)

    def test_insecure_marker_permissions_and_symlinks_fail_closed(self):
        self.save()
        self.marker('swap')
        self.pending.chmod(0o644)
        with self.assertRaises(ValueError):
            repair.recover()
        target = self.root / 'saved.json'
        self.pending.rename(target)
        target.chmod(0o600)
        self.pending.symlink_to(target)
        with self.assertRaises(ValueError):
            repair.recover()
        self.assertTrue(target.exists())
        self.assertFalse(self.actions)

    def test_trusted_account_recovers_only_matching_identity_for_current_leaf(self):
        self.save()
        (self.cache / self.account).write_bytes(b'unrecognized')
        (self.cache / self.leaf).write_bytes(b'current')
        self.save()
        def identity(path, _):
            return None, (path / self.account).read_text()
        with patch.object(repair, '_account', side_effect=identity):
            self.assertIsNone(repair._trusted_account(self.pr, 'unknown', self.saved, self.work))
            folder = repair._trusted_account(self.pr, 'previous', self.saved, self.work)
        self.validate.assert_called_once_with(folder, self.pr)
        self.assertEqual((folder / self.account).read_bytes(), b'previous')
        self.assertEqual((folder / self.leaf).read_bytes(), b'current')
        self.assertEqual((self.cache / self.account).read_bytes(), b'unrecognized')
        self.order.assert_not_called()

    def test_trusted_account_rejects_mismatched_leaf_and_removes_staging(self):
        self.save()
        self.validate.side_effect = repair.issuer.IssueError('账户不匹配')
        with patch.object(repair, '_account', return_value=(None, 'recognized')):
            staged = repair._trusted_account(self.pr, 'recognized', self.saved, self.work)
        self.assertIsNone(staged)
        self.validate.assert_called_once()
        self.assertFalse((self.work / 'recovered').exists())
        self.assert_recovered()
