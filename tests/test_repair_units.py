"""Scheduler lifecycle under a temporary root and an in-process systemd double."""
import contextlib
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from common import ROOT
from sbm.core import repair_units as units


class RepairUnits(unittest.TestCase):
    def setUp(self):
        ctx = contextlib.ExitStack()
        self.addCleanup(ctx.close)
        self.root = Path(ctx.enter_context(tempfile.TemporaryDirectory()))
        ctx.enter_context(patch.object(units.system, 'ROOT', self.root))
        ctx.enter_context(patch.object(units.system, '_ctl', self.ctl))
        self.service, self.timer, self.link, self.marker = units._paths()
        self.shortcut = self.root / 'usr/local/bin/sbm'
        for path in (self.shortcut, self.root / 'root/singbox-manager.sh'):
            path.parent.mkdir(parents=True, mode=0o755)
            path.write_text('fixture')
            path.chmod(0o700)
        self.active = self.stale = False
        self.calls = []
        self.override = {}
        self.fail = None

    def ctl(self, *args):
        cmd, name = args[0], args[-1]
        if cmd != 'daemon-reload':
            self.assertIn(name, (units.TIMER, units.SERVICE))
        if cmd == 'show':
            path = '/etc/systemd/system/' + name
            present = (self.root / path[1:]).is_file()
            fields = dict(LoadState='loaded' if present else 'not-found',
                          FragmentPath=path if present else '', DropInPaths='',
                          NeedDaemonReload='yes' if self.stale else 'no',
                          UnitFileState='enabled' if self.link.exists() else 'disabled',
                          ActiveState='active' if self.active else 'inactive')
            fields.update(self.override)
            return subprocess.CompletedProcess(args, 0, stdout='\n'.join(
                f'{k}={v}' for k, v in fields.items()))
        self.calls.append(args)
        if cmd == 'daemon-reload':
            self.stale = False
        else:
            self.assertIn(cmd, ('start', 'stop'))
            self.assertEqual(name, units.TIMER)
            self.active = cmd == 'start'
        if self.fail == cmd:
            self.fail = None
            raise OSError('sentinel private details')

    def test_explicit_enable_disable_and_no_self_stop(self):
        units.disable()
        self.assertFalse(units.operational())
        self.assertFalse(self.calls)
        self.assertFalse(self.marker.parent.exists())
        units.enable()
        self.assertTrue(units.operational())
        self.assertEqual(self.link.resolve(), self.timer.resolve())
        self.assertEqual(self.marker.stat().st_mode & 0o777, 0o600)
        self.assertIn('OnCalendar=*-*-* *:05:00', self.timer.read_text())
        self.assertIn('Persistent=true', self.timer.read_text())
        service = self.service.read_text()
        self.assertIn('ExecStart=/usr/local/bin/sbm cert auto', service)
        for key in ('Restart=no', 'TimeoutStartSec=12min', 'KillMode=control-group', 'UMask=0077'):
            self.assertIn(key, service)
        self.calls.clear()
        units.enable()
        self.assertTrue(units.operational())
        self.assertFalse(self.calls)
        # Even a missing shortcut must not prevent disabling the scheduler.
        self.shortcut.unlink()
        self.assertFalse(units.operational())
        units.disable()
        self.assertEqual(self.calls, [('stop', units.TIMER), ('daemon-reload',)])
        self.assertFalse(any(os.path.lexists(p) for p in units._paths()))
        self.assertFalse(units.operational())

    def test_foreign_files_and_partial_ownership(self):
        self.service.parent.mkdir(parents=True)
        self.service.write_text(units.UNIT)
        self.service.chmod(0o644)
        for fn in (units.enable, units.disable):
            with self.assertRaisesRegex(ValueError, '外部文件'):
                fn()
        self.assertFalse(self.calls)
        self.service.unlink()
        units.enable()
        self.timer.unlink()
        self.assertFalse(units.operational())
        units.enable()
        self.assertTrue(units.operational())
        self.service.write_text('changed locally')
        self.calls.clear()
        for fn in (units.enable, units.disable):
            with self.assertRaisesRegex(ValueError, '外部文件'):
                fn()
        self.assertFalse(units.operational())
        self.assertFalse(self.calls)
        self.assertEqual(self.service.read_text(), 'changed locally')

    def test_reject_untrusted_shortcut_and_links(self):
        self.shortcut.write_text('other')
        with self.assertRaises(ValueError):
            units.enable()
        self.shortcut.write_text('fixture')
        self.service.parent.mkdir(parents=True)
        self.service.symlink_to(self.shortcut)
        with self.assertRaises(ValueError):
            units.enable()
        self.service.unlink()
        os.link(self.shortcut, self.timer)
        with self.assertRaises(ValueError):
            units.enable()
        self.timer.unlink()
        self.link.parent.mkdir()
        self.link.symlink_to('/external')
        with self.assertRaises(ValueError):
            units.enable()
        self.assertFalse(self.calls)

    def test_overrides_and_dependency_links_refused(self):
        units.enable()
        self.calls.clear()
        for field, value in (('LoadState', 'masked'), ('DropInPaths', 'fixture.conf'),
                             ('FragmentPath', '/external')):
            self.override = {field: value}
            self.assertFalse(units.operational())
            with self.assertRaises(ValueError):
                units.disable()
        self.override.clear()
        ext = self.root / 'run/systemd/system/other.target.requires' / units.SERVICE
        ext.parent.mkdir(parents=True)
        ext.symlink_to('../' + units.SERVICE)
        with self.assertRaises(ValueError):
            units.enable()
        self.assertFalse(self.calls)

    def test_failed_start_and_reload_restore_clean_install(self):
        for failure in ('daemon-reload', 'start'):
            self.fail = failure
            with self.assertRaisesRegex(ValueError, '^' + units.FAILED + '$'):
                units.enable()
            self.assertFalse(self.active)
            self.assertFalse(any(os.path.lexists(p) for p in units._paths()))
            self.assertFalse(units._pending().exists())

    def test_failed_disable_restores_scheduler(self):
        units.enable()
        for failure in ('daemon-reload', 'stop'):
            self.fail = failure
            with self.assertRaises(ValueError):
                units.disable()
            self.assertTrue(units.operational())
            self.assertFalse(units._pending().exists())

    def test_interruption_recovery_refuses_unrelated_edit(self):
        self.fail = 'start'
        with patch.object(units, '_restore', side_effect=OSError()):
            with self.assertRaisesRegex(ValueError, '保留恢复记录'):
                units.enable()
        self.assertTrue(units._pending().exists())
        self.assertFalse(units.operational())
        self.timer.write_text('edited')
        with self.assertRaisesRegex(ValueError, '外部文件'):
            units.enable()
        self.assertEqual(self.timer.read_text(), 'edited')
        self.timer.write_text(units.SCHEDULE)
        units.enable()
        self.assertTrue(units.operational())
        self.assertFalse(units._pending().exists())

    def test_stale_state_repaired_only_on_explicit_request(self):
        units.enable()
        self.stale = True
        self.calls.clear()
        self.assertFalse(units.operational())
        self.assertFalse(self.calls)
        units.enable()
        self.assertTrue(units.operational())
