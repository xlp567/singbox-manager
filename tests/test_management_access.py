"""Public self-access and recognition of historical management restrictions."""
import copy
import unittest
from unittest.mock import patch

from common import engine, model
from sbm.core import network_policy as policy


V4 = '192.0.2.10'
V6 = '2001:db8::10'
SSH_PORT = 22022
PANEL_PORT = 22443
PANEL_NAME = 'panel.example.com'


class ManagementAccess(unittest.TestCase):
    def setUp(self):
        self.m = model()
        # Treat the two documentation addresses as historical public endpoints.
        fixture = patch.object(policy, 'is_public', side_effect=lambda a: str(a) in {V4, V6})
        fixture.start()
        self.addCleanup(fixture.stop)

    def old_model(self, version='v2'):
        self.m['security'] = {
            'policy': 'public-only-' + version,
            'local_addresses': [V4, V6],
            'management': {
                'ssh': {'address': V4, 'port': SSH_PORT},
                'panel': {'address': V6, 'port': PANEL_PORT, 'domain': PANEL_NAME},
            },
        }

    def test_own_public_ip_and_domain_use_the_standard_resolved_route(self):
        policy.stamp(self.m, [V4, V6])
        original = policy.route(self.m)
        for server in (V4, V6, PANEL_NAME):
            self.m['nodes'][0]['server'] = server
            self.assertEqual(policy.route(self.m), original)
        rules = original['rules']
        self.assertEqual([r['action'] for r in rules], ['reject', 'reject', 'resolve', 'reject', 'route', 'reject'])
        self.assertEqual(rules[0]['ip_cidr'], list(policy.NON_PUBLIC))
        self.assertEqual(rules[3], rules[0])
        self.assertTrue(rules[4]['udp_connect'])
        for rule in rules:
            self.assertFalse({'override_address', 'domain', 'port'} & rule.keys())

    def test_stamping_discards_historical_exceptions_without_changing_nodes(self):
        self.old_model()
        nodes = copy.deepcopy(self.m['nodes'])
        with patch.object(policy.subprocess, 'run', side_effect=AssertionError('unexpected listener query')):
            policy.stamp(self.m, [V4, V6])
            self.assertEqual(self.m['security'], {'policy': 'public-self-v3'})
            self.assertEqual(self.m['nodes'], nodes)
            self.assertEqual(engine.compile_config(self.m), engine.compile_config(model()))

    def test_v2_snapshot_and_exact_tcp_alias_are_recognized_for_migration(self):
        self.old_model()
        compiled = engine.compile_config(self.m)
        previous = dict(compiled, route=policy.legacy_route(self.m))
        rules = previous['route']['rules']
        self.assertEqual(rules[:3], [
            dict(network='tcp', port=[PANEL_PORT], action='route', outbound='direct', ip_cidr=[V6 + '/128']),
            dict(network='tcp', port=[PANEL_PORT], action='route', outbound='direct',
                 domain=[PANEL_NAME], override_address=V6),
            dict(network='tcp', port=[SSH_PORT], action='route', outbound='direct', ip_cidr=[V4 + '/32']),
        ])
        self.assertEqual(rules[3]['ip_cidr'][-2:], [V4 + '/32', V6 + '/128'])
        self.assertEqual(rules[4]['domain'], ['node.example.com'])
        self.assertTrue(rules[-2]['udp_connect'])
        self.assertTrue(policy.matches(self.m, previous, compiled))
        report = policy.status(self.m, previous, compiled)
        self.assertEqual(report['state'], 'v2')
        self.assertEqual(report['management'], self.m['security']['management'])
        self.assertEqual(report['local_address_count'], 2)
        self.assertTrue(report['requires_apply'])
        self.assertNotEqual(previous, compiled)
        self.assertEqual(compiled['route'], policy.route(model()))

    def test_changed_legacy_exception_or_marker_is_not_an_automatic_migration(self):
        self.old_model()
        compiled = engine.compile_config(self.m)
        changed = dict(compiled, route=policy.legacy_route(self.m))
        changed['route']['rules'][1]['override_address'] = V4
        self.assertFalse(policy.matches(self.m, changed, compiled))
        self.assertEqual(policy.status(self.m, changed, compiled)['management'], {})
        self.assertFalse(policy.matches(self.m, compiled, compiled))
        wrong_version = dict(compiled, route=policy.legacy_route(self.m, udp_connect=False))
        self.assertFalse(policy.matches(self.m, wrong_version, compiled))

    def test_legacy_marker_cannot_be_reused_after_migration(self):
        self.old_model()
        old = dict(engine.compile_config(self.m), route=policy.legacy_route(self.m))
        policy.stamp(self.m)
        compiled = engine.compile_config(self.m)
        self.assertFalse(policy.matches(self.m, old, compiled))
        self.assertEqual(policy.status(self.m, old, compiled)['state'], 'mismatch')
        report = policy.status(self.m, compiled, compiled)
        self.assertEqual(report['state'], 'current')
        self.assertEqual(report['management'], {})
        self.assertFalse(report['requires_apply'])

    def test_new_models_reject_accidental_legacy_settings(self):
        for option in ({'local_addresses': []}, {'management': {}}, {'management': {'ssh': {}}}):
            with self.subTest(option=option), self.assertRaises(ValueError):
                self.m['security'] = {'policy': policy.POLICY, **option}
                engine.compile_config(self.m)

    def test_bad_historical_address_or_panel_alias_is_rejected(self):
        for value in ['*.example.com', 'https://panel.example.com', 'panel.internal', 'panel.localhost', V4]:
            self.old_model()
            self.m['security']['management']['panel']['domain'] = value
            with self.subTest(value=value), self.assertRaises(ValueError):
                engine.compile_config(self.m)
        self.old_model()
        self.m['security']['management']['ssh']['address'] = '127.0.0.1'
        with self.assertRaises(ValueError):
            engine.compile_config(self.m)

    def test_unmarked_previous_templates_are_recognized_only_when_exact(self):
        compiled = engine.compile_config(self.m)
        for version in ('v1', 'v2'):
            previous = dict(compiled, route=policy.legacy_route(self.m, udp_connect=version == 'v2'))
            self.assertEqual(policy.status(self.m, previous, compiled)['state'], version)
            previous['route']['rules'][1]['domain'].append('other.example.com')
            self.assertFalse(policy.matches(self.m, previous, compiled))
