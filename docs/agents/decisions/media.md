# Decisions: attachments, uploads and Genmoji

How files move in both directions: what an attachment's metadata describes, how an upload
reaches disk, where a group icon and a Genmoji come from. The route-level rules are in
[`api.md`](../api.md).

The index, and how a superseded decision is marked, is [`decisions.md`](../decisions.md).

## A Genmoji is generated in this process: the creator, and on macOS 27 the sheet

`POST /api/v2/genmoji` runs Image Playground in the server process: no helper, no Private API,
no Shortcut. Two methods, one decision (`GenmojiSupport.decide`):

- **The creator on 15.4 through 26.** Apple's public, headless `ImageCreator` with the emoji
  style. No window, no private call. Below 15.4 there is nothing to call.
- **The sheet on 27.** The creator throws `notSupported` there for every caller, including a
  probe injected into Messages.app, so running inside Messages buys nothing. What Apple left is
  `ImagePlaygroundViewController`, and it turned out to need no person: given its concepts and
  the emoji style before its view loads, it generates on its own in a window never ordered on
  screen, and one private message, `confirmImageSelection` on its XPC connection, makes the
  PUBLIC delegate hand back the glyph. `docs/MACOS_COMPATIBILITY.md` §3d has the measurements.

**The sheet is chosen by the creator's refusal, never by the release alone.** A 27.x that
re-allows the creator goes back to the windowless public path by itself, and below 27 the sheet
is not tried, because the same refusal there means the Mac is not eligible and the sheet runs
the same model.

**The headless CLI cannot host the sheet, and says so.** Without a running AppKit event loop
the sheet never connects to its service, and the measured run crashed. So the sheet is refused
before any window exists, and on 27 the CLI answers `needs_app`, naming the app to start the
server from. The app's own `--headless` launch has the
event loop and works.

**A decline is silent, so the deadline carries the message.** A description Image Playground
will not draw produces no callback of any kind. The session therefore ends at 45 seconds,
several times the measured seven to ten, and the answer says the description was most likely
declined and to reword it, without claiming to know.

**Every refusal is a 400 with a reason, never a 503.** Some of them resolve on their own, and
503 would be the textbook answer for those. It is the wrong one here: a tunnel or proxy in
front of this server answers 5xx when the server itself is unreachable, so a client cannot
tell the two apart by status, and retry policies retry a 503 by default, which for this route
means running a model again unasked. So each refusal is `InterfaceError.declined`: 400, the
sentence in `error.message`, and a stable word in `data.reason`. The input checks stay plain
400s, and the only 5xx is an image this server could not encode.

**Discovery is a route, not a field on `server/info`.** v1's info payload is frozen, and the
answer is release- and host-dependent, so it is `GET /api/v2/genmoji/status`, which is never
refused and names the `method`. The create route's refusal is the same sentence.

**A revision is a new request.** Messages' own "ask for changes" runs inside Apple's remote
extension; appending a concept to a live sheet from the host was measured to change nothing.
A client revises by sending the amended description again, and asks for `count` variations to
offer a choice. The description is capped at 500 characters as a bound on the request, not
because Apple limits it: 1500 generated normally, condensed by Image Playground to four words.

**What comes back is a PNG, not an adaptive image glyph.** Messages sends a Genmoji from its
picker as an `NSAdaptiveImageGlyph`, a HEIC of several strikes with a content identifier, and
the classes that send one are dumped (`Messages genmoji` in `hosts.conf`). The sheet does hand
that HEIC back; sending it inline is the helper's half and is deferred. A PNG of
the largest strike is what the sticker route sends today, and it renders everywhere.

## The Genmoji library is the sticker store, read and never copied

A Genmoji the person has is a row in `stickers.stickerdb`, the same store the sticker library
reads: a sticker with a prompt (`ZSANITIZEDPROMPT`). The saved shelf syncs through iCloud, and
on macOS 27 the Image Playground sheet saves every Genmoji it makes for `POST genmoji` there by
itself, measured. So `GET /api/v2/genmoji/library` reads that store and this server keeps no
library of its own: a copy in `app.db` would show a different set from the picker the person
sees on every other device, and would have to learn about deletions it cannot observe.

**The identifier is the glyph's content identifier, not a row key.** One Genmoji is usually two
rows, a saved one and a recent copy whose external URI points back at it, and the UUID in that
URI equals `attachment.emoji_image_content_identifier` on a sent Genmoji, measured. Listing by
it shows each Genmoji once and gives a client the value that ties the library to conversations
and to a later inline send.

**Images are resized from the nearest stored size above, never enlarged, as PNG by default.**
The store keeps single-image HEICs at fixed sizes; a client asks for the size it draws, and PNG
keeps the transparency and decodes everywhere. HEIC is the stored rendition untouched.

**A bulk read is a batch route, not a loop and not thumbnails in the listing.** A first sync of
a full library is dozens of images, each a request through a tunnel whose round trip dominates
a few kilobytes of body, so `POST genmoji/library/images` answers up to 50 inline in one. It
takes identifiers rather than "everything", so a later sync downloads only what is new. Thumbnails
inline in the listing were turned down: every revalidation would carry every image again.

**Caching is the HTTP kind, and private.** The listing and the images carry a weak `ETag`, and a
request that sends it back is a 304 (`CacheValidation`). Every directive is `private`, because a
tunnel can put a shared cache in front of this server. Signed, credential-free image links were
turned down: the client downloads through its HTTP client and caches the file, which needs no
link that works without a login, and every such link is a credential that leaks with the URL.
The credential belongs in the `Authorization` header rather than the query, which this server
already accepts; a query string is what tunnels and proxies log.

**Deleting goes through `stickersd`, inside Messages, and is confirmed by reading back.** The
store is the daemon's, it mirrors the saved shelf to iCloud, and it removes rows only for a
process with the private stickers entitlement. So the delete is a helper call to the daemon's
own removal, never a write to the SQLite file: a write the daemon did not make would not be
mirrored, and the file is opened read-only here by construction. Every row of the Genmoji goes,
because a recent copy left behind keeps it in the picker. The route answers only once the store
no longer lists it, since the daemon's reply says it accepted the removal, not that a reader
sees it.

## An attachment's metadata describes the bytes the download serves

`GET /attachment/:guid/download` converts what most clients cannot open, and the attachment
object a client receives beforehand said `image/heic` while the download handed it a JPEG.
Clients branch on that string: one that reads `image/hei…` runs its own HEIC decoder on the
file it was given and logs a failure. The reference did not have this problem, because its
serializer converts and then reads `mimeType` and `transferName` off the entity the conversion
has just rewritten: a HEIC on disk is `image/jpeg` named `X.heic.jpeg` on the wire. The comment on
`AttachmentSerializerConfig.convert` said the opposite, from reading the output block without
the mutation above it, and `convertAttachments` sat in `knowinglyInert` on that reading.

**`AttachmentDelivery` is the one decision, and both sides ask it.** `AttachmentMetadataReader`
makes it once per attachment, from the file, and caches it with the Live Photo and dimension
reads it already does; the serializer reports it as `mimeType` and `transferName` (under
`convertAttachments`, which now does what the reference's does), and the download performs
the same value and names the file by the same spelling. A file that is not on disk is reported
as stored, because the reference converts only a file it finds and a client told JPEG for bytes
that are not there yet would ask for a JPEG the download cannot make. `uti` is never rewritten,
there or here.

**The format is decided by what is in the file, never by the row.** `image/heic` is a photo and also
a sticker; `image/heic-sequence` is an animated sticker. The reference wrote all three to JPEG, and
so did this: a sticker landed on a black square because JPEG has no alpha, and a 45-frame animation
became its first frame, silently, because ImageIO decodes frame 0 of a sequence without complaint. A
source with frames becomes an animated GIF (every frame, its own timing, looping forever: Messages
loops stickers, and the HEICS it writes says 1), a source with alpha becomes PNG, and a photo stays
JPEG. A resize keeps the format the client was told. Measured 2026-11-04: an animated sticker is
many times larger as a GIF than as HEICS, so an animation with no requested size is capped at 512 on
its longest edge, which the clients' 100-point sticker never exceeds.

**JPEG stays the default for photos.** Two real iPhone photos measured six to nine times
larger as PNG, ten to fifteen times slower to encode, and the clients' PNG decoder has no
scaled path, so a 12 MP PNG inflates to 48 MB on every draw where a JPEG decodes at an eighth.
PNG wins only alpha, and a camera photo has none.

The reference's `sips` output (a still of frame 0) and its resize path (every resize is a PNG)
were read for this; GIF is the only animated format ImageIO writes that the clients play, since
there is no WebP encoder and the clients draw frame 0 of an APNG.

## An attachment is found by either of its GUIDs, and its renaming is not announced

Messages renames an attachment after the send. A sent sticker's row is created under a fresh UUID,
which is the `guid` clients receive in `new-message` and in the send's reply; later Messages
rewrites `guid` to `at_<n>_<message guid>` and keeps the first value in `original_guid`. Many
attachment rows carry an `original_guid` that differs from `guid`, every outgoing sticker looked at
among them, and incoming rows as well as outgoing; the rest were written under an `at_` GUID from
the start. Four sends through the Private API the same day (a plain image, a placed sticker, a
tapback sticker and a four-part message carrying two images) were each delivered, and the first
read, with their UUIDs intact for the twenty minutes they were watched, so the rename is neither
immediate nor something every send goes through. The index in `at_<n>_` is the attachment's part
index: a photo under a line of text is `at_1_`, and a message of six images runs `at_0_` to `at_5_`.
The rename reaches the attributed body too: on a renamed row the file-transfer attribute of the
attachment's part names the `at_` form, not the UUID, so a client matching parts to attachments by
that attribute sees both sides change together.

`AttachmentReads.attachment(guid:)` matched `guid` alone, so a client holding the first GUID
was answered 404 once the rename landed, with no event to tell it why. The reference resolves
`GET /attachment/:guid` and the routes under it by `guid` or `original_guid`, each as a
suffix match, and when the request is longer than a UUID tries its last 36 characters as
well. The lookup now does the same, exact match first because that is the indexed path and
the suffix forms are a table scan each; `AttachmentLookupTests` pins every form. This is a v1
regression repaired rather than an addition: a lookup stricter than the reference is the one
way a lookup breaks a shipped client.

**No event announces the rename.** The change detector fingerprints message columns, an
attachment's `guid` is not among them, and nothing on a renamed row says when it was renamed,
so detecting one would mean joining `attachment` into every poll of the window. Not done, and
recorded in [rejected.md](../rejected.md), because nothing a client does breaks without it:
either GUID resolves, every serialized attachment carries `originalGuid` beside `guid`, and
an `updated-message` for the message (delivered, read) carries the current `guid` when the
rename came first. A client that keys its attachments by `originalGuid ?? guid` is unaffected
by the rename altogether. Reopen if a client shows a case the lookup does not cover.

## A group chat's icon is an attachment, not a file named after the chat

`GET /chat/:guid/icon` returned 404 for every chat on a macOS 26 host, including the six that
have a photo. It probed `~/Library/Messages/Attachments/GroupPhotoImage/<group_id>` for a file
named after the chat's `group_id`. That directory does not exist, and no evidence has been
found that Messages has ever used that layout on any release.

**What Apple does**, and what the reference has always read: the icon is an ORDINARY
ATTACHMENT in the sharded tree, carried on an `item_type = 3` group-action message under a
`transfer_name` of `GroupPhotoImage`, and the chat row points at it — `chat.properties` is a
binary plist whose `groupPhotoGuid` names the `attachment.guid`. Measured on a live database:
`groupPhotoGuid` and the attachment GUID matched exactly, and serving the resolved path
returned the 691,546-byte PNG the chat actually shows.

`chat.properties` is a **blob column on the chat row**, not a `chat_properties` table. That
mistake cost an hour: the table does not exist on macOS 26, which briefly looked like evidence
that the reference was broken here too. It is not — the reference works on Tahoe and this
server did not.

**The old unit test passed the entire time.** It created the directory in `tmp`, wrote a file
named after a fake group id, and asserted the probe found it — code and test agreeing about a
world neither had checked. The replacement drives a real `chat.db` through the real repository,
because that is the only assertion that could have caught this. Its first draft then made the
same class of mistake in miniature: it inserted its own chat row, the row did not resolve, and
three of four negative tests passed on `Chat does not exist!` — the right answer for the wrong
reason. They now assert the ICON refusal specifically.

The former GroupIconStore is deleted rather than kept as a fallback. A fallback that has never been
observed to fire is not defense in depth, it is a second thing to keep working and a third
place for a reader to look.

**Content type is unchanged and that is correct.** The reference's `getMimeType()` falls back
to `application/octet-stream` itself — `mime_type` is null, `user_info` carries no `mime-type`,
and the path has no extension for `mime.lookup` — so the route's `?? "image/jfif"` never fires.
Checked before "fixing" a divergence that was not one.

## Uploads are written to disk as they arrive

The six routes that take a file (`body: .file` in the route table) do not collect their body.
A multipart form on one is read a network buffer at a time: each file part is written to a
file in the uploads directory, the text fields are kept in memory, and the handler moves the
file into the upload store. `UploadReceiver` is the writer, `MultipartStreamReader` finds the
parts.

**The ceiling for an upload is 1 GiB, and it is the reference's.** The reference limits a JSON
or text body to 100 MB and an uploaded file to 1 GiB. Collecting every body under one 100 MB
ceiling was therefore stricter than the reference on exactly the routes that carry files: a
client that sent a 300 MB video in one request was answered 413 by this server and 200 by that
one. Raising a collected ceiling to match would have meant holding a gigabyte in memory per
request, so the ceiling moved only once the body stopped being collected. JSON bodies keep
100 MB, and so do the text fields of an upload.

**Nothing new is exposed by it.** The chunked route already accepts 1 GiB per transfer, a
caller is authenticated before a byte of the body is read, and the uploads directory is swept
to a budget. What remains is that uploads in flight together can exceed that budget until the
sweep runs, which was true of chunked transfers already.

**A file belongs to the request that sent it.** The form's fields can follow the file, so a
request that validation refuses has already written its file. Every way out of `dispatch`
deletes what the handler did not move, and a receive that throws deletes its own files first.
`UploadStreamingTests` reads the directory after a refusal, a 413 and an unauthenticated
request.

**The reader is ours, and it is small.** The delimiter can straddle two buffers, and the rule
that makes that safe is to hold back the last `delimiter.count - 1` bytes until more arrive,
so nothing is ever decided on a partial match. Part headers go through the same
`PartHeaders` the buffered parser uses. The two are held together by a test that feeds one
body through both, split at every offset. A library was the first choice and was turned down:
MultipartKit 4.7.1, the newest stable release, traps on a byte above 127 where a part's
header name is expected, which is a crash any authenticated caller can cause, and its 5.x
line is a pre-release.

**A form that cannot be read is still the handler's to refuse.** The receiver carries the
failure on the request rather than throwing it, so validation runs first and the handler
reports it, which is the order and the wording a collected body gets.

## A file that arrived with its send is deleted when the send ends (2026-12-12)

**The file a form carries on `message/attachment` or the sticker send, and the file a
chunked transfer is joined into, is deleted from the upload store as soon as its send ends,
sent or failed. A file `POST /attachment/upload` staged is kept for the age sweep.** Keeping
every sent file for a day was a second copy of each one on the old Macs this project targets.

It is safe because Messages never reads our copy. Every send first copies the file into Messages'
own container (`AttachmentStaging`), since a sandboxed Messages cannot read outside it, and Messages
then keeps its own copy under `~/Library/Messages/Attachments`, which is the path `chat.db` records.
Checked on 2026-12-12 over the outgoing attachments of a live database: none that was delivered
points at our store or our staging directory, none shares an inode with a file of ours, and the rows
that do point at the path they were handed are all failed sends (error 34 or 25). A live attachment
send then showed three separate files with the same bytes, and Messages' copy still downloaded
through the API after both of ours were deleted.

Failure deletes too: nothing can name a form's file again, a retry uploads it afresh, and a
failed chunked send keeps its slices (not the joined file), so the final request can still
be retried. A staged upload is different. The client holds its path and may send it again,
as the reference allows (it never deletes one), and `UploadStore.renamed(_:to:)` exists so
one upload can be sent under two names, so those stay until `maximumAge`.

