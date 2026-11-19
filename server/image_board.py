"""Private owner-only image jobs. No chat, public media routes, or provider retries."""
import base64
import fcntl
import hashlib
import http.client
import json
import os
import re
import sqlite3
import stat
import threading
import uuid
from pathlib import Path
from urllib.parse import urlsplit

from storage import APIError

CONFIG = '/etc/cove/image-board.json'
MIB = 1024 * 1024
MAX_REF, MAX_IMAGE = 2 * MIB, 10 * MIB
MAX_REF_TOTAL = 16 * MIB  # byte budget, not a picture-count limit
MAX_BODY = 4 * ((MAX_REF_TOTAL + 2) // 3) + 512 * 1024
_REF_SET = b'COVE-REFS\x01'
MAX_REPLY = 4 * ((MAX_IMAGE + 2) // 3) + 64 * 1024
MAX_ACTIVE, MAX_HISTORY, MAX_IDS = 4, 16, 100_000
_PRESETS = [('gpt-image-1', 'GPT Image 1'), ('gpt-image-1-mini', 'GPT Image 1 Mini')]
_INIT = threading.Lock()


def _name(s):
    return isinstance(s, str) and re.fullmatch(r'[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,127}', s)


def _profiles():
    """Open first, check the actual fd before reading. Never propagate config contents."""
    result = {}
    try:
        fd = os.open(CONFIG, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return result
    except OSError:
        raise APIError(503, 'Image board configuration unavailable') from None
    try:
        with os.fdopen(fd, 'rb') as f:
            st = os.fstat(f.fileno())
            if (not stat.S_ISREG(st.st_mode) or stat.S_IMODE(st.st_mode) != 0o600
                    or st.st_uid not in (0, os.geteuid())):
                raise ValueError
            raw = f.read(65537)
        if len(raw) > 65536:
            raise ValueError
        for profile in json.loads(raw)['profiles']:
            url = profile['baseURL']
            key = profile['apiKey']
            u = urlsplit(url)
            if (u.scheme != 'https' or not u.hostname or u.username is not None
                    or u.query or u.fragment or not url.isascii() or not url.isprintable()
                    or ' ' in url or '\\' in url or not isinstance(key, str)
                    or not re.fullmatch(r'[!-~]{1,4096}', key)):
                raise ValueError
            for m in profile['models']:
                id_, title = m['id'], m['title']
                model, edits = m.get('model', id_), m['supportsReference']
                if (not _name(id_) or not _name(model) or id_ in result or type(edits) is not bool
                        or not isinstance(title, str) or not 1 <= len(title) <= 128 or not title.isprintable()):
                    raise ValueError
                result[id_] = (title, edits, u.hostname, u.port or 443, u.path.rstrip('/'), key, model)
        return result
    except (LookupError, ValueError, TypeError, AttributeError, OSError, RecursionError):
        raise APIError(503, 'Invalid image board configuration') from None


def _decode(value, limit):
    if not isinstance(value, str) or not 0 < len(value) <= 4 * ((limit + 2) // 3):
        raise ValueError
    data = base64.b64decode(value, validate=True)
    if not 0 < len(data) <= limit:
        raise ValueError
    return data


def _jpeg(data):
    # Inspect bounded JPEG segments up to the first scan, without a raster decoder.
    if not data.startswith(b'\xff\xd8') or not data.endswith(b'\xff\xd9'):
        return False
    pos, frame = 2, False
    while pos + 4 < len(data) and data[pos] == 255:
        marker = data[pos + 1]
        if marker == 255:
            pos += 1
            continue
        size = int.from_bytes(data[pos + 2:pos + 4], 'big')
        end = pos + 2 + size
        if size < 2 or end > len(data) - 2:
            return False
        if marker in (192, 193, 194, 195, 197, 198, 199, 201, 202, 203, 205, 206, 207):
            frame = (size >= 11 and data[pos + 5:pos + 7] != b'\0\0'
                     and data[pos + 7:pos + 9] != b'\0\0')
        if marker == 218:
            return frame and size >= 8 and end < len(data) - 2
        pos = end
    return False


def _mime(data):
    if _jpeg(data):
        return 'image/jpeg'
    if len(data) >= 33 and data.startswith(b'\x89PNG\r\n\x1a\n\0\0\0\rIHDR'):
        return 'image/png'
    if len(data) >= 20 and data.startswith(b'RIFF') and data[8:12] == b'WEBP':
        return 'image/webp'
    raise ValueError


class _Rejected(Exception):
    pass


def _pack_refs(body):
    if 'reference' in body and 'references' in body:
        raise ValueError
    values = body.get('references', [body['reference']] if 'reference' in body else [])
    if not isinstance(values, list):
        raise ValueError
    refs, total = [], 0
    for value in values:
        ref = _decode(value, MAX_REF)
        total += len(ref)
        if total > MAX_REF_TOTAL:
            raise APIError(413, 'Reference images exceed total byte budget')
        if not _jpeg(ref):
            raise ValueError
        refs.append(ref)
    # Keep the legacy NULL/single JPEG representation and UUID fingerprints.
    if len(refs) < 2:
        return refs[0] if refs else None
    return _REF_SET + b''.join(len(ref).to_bytes(4, 'big') + ref for ref in refs)


def _unpack_refs(blob):
    if not blob.startswith(_REF_SET):
        return [blob]
    view = memoryview(blob)
    refs, pos = [], len(_REF_SET)
    while pos < len(view):
        size = int.from_bytes(view[pos:pos + 4], 'big'); pos += 4
        if not 0 < size <= MAX_REF or pos + size > len(view):
            raise ValueError
        refs.append(view[pos:pos + size]); pos += size
    if not refs:
        raise ValueError
    return refs


def _generate(profile, prompt, ref):
    _, _, host, port, path, key, model = profile
    if ref is None:
        body = json.dumps({'model': model, 'prompt': prompt, 'n': 1}).encode()
        kind, resource = 'application/json', 'generations'
    else:
        boundary = uuid.uuid4().hex
        prefix = ('--' + boundary + '\r\nContent-Disposition: form-data; name=').encode()
        parts = [prefix + ('"%s"\r\n\r\n' % k).encode() + v.encode() + b'\r\n'
                 for k, v in [('model', model), ('prompt', prompt), ('n', '1')]]
        refs = _unpack_refs(ref)
        for index, image in enumerate(refs):
            field, filename = ('image', 'reference.jpg') if len(refs) == 1 else ('image[]', f'reference-{index + 1}.jpg')
            parts.extend([prefix + f'"{field}"; filename="{filename}"\r\nContent-Type: image/jpeg\r\n\r\n'.encode(), image, b'\r\n'])
        body = b''.join([*parts, ('--' + boundary + '--\r\n').encode()])
        kind, resource = 'multipart/form-data; boundary=' + boundary, 'edits'
    conn = http.client.HTTPSConnection(host, port, timeout=90)
    try:
        conn.request('POST', path + '/images/' + resource, body=body,
                     headers={'Authorization': 'Bearer ' + key, 'Content-Type': kind})
        response = conn.getresponse()
        if 400 <= response.status < 500 and response.status != 408:
            raise _Rejected
        if response.status != 200 or (response.length is not None and response.length > MAX_REPLY):
            raise ValueError
        raw = response.read(MAX_REPLY + 1)
        if len(raw) > MAX_REPLY:
            raise ValueError
        item, = json.loads(raw)['data']
        data = _decode(item['b64_json'], MAX_IMAGE)  # URL-only results are never fetched.
        return _mime(data), data
    finally:
        conn.close()


def _id(value):
    if not isinstance(value, str) or len(value) != 36:
        raise APIError(400, 'Expected UUID')
    try:
        canonical = str(uuid.UUID(value))
        if canonical != value.lower():
            raise ValueError
        return canonical
    except ValueError:
        raise APIError(400, 'Expected UUID') from None


def _status(row):
    result = {'id': row['id'], 'status': row['status']}
    if row['error']:
        result['error'] = row['error']
    return result


def _target(profile):
    # Bind the destination at admission. Key rotation / renaming the title is OK.
    return json.dumps([*profile[2:5], profile[6]])


class ImageBoard:
    def __init__(self, directory):
        self.profiles = _profiles()
        root = Path(directory) / 'image-board'
        root.mkdir(mode=0o700, exist_ok=True)
        if root.is_symlink() or root.stat().st_uid != os.geteuid():
            raise APIError(503, 'Unsafe image board directory')
        root.chmod(0o700)
        self.cv = threading.Condition()
        self.closed = False
        self.guard = open(root / 'board.lock', 'a')
        self.db = None
        try:
            fcntl.flock(self.guard, fcntl.LOCK_EX | fcntl.LOCK_NB)
            path = root / 'board.sqlite3'
            os.close(os.open(path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600))
            path.chmod(0o600)
            self.db = sqlite3.connect(path, check_same_thread=False)
            self.db.row_factory = sqlite3.Row
            self.db.executescript('''
                PRAGMA synchronous=FULL;
                PRAGMA secure_delete=ON;
                CREATE TABLE IF NOT EXISTS ids(id TEXT PRIMARY KEY, fingerprint BLOB NOT NULL);
                CREATE TABLE IF NOT EXISTS jobs(id TEXT UNIQUE NOT NULL, model TEXT, target TEXT,
                    prompt TEXT, ref BLOB, status TEXT NOT NULL, error TEXT, mime TEXT, image BLOB);
                UPDATE jobs SET status='unknown', error='Interrupted; not retried', prompt=NULL, ref=NULL
                    WHERE status='running';
            ''')
            with self.db:
                self._trim()
            self.worker = threading.Thread(target=self._work, name='image-board', daemon=True)
            self.worker.start()
        except BaseException:
            if self.db is not None:
                self.db.close()
            self.guard.close()
            raise

    def close(self):
        with self.cv:
            if self.closed:
                return
            self.closed = True
            self.cv.notify_all()
            self.db.close()
            self.guard.close()
        # In-flight HTTPS may still return. The old worker cannot write after close.
        self.worker.join(0.1)

    def _open(self):
        if self.closed:
            raise APIError(503, 'Image board closed')

    def models(self):
        with self.cv:
            self._open()
            return {'models': [dict(id=k, title=p[0], supportsReference=p[1], available=True)
                               for k, p in self.profiles.items()] or
                              [dict(id=k, title=t, supportsReference=True, available=False)
                               for k, t in _PRESETS]}

    def submit(self, body):
        if not isinstance(body, dict) or body.keys() - {'id', 'model', 'prompt', 'reference', 'references'}:
            raise APIError(400, 'Invalid job fields')
        id_, model, prompt = _id(body.get('id')), body.get('model'), body.get('prompt')
        if not _name(model) or not isinstance(prompt, str) or not prompt.strip() or len(prompt) > 8192:
            raise APIError(400, 'Invalid model or prompt')
        try:
            ref = _pack_refs(body)
            fingerprint = hashlib.sha256(model.encode() + b'\0' + prompt.encode() + b'\0' +
                                         hashlib.sha256(ref or b'').digest()).digest()
        except ValueError:
            raise APIError(400, 'Invalid prompt or JPEG reference') from None
        with self.cv:
            self._open()
            with self.db:
                seen = self.db.execute('SELECT fingerprint FROM ids WHERE id=?', (id_,)).fetchone()
                if seen:
                    if seen[0] != fingerprint:
                        raise APIError(409, 'UUID already used for a different request')
                    return self.status(id_)
                p = self.profiles.get(model)
                if not p:
                    raise APIError(503, 'Model unavailable')
                if ref and not p[1]:
                    raise APIError(400, 'Model does not accept a reference')
                if not self.worker.is_alive():
                    raise APIError(503, 'Worker unavailable')
                if self.db.execute("SELECT count(*) FROM jobs WHERE status IN ('queued','running')").fetchone()[0] >= MAX_ACTIVE:
                    raise APIError(429, 'Image queue full')
                if self.db.execute('SELECT count(*) FROM ids').fetchone()[0] >= MAX_IDS:
                    raise APIError(507, 'Image board admission ledger full')
                self.db.execute('INSERT INTO ids VALUES(?,?)', (id_, fingerprint))
                self.db.execute("INSERT INTO jobs(id,model,target,prompt,ref,status) VALUES(?,?,?,?,?,'queued')",
                                (id_, model, _target(p), prompt, ref))
            self.cv.notify()
            return {'id': id_, 'status': 'queued'}

    def status(self, id_):
        id_ = _id(id_)
        with self.cv:
            self._open()
            row = self.db.execute('SELECT id,status,error FROM jobs WHERE id=?', (id_,)).fetchone()
            if row:
                return _status(row)
            if self.db.execute('SELECT 1 FROM ids WHERE id=?', (id_,)).fetchone():
                return {'id': id_, 'status': 'unknown', 'error': 'History expired; not retried'}
            raise APIError(404, 'Job not found')

    def image(self, id_):
        id_ = _id(id_)
        with self.cv:
            self._open()
            row = self.db.execute("SELECT mime,image FROM jobs WHERE id=? AND status='succeeded'", (id_,)).fetchone()
        if not row:
            raise APIError(404, 'Image unavailable')
        return {'mime': row[0], 'data': base64.b64encode(row[1]).decode('ascii')}

    def _trim(self):
        self.db.execute("""DELETE FROM jobs WHERE rowid IN (
            SELECT rowid FROM jobs WHERE status NOT IN ('queued','running')
            ORDER BY rowid DESC LIMIT -1 OFFSET ?)""", (MAX_HISTORY,))

    def _work(self):
        while True:
            with self.cv:
                if self.closed:
                    return
                row = self.db.execute("SELECT id,model,target,prompt,ref FROM jobs WHERE status='queued' ORDER BY rowid LIMIT 1").fetchone()
                if not row:
                    self.cv.wait()
                    continue
                with self.db:  # Durable dispatch fence before the first possible network byte.
                    self.db.execute("UPDATE jobs SET status='running', prompt=NULL, ref=NULL WHERE id=?", (row['id'],))
            mime = data = None
            p = self.profiles.get(row['model'])
            if not p or _target(p) != row['target'] or (row['ref'] and not p[1]):
                status, error = 'failed', 'Configured model changed; not sent'
            else:
                try:
                    mime, data = _generate(p, row['prompt'], row['ref'])
                    status, error = 'succeeded', None
                except _Rejected:
                    status, error = 'failed', 'Provider rejected the edit request' if row['ref'] else 'Provider rejected the request'
                except Exception:
                    status, error = 'unknown', 'Provider outcome unconfirmed; not retried'
            with self.cv:
                if self.closed:
                    return
                with self.db:
                    self.db.execute('UPDATE jobs SET status=?,error=?,mime=?,image=? WHERE id=?',
                                    (status, error, mime, data, row['id']))
                    self._trim()
            del row, data


def route_image_board(handler, app, path, method):
    """Call only after Cove owner authentication. `path` is the parsed URL path."""
    with _INIT:
        board = getattr(app, 'image_board', None)
        if board is None:
            app.image_board = board = ImageBoard(app.store.directory)
    if (method, path) == ('GET', '/v1/image-board/models'):
        return board.models()
    if (method, path) == ('POST', '/v1/image-board/jobs'):
        return board.submit(handler.body(MAX_BODY))
    match = re.fullmatch(r'/v1/image-board/jobs/([^/]+)(/image)?', path)
    if method == 'GET' and match:
        return (board.image if match[2] else board.status)(match[1])
    raise APIError(404, 'Image board route not found')
