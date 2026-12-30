"""Exercises private ACME snapshots only in disposable, synthetic directories."""
import os
from pathlib import Path
import stat
import tempfile
import unittest
from unittest.mock import patch

from common import engine, model
from sbm.core import cert_backup as backup
from sbm.core.cert_watch import ISSUERS


class CertBackupTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.live, self.source, self.base = (self.root / k for k in ('live', 'stage', 'backups'))
        self.provider = engine.compile_config(model())['certificate_providers'][0]
        self.provider['email'] = 'Admin+alert@example.com'
        issuer = ISSUERS[self.provider['provider']][0]
        self.cert = Path('certificates', issuer, 'node.example.com')
        self.account = Path('acme', issuer, 'users', 'admin_plus_alert@example.com')
        self.trio = [self.cert / ('node.example.com' + ext) for ext in ('.crt', '.json', '.key')]
        self.pair = [self.account / ('admin_plus_alert' + ext) for ext in ('.json', '.key')]
        self.unrelated = [Path('certificates', issuer, 'other.example.com', 'other.example.com.key'),
                          Path('acme', issuer, 'users', 'other@example.com', 'other.json')]
        self.paths = self.trio + self.pair + self.unrelated
        for root, label in ((self.live, b'original'), (self.source, b'new')):
            for path in self.paths + [Path('locks', 'renew')]:
                (root / path).parent.mkdir(parents=True, exist_ok=True)
                (root / path).write_bytes(label)

    def snap(self):
        return backup.snapshot(self.live, self.provider, self.base)

    def check(self, identifier):
        return backup.verified(self.base, identifier, self.provider)

    def test_private_snapshots_verify_list_and_exclude_volatile_files(self):
        self.assertEqual(backup.backups(self.base), [])
        first = self.snap()
        self.assertRegex(first, r'^[0-9]{19}-[a-f0-9]{12}$')
        cache = self.check(first)
        self.assertFalse((cache / 'locks').exists())
        self.assertEqual(backup.digest(cache), backup.digest(self.live))
        (self.live / 'locks' / 'renew').write_bytes(b'locked')
        second = self.snap()
        self.assertEqual(backup.digest(cache), backup.digest(self.live))
        (self.base / '.stage-incomplete').mkdir()
        self.assertEqual(backup.backups(self.base), [second, first])
        for p in (self.base, *(self.base / first).rglob('*')):
            self.assertEqual(stat.S_IMODE(p.stat().st_mode), 0o700 if p.is_dir() else 0o600)
        manifest = (self.base / first / 'manifest.json').read_text()
        self.assertNotIn('example.com', manifest)
        self.assertNotIn('original', manifest)

    def test_missing_files_rollback_removes_only_introduced_files(self):
        for path in (self.trio[1], self.pair[1]):
            (self.live / path).unlink()
        old = backup.digest(self.live)
        identifier = self.snap()
        backup.deploy(self.live, self.source, self.provider, account=True)
        self.assertNotEqual(old, backup.digest(self.live))
        for path in self.unrelated:
            self.assertEqual((self.live / path).read_bytes(), b'original')
        backup.restore(self.live, self.base, identifier, self.provider)
        self.assertEqual(backup.digest(self.live), old)
        backup.restore(self.live, self.base, identifier, self.provider)
        self.assertEqual(backup.digest(self.live), old)

    def test_cert_only_deploy_leaves_account_and_other_domains_untouched(self):
        backup.deploy(self.live, self.source, self.provider)
        for path in self.paths:
            expected = b'new' if path in self.trio else b'original'
            self.assertEqual((self.live / path).read_bytes(), expected)

    def test_interrupted_replacement_uses_rollback_backup(self):
        ident = self.snap()
        old = backup.digest(self.live)
        replace = os.replace
        def fail_second(src, dst):
            if dst == self.live / self.trio[2]:
                raise OSError('confidential path')
            replace(src, dst)
        with patch.object(backup.os, 'replace', side_effect=fail_second):
            with self.assertRaises(ValueError) as exc:
                backup.deploy(self.live, self.source, self.provider, account=True)
        self.assertNotIn('confidential', str(exc.exception))
        self.assertNotEqual(old, backup.digest(self.live))
        backup.restore(self.live, self.base, ident, self.provider)
        self.assertEqual(old, backup.digest(self.live))

    def test_wrong_scope_and_path_traversal_are_refused(self):
        identifier = self.snap()
        for update in ({'provider': 'zerossl'}, {'domain': ['other.example.com']},
                       {'email': 'other@example.com'}, {'domain': ['../bad']},
                       {'email': '../bad@example.com'}):
            with self.assertRaises(ValueError):
                backup.verified(self.base, identifier, {**self.provider, **update})
        for bad in ('..', str(self.root), '../backups/' + identifier, identifier + '\n'):
            with self.assertRaises(ValueError):
                self.check(bad)

    def test_missing_or_multiple_records_cannot_partially_deploy(self):
        old = backup.digest(self.live)
        extra = self.source / self.account / 'unexpected.json'
        extra.write_bytes(b'other')
        with self.assertRaises(ValueError):
            backup.deploy(self.live, self.source, self.provider, account=True)
        extra.unlink()
        (self.source / self.pair[-1]).unlink()
        with self.assertRaises(ValueError):
            backup.deploy(self.live, self.source, self.provider, account=True)
        (self.source / self.trio[-1]).unlink()
        with self.assertRaises(ValueError):
            backup.deploy(self.live, self.source, self.provider)
        self.assertEqual(old, backup.digest(self.live))

    def test_directory_in_place_of_key_refused_before_swap(self):
        target = self.live / self.pair[1]
        target.unlink()
        target.mkdir(mode=0o700)
        old = backup.digest(self.live)
        with self.assertRaises(ValueError):
            backup.deploy(self.live, self.source, self.provider, account=True)
        self.assertEqual(backup.digest(self.live), old)

    def test_restore_refuses_modified_missing_or_insecure_backup(self):
        old = backup.digest(self.live)
        for change in (lambda f: f.write_bytes(b'damaged'), lambda f: f.chmod(0o644),
                       lambda f: f.unlink(), lambda f: f.with_name('extra').write_bytes(b'x')):
            identifier = self.snap()
            change(self.check(identifier) / self.pair[1])
            with self.assertRaises(ValueError):
                backup.restore(self.live, self.base, identifier, self.provider)
        self.assertEqual(old, backup.digest(self.live))

    def test_mutation_or_disk_error_does_not_publish_partial_snapshot(self):
        with patch.object(backup, 'digest', return_value='changed'):
            with self.assertRaises(ValueError):
                self.snap()
        self.assertEqual(list(self.base.iterdir()), [])
        with patch.object(backup, '_write', side_effect=OSError('full')):
            with self.assertRaises(ValueError):
                self.snap()
        self.assertEqual(list(self.base.iterdir()), [])

    def test_unsafe_paths_and_permissions(self):
        alias = self.root / 'alias'
        alias.symlink_to(self.live, target_is_directory=True)
        with self.assertRaises(ValueError):
            backup.digest(alias)
        with self.assertRaises(ValueError):
            backup.snapshot(self.live, self.provider, alias / 'snapshots')
        self.base.mkdir()
        self.base.chmod(0o755)
        with self.assertRaises(ValueError):
            self.snap()
        self.base.chmod(0o700)
        old = self.live / self.pair[0]
        old.chmod(0o666)
        with self.assertRaises(ValueError):
            self.snap()

    def test_linked_or_special_files_rejected_before_any_write(self):
        sensitive = self.root / 'outside'
        sensitive.write_bytes(b'unchanged')
        old = backup.digest(self.live)
        for kind in ('symlink', 'link', 'fifo'):
            path = self.live / self.trio[-1]
            path.unlink()
            if kind == 'symlink':
                path.symlink_to(sensitive)
            elif kind == 'link':
                os.link(sensitive, path)
            else:
                os.mkfifo(path)
            with self.assertRaises(ValueError):
                backup.deploy(self.live, self.source, self.provider)
            path.unlink()
            path.write_bytes(b'original')
            self.assertEqual(backup.digest(self.live), old)
            self.assertEqual(sensitive.read_bytes(), b'unchanged')
