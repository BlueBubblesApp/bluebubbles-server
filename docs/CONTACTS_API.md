# Contacts over the API: v1 and v2

How a client reads and writes contacts on each API version, what each costs the client and the
Mac, and which to use. For a client author choosing between the two, and for anyone changing
either.

The short version: v1 sends the whole list, with every picture inline when asked, on every
sync, and cannot say "nothing changed". v2 sends a list with no pictures and a revision to
compare, and each picture is its own request with an entity tag. v1 stays exactly as shipped
clients expect it; v2 is where a client that can change goes.

## Contents

- [Two kinds of contact](#two-kinds-of-contact)
- [The routes side by side](#the-routes-side-by-side)
- [v1](#v1)
- [v2](#v2)
- [Syncing with v2](#syncing-with-v2)
- [Advantages and costs of each](#advantages-and-costs-of-each)
- [What neither version can tell a client](#what-neither-version-can-tell-a-client)
- [What the server stores](#what-the-server-stores)

## Two kinds of contact

Every contact has a `sourceType`, and the two behave differently on both versions.

| `sourceType` | Where it comes from | Who can change it | Where its picture lives |
|---|---|---|---|
| `api` | The address book on the Mac: iCloud, Google, On this Mac | Only the Contacts app | In Contacts, read on demand |
| `db` | A client created it through the API | Any client with the `server:admin` scope | A file on the server, named by its SHA-256 |

The server never writes to the address book. A contact a person has switched off on the
server's Contacts page is served by no route on either version.

## The routes side by side

| Job | v1 | v2 |
|---|---|---|
| List contacts | `GET /api/v1/contact` | `GET /api/v2/contact` |
| Look up by address | `POST /api/v1/contact/query` | Use v1 |
| Look up by external id | `GET /api/v1/contact/external/:externalId` | Use v1 |
| Create, update, delete | `POST`, `PUT`, `DELETE /api/v1/contact` | Use v1 |
| Read a picture | Inline in the list, `extraProperties=avatar` | `GET /api/v2/contact/:id/avatar` |
| Upload a picture | The `avatar` field on create and update | `PUT /api/v2/contact/:id/avatar` |
| Remove a picture | `avatar: ""` on create or update | `DELETE /api/v2/contact/:id/avatar` |
| Ask "has anything changed?" | Not possible | `If-None-Match` on the list and on each picture |

Every contact route, v1 and v2, answers on a server without Full Disk Access, because
contacts are not in chat.db: they live in the server's own database and the address book.

v2 adds routes; it replaces none. A v2 client still creates, updates and deletes contacts
through v1, and the two can be mixed freely: a picture uploaded on either version is served
by both.

## v1

### Reading

`GET /api/v1/contact` takes `limit` (default 1000, at most 1000), `offset` and
`extraProperties`. Each entry:

```json
{
  "id": "5E2A1C0D-7B3F-4A6E-9D21-0C8B7A6F5E4D",
  "sourceType": "db",
  "firstName": "Sam",
  "lastName": "Example",
  "displayName": "Sam Example",
  "externalId": "contacts-store-4182",
  "phoneNumbers": [{ "address": "+12025550143", "id": null }],
  "emails": [{ "address": "someone@example.com", "id": null }],
  "avatar": ""
}
```

`nickname` and `birthday` appear only when the contact has one.

`avatar` is the empty string unless the request asks for pictures. With
`extraProperties=avatar` it is the picture as base64, for both kinds of contact. The spellings
`contactImage` and `contactThumbnailImage` ask for the same thing.

`POST /api/v1/contact/query` with `addresses` resolves those addresses to contacts; without,
it lists like the `GET`. It takes `extraProperties` in the body.

### Writing

`POST /api/v1/contact` takes one contact or an array. A contact that matches one already
stored (the same `externalId`, or failing that the same names) is merged into it, not added
beside it, so a client can re-send its whole address book on every sync.

`PUT /api/v1/contact` takes an array of entries, each naming its contact by `id` or, failing
that, by `externalId`; `PUT /api/v1/contact/:id` takes one entry. An update is a partial
merge: a field the entry leaves out keeps its stored value, so an entry may carry only what
changed, down to a picture alone. Phone numbers and emails in an entry are added to the
stored ones, and an update never removes one. An entry that names no stored contact is
reported in `metadata.errors` and the rest of the batch is still applied. Both recorded
`PUT` fixtures under `Fixtures/http` hold the merge: each sends names only and is answered
with the contact's addresses still on it.

`avatar` on a create or an update is the picture as a base64 string:

| What the request carries | What happens to a stored picture |
|---|---|
| No `avatar` key, or `null` | Kept |
| A base64 string | Replaced |
| `""`, or text with no base64 in it | Removed |

The response to a create or an update always carries `avatar: ""`; read the contact back with
`extraProperties=avatar` to see the picture.

A picture larger than 1 MB, or one that is not a JPEG, PNG, GIF, HEIC or WebP image, is
dropped. The contact is still written and keeps any picture it already had, and the request
still succeeds. The server logs a warning with the size.

### What v1 costs

- **A sync is the whole list.** There is no revision, no `updatedAt` and no way to ask for
  what changed, so a client that wants to stay current re-reads everything.
- **Pictures multiply the response.** A page of 1,000 contacts with pictures is 1,000 images
  as base64 in one JSON body, built in memory on the Mac and parsed in memory on the client.
- **A picture cannot be asked about on its own.** To learn that one picture changed, a client
  downloads all of them.
- **Uploads ride in the contact.** A batch create with pictures is one JSON body holding
  every picture.

The server does what it can inside that shape. Contacts is asked only about address-book
contacts the index knows have a picture, client-created contacts are never looked up there,
and pictures are encoded a hundred at a time so the raw and encoded copies of a whole page are
never both in memory. None of that changes a byte of the response.

## v2

### `GET /api/v2/contact`

Takes `limit` (default 1000, at most 1000) and `offset`. `extraProperties` is refused with a
400, because this list never carries pictures.

```json
{
  "status": 200,
  "message": "Success",
  "data": [
    {
      "id": "5E2A1C0D-7B3F-4A6E-9D21-0C8B7A6F5E4D",
      "sourceType": "db",
      "firstName": "Sam",
      "lastName": "Example",
      "displayName": "Sam Example",
      "externalId": "contacts-store-4182",
      "phoneNumbers": [{ "address": "+12025550143", "id": null }],
      "emails": [{ "address": "someone@example.com", "id": null }],
      "updatedAt": 1794145008891,
      "hasAvatar": true,
      "avatarHash": "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"
    }
  ],
  "metadata": { "offset": 0, "limit": 1000, "count": 1, "total": 1, "revision": "1-3f2a9c…" }
}
```

Each entry is the v1 entry without `avatar`, plus three fields:

| Field | Type | Meaning |
|---|---|---|
| `updatedAt` | integer, milliseconds since the epoch | When this contact's fields last changed. It moves only on a real change: re-reading the address book does not touch it. |
| `hasAvatar` | boolean | Whether a picture exists. For an address-book contact this is the address book's own flag, read without loading the image. |
| `avatarHash` | string or null | The lowercase hex SHA-256 of an uploaded picture's bytes. Null for an address-book contact and for a contact with no picture. |

The response carries a weak `ETag` built from the list's revision and the page window, with
`Cache-Control: private, no-cache`. A request whose `If-None-Match` matches is answered
**304** with no body, before the page is read.

`metadata.revision` is the same on every page of one list. It changes when a contact is
added, changed, removed, switched off or switched back on, and at no other time: not on a
restart, and not when the address book is re-read and found the same. A client that sees it
change between two pages restarts its walk.

### `GET /api/v2/contact/:id/avatar`

`:id` is the `id` from a list entry. A phone number or an email also works, for a client that
holds a handle and no list.

| Status | When |
|---|---|
| 200 | The picture's bytes, with a `Content-Type` taken from the bytes and a weak `ETag` that is the SHA-256 of them |
| 304 | `If-None-Match` names the current picture |
| 404 | No such contact, the contact is switched off, or it has no picture |
| 503 | An address-book contact, and the Contacts service is not running |

For an uploaded picture a 304 is answered from the contact's row with no file read. For an
address-book picture the server has to read the thumbnail to know its tag, so a 304 still
costs the Mac one small image read; it saves the transfer, not the read.

### `PUT /api/v2/contact/:id/avatar`

The request body is the image itself: raw bytes, not JSON, not base64, not multipart. Needs
the `server:admin` scope.

```json
{ "id": "5E2A…", "hasAvatar": true, "avatarHash": "9f86d0…", "updatedAt": 1794145008891 }
```

| Status | When |
|---|---|
| 200 | Stored. Sending the picture the contact already has also answers 200 and writes nothing |
| 400 | Empty body, not a recognized image, or an address-book contact |
| 404 | No contact with that id |
| 413 | Larger than 1,048,576 bytes; refused as it arrives |

The bytes are stored exactly as sent, so the `avatarHash` in the response is the SHA-256 a
client computes over its own file.

### `DELETE /api/v2/contact/:id/avatar`

Removes an uploaded picture and answers with the same four fields, `hasAvatar` false and
`avatarHash` null. Removing a picture that is not there answers 200.

## Syncing with v2

What a client keeps: the list `ETag`, each contact with its `updatedAt`, and for each cached
picture its `ETag`.

1. **On connect**, send `GET /api/v2/contact` with `If-None-Match`. A 304 means the copy is
   current and the sync is over.
2. **On a 200**, walk every page and store the new tag. An `id` the client has not seen is a
   new contact. A different `updatedAt` means refresh that contact's fields. An `id` the
   client holds that the list no longer carries was deleted or switched off.
3. **Pictures**, when a contact is shown and not for the whole list at once: where `hasAvatar`
   is true, send `GET /api/v2/contact/:id/avatar` with the stored tag. A 304 means keep the
   cached image. Where `hasAvatar` is false, drop any cached image.
4. **Uploading**, for a client that pushes its own address book: create and update contacts
   through v1 with no `avatar` field. For each picture, compute the SHA-256 of the bytes that
   would be uploaded, compare it with the entry's `avatarHash`, and `PUT` only when they
   differ.

For an uploaded contact step 3 can skip the request entirely: `avatarHash` in the list is the
picture's tag, so a client whose cached copy has that hash already knows it is current.

## Advantages and costs of each

### v1

| | |
|---|---|
| **For** | Every shipped client speaks it. One request returns contacts and pictures together, which is the least code a client can write. Creating a contact and its picture is one call. |
| **Against** | Every sync transfers everything. Pictures are a third larger as base64 and are held whole in memory at both ends. A client cannot learn that nothing changed, that one contact changed, or that one picture changed. A refused picture is dropped silently from the client's point of view, because the request has to succeed. |
| **On an old Mac** | An avatar page reads up to a thousand thumbnails from Contacts and builds one large response, each time any client syncs. |

### v2

| | |
|---|---|
| **For** | An unchanged address book costs one small read and a 304. A changed one costs a list with no images. Pictures transfer as raw bytes, one at a time, only when they changed and only when needed. An uploaded picture's hash is in the list, so an unchanged one is neither uploaded nor downloaded twice. A refused upload is an error the client sees. |
| **Against** | More requests and more client state: a list tag, a timestamp per contact and a tag per picture. A first sync that wants every picture makes one request per picture where v1 makes one per page. Deletions are found by comparing ids, not announced. Only the list and the picture routes exist on v2; writes still go through v1. |
| **On an old Mac** | The common sync reads one revision and nothing else. A picture read is one image, and a full index pass writes only the rows that changed. |

### Which to use

A client that can change should read the list and pictures through v2 and keep its writes on
v1. A client that only ever needs names for the handles in a few chats is well served by
`POST /api/v1/contact/query` with those addresses and has no need of a list on either version.

## What neither version can tell a client

- **That an address-book picture was replaced by another.** Contacts reports that a picture
  exists, not when it changed, and learning it means reading the image. Neither `updatedAt`
  nor the list revision moves. The picture route's `ETag` is the only thing that notices,
  which is why step 3 above revalidates pictures as they are shown. Adding or removing a
  picture is different: `hasAvatar` flips, and `updatedAt` and the revision both move.
- **When a contact was deleted.** No deleted-at time is kept. A deleted contact is one whose
  `id` is no longer in the list.
- **A change within about ten seconds of it being made in Contacts.** The server waits for
  the address book to go quiet before re-reading it, so a burst of edits is one pass.

## What the server stores

For anyone changing this. The schema is in `Sources/BBContacts/ContactsSchema.swift`.

- `contact.content_hash`: a SHA-256 over everything a contact serializes, the same in every
  process. An index pass writes a row only when this differs from the stored one, which is
  what makes `updated_at` a change marker and what keeps an unchanged address book from being
  rewritten on every pass.
- `contact.has_avatar`: the address book's image-available flag, or whether a client uploaded
  a picture.
- `contact.avatar_hash`: the name of an uploaded picture's file.
- `ContactAvatarStore` keeps uploaded pictures as files under `ContactAvatars` in the
  server's Application Support directory, named by the SHA-256 of their bytes. Two contacts
  with the same picture share one file. A file is removed when the last contact naming it is
  deleted, given another picture, or cleared.
- The list revision is derived on each request from the served rows and is stored nowhere.

Every write that can store or remove a picture, on either version, runs one at a time, so one
request cannot remove a file another has just found already stored.
