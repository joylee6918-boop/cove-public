"""Offline tests; production HTTPS is replaced before any board is opened."""
import base64
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import tempfile
import threading
import time
import types
import unittest
from unittest.mock import patch
import uuid

import storage
import image_board as ib

PNG = base64.b64decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aV1kAAAAASUVORK5CYII=')
JPEG = base64.b64decode(
    '/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAP//////////////////////////////////////////////////////////////////////////////////////'
    '2wBDAf//////////////////////////////////////////////////////////////////////////////////////'
    'wAARCAABAAEDASIAAhEBAxEB/8QAFQABAQAAAAAAAAAAAAAAAAAAAAX/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/'
    '8QAFAEBAAAAAAAAAAAAAAAAAAAAAP/EABQRAQAAAAAAAAAAAAAAAAAAAAD/2gAMAwEAAhEDEQA/AIgA/9k=')
BASE = '/v1/image-board/'


class BoardTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.conf = self.root / 'config.json'
        self.app = types.SimpleNamespace(store=types.SimpleNamespace(directory=self.root))
        self.calls = []
        self.gate = threading.Event()
        self.gate.set()
        self.started = threading.Event()
        self.code = 200
        self.reply = json.dumps({'data': [{'b64_json': base64.b64encode(PNG).decode()}]}).encode()
        test = self

        class Connection:
            def __init__(self, host, port, timeout):
                self.host = host

            def request(self, method, path, body, headers):
                test.calls.append((self.host, method, path, body, headers))
                test.started.set()
                if not test.gate.wait(4):
                    raise TimeoutError

            def getresponse(self):
                return types.SimpleNamespace(status=test.code, length=len(test.reply),
                                             read=lambda n: test.reply[:n])

            def close(self):
                pass

        for p in (patch.object(ib, 'CONFIG', self.conf),
                  patch.object(ib.http.client, 'HTTPSConnection', Connection)):
            p.start()
            self.addCleanup(p.stop)
        self.addCleanup(self.cleanup_board)

    def cleanup_board(self):
        self.gate.set()
        if getattr(self.app, 'image_board', None):
            self.app.image_board.close()

    def configure(self):
        profiles = [dict(baseURL='https://' + host + '/v1', apiKey='placeholder',
                         models=[dict(id=name, title=name, model='upstream',
                                      supportsReference=edits)])
                    for host, name, edits in [('a.invalid', 'A', False), ('b.invalid', 'B', True)]]
        self.conf.write_text(json.dumps({'profiles': profiles}))
        self.conf.chmod(0o600)

    def route(self, tail, body=None):
        def read(maximum):
            self.assertEqual(maximum, ib.MAX_BODY)
            return body
        return ib.route_image_board(types.SimpleNamespace(body=read), self.app, BASE + tail,
                                    'GET' if body is None else 'POST')

    def job(self, **kw):
        return dict(dict(id=str(uuid.uuid4()), model='A', prompt='星空'), **kw)

    def wait(self, id_, status):
        end = time.monotonic() + 2
        while time.monotonic() < end:
            row = self.route('jobs/' + id_)
            if row['status'] == status:
                return row
            time.sleep(0.005)
        self.fail(str(row))

    def error(self, status, func, *args):
        with self.assertRaises(ib.APIError) as ctx:
            func(*args)
        self.assertEqual(status, ctx.exception.status)

    def test_unconfigured_and_bad_permissions(self):
        models = self.route('models')['models']
        self.assertEqual(len(models), 2)
        self.assertFalse(any(m['available'] for m in models))
        self.error(503, self.route, 'jobs', self.job(model=models[0]['id']))
        self.app.image_board.close()
        self.app.image_board = None
        self.configure()
        self.conf.chmod(0o644)
        self.error(503, self.route, 'models')
        self.assertFalse(self.calls)

    def test_generation_edit_and_idempotency(self):
        self.configure()
        self.assertEqual(len(self.route('models')['models']), 2)
        self.assertFalse(self.calls)
        job = self.job()
        with ThreadPoolExecutor(6) as pool:
            rows = list(pool.map(lambda _: self.route('jobs', job), range(12)))
        self.assertTrue(all(r['id'] == job['id'] for r in rows))
        self.wait(job['id'], 'succeeded')
        self.assertEqual(self.route('jobs/' + job['id'] + '/image'),
                         dict(mime='image/png', data=base64.b64encode(PNG).decode()))
        self.error(409, self.route, 'jobs', dict(job, prompt='changed'))
        edit = self.job(model='B', reference=base64.b64encode(JPEG).decode())
        self.route('jobs', edit)
        self.wait(edit['id'], 'succeeded')
        gen, ed = self.calls
        self.assertEqual(gen[:3], ('a.invalid', 'POST', '/v1/images/generations'))
        self.assertEqual(json.loads(gen[3]), dict(model='upstream', prompt='星空', n=1))
        self.assertEqual(ed[:3], ('b.invalid', 'POST', '/v1/images/edits'))
        self.assertIn('multipart/form-data; boundary=', ed[4]['Content-Type'])
        self.assertIn(b'name="image"; filename="reference.jpg"', ed[3])
        self.assertIn(JPEG, ed[3])
        self.assertEqual(ed[4]['Authorization'], 'Bearer placeholder')
        for p in [self.root / 'image-board', self.root / 'image-board' / 'board.sqlite3']:
            self.assertFalse(p.stat().st_mode & 0o077)

    def test_many_references_order_and_single_dispatch(self):
        self.configure()
        # Distinct, valid JPEGs with tiny comment segments; no provider traffic.
        refs = [JPEG[:2] + b'\xff\xfe\x00\x03' + bytes([i]) + JPEG[2:] for i in range(32)]
        values = [base64.b64encode(r).decode() for r in refs]
        job = self.job(model='B', references=values)
        self.route('jobs', job); self.wait(job['id'], 'succeeded'); self.route('jobs', job)
        self.assertEqual(len(self.calls), 1)
        _, method, path, data, _ = self.calls[0]
        self.assertEqual((method, path), ('POST','/v1/images/edits'))
        self.assertEqual(data.count(b'name="image[]"'), len(refs))
        pos = 0
        for i, ref in enumerate(refs, 1):
            pos = data.index(f'filename="reference-{i}.jpg"'.encode(), pos)
            pos = data.index(ref, pos) + len(ref)
        self.error(409, self.route, 'jobs', dict(job, references=values[::-1]))
        single = self.job(model='B', reference=values[0]); self.route('jobs', single)
        self.wait(single['id'], 'succeeded')
        self.route('jobs', dict(self.job(id=single['id'], model='B'),references=values[:1]))
        self.assertEqual(len(self.calls), 2)

    def test_invalid_batch_is_never_partially_sent(self):
        self.configure(); good = base64.b64encode(JPEG).decode()
        for kw in [dict(references=good), dict(references=[good,'broken']), dict(reference=good,references=[good])]:
            self.error(400, self.route, 'jobs', self.job(model='B', **kw))
        with patch.object(ib,'MAX_REF_TOTAL',len(JPEG)+1):
            self.error(413, self.route, 'jobs', self.job(model='B',references=[good,good]))
        self.assertFalse(self.calls)

    def test_validation(self):
        self.configure()
        for patch_ in [dict(id='bad'), dict(prompt=' '), dict(model=[]), dict(baseURL='malicious'),
                       dict(reference='broken'), dict(reference=base64.b64encode(PNG).decode()),
                       dict(reference='A' * (ib.MAX_BODY + 1)),
                       dict(reference=base64.b64encode(JPEG).decode())]:
            self.error(400, self.route, 'jobs', self.job(**patch_))
        self.error(404, self.route, 'jobs/' + str(uuid.uuid4()) + '/image')
        self.assertFalse(self.calls)

    def test_close_restart_fence_and_queue(self):
        self.configure()
        self.gate.clear()
        first, second = self.job(), self.job()
        self.route('jobs', first)
        self.assertTrue(self.started.wait(2))
        self.route('jobs', second)
        with patch.object(ib, 'MAX_ACTIVE', 2):
            self.error(429, self.route, 'jobs', self.job())
        old = self.app.image_board
        old.close()
        old.close()
        self.app.image_board = ib.ImageBoard(self.root)
        self.assertEqual(self.route('jobs', first)['status'], 'unknown')
        self.gate.set()
        old.worker.join(2)
        self.wait(second['id'], 'succeeded')
        self.assertEqual(self.route('jobs', first)['status'], 'unknown')
        self.assertEqual(len(self.calls), 2)

    def test_unconfirmed_not_retried_or_fetched(self):
        self.configure()
        for self.code, self.reply, outcome in [(302, b'', 'unknown'),
                (200, b'{"data":[{"url":"https://else.invalid/result"}]}', 'unknown'),
                (200, b'{"data":[{"b64_json":"not base64"}]}', 'unknown'),
                (401, b'private upstream message', 'failed')]:
            job = self.job()
            self.route('jobs', job)
            result = self.wait(job['id'], outcome)
            self.assertNotIn('private', str(result))
            self.assertEqual(self.route('jobs', job), result)
        self.assertEqual(len(self.calls), 4)

    def test_response_limits(self):
        self.configure()
        for cap in [patch.object(ib, 'MAX_REPLY', len(self.reply) - 1),
                    patch.object(ib, 'MAX_IMAGE', len(PNG) - 1)]:
            with cap:
                job = self.job()
                self.route('jobs', job)
                self.wait(job['id'], 'unknown')
                self.error(404, self.route, 'jobs/' + job['id'] + '/image')
        self.assertEqual(len(self.calls), 2)

    def test_bounded_history_and_ledger(self):
        self.configure()
        a, b = self.job(), self.job()
        with patch.object(ib, 'MAX_HISTORY', 1), patch.object(ib, 'MAX_IDS', 2):
            for job in [a, b]:
                self.route('jobs', job)
                self.wait(job['id'], 'succeeded')
            self.assertEqual(self.route('jobs', a)['status'], 'unknown')
            self.error(404, self.route, 'jobs/' + a['id'] + '/image')
            self.error(507, self.route, 'jobs', self.job())
        self.assertEqual(len(self.calls), 2)


if __name__ == '__main__':
    unittest.main()
