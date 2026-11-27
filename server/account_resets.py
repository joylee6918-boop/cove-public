"""Owner-confirmed Codex reset credits. Never called by a model or background job."""
import hashlib
import json
import sqlite3
import threading
import uuid
from datetime import datetime, timezone
from pathlib import Path

from storage import APIError, now


OUTCOMES = frozenset(('reset', 'alreadyRedeemed', 'nothingToReset', 'noCredit'))
UNKNOWN_MESSAGE = '使用结果待确认；请用同一次请求核对，勿另用一张。'


def _date(value):
    if type(value) is not int:
        return None
    try:
        return datetime.fromtimestamp(value, timezone.utc).isoformat().replace('+00:00', 'Z')
    except (ValueError, OverflowError, OSError):
        return None


def normalize_reset_credits(value):
    """Missing count is unknown, not zero; detail count never replaces availableCount."""
    if not isinstance(value, dict) or type(value.get('availableCount')) is not int or value['availableCount'] < 0:
        return None
    credits = None
    if isinstance(value.get('credits'), list):
        credits = []
        for row in value['credits'][:200]:
            if not isinstance(row, dict):
                continue
            identity = row.get('id')
            if not isinstance(identity, str) or not identity or len(identity) > 512:
                continue
            status = row.get('status')
            reset_type = row.get('resetType')
            if status not in ('available', 'redeeming', 'redeemed', 'unknown') or reset_type != 'codexRateLimits':
                continue
            credits.append({
                'id': identity, 'status': status, 'resetType': reset_type,
                'grantedAt': _date(row.get('grantedAt')), 'expiresAt': _date(row.get('expiresAt')),
                'title': row.get('title')[:200] if isinstance(row.get('title'), str) else None,
                'description': row.get('description')[:1000] if isinstance(row.get('description'), str) else None,
            })
    return {'availableCount': value['availableCount'], 'credits': credits}


class AccountResets:
    """Durable idempotency receipts, isolated from chat records and account credentials.

    ``rate_limit_reset_supported`` must be true only after a read-only CLI schema
    capability check. ``rate_limit_reset_identity`` may return the runtime's stable
    account/workspace ID; its raw value, email and credentials are never persisted.
    """
    def __init__(self, directory):
        path = Path(directory) / 'account-resets.sqlite3'
        self.lock = threading.RLock()
        self.active = None
        self.db = sqlite3.connect(path, timeout=10, check_same_thread=False, isolation_level=None)
        path.chmod(0o600)
        self.db.row_factory = sqlite3.Row
        self.db.executescript('''
            PRAGMA journal_mode=DELETE;
            PRAGMA synchronous=FULL;
            CREATE TABLE IF NOT EXISTS operations(
                id TEXT PRIMARY KEY, account TEXT NOT NULL, credit TEXT,
                state TEXT NOT NULL, outcome TEXT, created TEXT NOT NULL,
                updated TEXT NOT NULL);
            CREATE INDEX IF NOT EXISTS operations_account ON operations(account, updated);
        ''')

    def close(self):
        with self.lock:
            self.db.close()

    @staticmethod
    def supported(runtime):
        try:
            return runtime is not None and getattr(runtime, 'rate_limit_reset_supported', False) is True
        except Exception:
            return False

    @staticmethod
    def _identity(runtime):
        runtime.ensure_started()
        result = runtime.request('account/read', {'refreshToken': False})
        account = result.get('account') if isinstance(result, dict) else None
        if not isinstance(account, dict) or account.get('type') != 'chatgpt':
            raise APIError(409, '请先使用 ChatGPT 账号登录，才能使用重置卡。')
        helper = getattr(runtime, 'rate_limit_reset_identity', None)
        stable = helper() if callable(helper) else None
        exposed = {key: account[key].strip() for key in ('id', 'accountId', 'accountID', 'email', 'workspaceName')
                   if isinstance(account.get(key), str) and account[key].strip()}
        if not stable and not any(exposed.get(key) for key in ('id', 'accountId', 'accountID', 'email')):
            raise APIError(503, '暂时无法核验当前账号；未使用重置卡。')
        identity = {'type': account['type'], 'identity': str(stable)} if stable else {'type': account['type'], **exposed}
        return hashlib.sha256(json.dumps(identity, sort_keys=True, ensure_ascii=False).encode()).hexdigest()

    def _public(self, row):
        if row is None:
            return None
        # A request interrupted by service shutdown is uncertain. Reading recovery
        # state is strictly local; it must never redeem a card or rewrite a receipt.
        state = row['state']
        if state == 'dispatching' and self.active != row['id']:
            state = 'unknown'
        return {'idempotencyKey': row['id'], 'creditID': row['credit'], 'state': state,
                'outcome': row['outcome'], 'createdAt': row['created'], 'updatedAt': row['updated'],
                'error': UNKNOWN_MESSAGE if state == 'unknown' else None}

    def status(self, runtime):
        with self.lock:
            if not self.supported(runtime):
                return {'supported': False, 'operation': None,
                        'error': '当前 Codex 版本尚未确认支持使用重置卡。'}
            try:
                account = self._identity(runtime)
            except Exception:
                return {'supported': True, 'operation': None,
                        'error': '暂时无法核验账号与重置记录。'}
            row = self.db.execute("SELECT * FROM operations WHERE account=? ORDER BY (state!='completed') DESC, updated DESC, rowid DESC LIMIT 1", (account,)).fetchone()
            # These are real Cove receipts, not a reconstruction of the user's
            # complete upstream card history. Reads never redeem or rewrite.
            history = self.db.execute("SELECT * FROM operations WHERE account=? AND state='completed' ORDER BY updated DESC, rowid DESC LIMIT 50", (account,)).fetchall()
            return {'supported': True, 'operation': self._public(row),
                    'history': [self._public(item) for item in history], 'error': None}

    @staticmethod
    def _body(body):
        if not isinstance(body, dict) or set(body) - {'idempotencyKey', 'creditID', 'confirmed'} or body.get('confirmed') is not True:
            raise APIError(400, '使用重置卡需要明确确认。')
        key = body.get('idempotencyKey')
        try:
            if not isinstance(key, str) or str(uuid.UUID(key)) != key.lower():
                raise ValueError()
        except (ValueError, AttributeError):
            raise APIError(400, '重置请求 ID 必须为 UUID。')
        credit = body.get('creditID')
        if credit is not None and (not isinstance(credit, str) or not credit or len(credit) > 512 or any(ord(c) < 32 for c in credit)):
            raise APIError(400, '重置卡 ID 无效。')
        return key.lower(), credit

    def consume(self, runtime, body):
        key, credit = self._body(body)
        with self.lock:
            if not self.supported(runtime):
                raise APIError(503, '当前 Codex 版本尚未确认支持使用重置卡；未执行。')
            try:
                account = self._identity(runtime)
            except APIError:
                raise
            except Exception:
                raise APIError(503, '暂时无法核验当前账号；未使用重置卡。')
            self.db.execute('BEGIN IMMEDIATE')
            try:
                row = self.db.execute('SELECT * FROM operations WHERE id=?', (key,)).fetchone()
                if row is not None:
                    if row['account'] != account or row['credit'] != credit:
                        raise APIError(409, '这次请求的账号或重置卡与原请求不一致。')
                    if row['state'] == 'completed':
                        self.db.execute('COMMIT')
                        return {'supported': True, 'operation': self._public(row), 'error': None}
                other = self.db.execute("SELECT id FROM operations WHERE account=? AND state!='completed' AND id!=? LIMIT 1", (account, key)).fetchone()
                if other:
                    raise APIError(409, '已有一次重置结果待确认，请先核对原请求。')
                timestamp = now()
                if row is None:
                    self.db.execute('INSERT INTO operations VALUES(?,?,?,?,?,?,?)',
                                    (key, account, credit, 'dispatching', None, timestamp, timestamp))
                else:
                    self.db.execute("UPDATE operations SET state='dispatching',updated=? WHERE id=?", (timestamp, key))
                # Commit before the native request: uncertain dispatch is recoverable
                # by exactly this account, card and idempotency key after a crash.
                self.db.execute('COMMIT')
            except BaseException:
                if self.db.in_transaction:
                    self.db.execute('ROLLBACK')
                raise
            self.active = key
            params = {'idempotencyKey': key}
            if credit is not None:
                params['creditId'] = credit
            outcome = None
            try:
                result = runtime.request('account/rateLimitResetCredit/consume', params)
                candidate = result.get('outcome') if isinstance(result, dict) else None
                if candidate in OUTCOMES:
                    outcome = candidate
            except Exception:
                # Provider errors are intentionally sanitized by runtime.request.
                # They cannot prove that an upstream redemption did not complete.
                pass
            finally:
                self.active = None
            self.db.execute('UPDATE operations SET state=?,outcome=?,updated=? WHERE id=?',
                            ('completed' if outcome else 'unknown', outcome, now(), key))
            row = self.db.execute('SELECT * FROM operations WHERE id=?', (key,)).fetchone()
            return {'supported': True, 'operation': self._public(row), 'error': None}
