"""Manager-facing certificate repair consent, recovery and menu navigation."""
from common import ROOT
from pathlib import Path
import subprocess
import tempfile
import unittest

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
    if [[ $1 == cert-repair ]]; then
        printf 'repair-%s-%s\n' "$2" "${3:-}"
        case $2 in
            enabled) [[ -e $STATE/enabled ]] || return 3;;
            recover) unlink "$STATE/cert-repair/pending.json";;
        esac
    fi
}
main "$@"
'''


class RepairEntry(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.state = Path(temp.name)
        self.identifier = '2'*19 + '-' + 'c'*12

    def call(self, *args, answer=''):
        return subprocess.run(['bash','-c', HARNESS, 'bash', str(ROOT/'singbox-manager.sh'),
                               str(self.state), *args], capture_output=True,
                              text=True, input=answer, timeout=10)

    def test_cancel_each_mutation_and_exit_in_one_step(self):
        for path, op in [('3','enable'), ('4','repair'), ('5','reissue'),
                         ('7\n'+self.identifier,'restore'), ('8\n7','policy-7')]:
            result = self.call(answer='32\n'+path+'\nno\n0\n')
            self.assertEqual(result.stdout.count('多节点管理'), 2)
            self.assertNotIn('repair-'+op+('' if op=='policy-7' else '-'), result.stdout)
            self.assertNotIn('0  返回主菜单', result.stdout)
        for path in ('7\n0','8\n0','7\n/cancel'):
            result = self.call(answer='32\n'+path+'\n0\n')
            self.assertEqual(result.stdout.count('多节点管理'), 2)
            self.assertNotIn('0  返回主菜单', result.stdout)

    def test_confirmed_operations_dispatch_once(self):
        for path, op in [('3','enable-'), ('4','repair-'), ('5','reissue-'), ('6','history-'),
                         ('7\nb','backup-'), ('7\n'+self.identifier,'restore-'+self.identifier),
                         ('8\n21','policy-21')]:
            answer = '32\n'+path+'\n'+('' if path in ('6','7\nb') else 'yes\n')+'0\n0\n'
            result = self.call(answer=answer)
            self.assertEqual(result.returncode, 0)
            self.assertEqual(result.stdout.splitlines().count('repair-'+op),1)
            self.assertEqual(result.stdout.count('0  返回主菜单'),1)
        (self.state/'enabled').touch()
        result = self.call(answer='32\n3\nyes\n0\n0\n')
        self.assertIn('repair-disable-', result.stdout)
        self.assertNotIn('repair-enable-', result.stdout)

    def test_cli_confirm_or_eof(self):
        for args in [('repair',), ('reissue',), ('enable',), ('disable',),
                     ('policy','7'), ('restore',self.identifier)]:
            self.assertNotIn('repair-', self.call('cert',*args).stdout)
            self.assertIn('repair-'+args[0], self.call('cert',*args,answer='yes\n').stdout)
        for action in ('backup','backups','history','policy','auto'):
            self.assertIn('repair-'+action, self.call('cert',action).stdout)

    def test_bad_args_rejected_before_dispatch(self):
        for args in [('restore','../x'),('policy','60'),('auto','yes'),('repair','now'),
                     ('enable','yes'),('recover',),('restore',),('restore',self.identifier,'yes')]:
            result = self.call('cert',*args,answer='yes\n')
            self.assertNotEqual(result.returncode,0)
            self.assertNotIn('repair-',result.stdout)

    def test_unfinished_transaction_recovery_precedes_menu(self):
        pending = self.state/'cert-repair'/'pending.json'
        pending.parent.mkdir()
        pending.touch()
        self.assertNotEqual(self.call('cert','reissue',answer='yes\n').returncode,0)
        self.assertNotEqual(self.call('restart').returncode,0)
        output = self.call(answer='0\n').stdout
        self.assertLess(output.index('repair-recover'),output.index('多节点管理'))
        self.assertFalse(pending.exists())

    def test_draft_and_missing_service_guards(self):
        (self.state/'draft.json').touch()
        for action in ('enable','auto','repair','reissue'):
            result = self.call('cert',action,answer='yes\n')
            self.assertNotEqual(result.returncode,0)
            self.assertNotIn('repair-'+action, result.stdout)
        self.assertIn('repair-disable',self.call('cert','disable',answer='yes\n').stdout)
