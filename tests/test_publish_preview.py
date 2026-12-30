"""Read-only node comparison at the final publish confirmation."""
import json
import pathlib
import tempfile
import unittest

from common import model
from sbm.core.storage import publish_preview


class PublishPreview(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = pathlib.Path(temporary.name)
        self.before = self.root / 'manager.json'
        self.after = self.root / 'model.json'
        self.nodes = model()['nodes']

    def preview(self, before, after):
        self.before.write_text(json.dumps({'nodes': before}))
        self.after.write_text(json.dumps({'nodes': after}))
        originals = {path: path.read_bytes() for path in self.root.iterdir()}
        result = publish_preview(self.before, self.after)
        self.assertEqual({path: path.read_bytes() for path in self.root.iterdir()}, originals)
        return result

    def test_changes_follow_ids_and_reference_correct_positions(self):
        first, second, third, fourth = self.nodes[:4]
        before = [first, second, dict(third, enabled=False)]
        after = [third, dict(second, enabled=False), dict(fourth, enabled=False)]
        result = self.preview(before, after)
        self.assertIn('发布后启用 1 / 共 3', result)
        self.assertIn('删除原第 1 项', result)
        self.assertIn('停用原第 2 项', result)
        self.assertIn('启用原第 3 项（发布后第 1 项）', result)
        self.assertIn('新增第 3 项（停用）', result)
        self.assertNotIn('修改', result)

    def test_credentials_and_custom_values_never_appear(self):
        old = dict(self.nodes[0], name='private-label', port=41751,
                   server='panel.example.com', parameters={'custom': 'old-value'})
        new = dict(old, password='new-value', parameters={'custom': 'new-value'})
        result = self.preview([old], [new])
        self.assertIn('修改原第 1 项', result)
        for value in (old['id'], old['password'], new['password'], old['name'],
                      str(old['port']), old['server'], 'custom', 'old-value'):
            self.assertNotIn(value, result)

    def test_password_only_change_and_simultaneous_toggle(self):
        first, second = self.nodes[:2]
        result = self.preview([first, second], [dict(first, password='rotated'),
                                               dict(second, enabled=False, name='renamed')])
        self.assertIn('修改原第 1 项', result)
        self.assertIn('停用、修改原第 2 项', result)

    def test_reordering_alone_is_not_a_node_edit(self):
        self.assertIn('节点无变更', self.preview(self.nodes, self.nodes[::-1]))
        self.assertIn('节点无变更', self.preview([], []))

    def test_no_baseline_is_distinct_from_an_empty_managed_list(self):
        self.after.write_text(json.dumps({'nodes': self.nodes[:1]}))
        result = publish_preview(self.before, self.after)
        self.assertIn('无法对比原节点', result)
        self.assertIn('待发布第 1 项：启用', result)
        self.assertNotIn('新增', result)
        self.assertFalse(self.before.exists())
        self.assertIn('新增第 1 项', self.preview([], self.nodes[:1]))

    def test_invalid_baseline_does_not_report_unverified_differences(self):
        self.after.write_text(json.dumps({'nodes': []}))
        for invalid in ('{', 'null', '{"nodes":{}}', json.dumps({'nodes': [self.nodes[0]] * 2})):
            with self.subTest(invalid=invalid):
                self.before.write_text(invalid)
                self.assertIn('无法对比原节点', publish_preview(self.before, self.after))
                self.assertEqual(self.before.read_text(), invalid)

    def test_invalid_or_linked_candidate_fails_without_echoing_data(self):
        self.before.write_text(json.dumps({'nodes': self.nodes}))
        for bad in (None, {}, {'nodes': [None]}, {'nodes': [{'id':'test','enabled':1}]},
                    {'nodes': [self.nodes[0]] * 2}):
            with self.subTest(invalid=bad):
                self.after.write_text(json.dumps(bad))
                with self.assertRaisesRegex(ValueError, '待发布节点清单无法核对'):
                    publish_preview(self.before, self.after)
        self.after.unlink()
        with self.assertRaises(ValueError):
            publish_preview(self.before, self.after)
        self.after.symlink_to(self.before)
        with self.assertRaises(ValueError):
            publish_preview(self.before, self.after)

    def test_removing_all_nodes_reports_deletions_and_zero_enabled(self):
        result = self.preview(self.nodes, [])
        self.assertIn('发布后启用 0 / 共 0', result)
        self.assertEqual(result.count('删除原第'), len(self.nodes))
