"""Synthetic account/card data only; never contacts or consumes a real credit."""
import copy
import json
import sqlite3
import tempfile
import threading
import unittest
import uuid
from pathlib import Path

from account_resets import AccountResets, normalize_reset_credits
from storage import APIError


class FakeRuntime:
    rate_limit_reset_supported = True

    def __init__(self, outcome='reset'):
        self.account = {'type': 'chatgpt', 'email': 'synthetic@example.invalid', 'planType': 'pro'}
        self.calls = []
        self.outcome = outcome
        self.started = 0

    def ensure_started(self):
        self.started += 1

    def request(self, method, params=None):
        self.calls.append((method, copy.deepcopy(params)))
        if method == 'account/read':
            return {'account': copy.deepcopy(self.account)}
        if method != 'account/rateLimitResetCredit/consume':
            raise AssertionError(method)
        if isinstance(self.outcome, BaseException):
            raise self.outcome
        if callable(self.outcome):
            return self.outcome(params)
        return {'outcome': self.outcome}

    @property
    def consumes(self):
        return [params for method, params in self.calls if method.endswith('/consume')]


class CreditsTests(unittest.TestCase):
    def test_missing_malformed_and_zero_are_distinct(self):
        for value in (None, {}, {'availableCount': True}, {'availableCount': -1}, {'availableCount': '3'}):
            self.assertIsNone(normalize_reset_credits(value))
        self.assertEqual(normalize_reset_credits({'availableCount': 0}), {'availableCount': 0, 'credits': None})
        self.assertEqual(normalize_reset_credits({'availableCount': 0, 'credits': []}), {'availableCount': 0, 'credits': []})

    def test_count_authoritative_details_dates_and_invalid_rows(self):
        row = {'id': 'synthetic-credit', 'status': 'available', 'resetType': 'codexRateLimits',
               'grantedAt': 1781654400, 'expiresAt': 1784246400, 'title': 'Fixture', 'description': None}
        value = normalize_reset_credits({'availableCount': 5, 'credits': [row, None, dict(row, id=''), dict(row, resetType='unrecognized')]})
        self.assertEqual(value['availableCount'], 5)
        self.assertEqual(len(value['credits']), 1)
        self.assertEqual(value['credits'][0]['grantedAt'], '2026-06-17T00:00:00Z')
        self.assertEqual(value['credits'][0]['expiresAt'], '2026-07-17T00:00:00Z')
        row['expiresAt'] = True
        self.assertIsNone(normalize_reset_credits({'availableCount': 1, 'credits': [row]})['credits'][0]['expiresAt'])


class ResetTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.resets = AccountResets(self.temp.name)
        self.runtime = FakeRuntime()
        self.body = {'idempotencyKey': str(uuid.uuid4()), 'creditID': 'synthetic-credit', 'confirmed': True}

    def tearDown(self):
        self.resets.close()
        self.temp.cleanup()

    def error(self, status, body=None, runtime=None):
        with self.assertRaises(APIError) as caught:
            self.resets.consume(runtime or self.runtime, body if body is not None else self.body)
        self.assertEqual(caught.exception.status, status)

    def test_four_authoritative_outcomes_and_duplicate_cached(self):
        for outcome in ('reset', 'alreadyRedeemed', 'nothingToReset', 'noCredit'):
            self.runtime.outcome = outcome
            body = dict(self.body, idempotencyKey=str(uuid.uuid4()))
            result = self.resets.consume(self.runtime, body)
            self.assertEqual(result['operation']['state'], 'completed')
            self.assertEqual(result['operation']['outcome'], outcome)
            count = len(self.runtime.consumes)
            self.assertEqual(self.resets.consume(self.runtime, body), result)
            self.assertEqual(len(self.runtime.consumes), count)
        self.assertEqual(self.runtime.consumes[0]['creditId'], 'synthetic-credit')

    def test_confirm_validation_capability_and_account_checks_do_not_consume(self):
        for body in ({}, dict(self.body, confirmed=False), dict(self.body, confirmed=1),
                     dict(self.body, idempotencyKey='bad'), dict(self.body, creditID=''),
                     dict(self.body, auto=True), dict(self.body, creditID=5)):
            self.error(400, body)
        self.runtime.rate_limit_reset_supported = False
        self.error(503)
        self.runtime.rate_limit_reset_supported = True
        self.runtime.account = {'type': 'apiKey'}
        self.error(409)
        self.runtime.account = {'type': 'chatgpt', 'email': None}
        self.error(503)
        self.assertEqual(self.runtime.consumes, [])

    def test_unknown_recovery_reuses_exact_request_and_blocks_new_card(self):
        self.runtime.outcome = RuntimeError('sensitive raw provider text must not leak')
        result = self.resets.consume(self.runtime, self.body)
        self.assertEqual(result['operation']['state'], 'unknown')
        self.assertNotIn('sensitive', json.dumps(result))
        self.error(409, dict(self.body, idempotencyKey=str(uuid.uuid4())))
        self.error(409, dict(self.body, creditID='different'))
        self.runtime.outcome = 'alreadyRedeemed'
        recovered = self.resets.consume(self.runtime, self.body)
        self.assertEqual(recovered['operation']['outcome'], 'alreadyRedeemed')
        self.assertEqual(self.runtime.consumes[0], self.runtime.consumes[1])

    def test_crash_dispatch_committed_status_read_only_then_explicit_recovery(self):
        self.runtime.outcome = KeyboardInterrupt()
        with self.assertRaises(KeyboardInterrupt):
            self.resets.consume(self.runtime, self.body)
        self.resets.close()
        self.resets = AccountResets(self.temp.name)
        before = self.resets.db.total_changes
        result = self.resets.status(self.runtime)
        self.assertEqual(result['operation']['state'], 'unknown')
        self.assertEqual(self.resets.db.total_changes, before)
        self.assertEqual(len(self.runtime.consumes), 1)
        self.runtime.outcome = 'alreadyRedeemed'
        self.assertEqual(self.resets.consume(self.runtime, self.body)['operation']['outcome'], 'alreadyRedeemed')
        self.assertEqual(len(self.runtime.consumes), 2)

    def test_committed_before_dispatch_and_concurrent_same_attempt_dedupes(self):
        entered, release = threading.Event(), threading.Event()

        def native(params):
            db = sqlite3.connect(Path(self.temp.name) / 'account-resets.sqlite3')
            try:
                state = db.execute('SELECT state FROM operations WHERE id=?', (params['idempotencyKey'],)).fetchone()[0]
            finally:
                db.close()
            self.assertEqual(state, 'dispatching')
            entered.set()
            self.assertTrue(release.wait(2))
            return {'outcome': 'reset'}

        self.runtime.outcome = native
        results = []
        threads = [threading.Thread(target=lambda: results.append(self.resets.consume(self.runtime, self.body))) for _ in range(2)]
        threads[0].start()
        self.assertTrue(entered.wait(2))
        threads[1].start()
        release.set()
        for thread in threads:
            thread.join(3)
            self.assertFalse(thread.is_alive())
        self.assertEqual(len(self.runtime.consumes), 1)
        self.assertEqual(len(results), 2)
        self.assertEqual(results[0], results[1])

    def test_account_fence_no_email_persisted_plan_change_not_identity_change(self):
        self.resets.consume(self.runtime, self.body)
        self.runtime.account['planType'] = 'plus'
        self.resets.consume(self.runtime, self.body)
        self.assertEqual(len(self.runtime.consumes), 1)
        self.runtime.account['email'] = 'different@example.invalid'
        self.error(409)
        self.assertIsNone(self.resets.status(self.runtime)['operation'])
        self.assertNotIn(b'example.invalid', (Path(self.temp.name) / 'account-resets.sqlite3').read_bytes())

    def test_unknown_response_is_not_success_and_no_automatic_retry(self):
        self.runtime.outcome = 'invented'
        self.assertEqual(self.resets.consume(self.runtime, self.body)['operation']['state'], 'unknown')
        for _ in range(3):
            self.assertEqual(self.resets.status(self.runtime)['operation']['state'], 'unknown')
        self.assertEqual(len(self.runtime.consumes), 1)

    def test_opaque_identity_hook_fences_workspaces(self):
        self.runtime.rate_limit_reset_identity = lambda: 'workspace-one'
        self.resets.consume(self.runtime, self.body)
        self.runtime.rate_limit_reset_identity = lambda: 'workspace-two'
        self.error(409)
        self.assertIsNone(self.resets.status(self.runtime)['operation'])

    def test_without_explicit_card_omits_native_credit_parameter(self):
        body = dict(self.body)
        del body['creditID']
        self.resets.consume(self.runtime, body)
        self.assertEqual(self.runtime.consumes, [{'idempotencyKey': body['idempotencyKey']}])

    def test_unsupported_status_does_not_start_or_contact_runtime(self):
        self.runtime.rate_limit_reset_supported = False
        self.assertFalse(self.resets.status(self.runtime)['supported'])
        self.assertEqual(self.runtime.started, 0)
        self.assertEqual(self.runtime.calls, [])
        self.assertFalse(self.resets.status(None)['supported'])

    def test_history_is_read_only_current_account_receipts_with_exact_selected_cards(self):
        self.assertEqual(self.resets.status(self.runtime)['history'], [])
        for card in ('selected-card-two', 'selected-card-one'):
            body = dict(self.body, idempotencyKey=str(uuid.uuid4()), creditID=card)
            self.resets.consume(self.runtime, body)
        before = self.resets.db.total_changes
        history = self.resets.status(self.runtime)['history']
        self.assertEqual([row['creditID'] for row in history], ['selected-card-one', 'selected-card-two'])
        self.assertEqual(self.resets.db.total_changes, before)
        self.assertEqual([row['creditId'] for row in self.runtime.consumes], ['selected-card-two', 'selected-card-one'])
        self.runtime.account['email'] = 'different@example.invalid'
        self.assertEqual(self.resets.status(self.runtime)['history'], [])


if __name__ == '__main__':
    unittest.main()
