"""Offline checks for the status line, retired commands and draft preservation."""
import contextlib
import io
import pathlib
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from common import ROOT, engine, legacy_engine, model
from sbm.core import network_policy


class MenuSummary(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = pathlib.Path(folder.name)
        self.manager = self.folder / 'manager.json'
        self.config = self.folder / 'config.json'
        self.model = model()
        self.model['nodes'] = self.model['nodes'][:2]
        self.model['nodes'][0]['enabled'] = False
        self.model['nodes'][1]['name'] = 'FixtureNode'
        self.model['nodes'][1]['password'] = 'FixtureOnlyValue'
        network_policy.stamp(self.model)
        self.write_pair(engine.compile_config(self.model))

    def write_pair(self, config):
        engine.save(self.manager, self.model)
        engine.save(self.config, config)

    def snapshot(self):
        return {p.name: p.read_bytes() for p in self.folder.iterdir()}

    def summary(self):
        before = self.snapshot()
        with contextlib.redirect_stdout(io.StringIO()) as output, \
                contextlib.redirect_stderr(io.StringIO()) as errors, \
                patch.object(subprocess, 'run', side_effect=AssertionError('unexpected command')), \
                patch.object(engine, 'verify_dns', side_effect=AssertionError('unexpected DNS check')):
            engine.menu_summary(self.folder)
        self.assertEqual(self.snapshot(), before)
        self.assertEqual(errors.getvalue(), '')
        result = output.getvalue()
        self.assertEqual(len(result.splitlines()), 1)
        for value in ('FixtureNode', 'FixtureOnlyValue', 'node.example.com', '192.0.2.10'):
            self.assertNotIn(value, result)
        return result.strip()

    def test_current_policy_reports_counts_without_node_details(self):
        self.assertEqual(self.summary(), '1/2｜出口配置：允许本机公网访问')

    def test_historical_rules_offer_migration_without_exposing_snapshot(self):
        for version in ('v1', 'v2'):
            with self.subTest(version=version):
                self.model['security'] = {'policy': 'public-only-' + version, 'local_addresses': ['192.0.2.10']}
                old = engine.compile_config(self.model)
                old['route'] = network_policy.legacy_route(self.model, udp_connect=version == 'v2')
                self.write_pair(old)
                result = self.summary()
                self.assertIn('1/2｜出口配置：旧版规则', result)
                self.assertIn('31 → 1', result)

    def test_earliest_direct_config_is_distinct_from_the_public_policy(self):
        del self.model['security']
        self.write_pair(legacy_engine().compile_config(self.model))
        result = self.summary()
        self.assertIn('早期直连配置', result)
        self.assertIn('31 → 1', result)

    def test_modified_rules_do_not_offer_migration_or_claim_access(self):
        config = engine.load(self.config)
        del config['route']['rules'][-2]['udp_connect']
        engine.save(self.config, config)
        result = self.summary()
        self.assertIn('1/2｜出口配置：配置不一致', result)
        self.assertIn('菜单 12', result)
        self.assertNotIn('迁移', result)
        self.assertNotIn('允许本机公网访问', result)

    def test_unreadable_config_keeps_counts_and_reports_uncertainty(self):
        self.config.write_text('{"truncated":"FixtureOnlyValue')
        self.assertIn('1/2｜出口配置：无法核验', self.summary())
        self.config.unlink()
        self.assertIn('1/2｜出口配置：无法核验', self.summary())

    def test_damaged_model_hides_counts_and_reports_uncertainty(self):
        for data in ('{"unfinished":', 'null', '{"nodes":[{}],"schema":2}', '[]'):
            with self.subTest(data=data):
                self.manager.write_text(data)
                self.assertIn('?｜出口配置：无法核验', self.summary())

    def test_bundled_redraw_preserves_existing_notices_and_cleans_up(self):
        (self.folder / 'draft.json').write_text('FixtureOnlyValue')
        (self.folder / 'pending').write_text('FixtureOnlyValue')
        before = self.snapshot()
        script = r'''
source "$1"
CONF=$2
STATE=$2
systemctl() { [[ "$*" == 'is-active sing-box' ]] && echo active; }
active_binary() { return 1; }
status_line
'''
        result = subprocess.run(
            ['bash', '-c', script, 'test', str(ROOT / 'singbox-manager.sh'), str(self.folder)],
            capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('1/2｜出口配置：允许本机公网访问', result.stdout)
        self.assertIn('有未提交草稿（22）', result.stdout)
        self.assertIn('有未完成事务', result.stdout)
        self.assertNotIn('FixtureOnlyValue', result.stdout + result.stderr)
        self.assertEqual(self.snapshot(), before)


class CommandGuards(unittest.TestCase):
    def test_retired_exception_commands_stop_before_host_or_service_actions(self):
        script = r'''
source "$1"
shift
require_host() { exit 90; }
action() { exit 91; }
main security "$@"
'''
        for args in [('ssh', 'allow', '192.0.2.10', '22022'), ('panel', 'allow', '192.0.2.10', '22443', 'panel.example.com'),
                     ('ssh', 'revoke'), ('panel', 'revoke'), ('all', 'revoke')]:
            with self.subTest(command=args):
                result = subprocess.run(
                    ['bash', '-c', script, 'test', str(ROOT / 'singbox-manager.sh'), *args],
                    capture_output=True, text=True, timeout=5)
                self.assertEqual(result.returncode, 1)
                self.assertIn('逐端口例外已取消', result.stderr)
                self.assertIn('sbm security status', result.stderr)
                self.assertNotIn('192.0.2.10', result.stderr)
                self.assertNotIn('panel.example.com', result.stderr)

    def test_draft_blocks_writers_before_setup_or_user_confirmation(self):
        script = r'''
source "$1"
STATE=$2
shift 2
confirm() { exit 90; }
dependencies() { exit 91; }
managed_unit_check() { exit 92; }
active_binary() { exit 93; }
require_managed() { exit 94; }
prepare_model() { exit 95; }
"$@"
'''
        with tempfile.TemporaryDirectory() as directory:
            draft = pathlib.Path(directory) / 'draft.json'
            for dangling in (False, True):
                if dangling:
                    draft.unlink()
                    draft.symlink_to('missing')
                else:
                    draft.write_text('FixtureOnlyValue')
                for args in [('initialize',), ('reinitialize',), ('edit_nodes', 'add'), ('change_version',)]:
                    with self.subTest(command=args, dangling=dangling):
                        result = subprocess.run(
                            ['bash', '-c', script, 'test', str(ROOT / 'singbox-manager.sh'), directory, *args],
                            capture_output=True, text=True, timeout=5)
                        self.assertEqual(result.returncode, 1)
                        self.assertIn('菜单 22', result.stderr)
                        self.assertNotIn('FixtureOnlyValue', result.stdout + result.stderr)
                        if dangling:
                            self.assertTrue(draft.is_symlink())
                            self.assertFalse(draft.exists())
                        else:
                            self.assertEqual(draft.read_text(), 'FixtureOnlyValue')
