# Send Later

Apple's own message scheduling, and how to drive it through this server's API. Everything here
was measured on macOS 26.5.2 (Tahoe) against a real conversation: where something is a guess,
it says so.

---

## What it actually is

Send Later is the thing you get in Messages by holding the send button and picking a time. The
message goes to Apple **already scheduled**. iMessage delivers it at the appointed time whether
or not your Mac is awake, running, or on the network.

That is worth stating plainly because this server has a second, unrelated feature with a
similar name: `POST /api/v1/message/schedule` and friends. Those are **the server's own timer**:
BlueBubbles holds the message and sends it when the clock comes round, which means the Mac has
to be up and the server has to be running. Same idea, completely different machinery.

| | v1 `/message/schedule` | v2 `/message/send-later` |
|---|---|---|
| Who holds it | This server, in `app.db` | Apple, in iMessage |
| Mac must be awake at send time | Yes | No |
| Shows in Messages.app before it sends | No | Yes, in the transcript |
| Works without the Private API | Yes | No |

Both are useful. If you want a message to go out while the Mac is asleep, you want this one.

A scheduled message lives in `chat.db` like any other row, from the moment you create it. It has
two extra columns set:

- `schedule_type`: 2 means "the user scheduled this". 0 is an ordinary message.
- `schedule_state`: 1 when it is first accepted, 2 once the daemon has it. Both mean pending.
  3 means its time has come and it is going out, which lasted about ten seconds when measured on
  macOS 27.0.1; both columns are 0 once it is sent, and it is then an ordinary message.
  4 means Apple refused to schedule it, for example because the recipient is not registered for
  iMessage: the row has an `error`, nothing will be sent, and it is not in the pending list.

Its `date` is **the delivery time**, not when you composed it. That is Apple's choice, not ours,
and it is why a pending message sorts into the future in a transcript, which is exactly where
Messages shows it.

---

## How the sending actually works

Skip this unless you are working on the server itself.

The obvious approach does not work, which cost an afternoon. `IMMessage` has `scheduleType` and
`scheduleState` properties and an initializer that takes both. Set them, send with
`-[IMChat sendMessage:]`, and the message goes out **immediately**: the row lands with
`schedule_type 0` and a delivery time of now. No error anywhere. Those two words on the message
object are not what schedules anything.

What Messages does is put the date on the **composition**:

1. `CKSendLaterPluginInfo` initialized with the date.
2. `-[CKComposition setSendLaterPluginInfo:]`.
3. `-[CKConversation messagesFromComposition:]`: this is where it happens. That method asks the
   composition for its send-later info, and if there is one it passes `selectedDate` as the
   message's `time:` along with `scheduleType 2` / `scheduleState 1`. No info, and it passes
   "now" and 0/0.
4. `-[CKConversation sendMessage:newComposition:]` as usual.

The rest of the lifecycle is `IMChat`:

| Operation | Selector | Notes |
|---|---|---|
| Cancel | `cancelScheduledMessageItem:cancelType:` | Cancel type 1. Takes the message **item**: the GUID-based variant returns success and does nothing |
| Reschedule | `editScheduledMessageItem:scheduleType:deliveryTime:` | Type 2 with the new date |
| Send now | the same selector | Type **0** with a **nil** date. IMCore logs this branch as "Modifying scheduled time to be immediate" |
| Edit text | `editScheduledMessageItem:atPartIndex:withNewPartText:newPartTranslation:` | Rewrites the pending item in place |

None of these four says whether it worked. Each is a request to Apple's servers, and Messages
writes the change to the row before they answer. The server reads the answer from `chat.db`
(measured on macOS 27.0.1):

| Operation | Accepted | Refused |
|---|---|---|
| Cancel | The row is deleted | The row stays |
| Edit text | `date_edited` moves, `is_sent` goes 0, then 1, and `ec` leaves `message_summary_info` | `edfp` lists the part, and the row keeps the NEW text |
| Reschedule | `date` moves and `is_sent` goes 0, then 1; `date_edited` never changes | `edfp` lists the part, and the row keeps the NEW time |
| Send now | `schedule_type` 0, then `is_sent` 1 | `schedule_type` 0 and an `error` |

`edfp` is IMCore's `failedEditPartIndexes`. The rules are in `ScheduledMessageChange`.

The "takes the item, not the GUID" pattern shows up twice, and both times the GUID variant fails
silently. If you add anything here, load the message item first.

---

## The REST API

Everything is v2 and needs the Private API. macOS 15 or newer; below that the routes answer 400
with "Send Later is only supported on macOS Sequoia (15) and newer". Scheduling into a conversation
that cannot carry it, such as an SMS one, answers 400 too: the helper asks
`-[IMChat _supportsSendLater]` before it builds anything.

### Schedule one

```http
POST /api/v2/message/send-later
{
  "chatGuid": "iMessage;-;+15551234567",
  "message": "Happy birthday!",
  "scheduledFor": 1788440082220
}
```

`scheduledFor` is **epoch milliseconds** and has to be in the future (there is a minute of slack
for clock skew). Everything `/message/text` accepts works here too: `subject`, `effectId`,
`selectedMessageGuid` for a reply, `partIndex`, `textFormatting`, `tempGuid`.

You get back the serialized message row, same as any send. It will have `scheduleType: 2` and
`scheduleState: 1` on it.

### List what is pending

```http
GET /api/v2/message/send-later
GET /api/v2/message/send-later?chatGuid=iMessage;-;+15551234567
GET /api/v2/message/send-later?with=chat,attachment
```

Ordinary message rows, soonest delivery first, with `count` in `metadata`. Pending means a
`schedule_state` of 1 or 2. This one reads `chat.db` directly, so it works even if the helper
is not connected.

### Change one

```http
PUT /api/v2/message/send-later/:guid
{ "chatGuid": "…", "message": "New text" }
{ "chatGuid": "…", "scheduledFor": 1788443682220 }
{ "chatGuid": "…", "message": "New text", "scheduledFor": 1788443682220 }
```

Send the text, the time, or both. At least one, or you get a 400. `partIndex` defaults to 0 and
only matters for multipart messages. `textFormatting` styles the new text, as it does when
scheduling: leave it out and the new text is plain, and send it without `message` and you get a
400.

Editing the text of a *scheduled* message is not the same as editing a *sent* one. Nothing has
been delivered, so there is no edit history, no "Edited" label, and the recipient never sees the
earlier version. It is just a draft with a timer.

The route answers once Apple has accepted the change, usually in under a second. If Apple
refuses, or has not answered after 15 seconds, the answer is a 400 with `data.reason` set to
`not_updated`. **Do not trust the row then**: Messages keeps the new text or time in `chat.db`,
but the message may still go out as it was. When you send both text and time, the text goes
first, so a refused text leaves the time alone and a refused time may leave the text changed.

### Send it now

```http
POST /api/v2/message/send-later/:guid/send-now
{ "chatGuid": "…" }
```

Delivers immediately. The row becomes an ordinary message (`scheduleType` and `scheduleState`
drop to 0, `isDelivered` goes to 1) and disappears from the pending list.

Two refusals, both a 400 with a `data.reason`:

- `not_sent`: it was released and the send failed. It is no longer scheduled, and its row has an
  `error` like any failed message.
- `still_scheduled`: nothing happened within 15 seconds, and it is still due at its time.

### Cancel it

```http
DELETE /api/v2/message/send-later/:guid
{ "chatGuid": "…" }
```

The row is **deleted** from `chat.db`. Not marked canceled, not left in some terminal state:
gone. Connected clients are told with an `updated-message` that carries `dateDeleted`; see
[What the events say](#what-the-events-say).

The route answers once the row is gone, usually in under a second. Messages has to ask Apple's
servers to drop the message, and they can refuse: they do when the recipient is not registered
for iMessage. If the row is still there after 15 seconds the answer is a 400 with
`data.reason` set to `not_canceled`. **Keep the message in your UI then**: it is still
scheduled and may still be sent.

### A message that is not pending

Changing, releasing or canceling a message Send Later is not waiting to send answers 400: one
that already went out, or one Apple refused to schedule.

---

## What the events say

A client follows a scheduled message through the two message events it already handles. There is
no event name of its own.

| What happened | Event | What to read |
|---|---|---|
| Scheduled | `new-message` | `scheduleType` 2. `dateCreated` is when it is due |
| Text or time changed | `updated-message` | The new text, or the new `dateCreated` |
| Going out | `updated-message` | `scheduleState` 3. Not in the pending list any more |
| Refused by Apple | `updated-message`, or `message-send-error` when the row has an `error` | `scheduleState` 4 |
| Sent | `updated-message` | No `scheduleType` key, and `dateCreated` is the time it went out, which may be EARLIER than the one you hold |
| Canceled | `updated-message` | `dateDeleted`, epoch milliseconds. Remove the message |

- It does not matter who made the change: this API, Messages on this Mac, or another device
  whose change syncs to this Mac.
- **A canceled message's payload is the row as it was last seen**, because there is no row left
  to read. It still says `scheduleType` 2, so check `dateDeleted` first.
- `dateDeleted` is sent for a pending Send Later message only. Deleting an ordinary message is
  not announced.
- **A cancel can be missed**: while your client is disconnected, or while the server is not
  running. A reconnect does not replay it and an incremental sync cannot find it. After
  connecting, compare the pending messages you hold with `GET /api/v2/message/send-later`. For
  one that is not in the list, `GET /api/v1/message/:guid` tells a sent message from a canceled
  one, which answers 404.

---

## Notes for client authors

- **`dateCreated` is the delivery time.** For pending messages it is the future. If you sort a
  transcript by it, they land where Messages puts them, which is usually what you want. If you
  need "when did I write this", it is not in the row.
- **Check `scheduleType`, not `isSent`.** `isSent` goes to 1 the moment Messages accepts the
  message, long before it is delivered. A pending message and a sent one are indistinguishable
  without the schedule fields. Those fields are only present on scheduled rows, so their absence
  means "ordinary message".
- **These are ours, not the reference server's.** The Node server never read those columns, so
  `scheduleType` and `scheduleState` are additions. They are documented in `acceptedDifferences`
  and are not going away, but a client written against the old server will not know them.
- **The same GUID from start to finish.** Sending does not make a second message: the row it was
  scheduled as is the row that is sent, with its schedule fields cleared.
- **Only text is schedulable.** Attachments and multipart go through a different send path in
  the helper, which does not take `scheduledFor`.
