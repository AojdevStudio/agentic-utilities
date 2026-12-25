# Hush bridge contract

The Hush iOS app talks to Bitwarden Secrets Manager only through this bridge.
The bridge wraps the pinned public crate `bitwarden = "=2.1.0"`. Bitwarden's SDK
keeps ownership of encryption and protocol behavior. The bridge only shapes
requests, enforces limits, and maps outcomes to stable codes.

The C declarations live in `include/hush_bridge.h`. Swift imports them as the
`HushBridge` module through `include/module.modulemap`.

## Functions

The ABI has four functions and nothing else.

| Function | Purpose |
| --- | --- |
| `hush_session_new(region)` | Creates a session. `0` is the US cloud, `1` is the EU cloud. Any other value returns `NULL`. |
| `hush_session_call(session, input, len)` | Runs one JSON request. Always returns a JSON envelope buffer. |
| `hush_session_drop(session)` | Destroys the session. `NULL` is a no-op. |
| `hush_buffer_free(buffer)` | Zeroizes and frees a returned buffer. A buffer with `NULL` data is a no-op. |

Region endpoints:

| Region | Identity | API |
| --- | --- | --- |
| `0` US | `https://identity.bitwarden.com` | `https://api.bitwarden.com` |
| `1` EU | `https://vault.bitwarden.eu/identity` | `https://vault.bitwarden.eu/api` |

## Caller rules

1. Swift calls every function for one session on one private serial
   `DispatchQueue`. The same queue calls `hush_session_drop`. Calls on one
   session never overlap. Overlapping calls are outside the contract.
2. The bridge copies input bytes before `hush_session_call` returns.
3. Swift frees each returned buffer exactly once with `hush_buffer_free`.
   Double free and use after free are outside the contract.
4. One call blocks the queue for at most about 30 seconds. Every network
   operation runs under a 30 second deadline.
5. A session starts locked. `login` unlocks it. A session never locks again.
   To lock, Swift drops the session and later creates a new one.

## Envelope

Success:

```json
{ "ok": true, "data": { } }
```

Failure:

```json
{ "ok": false, "error": { "code": "network" } }
```

The envelope never carries SDK error text, server bodies, or messages.

## Requests

All requests are one UTF-8 JSON object with an `op` field. Unknown fields are
rejected. IDs are lowercase or uppercase UUID strings. Output IDs are lowercase.

### login

```json
{ "op": "login", "token": "<machine access token>" }
```

Data: `{ "organizationID": "<uuid>" }`

The bridge checks the token format locally first. A malformed token returns
`invalid_token` with no network call. Login on an unlocked session returns
`invalid_request`. A failed login leaves the session locked, so Swift may try
again on the same session.

### catalog

```json
{ "op": "catalog" }
```

Data:

```json
{
  "projects": [{ "id": "<uuid>", "name": "..." }],
  "secrets": [{ "id": "<uuid>", "key": "...", "projectIDs": ["<uuid>"] }]
}
```

Catalog is metadata only. It calls the SDK project list and secret identifier
list. It never fetches secret values or notes.

### read

```json
{ "op": "read", "id": "<uuid>" }
```

Data: `{ "id", "key", "value", "note", "projectID", "revision" }`. `projectID` is
a UUID string or `null`. `revision` is opaque text that changes with every write
to the secret.

### create

```json
{ "op": "create", "key": "...", "value": "...", "note": "...", "projectID": "<uuid>" }
```

Data: the same shape as `read`. A success response is the SDK round trip
result. The bridge does not add a second read.

The bridge never retries `create`, `update`, `delete`, or `project`, and the SDK adds no
retry middleware.

### update

```json
{ "op": "update", "id": "<uuid>", "revision": "...", "key": "...", "value": "...", "note": "...", "projectID": "<uuid>" }
```

Data: the same shape as `read`.

- `value` is optional. Without it the stored value stays. The provider replaces
  every field on an update, so the bridge reads the value and sends it back. Swift
  does not have to know or send it. The reply holds the full secret, like `read`.
- `projectID` may be `null` or absent, which leaves the secret without a project.
- The bridge reads the secret first and compares `revision`. A difference returns
  `conflict` with no write. The server has no conditional write, so a change that
  lands between that read and the write is not seen.
- A replaced value does not enter the version history of Bitwarden, because the
  SDK does not send the flag for it.

### delete

```json
{ "op": "delete", "id": "<uuid>", "key": "...", "projectID": "<uuid>" }
```

Data: `{ "id": "<uuid>" }`

`key` and `projectID` are what the person confirmed. The bridge reads the secret
first. If either differs, it returns `conflict` with no write. Bitwarden moves a
deleted secret to the trash for 30 days. Only an organization owner or admin can
restore it, in the web app. A machine account cannot.

### project

```json
{ "op": "project", "id": "<uuid>", "name": "..." }
```

Data: `{ "id": "<uuid>", "name": "..." }`

Without `id` it makes a new project. With `id` it renames that project. It sends one
request and never retries. The error codes are the ones of `update`, without
`missing` and `conflict`: a refusal is `read_only`, and `unknown_write` means that the
project may or may not be saved. Bitwarden allows two projects with one name.

`update` and `delete` make two requests under one 30 second deadline. When the read uses
it up, the write is not sent and the code is `network`. When the read is about another
secret, nothing is written and the code is `internal`.

## Limits

The bridge checks these limits before any network call. A breach returns
`invalid_request`. Lengths count Unicode scalar values, the same unit the SDK
validator uses.

The server also limits the encrypted text: 1000 characters for a key or a name, 35000 for
a value and 10000 for a note. That is 687, 26191 and 7439 bytes of UTF-8. The bridge does
not check this. The server refuses it with 400, which is `invalid_request`, and nothing is
written. The app checks it before it sends.

| Field | Rule |
| --- | --- |
| whole request | 1 to 524288 bytes |
| `token` | 1 to 1024 bytes |
| `key` of `create` and `update` | 1 to 500 characters, not only whitespace |
| `name` | 1 to 500 characters, not only whitespace |
| `value` | 1 to 25000 characters |
| `note` | 0 to 7000 characters, not only whitespace when not empty |
| `id`, `projectID` | a valid UUID |

## Error codes

| Code | Meaning |
| --- | --- |
| `invalid_request` | NULL or empty input, bad UTF-8, bad JSON, unknown op or field, bad UUID, limit breach, login on an unlocked session, or server status 400. |
| `invalid_token` | The token is malformed, or its key cannot open the login payload. |
| `authentication` | The identity server rejected the token, or the API returned 401. |
| `permission` | The API returned 403 or 404. |
| `network` | Transport failure, deadline passed, a 5xx status, or another 4xx status. Safe to retry for login, catalog, and read. |
| `locked` | Any data operation before a successful login. |
| `unknown_create` | create may or may not have stored the secret: transport failure, deadline passed, a 5xx status, 408, 499, or a failure after the server answered. Never retry automatically. Refresh metadata and let the user decide. |
| `missing` | update or delete: the read before the write returned 403 or 404. The secret is gone, or the token lost access to it. Nothing was written. |
| `conflict` | update or delete: the secret is not the version, or not the key and project, that the request names. Nothing was written. |
| `read_only` | update or delete: the read worked and the write was refused. The token may not write to the secret or to the new project. project: the write was refused, or the project to rename is gone. Nothing was written. |
| `unknown_write` | update, delete or project may or may not have gone through, for the same reasons as `unknown_create`. Never retry automatically. Read the secret or refresh the catalog to find out. |
| `internal` | Unexpected SDK output, a panic, or a poisoned session. |

For a write, these outcomes are definite and mean nothing changed:
`invalid_request`, `authentication`, `permission`, `locked`, `missing`,
`conflict`, `read_only`, and `network`. A write returns `network` only for a 4xx
status without its own code, or when the read before it failed.

## Safety

- No panic crosses the C boundary. Each function runs inside `catch_unwind`.
  The crate builds with `panic = "unwind"`.
- A panic inside a session call poisons the session. Every later call returns
  `internal`. Swift drops the session and creates a new one.
- `hush_session_new` returns `NULL` on a panic.
- A panic during `hush_session_drop` leaks the session instead of unwinding.
- Returned buffers are zeroized before free. The copied request bytes, the
  token, and secret values in requests and responses are zeroized after use
  where the bridge owns them. Copies inside the SDK and the HTTP stack are
  outside bridge control.
- The bridge installs no logger and passes no SDK state file.

## Error classification

The SDK does not export its Secrets Manager error type, so the bridge cannot
match its variants by name. The bridge classifies an SDK error from its
`Debug` form: the variant name and, for server responses, the HTTP status.
The text never leaves the bridge. Mock server tests pin each class against the
locked SDK version, so a format change in an SDK update fails the tests.
