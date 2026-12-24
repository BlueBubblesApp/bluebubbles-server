#!/usr/bin/env node
//
// Conformance recorder.
//
// Sits in front of a running BlueBubbles (Electron) server and captures every HTTP
// request/response pair and the full Socket.IO frame transcript as golden fixtures. Those
// fixtures are what the Swift server is later diffed against, strictly in both directions.
//
// This is the single most important artifact of Phase 0: it is the only source of truth for
// what "unchanged behavior" actually means, and it can only be produced against the real
// server on a real Mac.
//
// Zero dependencies: Node built-ins only, so it runs anywhere without an npm install.
//
// Usage:
//   node record.mjs --from node --target http://localhost:1234 --out ../../Fixtures/http
//
// `--from` is required, and is written into every fixture as `recordedFrom`. A fixture
// recorded from the Swift server is a photograph of the candidate, so the replay must know
// which server answered, and the file is the only place that can say. The operator states
// it because the operator started the server; `checkSource` refuses a response whose own
// `server` header contradicts the claim.
//
// Then point a client (or curl, or the Flutter app) at the recorder's port instead of the
// server's. Every exchange is written to the fixture directory.
//
// See ../../docs/TESTING.md.

import http from 'node:http';
import net from 'node:net';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { pathToFileURL } from 'node:url';

// Query params and body/header fields that carry credentials. Replaced with a stable
// placeholder so a fixture corpus is safe to share and diff. The placeholder is stable so
// it does not itself become a spurious diff.
const SECRET_QUERY_PARAMS = ['guid', 'password', 'token'];
const SECRET_HEADERS = ['authorization', 'cookie', 'set-cookie', 'proxy-authorization'];
// Credentials that arrive in a BODY rather than a URL or a header. Redacting the query
// string and the Authorization header covered how a credential is SENT and missed how one is
// ISSUED: `POST /auth/register` answers with a `client_secret`, and `POST /auth/token` with
// an `access_token`, so a working enrollment wrote a live credential into the corpus. These
// are keys, matched wherever they appear, because the response nests them under `data`.
const SECRET_BODY_KEYS = new Set([
  'client_secret', 'access_token', 'refresh_token', 'secret', 'password', 'token',
  'auth_token', 'authtoken', 'private_key', 'api_key',
  // The `google-services.json` spellings. `api_key` above covers the wrapper, and the
  // subtree rule in `scrubValue` covers everything under it, but these are named explicitly
  // so a leaf that turns up on its own is still caught.
  'current_key', 'private_key_id', 'mobilesdk_app_id'
]);
const REDACTED = '__REDACTED__';

// Replaces a credential-keyed value WHOLE, at whatever depth it sits.
//
// A string becomes the marker; an array or object is walked so the shape survives (a client
// that reads `api_key[0].current_key` still finds a string there) while every scalar inside
// it is replaced. Non-strings are left alone: a number or a boolean under a secret-shaped key
// is not a credential, and blanking it would change the shape the diff asserts.
function redactSubtree(value) {
  if (value === null) return null;
  if (Array.isArray(value)) return value.map(redactSubtree);
  if (typeof value === 'object') {
    const out = {};
    for (const [k, v] of Object.entries(value)) out[k] = redactSubtree(v);
    return out;
  }
  return typeof value === 'string' ? REDACTED : value;
}

// PERSONAL DATA SCRUBBING (--scrub, on by default).
//
// A corpus recorded against a real Mac contains the operator's entire address book and the
// text of real conversations with real people. This repository is public, so committing that
// verbatim would publish third parties' personal data, and the harness does not need it.
//
// What the parity diff actually asserts is SHAPE: which keys exist, what type each value is,
// how long the arrays are, and the handful of literal values that ARE the contract (status
// codes, `error.type` strings, the envelope's `message`). So scrubbing replaces personal
// VALUES while preserving all of that: same keys, same types, same lengths, same envelope.
//
// Two rules, and the second is the one that makes this worth doing rather than blanket-
// redacting everything:
//   1. Values under a key known to carry personal data are replaced by a same-typed stand-in.
//   2. Any string that LOOKS like a phone number or an email is replaced wherever it appears,
//      because addresses turn up inside GUIDs (`iMessage;-;+12025550143`) and free text.
// Everything else is left exactly as recorded, so a fixture still catches an envelope whose
// `message` drifted from "Ping received!" to "Success".
//
// Rule 1 has two kinds of key, and mixing them leaked message text. FREE TEXT is replaced
// whole, always: a message body that happens to contain a phone number is still a message
// body, and scrubbing only the number wrote the rest of it out verbatim. `string` is the
// message text inside `attributedBody`. An IDENTIFIER keeps its shape when it is an address,
// because a client parses `address` as one; anything else under it is replaced whole.
const FREE_TEXT_KEYS = new Set([
  'text', 'subject', 'string', 'displayName', 'firstName', 'lastName', 'nickname',
  'groupName', 'transferName', 'filename', 'groupTitle', 'avatar',
  // The Apple ID's display name, from `/icloud/account`: the account holder's real name.
  'account_name'
]);
const IDENTIFIER_KEYS = new Set([
  'address', 'chatIdentifier', 'uncanonicalizedId', 'lastAddressedHandle', 'lastSeenMessageGuid'
]);

const PHONE = /\+?\d[\d\s().-]{7,}\d/g;
// A canonical UUID is hex and hyphens, which is exactly the character set `PHONE` accepts
// after its first digit, so `9C97AE12-3456-7890-A58B-1E987EA00F18` had its digit runs
// overwritten and came out as `9C97AE+15555550100A58-8BB9-1E987EA00F18`. A UUID is an opaque
// machine identifier, not personal data, and mangling it corrupts the very shape the corpus
// exists to pin: a client that parses `group_uuid` cannot be tested against a value that is
// no longer a UUID.
//
// Matched FIRST and passed through unchanged, which is safe in the under-redaction direction
// because no phone number is 8-4-4-4-12 hex. A chat GUID like `iMessage;-;+12025550143` does
// not have that shape and is still scrubbed; a GUID that EMBEDS a UUID keeps the UUID and
// loses the address, which is exactly the split we want.
const UUID = /[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/;
// An ISO-8601 timestamp is digits and hyphens, which is the character set `PHONE` accepts:
// so `2026-08-30T15:36:06.267Z` had its DATE half overwritten and came out as
// `+15555550100T15:36:06.267Z`. Exactly the failure documented above for UUIDs, in a second
// shape, and it reached the committed corpus: 39 fixtures carry it across `scheduledFor`,
// `created`, `markedAsKnownDate`, `lastTUConversationCreatedDate` and `LSMD`.
//
// A timestamp is not personal data. It says when the recording ran, not who was in it, and
// the wire format's date handling is a thing the corpus is supposed to be able to prove.
const ISO_DATE =
  /\d{4}-\d{2}-\d{2}(?:[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?)?/;

// A group chat's id is the third shape `PHONE` was eating, and the only one of the three
// that DOES have to be replaced: it names a real conversation. What it must not do is come
// out malformed. `any;+;chat123456789012345678` was stored as `any;+;chat+15555550100`,
// which is not a chat GUID at all: the grammar is `<service>;<kind>;<id>`, where the id is
// `+<E.164>` for a direct message and `chat<digits>` for a group. A client that parses a
// GUID could never have been tested against `chat+15555550100`, because no server emits it.
//
// So it is replaced with a well-formed stand-in of the same shape rather than passed
// through. The SERVICE half is real data and is never rewritten: it is `any` on macOS
// Tahoe and `iMessage` or `SMS` before it, and which one a server says is a thing the
// corpus is entitled to assert.
// A group's id comes in two shapes and BOTH are the id half of a chat GUID: the classic
// `chat` followed by digits, and a bare 32-character hex room name. The corpus holds
// `any;+;41c705874a...d3d7f35cf13e5` for the second, which `PHONE` had already chewed a
// nine-digit hole in.
//
// Both are REPLACED rather than preserved. Unlike a UUID (which this file passes through
// because it identifies a call or a message, not a person) a chat id maps to a real
// conversation with real participants, and the corpus is published. Replaced with a
// stand-in of the same shape, so the GUID stays parseable.
const GROUP_CHAT_ID = /chat\d{6,}|\b[0-9a-f]{32}\b/;

/// A stand-in for one group id: same shape, stable, and DISTINCT per input.
///
/// Not a single fixed placeholder, which is what a phone number gets. Phone numbers may all
/// collapse to `+15555550100` because nothing is keyed on them, but a chat id IS part of the
/// URL, and the fixture filename is derived from the URL, so collapsing every group to one
/// id would make `/chat/<a>/leave` and `/chat/<b>/leave` the same fixture and let one
/// silently overwrite the other. Deriving from the input keeps distinct chats distinct.
///
/// A digest, not a counter, so it does not depend on the order requests were recorded in:
/// re-recording the same conversation twice has to produce the same fixture both times.
/// Irreversible in the way that matters: the input is 128 bits of hex, so the mapping
/// cannot be walked backwards by guessing.
function groupChatPseudonym(id) {
  const digest = crypto.createHash('sha1').update(id).digest('hex');
  if (!id.startsWith('chat')) return digest.slice(0, 32);
  return 'chat' + BigInt('0x' + digest.slice(0, 16)).toString().padStart(10, '0').slice(0, 10);
}

// Order is load-bearing: alternation is leftmost-first, so the shapes to PRESERVE are
// listed before the shape to replace. Anything the preserve list does not match is a phone.
const PRESERVED_OR_PHONE = new RegExp(
  `${UUID.source}|${ISO_DATE.source}|${GROUP_CHAT_ID.source}|${PHONE.source}`, 'g');
const PRESERVED_ONLY = new RegExp(`^(?:${UUID.source}|${ISO_DATE.source})$`);
const IS_GROUP_CHAT_ID = new RegExp(`^${GROUP_CHAT_ID.source}$`);
const EMAIL = /[\w.+-]+@[\w-]+\.[\w.]+/g;
// A link-local IPv6 address embeds the interface MAC via EUI-64, so `fe80::c4c1:b7ff:fe52:388f`
// is a hardware identifier for the machine that recorded the corpus. `server_info` returns the
// whole list. Matched on the `::` form rather than any colon-run so chat GUIDs are untouched.
const IPV6 = /\b(?:[0-9a-fA-F]{0,4}:){2,7}[0-9a-fA-F]{0,4}\b(?:%[0-9a-zA-Z]+)?/g;
// Stack traces in `server_logs` carry absolute paths, which name the operator's account and
// lay out their filesystem. The username is the part worth losing; the shape is not.
const HOME_PATH = /\/Users\/[^\/\s"']+/g;
// A FaceTime link's `p` and `k` are its pseudonym and key: while the link is active, anyone
// holding them can ask to join a call on the recording account. Replaced with placeholders
// of the same length, so the link keeps its shape.
const FACETIME_LINK = /(join#v=1&p=)([A-Za-z0-9+\/=_-]+)(&k=)([A-Za-z0-9+\/=_-]+)/g;
// The pseudonymous handles FaceTime's debug dump prints (`u:` and sixteen characters).
const FACETIME_HANDLE = /\bu:[A-Za-z0-9+\/=_-]{16}\b/g;
// A Game Pigeon install id: a UUID with a suffix, stable per install, so it tells one
// correspondent's games apart from another's. The UUID rule keeps a bare UUID; this one
// replaces the suffixed form whole.
const GAME_PIGEON_INSTALL_ID =
  /\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}[A-Za-z0-9]{6}\b/g;

// The fourth shape `PHONE` was eating: an epoch timestamp, which is a run of digits and
// nothing else. `/message/count/updated?after=1756569551093` was stored as
// `after=+15555550100`, a moment in 1970, so the fixture went on replaying and no longer
// asked what it was recorded to ask. Recognized by the FIELD, not the digits, because a bare
// digit run is exactly what a phone number without punctuation looks like: these are the v1
// inputs declared as dates (`InputField.date` in `BBRouteContract`), in a query string or a
// body. A value under one of these names that is not all digits is scrubbed as before.
const DATE_FIELDS = new Set(['after', 'before', 'scheduledFor']);
const EPOCH = /^\d+$/;

/// Whether `value`, under `key`, is a timestamp to keep rather than a phone to replace.
function isEpochDate(key, value) {
  return DATE_FIELDS.has(key) && EPOCH.test(value);
}

/** Replaces personal substrings while keeping the surrounding shape (a chat GUID stays a chat GUID). */
function scrubString(value) {
  return value
    .replace(EMAIL, 'person@example.com')
    // One pass, not two. Replacing phones first and repairing UUIDs afterwards cannot work:
    // the digits are overwritten, not encoded, so the original is unrecoverable by the time
    // a second pass sees it. Alternation with UUID first means the scan reaches a UUID and
    // consumes it whole before `PHONE` can start inside it.
    .replace(PRESERVED_OR_PHONE, (match) => {
      if (PRESERVED_ONLY.test(match)) return match;
      if (IS_GROUP_CHAT_ID.test(match)) return groupChatPseudonym(match);
      return '+15555550100';
    });
}

/// The body-only rules.
///
/// Deliberately NOT part of `scrubString`, which also runs over request URLs and therefore
/// decides fixture FILENAMES. Widening that function renames the corpus on the next
/// recording and silently orphans every fixture already on disk: the recorder self-test
/// catches it, which is how this split was found. Bodies are the only place an IPv6 address
/// or an absolute home path has ever appeared.
function scrubBodyString(value) {
  return scrubString(value)
    .replace(IPV6, match => (match.includes('::') ? 'fe80::1' : match))
    .replace(HOME_PATH, '/Users/user')
    .replace(FACETIME_LINK, (_, p, pseudonym, k, key) =>
      `${p}${'P'.repeat(pseudonym.length)}${k}${'K'.repeat(key.length)}`)
    .replace(FACETIME_HANDLE, 'u:' + 'H'.repeat(16))
    .replace(GAME_PIGEON_INSTALL_ID, '00000000-0000-0000-0000-000000000000AAAAAA');
}

function scrubValue(value, key) {
  if (value === null) return null;
  // THE SECRET CHECK COMES FIRST, above the array and object branches, and that ordering is
  // the whole fix. It used to sit below them, so a secret-keyed value that was not a leaf
  // never met it: the branches recursed and RE-KEYED the leaf to whatever the inner property
  // was called. `google-services.json` nests the Firebase key as
  // `"api_key": [ { "current_key": "AIza..." } ]`, so `api_key` was in the set, the leaf
  // arrived as `current_key`, which was not, and a live Google API key was written into a
  // fixture that is committed to a public repository. Every sibling field on the same object
  // was scrubbed correctly, which is what made it so easy to miss.
  //
  // Redacting the SUBTREE rather than descending into it is also the safer rule in general: a
  // credential's internal shape is not something the parity diff needs, and whatever a
  // provider decides to nest under a secret-shaped key tomorrow is covered without anyone
  // having to add its leaf name here.
  if (SECRET_BODY_KEYS.has(key)) return redactSubtree(value);
  if (Array.isArray(value)) return value.map(v => scrubValue(v, key));
  if (typeof value === 'object') {
    const out = {};
    for (const [k, v] of Object.entries(value)) out[k] = scrubValue(v, k);
    return out;
  }
  if (typeof value !== 'string') return value;
  if (isEpochDate(key, value)) return value;
  // A same-LENGTH-ish stand-in, not an empty string: a client-visible truncation rule would
  // otherwise look like it passed on a corpus that never exercised it.
  if (FREE_TEXT_KEYS.has(key)) return 'REDACTED';
  // A birthday keeps its form, with or without the year, because the form is what a client
  // parses. It comes before the string pass, which reads the digits of a full date as a phone
  // number and leaves a month and a day alone.
  if (key === 'birthday') return value.startsWith('--') ? '--01-01' : '1990-01-01';
  if (IDENTIFIER_KEYS.has(key)) {
    return scrubString(value) === value ? 'REDACTED' : scrubBodyString(value);
  }
  return scrubBodyString(value);
}

function scrubBody(body) {
  if (!body) return body;
  if (body.kind === 'json') return { ...body, value: scrubValue(body.value, null) };
  // TEXT BODIES ARE SCRUBBED TOO, and forgetting that leaked real addresses into the corpus.
  // A multipart/form-data request body is not JSON, so it lands here as `text`, and every
  // form field, including the `chatGuid` carrying somebody's email, was being written out
  // verbatim while the equivalent JSON request was cleaned. Anything that is not JSON and not
  // binary gets the same string pass the JSON leaves do.
  if (body.kind === 'text' && typeof body.value === 'string') {
    return { ...body, value: scrubBodyString(body.value) };
  }
  return body;
}

// Which servers a fixture can come from: the reference, or this repository's server.
const SOURCES = ['node', 'swift'];

// The `server` header the Swift listener sends on every response (`HTTPListener`'s
// `serverName`). The reference sends none.
const SWIFT_SERVER_HEADER = 'BlueBubbles';

/// Why a response cannot have come from `from`, or null when nothing contradicts it.
///
/// Only the Swift side carries a deliberate identity, so the check is one-sided in what it
/// proves and two-sided in what it refuses: our header on a `node` recording is certainly a
/// mistake, and its absence on a `swift` one means the target is not this server either.
function checkSource(from, responseHeaders) {
  const header = Object.entries(responseHeaders)
    .find(([key]) => key.toLowerCase() === 'server')?.[1];
  const isSwift = header === SWIFT_SERVER_HEADER;
  if (from === 'node' && isSwift) {
    return `--from node, but the response carries "server: ${SWIFT_SERVER_HEADER}": the target is the Swift server`;
  }
  if (from === 'swift' && !isSwift) {
    return `--from swift, but the response has no "server: ${SWIFT_SERVER_HEADER}" header: the target is not the Swift server`;
  }
  return null;
}

// Response headers that vary per request and would otherwise dominate every diff.
const VOLATILE_HEADERS = new Set([
  'date', 'content-length', 'etag', 'last-modified', 'x-response-time', 'connection', 'keep-alive'
]);

function parseArgs(argv) {
  const args = {
    target: 'http://localhost:1234', out: null, port: 1235, maxBody: 1024 * 1024,
    // On by default. Recording personal data is the surprising outcome, so it is the one that
    // has to be asked for.
    scrub: true
  };
  for (let i = 0; i < argv.length; i += 1) {
    const flag = argv[i];
    const next = () => argv[++i];
    if (flag === '--from') args.from = next();
    else if (flag === '--target') args.target = next();
    else if (flag === '--out') args.out = next();
    else if (flag === '--port') args.port = Number(next());
    else if (flag === '--max-body') args.maxBody = Number(next());
    else if (flag === '--no-scrub') args.scrub = false;
    else if (flag === '--help' || flag === '-h') args.help = true;
  }
  return args;
}

function redactUrl(rawUrl, scrub = true) {
  const url = new URL(rawUrl, 'http://placeholder');
  for (const key of SECRET_QUERY_PARAMS) {
    if (url.searchParams.has(key)) url.searchParams.set(key, REDACTED);
  }
  const path = url.pathname + (url.search || '');
  if (!scrub) return path;
  // The PATH carries addresses too: `/api/v1/handle/person@example.com`,
  // `/api/v1/chat/any;-;+12025550143`. Scrubbing only bodies leaves them in the fixture, and
  // in its filename, which is derived from the path.
  //
  // Each query pair is scrubbed on its own, so a date field's value can be kept. No rule
  // matches across `&`, so this scrubs every other pair exactly as the whole string did.
  const [pathname, query] = splitOnce(decodeURIComponent(path), '?');
  if (query === null) return scrubString(pathname);
  const pairs = query.split('&').map((pair) => {
    const [key, value] = splitOnce(pair, '=');
    return value !== null && isEpochDate(key, value) ? pair : scrubString(pair);
  });
  return `${scrubString(pathname)}?${pairs.join('&')}`;
}

/// `value` split at the first `separator`, with null for the second half when there is none.
function splitOnce(value, separator) {
  const index = value.indexOf(separator);
  return index === -1 ? [value, null] : [value.slice(0, index), value.slice(index + 1)];
}

function redactHeaders(headers) {
  const out = {};
  for (const [key, value] of Object.entries(headers)) {
    const lower = key.toLowerCase();
    if (SECRET_HEADERS.includes(lower)) out[lower] = REDACTED;
    else if (!VOLATILE_HEADERS.has(lower)) out[lower] = value;
  }
  return out;
}

/**
 * Fixture filenames must be stable across runs so re-recording produces a reviewable diff
 * rather than a churn of new files. Derived from method + path shape + a hash of the query
 * keys, deliberately excluding values (which contain GUIDs and timestamps).
 */
function fixtureName(method, rawUrl, scrub = true, status = null) {
  const url = new URL(scrub ? decodeURIComponent(rawUrl) : rawUrl, 'http://placeholder');
  const shape = url.pathname
    .split('/')
    .filter(Boolean)
    // Classified BEFORE scrubbing, then scrubbed only if it survives as a literal.
    //
    // `PHONE` matches the digit-and-hyphen runs inside a UUID, so scrubbing the whole path
    // first turned `A1B2C3D4-1111-2222-3333-444455556666` into `A1B2C3D+15555550100`, no
    // longer id-shaped, so the collapse never fired and two different GUIDs on one route
    // produced two fixtures. That is the opposite of what collapsing is for, and it is why
    // the corpus contains a name like `..._allowlist_AF4D6D+15555550100AE-BDB7-...`.
    //
    // Ordering it this way loses nothing: a segment that collapses is GONE, so there is
    // nothing left in it to redact, and every segment that does NOT collapse still gets the
    // same scrub it got before.
    .map((segment) => {
      if (/^[0-9a-fA-F-]{8,}$/.test(segment) || /^\d+$/.test(segment)) return ':id';
      return scrub ? scrubString(segment) : segment;
    })
    .join('_');
  const queryKeys = [...url.searchParams.keys()].sort().join(',');
  const suffix = queryKeys
    ? '-' + crypto.createHash('sha1').update(queryKeys).digest('hex').slice(0, 6)
    : '';
  // The STATUS is part of the name, because a 200 and a 401 for the same path are two
  // different fixtures and both are contract: the status/error-type pairing is one of the
  // invariants this corpus exists to pin. Without it the error cases silently overwrote the
  // success cases they were recorded alongside, which is how the first corpus ended up with a
  // 401 stored as `get_api_v1_ping`.
  const statusPart = status == null ? '' : `-${status}`;
  return `${method.toLowerCase()}_${shape || 'root'}${suffix}${statusPart}.json`;
}

function tryParseJson(buffer, contentType) {
  if (!contentType || !contentType.includes('application/json')) return null;
  try {
    return JSON.parse(buffer.toString('utf8'));
  } catch {
    return null;
  }
}

/** Content types whose BYTES are not the contract and must never be transcribed into a fixture. */
function isBinaryContentType(contentType) {
  if (!contentType) return false;
  const type = contentType.toLowerCase();
  return /^(image|video|audio|font)\//.test(type)
    || type.startsWith('application/octet-stream')
    || type.startsWith('application/pdf')
    || type.startsWith('application/zip');
}

function summarizeBody(buffer, contentType, maxBody) {
  if (buffer.length === 0) return { kind: 'empty' };
  const json = tryParseJson(buffer, contentType);
  if (json !== null) return { kind: 'json', value: json };
  // Checked BEFORE the size test. An attachment download under the size cap was being
  // recorded as `text`, which put a real photo's bytes into a committed fixture as mojibake:
  // the size cap is about keeping fixtures reviewable, not about what is safe to store.
  if (isBinaryContentType(contentType) || buffer.length > maxBody) {
    // Attachment downloads are large and their bytes are not the contract. Record the
    // shape instead so the fixture stays reviewable.
    return {
      kind: 'binary',
      byteLength: buffer.length,
      sha256: crypto.createHash('sha256').update(buffer).digest('hex')
    };
  }
  return { kind: 'text', value: buffer.toString('utf8') };
}

function writeFixture(dir, name, payload) {
  fs.mkdirSync(dir, { recursive: true });
  const file = path.join(dir, name);
  fs.writeFileSync(file, JSON.stringify(payload, null, 2) + '\n');
  return file;
}

function startRecorder(args) {
  const target = new URL(args.target);
  const httpDir = path.join(args.out, 'http');
  const socketDir = path.join(args.out, 'socket');
  let recorded = 0;

  const server = http.createServer((clientReq, clientRes) => {
    const chunks = [];
    clientReq.on('data', (chunk) => chunks.push(chunk));
    clientReq.on('end', () => {
      const requestBody = Buffer.concat(chunks);

      const proxyReq = http.request(
        {
          hostname: target.hostname,
          port: target.port,
          path: clientReq.url,
          method: clientReq.method,
          headers: { ...clientReq.headers, host: target.host }
        },
        (proxyRes) => {
          const responseChunks = [];
          proxyRes.on('data', (chunk) => responseChunks.push(chunk));
          proxyRes.on('end', () => {
            const responseBody = Buffer.concat(responseChunks);

            // Socket.IO polling traffic is captured by the socket transcript, not as HTTP.
            const isEngineIO = clientReq.url.startsWith('/socket.io/');
            const contradiction = isEngineIO ? null : checkSource(args.from, proxyRes.headers);
            if (contradiction) {
              process.stderr.write(`[skip] ${clientReq.method} not recorded: ${contradiction}\n`);
            } else if (!isEngineIO) {
              const fixture = {
                request: {
                  method: clientReq.method,
                  path: redactUrl(clientReq.url, args.scrub),
                  headers: redactHeaders(clientReq.headers),
                  body: (() => {
                    const summarized = summarizeBody(
                      requestBody, clientReq.headers['content-type'], args.maxBody
                    );
                    return args.scrub ? scrubBody(summarized) : summarized;
                  })()
                },
                response: {
                  status: proxyRes.statusCode,
                  headers: redactHeaders(proxyRes.headers),
                  body: (() => {
                    const summarized = summarizeBody(
                      responseBody, proxyRes.headers['content-type'], args.maxBody
                    );
                    return args.scrub ? scrubBody(summarized) : summarized;
                  })()
                },
                recordedAt: new Date().toISOString(),
                recordedFrom: args.from
              };
              const name = fixtureName(
                clientReq.method, clientReq.url, args.scrub, proxyRes.statusCode
              );
              writeFixture(httpDir, name, fixture);
              recorded += 1;
              process.stdout.write(
                `[http] ${clientReq.method} ${redactUrl(clientReq.url, args.scrub)} -> ${proxyRes.statusCode}  (${name})\n`
              );
            } else {
              const transcriptFile = path.join(socketDir, 'polling-transcript.jsonl');
              fs.mkdirSync(socketDir, { recursive: true });
              fs.appendFileSync(
                transcriptFile,
                JSON.stringify({
                  transport: 'polling',
                  method: clientReq.method,
                  path: redactUrl(clientReq.url, args.scrub),
                  status: proxyRes.statusCode,
                  payload: responseBody.toString('utf8'),
                  at: new Date().toISOString()
                }) + '\n'
              );
              process.stdout.write(`[eio ] ${clientReq.method} ${redactUrl(clientReq.url, args.scrub)}\n`);
            }

            clientRes.writeHead(proxyRes.statusCode, proxyRes.headers);
            clientRes.end(responseBody);
          });
        }
      );

      proxyReq.on('error', (error) => {
        process.stderr.write(`[err ] ${error.message}\n`);
        clientRes.writeHead(502);
        clientRes.end('recorder: upstream unreachable');
      });

      proxyReq.end(requestBody);
    });
  });

  // WebSocket upgrade. Frames are copied through verbatim and appended to the transcript in
  // both directions, because the Socket.IO handshake and frame sequence are exactly what the
  // Swift implementation has to reproduce.
  server.on('upgrade', (req, clientSocket, head) => {
    const upstream = net.connect(Number(target.port), target.hostname, () => {
      const headerLines = Object.entries(req.headers)
        .map(([key, value]) => `${key}: ${value}`)
        .join('\r\n');
      upstream.write(
        `${req.method} ${req.url} HTTP/1.1\r\n${headerLines}\r\n\r\n`
      );
      if (head && head.length) upstream.write(head);

      fs.mkdirSync(socketDir, { recursive: true });
      const transcriptFile = path.join(socketDir, 'websocket-transcript.jsonl');
      const append = (direction, buffer) => {
        fs.appendFileSync(
          transcriptFile,
          JSON.stringify({
            transport: 'websocket',
            direction,
            base64: buffer.toString('base64'),
            at: new Date().toISOString()
          }) + '\n'
        );
      };

      clientSocket.on('data', (buffer) => {
        append('client->server', buffer);
        upstream.write(buffer);
      });
      upstream.on('data', (buffer) => {
        append('server->client', buffer);
        clientSocket.write(buffer);
      });

      process.stdout.write(`[ws  ] upgrade ${redactUrl(req.url, args.scrub)}\n`);
    });

    const teardown = () => {
      upstream.destroy();
      clientSocket.destroy();
    };
    upstream.on('error', teardown);
    clientSocket.on('error', teardown);
    upstream.on('close', teardown);
    clientSocket.on('close', teardown);
  });

  server.listen(args.port, () => {
    if (args.quiet) return;
    process.stdout.write(
      `Conformance recorder listening on http://localhost:${args.port}\n` +
        `  upstream: ${args.target}\n` +
        `  fixtures: ${path.resolve(args.out)}\n\n` +
        `Point a client at the recorder's port instead of the server's, then exercise it.\n` +
        `Ctrl-C when done.\n\n`
    );
  });

  process.on('SIGINT', () => {
    process.stdout.write(`\nRecorded ${recorded} HTTP exchanges.\n`);
    process.exit(0);
  });

  return server;
}

// Only start when invoked directly, so selftest.mjs can import the pure helpers.
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const args = parseArgs(process.argv.slice(2));
  if (args.help || !args.out || !SOURCES.includes(args.from)) {
    process.stdout.write(
      'Conformance recorder: captures golden fixtures from the running Electron server.\n\n' +
        'Usage:\n' +
        '  node record.mjs --from <node|swift> --out <dir> [--target http://localhost:1234] [--port 1235]\n\n' +
        'Options:\n' +
        '  --from <source>   Which server the target is: node (the reference) or swift (required)\n' +
        '  --out <dir>       Fixture output directory (required)\n' +
        '  --target <url>    Upstream server (default http://localhost:1234)\n' +
        '  --port <n>        Port to listen on (default 1235)\n' +
        '  --max-body <n>    Bodies larger than this are recorded as a hash (default 1MiB)\n'
    );
    process.exit(args.help ? 0 : 1);
  }
  startRecorder(args);
}

export {
  parseArgs, redactUrl, redactHeaders, fixtureName, summarizeBody, startRecorder, REDACTED,
  checkSource, SOURCES,
  scrubValue, scrubBody, scrubString, scrubBodyString, isBinaryContentType
};
