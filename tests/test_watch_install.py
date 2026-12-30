"""Filesystem-only certificate watcher lifecycle tests. No host systemctl calls."""
import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import Mock, patch

from common import ROOT
from sbm import core
from sbm.core import watch_install as watcher

real_ctl = watcher._ctl

class FakeUnits:
    def __init__(self, test):
        self.test = test
        self.enabled = self.active = False
        self.stale = False
        self.foreign = self.dropin = self.fail = None
        self.calls = []
        self.on_run = None

    def __call__(self, *args, check=True):
        self.calls.append(args)
        command = args[0]
        unit = args[-1]
        if command != 'daemon-reload':
            self.test.assertIn(unit, [watcher.TIMER, watcher.SERVICE])
        if command == self.fail:
            self.fail = None
            raise ValueError('模拟失败')
        response = ''
        if command == 'show':
            source = '/etc/systemd/system/' + unit
            if self.foreign == unit:
                source = '/run/systemd/system/' + unit
            elif not (self.test.home / source[1:]).exists():
                source = ''
            dropin = '/etc/systemd/system/' + unit + '.d/override.conf' if self.dropin == unit else ''
            response = ('LoadState=' + ('loaded' if source else 'not-found')
                        + '\nFragmentPath=' + source + '\nDropInPaths=' + dropin
                        + '\nNeedDaemonReload=' + ('yes' if self.stale else 'no')
                        + '\nUnitFileState=' + ('enabled' if self.enabled else 'disabled')
                        + '\nActiveState=' + ('active' if self.active else 'inactive'))
        elif command == 'daemon-reload':
            self.stale = False
        elif command == 'enable':
            self.enabled = True
        elif command == 'disable':
            self.enabled = False
            if '--now' in args:
                self.active = False
        elif command == 'start' and unit == watcher.SERVICE:
            if self.on_run:
                self.on_run()
        elif command in ('start', 'stop') and unit == watcher.TIMER:
            self.active = command == 'start'
        return subprocess.CompletedProcess(args, 0, stdout=response, stderr='')

    def mutations(self):
        return [args for args in self.calls if args[0] != 'show']


class WatchInstall(unittest.TestCase):
    def setUp(self):
        ctx = contextlib.ExitStack()
        self.addCleanup(ctx.close)
        self.home = Path(ctx.enter_context(tempfile.TemporaryDirectory()))
        self.system = self.home / 'run/systemd/system'
        self.system.mkdir(parents=True)
        self.state = self.home / watcher.STATE
        self.files = [self.home / name for name in watcher.FILES]
        self.manager = self.state / 'managed.json'
        self.units = FakeUnits(self)
        ctx.enter_context(patch.object(watcher, 'ROOT', self.home))
        ctx.enter_context(patch.object(watcher, '_ctl', self.units))
        ctx.enter_context(patch.object(watcher.sys, 'platform', 'linux'))
        self.module = ctx.enter_context(patch.object(watcher.importlib.resources, 'read_binary',
                                                     return_value=b'print("fixture")\n'))

    def invoke(self, mode='install'):
        with contextlib.redirect_stdout(io.StringIO()) as stream:
            watcher._manage(mode)
        return stream.getvalue()

    def put(self, path, data=b'fixture\n'):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        path.chmod(0o600)

    def contents(self):
        return [(p.read_bytes(), p.stat().st_mode & 0o777) if p.exists() else None
                for p in self.files + [self.manager]]

    def test_install_and_ensure_twice(self):
        self.invoke()
        self.module.assert_called_with('sbm.core', 'cert_watch.py')
        self.assertTrue(self.units.active and self.units.enabled)
        self.assertEqual(self.files[0].read_bytes(), self.module.return_value)
        self.assertIn('sbm-renewal-check run', self.files[1].read_text())
        self.assertIn('OnCalendar=hourly', self.files[2].read_text())
        self.assertIn('SKIP', self.files[3].read_text())
        self.assertEqual([x[1] for x in self.contents()], [0o700, 0o644, 0o644, 0o755, 0o600])
        self.units.calls.clear()
        with patch.object(watcher, 'atomic_bytes', side_effect=AssertionError('unexpected write')):
            self.assertEqual(self.invoke('ensure'), '')
            self.assertIn('运行中', self.invoke('status'))
            self.invoke('install')
        self.assertFalse(self.units.mutations())

    def test_legacy_requires_a_complete_match(self):
        hashes = []
        for i, path in enumerate(self.files):
            data = str(i).encode()
            self.put(path, data)
            hashes.append(hashlib.sha256(data).hexdigest())
        original = self.contents()
        with patch.object(watcher, 'STANDALONE', hashes):
            self.put(self.files[1], b'1\r\n')
            with self.assertRaisesRegex(ValueError, '外部文件'):
                self.invoke('ensure')
            self.assertFalse(self.units.mutations())
            self.put(self.files[1], original[1][0])
            self.units.active = self.units.enabled = True
            self.invoke('ensure')
            self.assertEqual(self.units.calls.count(('start', watcher.TIMER)), 1)
            self.assertTrue(self.manager.exists())
            self.assertEqual(self.files[0].read_bytes(), self.module.return_value)

    def test_upgrade_and_failure_restore_previous_installation(self):
        self.invoke()
        before = self.contents()
        self.module.return_value = b'print("new")\n'
        self.units.fail = 'start'
        with self.assertRaisesRegex(ValueError, '模拟失败'):
            self.invoke('ensure')
        self.assertEqual(self.contents(), before)
        self.assertTrue(self.units.active and self.units.enabled)
        self.invoke('ensure')
        self.assertEqual(self.files[0].read_bytes(), self.module.return_value)

    def test_first_install_rollback(self):
        for failure in ('daemon-reload', 'enable', 'start'):
            with self.subTest(failure=failure):
                self.units.fail = failure
                with self.assertRaisesRegex(ValueError, '模拟失败'):
                    self.invoke()
                self.assertFalse(any(self.contents()))
                self.assertFalse((self.state / 'pending.json').exists())
                self.assertFalse(self.units.active or self.units.enabled)

    def test_interrupted_recovery_preserves_unrelated_edits(self):
        self.units.fail = 'enable'
        with patch.object(watcher, '_restore', side_effect=OSError()):
            with self.assertRaisesRegex(ValueError, '恢复记录'):
                self.invoke()
        pending = self.state / 'pending.json'
        self.assertTrue(pending.exists())
        with self.assertRaisesRegex(ValueError, '中断'):
            self.invoke('status')
        data = self.files[1].read_bytes()
        self.put(self.files[1], b'unrelated')
        with self.assertRaisesRegex(ValueError, '外部文件'):
            self.invoke('ensure')
        self.assertEqual(self.files[1].read_bytes(), b'unrelated')
        self.put(self.files[1], data)
        self.invoke('ensure')
        self.assertFalse(pending.exists())
        self.assertTrue(self.units.active and self.units.enabled)

    def test_uninstall_retains_status_and_honors_explicit_removal(self):
        self.invoke()
        self.put(self.state / 'status', b'SKIP fixture\n')
        self.invoke('remove')
        self.assertFalse(any(p.exists() for p in self.files))
        self.assertFalse(self.units.active or self.units.enabled)
        self.assertEqual((self.state / 'status').read_bytes(), b'SKIP fixture\n')
        self.units.calls.clear()
        self.invoke('ensure')
        self.invoke('remove')
        self.assertFalse(self.units.mutations())
        self.assertFalse(any(p.exists() for p in self.files))
        self.assertTrue(json.loads(self.manager.read_text())['removed'])
        self.invoke()
        self.assertTrue(self.units.active and self.units.enabled)

    def test_partial_managed_file_repaired(self):
        self.invoke()
        self.files[0].unlink()
        self.invoke('ensure')
        self.assertTrue(self.files[0].exists())

    def test_refuse_foreign_path_and_modified_managed_file(self):
        self.put(self.files[0])
        with self.assertRaisesRegex(ValueError, '外部文件'):
            self.invoke()
        self.files[0].unlink()
        self.invoke()
        self.put(self.files[3])
        before = self.contents()
        self.units.calls.clear()
        for action in ('install', 'ensure', 'remove', 'run'):
            with self.assertRaisesRegex(ValueError, '外部文件'):
                self.invoke(action)
        self.assertEqual(self.contents(), before)
        self.assertFalse(self.units.mutations())

    def test_symlinks_and_hard_links_refused(self):
        link = self.home / 'other'
        self.put(link)
        for path in (self.state, self.state / 'status', self.manager, self.state / 'pending.json',
                     self.files[0].parent, *self.files):
            with self.subTest(path=path):
                path.parent.mkdir(parents=True, exist_ok=True)
                path.symlink_to(link)
                with self.assertRaisesRegex(ValueError, '不安全路径'):
                    self.invoke()
                path.unlink()
        os.link(link, self.files[0])
        with self.assertRaisesRegex(ValueError, '不安全路径'):
            self.invoke()
        self.assertEqual(link.read_bytes(), b'fixture\n')
        self.assertFalse(self.units.mutations())

    def test_external_unit_and_dropins_refused(self):
        for field in ('foreign', 'dropin'):
            setattr(self.units, field, watcher.SERVICE)
            with self.assertRaisesRegex(ValueError, '外部文件'):
                self.invoke()
            self.assertFalse(self.units.mutations())
            setattr(self.units, field, None)

    def test_explicit_run_needs_verified_install_and_fresh_report(self):
        with self.assertRaisesRegex(ValueError, '请先安装'):
            self.invoke('run')
        self.invoke()
        path = self.state / 'status'
        self.put(path, b'OK fixture')
        reader = Mock()
        reader.main.return_value = 0
        with patch.object(core, 'cert_watch', reader, create=True):
            with self.assertRaisesRegex(ValueError, '新报告'):
                self.invoke('run')
            self.units.on_run = lambda: watcher.atomic_bytes(path, b'OK fresh')
            self.invoke('run')
            reader.main.assert_called_once_with(['status'])
            reader.main.return_value = 1
            with self.assertRaisesRegex(ValueError, '发现异常'):
                self.invoke('run')

    def test_non_systemd_no_writes(self):
        self.system.rmdir()
        self.assertEqual(watcher.main(['ensure']), 0)
        with self.assertRaisesRegex(ValueError, 'systemd'):
            watcher.main(['install'])
        self.assertFalse(self.units.calls)
        self.assertFalse(self.state.exists())

    def test_external_wants_symlink_and_stale_unit(self):
        link = self.home / 'etc/systemd/system/timers.target.wants' / watcher.TIMER
        link.parent.mkdir(parents=True)
        link.symlink_to('/tmp/external.timer')
        with self.assertRaisesRegex(ValueError, '外部文件'):
            self.invoke()
        self.assertFalse(self.units.mutations())
        link.unlink()
        self.invoke()
        link.symlink_to('../' + watcher.TIMER)
        self.units.stale = True
        with self.assertRaisesRegex(ValueError, '请先安装'):
            self.invoke('run')
        self.invoke('ensure')
        self.assertFalse(self.units.stale)

    def test_report_suppresses_stale_status_for_inactive_installations(self):
        reader = Mock()
        with patch.object(core, 'cert_watch', reader, create=True), contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(watcher._manage('report'), 1)
            self.assertIn('32 → 2', out.getvalue())
            self.invoke()
            self.assertEqual(watcher._manage('report'), 0)
            self.assertIn('待首检', out.getvalue())
            self.put(self.state / 'status', b'OK before')
            self.units.active = False
            self.assertEqual(watcher._manage('report'), 1)
            self.invoke('remove')
            self.assertEqual(watcher._manage('report'), 0)
            self.assertIn('已卸载', out.getvalue())
            reader.main.assert_not_called()
            self.invoke()
            os.utime(self.state / 'status', (1, 1))
            self.assertEqual(watcher._manage('report'), 0)
            reader.main.assert_not_called()
            os.utime(self.manager, (2, 2))
            self.assertEqual(watcher._manage('report'), 1)
            self.assertIn('未生成新报告', out.getvalue())
            reader.main.assert_not_called()
            self.put(self.state / 'status', b'ALERT fixture')
            reader.main.return_value = 1
            self.assertEqual(watcher._manage('report'), 1)
            reader.main.assert_called_once_with(['status'])

    def test_absent_systemctl_even_if_systemd_directory_exists(self):
        for action in ('ensure', 'remove'):
            self.assertEqual(watcher.main([action]), 0)
        with self.assertRaisesRegex(ValueError, 'systemd'):
            watcher.main(['install'])
        self.assertFalse(self.units.calls)
        self.assertFalse(self.state.exists())

    def test_systemctl_paths_and_explicit_not_found_only(self):
        result = subprocess.CompletedProcess([], 4, stdout='LoadState=not-found\n')
        with patch.object(watcher.subprocess, 'run', return_value=result) as run:
            for name in ('bin/systemctl', 'usr/bin/systemctl'):
                exe = self.home / name
                self.put(exe)
                exe.chmod(0o700)
                real_ctl('show', watcher.SERVICE)
                self.assertEqual(run.call_args[0][0][0], str(exe))
            with self.assertRaisesRegex(ValueError, 'systemd'):
                real_ctl('start', watcher.TIMER)
            result.stdout = ''
            with self.assertRaisesRegex(ValueError, 'systemd'):
                real_ctl('show', watcher.SERVICE)
            result.stdout = 'LoadState=not-found\n'
            result.returncode = 1
            with self.assertRaisesRegex(ValueError, 'systemd'):
                real_ctl('show', watcher.SERVICE)

    def test_external_dependency_links_refused(self):
        for base in ('etc/systemd/system', 'run/systemd/system'):
            entry = self.home / base / 'another.target.wants' / watcher.TIMER
            entry.parent.mkdir(parents=True)
            entry.symlink_to('../' + watcher.TIMER)
            with self.assertRaisesRegex(ValueError, '外部文件'):
                self.invoke()
            entry.unlink()
        self.assertFalse(self.units.mutations())

    def test_banner_grace_and_old_records(self):
        self.invoke()
        status = self.state / 'status'
        script = watcher.BANNER.replace('/var/lib/sbm-renewal-check', str(self.state))
        def banner():
            return subprocess.check_output(['/bin/sh'], input=script, text=True)
        self.assertEqual(banner(), '')
        self.put(status, b'ALERT older')
        os.utime(status, (1, 1))
        self.assertEqual(banner(), '')
        os.utime(self.manager, (2, 2))
        self.assertIn('未生成新记录', banner())
        self.put(status, b'ALERT newer')
        self.assertIn('异常', banner())
        self.put(status, b'SKIP fixture')
        self.assertEqual(banner(), '')
