"""Experiment launch tracking: registration, checks, and the once-per-change Stop gate."""
from pathlib import Path
import tempfile
import unittest

from token_kit import simple_experiments as exp
from token_kit.simple_process import read, write
from token_kit.simple_records import experiments_note, record_launch
from token_kit.simple_runtime import handle, initialize
from token_kit.simple_types import LaunchOptions
from token_kit.task_files import create_task


class ExperimentTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.view = create_task(self.root / 'tasks', 'Exp', self.root, 'Do it')
        self.task = self.view.root
        self.run = self.task / '.token-kit' / 'run'
        self.run.mkdir()
        initialize(self.run, LaunchOptions(rollover=None), 'parent', self.view.state,
                   assignment=self.view.assignment, output=self.view.output)
        control = read(self.run / 'control.json')
        control['task_root'] = str(self.task)
        write(self.run / 'control.json', control)
        self.hook('SessionStart')

    def hook(self, event, **fields):
        return handle(self.run, dict({'session_id': 'parent', 'hook_event_name': event}, **fields), self.run.name)

    def stop(self, **fields):
        return self.hook('Stop', **fields)

    def md(self):
        return (self.task / 'experiments.md').read_text()

    def test_unlabeled_launch_blocks_once_then_label_clears_it(self):
        record_launch(self.task, 'sbatch train.sh', 'main')
        first = self.stop()
        self.assertEqual(first['decision'], 'block')
        self.assertIn('E1: unlabeled launch', first['reason'])
        self.assertEqual(self.stop(), {})  # same set: the model is not woken into a loop
        ident = exp.add(self.task, 'Does ADR move?', 'job 123', 'echo running', ident='E1', expect='decisions > 0')
        self.assertEqual(ident, 'E1')
        self.assertIn('[running] E1', self.md().split('\n## Open\n')[1])
        self.assertIn('cmd: sbatch train.sh', self.md())
        self.assertIn('where: job 123', self.md())
        self.assertNotIn('unlabeled launch', self.md())
        self.assertEqual(self.stop(), {})

    def test_ended_without_verdict_blocks_until_closed(self):
        exp.add(self.task, 'q', 'job 9', 'echo "COMPLETED 0:0"')
        exp.check(self.task, 'E1')
        out = self.stop()
        self.assertEqual(out['decision'], 'block')
        self.assertIn('ended without a verdict', out['reason'])
        self.assertEqual(self.stop(), {})
        with self.assertRaises(ValueError):
            exp.close(self.task, 'E1')  # reading a result is required, not just closing
        exp.close(self.task, 'E1', verdict='ADR flat', doc='docs/e1.md')
        self.assertIn('verdict: ADR flat -> docs/e1.md', self.md().split('\n## Closed\n')[1])
        self.assertEqual(self.stop(), {})

    def test_stop_runs_due_checks(self):
        exp.add(self.task, 'q', 'job 9', 'echo failed oom')
        out = self.stop()  # never checked, so the hook checks it now
        self.assertEqual(out['decision'], 'block')
        self.assertIn('failed without a verdict', out['reason'])

    def test_running_experiment_does_not_block(self):
        exp.add(self.task, 'q', 'job 9', 'echo RUNNING 12:03')
        self.assertEqual(self.stop(), {})
        self.assertEqual(read(self.run / 'control.json').get('experiments_noted'), None)

    def test_lost_experiment_blocks_after_repeated_unknown(self):
        exp.add(self.task, 'q', 'job 9', 'echo "no such job"')
        for _ in range(exp.LOST_AFTER):
            exp.check(self.task, 'E1')
        out = self.stop()
        self.assertIn('cannot tell where it is', out['reason'])

    def test_worker_stop_is_not_gated(self):
        record_launch(self.task, 'sbatch train.sh', 'main')
        self.assertEqual(self.stop(agent_id='w1'), {})

    def test_note_shows_ended_state(self):
        exp.add(self.task, 'q', 'job 9', 'echo done')
        exp.check(self.task, 'E1')
        self.assertIn('E1 (ended)', experiments_note(self.task))

    def test_classify(self):
        for text, state in [('RUNNING', 'running'), ('PENDING (Resources)', 'running'), ('COMPLETED 0:0', 'ended'),
                            ('state: succeeded', 'ended'), ('CANCELLED by 1', 'failed'), ('', 'unknown'),
                            ('weird', 'unknown')]:
            self.assertEqual(exp.classify(text, 0), state, text)

    def test_check_timeout_is_unknown_not_hang(self):
        exp.add(self.task, 'q', 'job 9', 'sleep 5')
        entry = exp.check(self.task, 'E1', timeout=1)
        self.assertEqual(entry['state'], 'unknown')
        self.assertIn('timed out', entry['detail'])


if __name__ == '__main__':
    unittest.main()
