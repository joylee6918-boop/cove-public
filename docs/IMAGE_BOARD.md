# Cove Image Board

Owner-only, stdlib image jobs, independent of chat and the model runtime. The source tree registers these routes in `server/cove.py` after owner authentication; the first owner request lazily initializes the board. Adding this feature to an iPhone does not deploy the server or install provider credentials.

## Integration

After validating the **owner token** (not shortcut auth), dispatch the parsed path and return the dict through Cove’s existing JSON output with `Cache-Control: no-store`. Reject query strings; there is no query-based API.

```python
if path == '/v1/image-board' or path.startswith('/v1/image-board/'):
    if url.query:
        raise APIError(400, 'Image board does not accept query parameters')
    return route_image_board(self, app, path, method)
```

The first route initializes `app.image_board` under a lock. Alternatively, set `app.image_board = ImageBoard(app.store.directory)` before serving; this lets the worker resume queued work without waiting for an owner request. Use one instance per data directory. Stop accepting requests before shutdown; call `board.close()` if initialized. Repeated close is safe. It does not wait for an upstream timeout or cancel an already dispatched charge.

## Provider configuration

Read once at board startup from **/etc/cove/image-board.json**. Use a trusted parent directory and a regular non-symlink file owned by root or the service UID, mode **0600**, readable by the service. Missing file (or empty profiles) lists two unavailable GPT Image presets. Unsafe or invalid configuration fails closed. Restart to reload. Example shape (placeholder only):

```json
{
  "profiles": [{
    "baseURL": "https://api.openai.com/v1",
    "apiKey": "<your server-side key>",
    "models": [
      {"id":"gpt-image-1","title":"GPT Image 1","supportsReference":true},
      {"id":"studio-mini","model":"gpt-image-1-mini","title":"Studio Mini","supportsReference":true}
    ]
  }]
}
```

Add profiles for other trusted HTTPS bases/keys. Client-facing IDs are unique across profiles; optional `model` maps an ID to its upstream name. Listing exposes only ID, title, edit capability and configured availability, **not** a health or billing check. GET handlers never probe providers. The worker sends one JSON POST to `<baseURL>/images/generations` or a JPEG multipart POST to `<baseURL>/images/edits`. Providers must return a single inline `data[0].b64_json` image. No proxy discovery, redirects, URL downloads, automatic retry, or client-specified upstream options.

## Owner API

| Method and path (prefix: `/v1/image-board`) | JSON |
|---|---|
| GET `/models` | `{"models":[{"id":"…","title":"…","supportsReference":true,"available":true}]}` |
| POST `/jobs` | Send `{"id":"<hyphenated UUID>","model":"<configured id>","prompt":"…"}`; optionally add `references` (ordered array of bare base64 JPEGs). Legacy `reference` (one base64 JPEG) remains supported and is equivalent to the same one-element array; never send both. Returns job status. |
| GET `/jobs/<id>` | For example, `{"id":"…","status":"succeeded"}`. Status: queued, running, succeeded, failed or unknown. Optional safe `error`. Never-admitted UUID: 404. |
| GET `/jobs/<id>/image` | `{"mime":"image/png","data":"<base64>"}` (also JPEG/WebP); 404 if no retained successful result. |

Prompts: 1–8192 characters, not all whitespace. References: ≤2 MiB per JPEG and ≤16 MiB decoded in aggregate. No fixed image-count cap in Cove. The phone can append ordered selections, remove individual images and reopen older one-image drafts. The server validates the entire batch before admission; ordered inputs go in one edit request as repeated `image[]` parts, never silently truncated or split into billable calls. The upstream model and reverse proxy may have tighter limits. POST body is capped before parsing (base64 allowance + 512 KiB). Result: ≤10 MiB of image-file bytes after base64 decoding, with a separate cap on the upstream JSON. Image types are identified from file headers; the server does not decompress rasters. There is no thumbnail, static result file, or unauthenticated media URL. Do not log request/response bodies or cache images through another route.

## Saving an artwork on iPhone

The result's **保存到相册** action adds the original encoded image to the system Photos library, not Files or a resized preview. Only an explicit tap requests add-only authorization; denying it leaves the local result intact. Saving is independent of sending to chat and does not resubmit a generation.

## Recovery and retention

- One independent FIFO worker, at most four running + queued jobs combined (429 on overflow). Admission commits the UUID, payload fingerprint and queued job together. Retry an uncertain client POST with the **same UUID and payload**: it returns current status, including after restart. Same UUID with different input: 409.
- The worker commits `running` **before** sending. Restart marks interrupted running jobs `unknown`; only never-dispatched queued jobs resume. A changed/removed destination fails before sending. Ambiguous responses, disconnects and timeouts end as `unknown`, never replayed. A new UUID is a new potentially billable request.
- Results live in the private `image-board/board.sqlite3` (directory 0700, database 0600). Queued prompts and references are removed at dispatch. Keep the latest 16 terminal jobs by admission order; evicted jobs retain only their UUID and fingerprint and report `unknown` / history expired. SQLite reuses freed pages; the file need not shrink after pruning.
- The replay ledger never silently forgets UUIDs. At 100,000 admissions the board rejects **new** IDs with 507 rather than risking duplicate charges; old IDs remain queryable. Preserve the board DB across upgrades. Removing it or restoring a stale backup loses replay protection for missing IDs. Protect backups as private owner data.

Offline check: `PYTHONDONTWRITEBYTECODE=1 python3 -m unittest -v test_image_board`. Tests use temporary private files, a fake HTTPS connection and Cove’s real `storage.APIError`.
