# Prompt for Lovable: ClipBridge backend on biz-cord

> **No longer used (ClipBridge 0.4.11 and later).** ClipBridge removed the biz-cord relay: no clipboard data, member
> lists or address notes go through biz-cord. This prompt is kept for reference only; nothing needs to change on
> biz-cord.

Paste everything below the line into the biz-cord Lovable project. It is self-contained. A working reference of
the same interface is `clipbridge/tools/mock_relay.py` on the `clipbridge` branch of macsboost/BoostBar.

---

## Task: add the ClipBridge service to biz-cord

Add a small backend service called **ClipBridge** for the BOOSTBAR desktop apps (macOS, Windows, Linux). It lets a
signed-in person link their computers to their biz-cord account, and it passes small encrypted messages between
computers on the same account. biz-cord never sees clipboard text: every payload is already encrypted by the apps
and must be treated as opaque bytes.

Before changing anything, inspect the project and follow its existing rules (AGENTS.md): shared admin guard, server
routes for anything sensitive, Google sign-in through the managed Lovable OAuth helper returning to `/auth` with a
validated same-origin destination, no raw IP addresses stored. Do not change any existing store, checkout, order,
QR or BoostBar page behaviour. Keep ClipBridge isolated: its own tables, its own routes, its own lib files.

### Rules that must hold
1. Never log, store beyond 120 seconds, or inspect message payloads. No payload in logs, analytics or error reports.
2. Desktop apps never receive a Supabase key, a session token or any service credential. They authenticate every
   request with a signature (below). All database access happens in server routes with the service role. Enable
   RLS on every new table with no policies for anon or authenticated clients.
3. A machine may only send to machines on the same account.
4. The monthly allowance is enforced on the server, atomically. Default 10 MB (10,485,760 bytes) per account per
   calendar month (UTC), changeable by an admin without a deploy.
5. All responses are JSON with `Content-Type: application/json`. Errors are `{"error": "<code>"}` with the status
   given below, plus `"usage"` where shown.

### Database (new tables, all with RLS on and no client policies)
- `clipbridge_machines`: `machine_id text primary key` (32 hex chars), `user_id uuid not null` (the account),
  `sign_pub text not null`, `agree_pub text not null` (base64 of 65 bytes), `name text`, `platform text`,
  `created_at`, `last_seen timestamptz`. Index on `user_id`. At most 32 machines per user.
- `clipbridge_links`: `link_id text primary key` (32 hex chars, random), `code text unique not null`
  (format `XXXX-XXXX`), `machine_id`, `sign_pub`, `agree_pub`, `name`, `platform`, `status text` (`pending`,
  `approved`, `denied`), `user_id uuid null`, `created_at`. A link expires 10 minutes after creation.
- `clipbridge_messages`: `id bigint generated always as identity primary key`, `to_machine text not null`,
  `from_machine text not null`, `kind text not null` (`copy` or `control`), `payload text not null` (base64),
  `created_at timestamptz default now()`. Index on `(to_machine, id)`. Rows older than 120 seconds must be deleted
  (delete them at the start of every send and inbox call, and with a scheduled job if the project has one).
- `clipbridge_usage`: `user_id uuid`, `month text` (`YYYY-MM`), `bytes bigint not null default 0`, primary key
  `(user_id, month)`.
- `clipbridge_settings`: one row holding `monthly_limit_bytes bigint not null default 10485760`.

Database functions (service role only):
- `clipbridge_send(p_from text, p_to text[], p_kind text, p_payload text, p_bytes int)`: in one transaction, check
  every recipient belongs to the sender's user, and for kind `copy` check `usage + p_bytes * array_length(p_to)`
  does not exceed the limit and add it; then insert one message row per recipient. Return the result code and the
  new usage. Without this being atomic, two machines can exceed the allowance.
- `clipbridge_take_inbox(p_machine text)`: `delete from clipbridge_messages where to_machine = p_machine and
  created_at > now() - interval '120 seconds' returning ...` ordered by id. A message is delivered at most once.

### How a machine proves itself
Every authenticated request carries three headers:
- `X-CB-Machine`: the machine id
- `X-CB-Time`: Unix time in seconds
- `X-CB-Sig`: base64 of a 64-byte ECDSA P-256 / SHA-256 signature in raw `r ‖ s` form (the WebCrypto format)

The signed message is this UTF-8 text, lines joined with `\n` (no trailing newline):

```
CB1 http
<METHOD in upper case>
<path and query exactly as requested, for example /api/clipbridge/v1/inbox?wait=20>
<the X-CB-Time value>
<lower-case hex SHA-256 of the raw request body; of the empty string when there is no body>
```

Verify with WebCrypto: import `sign_pub` (base64 decoded, 65 bytes) as a `raw` ECDSA `P-256` public key and call
`crypto.subtle.verify({name: "ECDSA", hash: "SHA-256"}, key, signature, messageBytes)`. Reject with
`401 {"error":"unauthorized"}` when the machine is unknown, the time is more than 120 seconds from server time, or
the signature fails. On success set `last_seen = now()`.

A machine id must equal the first 16 bytes of `SHA-256(sign_pub_bytes ‖ agree_pub_bytes)` as lower-case hex.

Unit test values (add a test):
- `sign_pub` hex `0407cc0711edf487c269083a186bddd4045fa1d07b5c45ae0d68e20475686997955274c3ec92d846da4aecd4742f22e62746a5669e528a19e0912735bc94347624`
- `agree_pub` hex `041689f4feca42e6edea102671285cb1016c1eb05ac6527f9708af440daad75e9e07d2e4a4f9ece0a27b8ebe9abe6022569c15e52badf65a567951f3d985d13d0f`
- machine id for those two keys: `a7d0bdd6f71845bbdfba704c8d1547bf`
- message bytes (hex) `434231207369676e206d65`, signature hex
  `267058edaee90f02ab161cf30a43cfd9f0f53efe77dc85b250261c9572a350b5b1db99754bdc3ef1c67c9ce3b0f4a34aabee95b2517f6822401160ef58121db3`
  must verify with that `sign_pub`.
- For `POST /api/clipbridge/v1/send` at time `1797012000` with body `{"x":1}` the signed message is
  `CB1 http\nPOST\n/api/clipbridge/v1/send\n1797012000\n5041bf1f713df204784353e82f6a4a535931cb64f1f4b4a5aeaffcb720918b22`.

### Server routes, all under `/api/clipbridge/v1`

**POST `/link/start`** (no signature)
Body `{"machine_id","sign_pub","agree_pub","name","platform"}`. Check the machine id matches the keys
(`400 bad_machine` otherwise). Create a link with a random 32-hex `link_id` and a random code of 8 characters from
`ABCDEFGHJKMNPQRSTVWXYZ23456789`, shown as `XXXX-XXXX`. Limit: at most 5 pending links per machine id.
Response `200 {"link_id","code","url":"https://biz-cord.com/clipbridge/link?code=XXXX-XXXX","expires_in":600,"interval":3}`.

**GET `/link/status?link_id=...`** (no signature; the link id is the secret)
Response `200 {"status":"pending"|"approved"|"denied"|"expired"}`; `404 not_found` for an unknown id.

**GET `/machines`** (signed)
Response `200 {"machines":[{"machine_id","sign_pub","agree_pub","name","platform","last_seen"}], "usage":{"used","limit","resets_at"}}`
listing every machine on the caller's account, the caller included. `last_seen` is Unix seconds. `resets_at` is the
ISO date of the first day of next month (UTC).

**POST `/send`** (signed)
Body `{"to":["<machine_id>", ...],"kind":"copy"|"control","payload":"<base64>"}`. 1 to 32 recipients.
- `400 bad_request` for a malformed body.
- `413 too_large` if the decoded payload is over 409,600 bytes.
- `404 unknown_recipient` if any recipient is not a machine on the caller's account.
- `429 rate_limited` over 60 sends per minute per machine.
- For kind `copy` only: bytes counted = decoded payload length × number of recipients. If that would pass the
  monthly limit: `402 {"error":"allowance_exceeded","usage":{...}}` and nothing is stored. `control` is never counted.
- Success: `200 {"ok":true,"usage":{"used","limit","resets_at"}}`.

**GET `/inbox?wait=N`** (signed)
Return and delete the caller's waiting messages:
`200 {"messages":[{"id","from","kind","payload","ts"}], "retry_after": <seconds>, "usage":{...}}` in id order, `ts`
in Unix seconds. The server may hold the request up to `N` seconds (at most 20) waiting for a message, or return
at once with an empty list; either is fine. `retry_after` tells the app how long to wait before asking again: use
`0` when messages were returned and `3` when the list is empty.

**POST `/unlink`** (signed)
Delete the caller's machine row and its waiting messages. `200 {"ok":true}`.

### Pages
- **`/clipbridge/link?code=XXXX-XXXX`** (public route that requires sign-in; use the existing Google sign-in and
  return here afterwards). Show: "Link this computer to your biz-cord account?", the machine name, platform and the
  code, with **Link** and **Don't link**. Link sets the link to `approved`, stores the user id, and inserts or
  updates the `clipbridge_machines` row (refuse with a clear message at 32 machines). Unknown, used or expired
  codes show a plain message. Explain in one line: "BoostBar ClipBridge copies and pastes between your computers.
  biz-cord cannot read your clipboard."
- **`/account/clipbridge`** (signed-in): the account's machines (name, platform, last seen) with **Remove**, and this
  month's relay use as "1.2 MB of 10 MB, resets 1 Jan".
- **Admin** (under the existing admin guard): the monthly limit (editable), counts of linked machines and
  accounts, total relayed bytes this month, and the ten heaviest accounts this month. No message contents anywhere.

### Privacy
Add one paragraph to the privacy page: what ClipBridge stores (sign-in identity, machine names, public keys,
last-seen times, monthly byte counts), that message contents are end-to-end encrypted and deleted within two
minutes, and that ClipBridge works on a local network with no account at all.

### Deliverables
Migrations with RLS, the two database functions, the six routes, the three pages, tests for signature checking,
allowance arithmetic and the same-account rule, and a short `docs/clipbridge.md`. Report the project's real limits
for request duration and database connections, since they decide whether the inbox can wait or must return at once.

### Acceptance check
From the `clipbridge` branch of macsboost/BoostBar, with the relay URL pointed at this service, a new machine can:
start a link, be approved on the web page, list machines, send a `control` message to another machine on the same
account and have it arrive once in that machine's inbox, be refused with `unknown_recipient` for a machine on a
different account, and be refused with `allowance_exceeded` once `copy` bytes pass the limit.
