"""Owner-only reset routes and capability checks; synthetic data, no redemption."""
import json
import os
from pathlib import Path
import tempfile
import unittest
import uuid
from unittest.mock import patch

import reset_capability
import test_server as support
from test_account_resets import FakeRuntime


class ResetRouteTests(unittest.TestCase):
    setUp = support.HTTPTests.setUp
    tearDown = support.HTTPTests.tearDown
    request = support.HTTPTests.request

    def fixture(self):
        fake = FakeRuntime()
        self.runtime.rate_limit_reset_supported = True
        self.runtime.ensure_started = fake.ensure_started
        self.runtime.request = fake.request
        return fake

    def test_auth_confirm_and_wrong_methods_never_consume(self):
        fake = self.fixture()
        body = {'idempotencyKey': str(uuid.uuid4()), 'confirmed': True}
        self.assertEqual(self.request('POST', '/v1/usage/reset', body, auth=False)[0], 401)
        self.assertEqual(self.request('GET', '/v1/usage/reset-operation', auth=False)[0], 401)
        self.assertEqual(self.request('POST', '/v1/usage/reset', dict(body, confirmed=False))[0], 400)
        self.assertEqual(self.request('GET', '/v1/usage/reset')[0], 405)
        self.assertEqual(self.request('POST', '/v1/usage/reset?x=y', body)[0], 400)
        self.assertEqual(fake.consumes, [])
        self.assertEqual(self.runtime.calls, [])

    def test_post_receipt_get_recovery_and_replay(self):
        fake = self.fixture()
        body = {'idempotencyKey': str(uuid.uuid4()), 'confirmed': True}
        status, response = self.request('POST', '/v1/usage/reset', body)
        self.assertEqual(status, 200)
        self.assertEqual(response['operation']['outcome'], 'reset')
        recovered = self.request('GET', '/v1/usage/reset-operation')[1]
        self.assertEqual(recovered['operation'], response['operation'])
        self.assertEqual(recovered['history'], [response['operation']])
        self.assertEqual(self.request('POST', '/v1/usage/reset', body)[1], response)
        self.assertEqual(len(fake.consumes), 1)
        self.assertEqual(self.runtime.calls, [])

    def test_unknown_status_never_dispatches_again(self):
        fake = self.fixture()
        fake.outcome = TimeoutError()
        body = {'idempotencyKey': str(uuid.uuid4()), 'confirmed': True}
        self.assertEqual(self.request('POST', '/v1/usage/reset', body)[1]['operation']['state'], 'unknown')
        self.assertEqual(self.request('GET', '/v1/usage/reset-operation')[1]['operation']['state'], 'unknown')
        self.assertEqual(len(fake.consumes), 1)


class CapabilityTests(unittest.TestCase):
    def test_model_free_schema_detection_is_cached_and_old_versions_disabled(self):
        with tempfile.TemporaryDirectory() as directory:
            executable = Path(directory) / 'codex'
            executable.write_text('synthetic binary')
            reset_capability._cache.clear()
            with patch.object(reset_capability.shutil, 'which', return_value=str(executable)), \
                    patch.object(reset_capability, '_inspect', return_value=True) as inspect:
                self.assertTrue(reset_capability.supports_reset(['codex', 'app-server']))
                self.assertTrue(reset_capability.supports_reset(['codex', 'app-server']))
                inspect.assert_called_once_with(str(executable))
            reset_capability._cache.clear()
            with patch.object(reset_capability.shutil, 'which', return_value=str(executable)), \
                    patch.object(reset_capability, '_inspect', return_value=False):
                self.assertFalse(reset_capability.supports_reset(['codex', 'app-server']))

    def test_account_identity_requires_stable_workspace_and_never_returns_secret(self):
        fake = FakeRuntime()
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, {'CODEX_HOME': directory}):
            path = Path(directory) / 'auth.json'
            path.write_text(json.dumps({'tokens': {'account_id': 'synthetic-account-one', 'access_token': 'synthetic-secret'}}))
            first = reset_capability.account_identity(fake)
            self.assertEqual(len(first), 64)
            self.assertNotIn('synthetic', first)
            fake.account['planType'] = 'plus'
            self.assertEqual(reset_capability.account_identity(fake), first)
            path.write_text(json.dumps({'tokens': {'account_id': 'synthetic-account-two'}}))
            self.assertNotEqual(reset_capability.account_identity(fake), first)
            path.write_text('{}')
            with self.assertRaises(RuntimeError):
                reset_capability.account_identity(fake)


if __name__ == '__main__':
    unittest.main()
