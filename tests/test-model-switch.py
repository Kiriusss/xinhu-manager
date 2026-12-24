"""Exercise the menu's stop/switch transaction without launchd or real models."""
import importlib.util
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch, Mock

script = Path(__file__).resolve().parents[1] / 'scripts/qwen4-splash-control.py'
spec = importlib.util.spec_from_file_location('control', script)
control = importlib.util.module_from_spec(spec)
spec.loader.exec_module(control)


class SwitchTest(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.selection = Path(tmp.name) / 'selected'
        self.selection.write_text('qat\n')
        for replacement in (patch.object(control, 'SELECTED', self.selection),
                            patch.object(control.Service, 'registered', return_value=False),
                            patch.object(control.Plan, 'verify'),
                            patch.object(control.Plan, 'preflight'),
                            patch.object(control.Plan, 'clients')):
            replacement.start()
            self.addCleanup(replacement.stop)
        self.server = control.Service(False)
        self.old = control.Plan('qat', '256K', 'xhigh')
        self.new = control.Plan('muse', '128K', 'low', 'int4')
        self.server.previous = Mock(return_value=self.old)
        self.server.wait_idle = Mock()
        self.server.unload = Mock()
        self.server.boot = Mock()

    def test_start(self):
        self.server.switch(self.new)
        self.server.wait_idle.assert_called_once_with('qat')
        self.server.unload.assert_called_once()
        self.server.boot.assert_called_once_with(self.new)
        self.assertEqual(self.selection.read_text(), 'muse\n')
        self.assertEqual(self.new.clients.call_count, 2)
        for plan in [self.old, self.new]:
            args = plan.command(8000)
            self.assertIn(plan.alias, args)
            self.assertIn('local-default', args)
            self.assertIn('--offline', args)
            self.assertEqual(args[args.index('--host') + 1], '127.0.0.1')

    def test_bad_preflight_leaves_service_alone(self):
        self.new.preflight.side_effect = control.Error('missing shard')
        with self.assertRaises(control.Error):
            self.server.switch(self.new)
        self.server.unload.assert_not_called()
        self.server.boot.assert_not_called()

    def test_busy_leaves_service_alone(self):
        self.server.wait_idle.side_effect = control.Error('busy')
        with self.assertRaises(control.Error):
            self.server.switch(self.new)
        self.server.unload.assert_not_called()
        self.assertEqual(self.selection.read_text(), 'qat\n')

    def test_failed_load_restores_actual_previous_plan(self):
        self.server.boot.side_effect = [control.Error('failed'), None]
        with self.assertRaises(control.Error):
            self.server.switch(self.new)
        self.assertEqual(self.server.boot.call_count, 2)
        self.server.boot.assert_called_with(self.old)
        self.assertEqual(self.selection.read_text(), 'qat\n')
        self.new.clients.assert_called_once_with(check=True)

    def test_failed_sync_restores_old_profile_after_boot(self):
        self.new.clients.side_effect = [None, control.Error('conflict')]
        with self.assertRaises(control.Error):
            self.server.switch(self.new)
        self.assertEqual(self.server.unload.call_count, 2)
        self.server.boot.assert_called_with(self.old)
        self.assertEqual(self.selection.read_text(), 'qat\n')

    def test_same_model_no_interruption(self):
        self.server.ready = Mock(return_value=True)
        self.server.switch(self.old)
        self.server.unload.assert_not_called()
        self.server.boot.assert_not_called()

    def test_staging_never_synchronizes(self):
        self.server = control.Service(True)
        self.server.previous = Mock(return_value=None)
        self.server.boot = Mock()
        self.server.switch(self.new)
        self.assertEqual(self.selection.read_text(), 'qat\n')
        self.new.clients.assert_not_called()

    def test_idle_checks_identity_active_queue_and_staleness(self):
        server = control.Service(False)
        idle = dict(ready=True, active_requests=[], admission={},
                    http={'requests': {'active': 0}, 'token_counts': {'active': 0}})
        server.current = Mock(side_effect=[
            ('muse', idle), ('qat', dict(idle, active_requests=[{}])),
            ('qat', dict(idle, admission={'waiting_concurrency': 1})),
            ('qat', dict(idle, transport={'status_stale': True})), ('qat', idle),
            ('qat', dict(idle, http={'requests': {'active': 1}, 'token_counts': {'active': 0}})),
            ('qat', idle), ('qat', idle)])
        with patch.object(control.time, 'sleep'):
            server.wait_idle('qat')
        self.assertEqual(server.current.call_count, 8)


if __name__ == '__main__':
    unittest.main()
