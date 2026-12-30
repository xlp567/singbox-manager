"""Cross-layer checks of the distributed command, menu, and release boundary."""
import base64
import io
import json
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest
import zipfile

from common import ROOT
from sbm.core.storage import publish_preview

# No host unit or network operations, even when run by root.
HARNESS = r'''
source "$1"
STATE=$2
CONF=$STATE/config
shift 2
require_host(){ :; }
recover_pending(){ :; }
status_line(){ :; }
audit_record(){ :; }
engine(){
    printf '%s\n' "$*" >> "$STATE/calls"
    if [[ $1 == watch ]]; then
        echo "WATCH $2"
        [[ ! -e "$STATE/fail" ]]
    fi
}
main "$@"
'''


class MonitorEntry(unittest.TestCase):
    def setUp(self):
        ctx = tempfile.TemporaryDirectory()
        self.addCleanup(ctx.cleanup)
        self.root = pathlib.Path(ctx.name)
        self.script = ROOT/'singbox-manager.sh'

    def cli(self, *args, answer=''):
        return subprocess.run(['bash','-c',HARNESS,'bash',str(self.script),str(self.root),*args],
                              input=answer,text=True,capture_output=True,timeout=12)

    def test_cli_no_prompt_and_no_implicit_repair(self):
        for cmd, watch in (('status','report'),('check','run'),('install','install')):
            result = self.cli('cert',cmd)
            self.assertEqual(result.returncode,0,result.stderr)
            self.assertEqual(result.stdout.strip(),'WATCH '+watch)
        self.assertEqual(self.cli('cert').stdout.strip(),'WATCH report')
        self.assertNotEqual(self.cli('cert','delete').returncode,0)
        self.assertNotEqual(self.cli('cert','check','extra').returncode,0)

    def test_explicit_cancel_keeps_existing_components(self):
        result = self.cli(answer='32\n2\nno\n0\n')
        self.assertIn('WATCH report',result.stdout)
        self.assertNotIn('WATCH install',result.stdout)
        self.assertNotIn('请输入 0 返回',result.stdout)
        self.assertEqual(result.stdout.count('多节点管理'),2)
        self.assertEqual(self.cli(answer='32\n2\nyes\n0\n0\n').stdout.count('WATCH install'),1)

    def test_issues_are_visible_and_menu_remains_available(self):
        (self.root/'fail').touch()
        self.assertNotEqual(self.cli('cert','check').returncode,0)
        self.assertNotEqual(self.cli('cert','status').returncode,0)
        result = self.cli(answer='32\n0\n0\n')
        self.assertIn('勿删除 ACME 缓存',result.stdout)
        self.assertNotIn('请输入 0 返回',result.stdout)
        self.assertEqual(result.returncode,0)

    def test_conflicting_transaction_blocks_new_operations(self):
        for name in ('pending','manager-update-pending.json'):
            p=self.root/name
            p.touch()
            for cmd in ('status','check','install'):
                self.assertNotEqual(self.cli('cert',cmd).returncode,0)
                self.assertTrue(p.exists())
                self.assertFalse((self.root/'calls').exists())
            p.unlink()

    def test_sourced_manager_and_alternate_paths_never_auto_install(self):
        self.assertNotIn('WATCH',self.cli(answer='0\n').stdout)
        self.assertNotIn('watch ensure',(self.root/'calls').read_text())

    def test_distribution_includes_exact_standalone_source(self):
        data=self.script.read_bytes()
        path=self.root/'engine.pyz'
        path.write_bytes(base64.b64decode(re.search(rb"<<'SBM_BUNDLE'\n(.*?)\nSBM_BUNDLE",data,re.S)[1]))
        with zipfile.ZipFile(path) as z:
            for module in ('cert_watch','watch_install'):
                key='sbm/core/'+module+'.py'
                self.assertEqual(z.read(key),(ROOT/'src'/key).read_bytes())
        code="import sys;sys.path.insert(0,sys.argv[1]);from sbm.core.watch_install import _payload;print(_payload()[0][1],end='')"
        self.assertEqual(subprocess.check_output([sys.executable,'-I','-c',code,str(path)]),
                         (ROOT/'src/sbm/core/cert_watch.py').read_bytes())

    def test_account_only_change_has_private_warning(self):
        p=self.root/'source'
        q=self.root/'candidate'
        item={'acme':{'provider':'letsencrypt','email':'first@example.com'},'nodes':[]}
        p.write_text(json.dumps(item))
        q.write_text(p.read_text())
        self.assertNotIn('签发账户',publish_preview(p,q))
        item['acme']['email']='second@example.com'
        q.write_text(json.dumps(item))
        output=publish_preview(p,q)
        self.assertIn('签发账户',output)
        self.assertNotIn('example.com',output)
