# Checking the iMessage and SMS split on macOS 14 or 15

Before macOS 26 an address the Mac has reached on both services has two chats in `chat.db`:
`iMessage;-;<address>` and `SMS;-;<address>`, each with its own messages. A request that names
one of them is answered from that chat alone, and a send to the `SMS;` one goes out as SMS or is
refused. The rule is in [`.claude/docs/imessage.md`](../.claude/docs/imessage.md#the-rules), and
the reasoning in [`decisions/imessage.md`](../.claude/docs/decisions/imessage.md#a-requested-sms-guid-is-an-instruction-2026-11-26).

The tests drive every read against fixture databases of both shapes. What they cannot show is
what Messages on 14 or 15 does with a send to a chat it holds as one conversation, because no
Mac on 26 or later has two rows to try it on. This page is the procedure for a tester who has.

## What you need

- macOS 14 (Sonoma) or 15 (Sequoia), with this server running and a password set.
- One address with both chats. To confirm, run this read-only count, which prints no address,
  and expect at least one row:

  ```bash
  sqlite3 -readonly ~/Library/Messages/chat.db \
    "SELECT COUNT(*) FROM chat GROUP BY chat_identifier, style \
     HAVING COUNT(DISTINCT service_name) > 1;"
  ```

- The two GUIDs, from `POST /api/v1/chat/query` (look for two entries whose `guid` differs only
  in the prefix). Below they are `$IM` and `$SMS`, and `$ADDR` is the address after `;-;`.
- Whether this Mac can send SMS at all: Text Message Forwarding must be on for this Mac on the
  iPhone (Settings › Apps › Messages › Text Message Forwarding).

Set these once. Write a GUID with `%3B` for each `;` in a URL path, and pass it with
`--data-urlencode` in a query string:

```bash
export BB=http://localhost:1234 PW=your-password
export IM='iMessage;-;<address>' SMS='SMS;-;<address>'
IM_PATH=${IM//;/%3B} SMS_PATH=${SMS//;/%3B}
```

## Reads

Each pair below should give different answers, and neither should contain the other's messages.
Compare the `guid` of each message against `chats[0].guid` where the response carries it.

| Request | Expected |
|---|---|
| `curl -s "$BB/api/v1/chat/$SMS_PATH?password=$PW"` | `data.guid` is `$SMS`, `data.service_name` is `SMS` |
| `curl -s "$BB/api/v1/chat/$IM_PATH?password=$PW"` | `data.guid` is `$IM` |
| `curl -s "$BB/api/v1/chat/$SMS_PATH/message?password=$PW&with=chat"` | only SMS messages; every `chats[0].guid` is `$SMS`; `metadata.total` equals the SMS chat's message count |
| `curl -s "$BB/api/v1/chat/$IM_PATH/message?password=$PW&with=chat"` | only iMessage messages; `metadata.total` excludes the SMS ones |
| `curl -s -X POST "$BB/api/v1/message/query?password=$PW" -H 'Content-Type: application/json' -d "{\"chatGuid\":\"$SMS\",\"with\":[\"chat\"]}"` | the same messages as the SMS transcript, and the same `metadata.total` |
| The same with `"where":[{"statement":"chat.guid = :guid","args":{"guid":"$SMS"}}]` and no `chatGuid` | the same messages again |
| `curl -s -G "$BB/api/v1/message/count?password=$PW" --data-urlencode "chatGuid=$SMS"` | `data.total` is the SMS chat's count; with `$IM` the iMessage chat's |
| `curl -s -G "$BB/api/v1/message/count/updated?password=$PW" --data-urlencode "chatGuid=$SMS" --data-urlencode after=0` | counts only the SMS chat |
| `curl -s "$BB/api/v1/chat/any%3B-%3B$ADDR?password=$PW"` | found; an `any;` GUID names no service, so it may be either chat |
| `curl -s "$BB/api/v1/chat/SMS%3B-%3Bperson%40example.com?password=$PW"` with an address that has only an iMessage chat | 404, never the iMessage chat |

v2 has no chat-scoped message listing. If the server is set to a `reference-v2` event codec,
`POST /api/v2/message/hydrate` with an SMS message's GUID in `guids` should name `$SMS` as its
chat.

Receive one SMS from the address while a client is connected. The `new-message` event should
carry `chats[0].guid` equal to `$SMS`, and list the participant once.

## Sends

Send one message for each row, with the body `BB test <what> <time>`, and no more than that.
Use a `tempGuid` of your own each time.

```bash
curl -s -X POST "$BB/api/v1/message/text?password=$PW" -H 'Content-Type: application/json' \
  -d "{\"chatGuid\":\"$SMS\",\"message\":\"BB test sms $(date +%H%M)\",\"tempGuid\":\"$(uuidgen)\",\"method\":\"apple-script\"}"
```

| Send | Expected |
|---|---|
| `$SMS`, `"method":"apple-script"` | delivered as SMS (a green bubble, in the SMS conversation), **or** a 500 with `error.type` `iMessage Error` whose message says the request asks for SMS and Messages holds the conversation on another service. Never an iMessage |
| `$SMS`, `"method":"private-api"` (Private API connected) | the same two outcomes |
| `$IM`, either method | delivered; as iMessage, or as SMS if Messages falls back for an address not on iMessage |
| `$SMS` with Text Message Forwarding off | refused as above, nothing sent |
| `POST /api/v1/chat/new` with `"addresses":["$ADDR"]`, `"service":"SMS"` and a `message` | `data.guid` is `$SMS` (or the inferred `SMS;-;<address>` if no SMS row appears within 30 seconds), and the message went as SMS |

## What to send back

For each row that does not match, send:

1. The macOS version (`sw_vers`) and whether the Private API was connected
   (`GET /api/v1/server/info`, `private_api` and `helper_connected`).
2. The request, with the address replaced by `<address>`.
3. The response's status, `error.type`, `error.message` and, for a read, the list of
   `{guid, chats[0].guid}` pairs. Replace addresses; leave message GUIDs as they are.
4. For a send, what Messages shows: the bubble color, and which conversation it landed in.
5. The server log lines around the request, at debug level (`--set log_level=debug`). Chat
   GUIDs in them are already redacted.

Two answers matter most, because no test can produce them. When an SMS send through the
Private API is refused, its `error.message` names the service Messages reported for the chat;
send that. When an SMS send is delivered, say whether it landed in the SMS conversation or the
iMessage one.
