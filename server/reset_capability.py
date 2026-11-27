"""Model-free protocol detection and non-secret account binding for reset cards."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading

_cache = {}
_lock = threading.Lock()


def supports_reset(command):
    """Inspect the installed CLI schema, never probe by consuming a real card."""
    try:
        executable = shutil.which(command[0])
        if not executable or Path(executable).name != 'codex':
            return False
        stat = Path(executable).stat()
        key = (executable, stat.st_ino, stat.st_mtime_ns, stat.st_size)
        with _lock:
            if key not in _cache:
                _cache[key] = _inspect(executable)
            return _cache[key]
    except (OSError, IndexError, TypeError):
        return False


def _inspect(executable):
    try:
        with tempfile.TemporaryDirectory(prefix='cove-reset-schema-') as directory:
            result = subprocess.run(
                [executable, 'app-server', 'generate-json-schema', '--experimental', '--out', directory],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=20,
                stdin=subprocess.DEVNULL,
            )
            if result.returncode:
                return False
            path = Path(directory) / 'v2'
            params = json.loads((path / 'ConsumeAccountRateLimitResetCreditParams.json').read_text())
            response = json.loads((path / 'ConsumeAccountRateLimitResetCreditResponse.json').read_text())
            return ('idempotencyKey' in params.get('required', [])
                    and 'outcome' in response.get('required', []))
    except (OSError, ValueError, subprocess.SubprocessError):
        return False


def account_identity(runtime):
    """Bind receipts to the account/workspace; no credential or email is persisted."""
    account = runtime.request('account/read', {'refreshToken': False}).get('account')
    if not isinstance(account, dict) or account.get('type') != 'chatgpt':
        raise RuntimeError('重置卡需要 ChatGPT 登录')
    account_id = next((account.get(k) for k in ('id', 'accountId', 'accountID')
                       if isinstance(account.get(k), str) and account[k]), None)
    if account_id is None:
        # The currently shipped account/read omits the account ID. Read only
        # this identifier from Codex's own auth document; never return tokens.
        auth_path = Path(os.getenv('CODEX_HOME', str(Path.home() / '.codex'))) / 'auth.json'
        try:
            auth = json.loads(auth_path.read_text())
            account_id = (auth.get('tokens') or {}).get('account_id')
        except (OSError, ValueError, TypeError, AttributeError):
            account_id = None
    if not isinstance(account_id, str) or not account_id:
        raise RuntimeError('尚不能确认重置卡所属账号')
    identity = [account_id, account.get('email'), account.get('workspaceName')]
    return hashlib.sha256(json.dumps(identity, ensure_ascii=False, separators=(',', ':')).encode()).hexdigest()
