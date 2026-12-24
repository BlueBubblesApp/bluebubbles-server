//  ReadHandlers
//  Controllers for everything that reads chat.db. The contact reads are `ContactHandlers`.
//
//  Thin by design: each one parses its request, calls the interfaces layer, and returns.
//  Anything that looks like a decision belongs one level down, where the SwiftUI app and the
//  socket handlers can reach it too. See `docs/agents/api.md`.

import BBCore
import BBHTTPAPI
import BBIMessageModel
import BBInterfaces
import BBRouteContract
import BBSerialization
import Foundation

package enum ReadHandlers {

  package static func register(
    into registry: inout HandlerRegistry,
    context: some InterfaceProviding
  ) {
    registerMessage(into: &registry, context: context)
    registerChat(into: &registry, context: context)
    registerHandle(into: &registry, context: context)
    registerAttachment(into: &registry, context: context)
  }

  // MARK: - Message

  private static func registerMessage(
    into registry: inout HandlerRegistry,
    context: some InterfaceProviding
  ) {
    registry.register(.messageQuery, reading: context) { request, interfaces in
      // A `where` this server cannot apply is a 400 naming the statement, and an unknown
      // `chatGuid` is answered before any query; both are `MessageReader`'s.
      let query = try MessageReader.Query(v1: try request.values())
      switch try await interfaces.message.listing(query) {
      case .unknownChat(let guid):
        // A 200 with `data: []`, the sentence and no metadata: the reference's answer.
        return .data(.array([]), message: MessageReader.unknownChatSentence(guid))
      case .page(let messages, let total):
        return .page(
          interfaces.message.serialize(messages, query: query), query.page, total: total)
      }
    }

    registry.register(.messageFind, reading: context) { request, interfaces in
      let guid = try request.require(MessageFindInput.guid)
      // Every relation `/message/query` reads from `with`, through the same mapping.
      let query = MessageReader.Query(
        find: RequestedRelations(commaSeparated: try request.read(MessageFindInput.with)))
      guard let message = try await interfaces.message.find(guid: guid, query: query) else {
        throw NotFound(ReferenceMessages.messageNotFound)
      }
      return .data(interfaces.message.serialize(message, query: query))
    }

    // THE SAME FIVE PARAMETERS ON ALL THREE COUNTS, because the reference accepts the same
    // five on `message/count`, `message/count/me` and `message/count/updated`. Reading one
    // on one route and dropping it on the others makes "how many have I sent IN THIS CHAT"
    // answer for every chat.
    for (id, options, fields): (HandlerID, (fromMe: Bool, updated: Bool), CountFields) in [
      (
        .messageCount, (false, false),
        CountFields(
          chatGuid: MessageCountInput.chatGuid, after: MessageCountInput.after,
          before: MessageCountInput.before, minRowId: MessageCountInput.minRowId,
          maxRowId: MessageCountInput.maxRowId)
      ),
      (
        .messageSentCount, (true, false),
        CountFields(
          chatGuid: MessageSentCountInput.chatGuid, after: MessageSentCountInput.after,
          before: MessageSentCountInput.before, minRowId: MessageSentCountInput.minRowId,
          maxRowId: MessageSentCountInput.maxRowId)
      ),
      (
        .messageCountUpdated, (false, true),
        CountFields(
          chatGuid: MessageCountUpdatedInput.chatGuid, after: MessageCountUpdatedInput.after,
          before: MessageCountUpdatedInput.before, minRowId: MessageCountUpdatedInput.minRowId,
          maxRowId: MessageCountUpdatedInput.maxRowId)
      ),
    ] {
      registry.register(id, reading: context) { request, interfaces in
        // `after` is REQUIRED on `count/updated` and optional on the other two, which is
        // the reference's rule and not ours: `messageValidator` declares
        // `after: "required|numeric|min:0"` for that route alone. Recorded as a 400 in
        // `get_api_v1_message_count_updated-5baa61-400.json`, which is what caught an
        // attempt to "fix" this into accepting an absent `after`.
        //
        // NOT a repeat of the validation stage, which has already refused an absent one.
        // A value `numeric` passes can still be no instant (`Infinity`, `0b101`, a value
        // padded with a newline), and without this the route would count every updated row
        // with no lower bound. `RequestValidationTests` holds that such values exist.
        if options.updated, try request.read(fields.after) == nil {
          throw BadRequest("The after field is required.")
        }
        let total = try await interfaces.message.count(
          MessageReader.CountQuery(
            chatGUID: try request.read(fields.chatGuid),
            after: try request.read(fields.after),
            before: try request.read(fields.before),
            dateField: options.updated ? .updated : .created,
            onlyFromMe: options.fromMe,
            // Inclusive, as the reference's are.
            minRowID: try request.read(fields.minRowId).map(Int64.init),
            maxRowID: try request.read(fields.maxRowId).map(Int64.init)
          ))
        return .data(.object(["total": .int(total)]))
      }
    }
  }

  /// The five filters one count route declares, so the three can share one body while each
  /// reads through its own declaration.
  private struct CountFields: Sendable {
    let chatGuid: InputField<String>
    let after: InputField<Date>
    let before: InputField<Date>
    let minRowId: InputField<Int>
    let maxRowId: InputField<Int>
  }

  // MARK: - Chat

  private static func registerChat(
    into registry: inout HandlerRegistry,
    context: some InterfaceProviding
  ) {
    registry.register(.chatQuery, reading: context) { request, interfaces in
      let values = try request.values()
      let query = try ChatInterface.Query.parse(values.raw)
      let listing = try await interfaces.chat.listing(query)
      return .page(interfaces.chat.serialize(listing.chats), query.page, total: listing.total)
    }

    registry.register(.chatFind, reading: context) { request, interfaces in
      let guid = try request.requirePathParameter("guid")
      // Participants only when ASKED for, which is the opposite of `chat/query`'s
      // default and is the reference's behavior on both: `GET /chat/:guid` includes them
      // only when `with` names `participants`, while `POST /chat/query` includes them
      // whatever `with` says. Measured: the reference answers `participants: []` here
      // without `with` and a populated array on `chat/query`.
      let relations = RequestedRelations(commaSeparated: try request.read(ChatFindInput.with))
      let query = ChatInterface.Query(
        withParticipants: relations.wants("participant"),
        withLastMessage: relations.wants("lastmessage")
      )
      guard let chat = try await interfaces.chat.find(guid: guid, query: query) else {
        throw NotFound(ReferenceMessages.chatNotFound)
      }
      return .data(interfaces.chat.serialize(chat))
    }

    registry.register(.chatCount, reading: context) { request, interfaces in
      // Absent means true, matching `withArchived`'s default. The truthy reading answers
      // nil for an absent parameter, so the default is this route's to give.
      let includeArchived = try request.read(ChatCountInput.includeArchived) ?? true
      return .data(
        ChatInterface.serialize(
          try await interfaces.chat.countByService(
            archived: ArchivedChats(including: includeArchived))))
    }

    registry.register(.chatMessages, reading: context) { request, interfaces in
      let guid = try request.requirePathParameter("guid")
      let with = try request.read(ChatMessagesInput.with)
      let relations = RequestedRelations(commaSeparated: with)
      var query = MessageReader.Query(
        limit: try request.read(ChatMessagesInput.limit) ?? 100,
        offset: try request.read(ChatMessagesInput.offset) ?? 0,
        ascending: (try request.read(ChatMessagesInput.sort) ?? "DESC").uppercased() == "ASC",
        after: try request.read(ChatMessagesInput.after),
        before: try request.read(ChatMessagesInput.before),
        // Ours: which date the window brackets. Absent is the reference's `date`.
        dateField: try MessageReader.Query.dateField(
          named: try request.read(ChatMessagesInput.dateField)),
        // The chat the messages came from is included by default. A client reading
        // this route builds a conversation view from it, and the reference sends it;
        // measured, `data[0].chats` has one entry there and had none here.
        withChats: with == nil || relations.chats,
        withAttachments: with == nil || relations.attachments,
        withHandle: true,
        // THE THREE BLOB COLUMNS, which this route parsed from `with` and this one did not.
        //
        // The reference spells them with a `message.` prefix here
        // (`message.attributedbody`) and without one on `/message/query` (`attributedbody`),
        // which is why `wants` is given both:
        // it matches on a contained substring, so the prefixed spelling a client sends
        // satisfies the bare name too.
        //
        // The app's FULL SYNC pulls every conversation through this route asking for all
        // three (`attachments,handle,message.attributedBody,
        // message.messageSummaryInfo,message.payloadData`). Dropping them meant a full sync
        // imported no edits, no unsends, no rich-link payloads, and no attributed body —
        // so no mentions, no styling and no part splits. The text survived only because
        // `universalText()` decodes the body server-side to fill `text`.
        withAttributedBody: relations.attributedBody,
        withMessageSummaryInfo: relations.messageSummaryInfo,
        withPayloadData: relations.payloadData,
        withAppPayload: relations.appPayload
      )
      query.chatGUID = guid
      let messages = try await interfaces.chat.messages(chatGUID: guid, query: query)
      // A client paging through a conversation needs the total to page against, and the
      // CLAMPED window, which is what it was actually given; see `Page`. The total is the
      // same query as the rows, `after` and `before` included: counting the chat alone
      // told an incremental sync the size of the whole conversation.
      return .page(
        interfaces.message.serialize(messages, query: query), query.page,
        total: try await interfaces.message.total(query))
    }
  }

  // MARK: - Handle

  private static func registerHandle(
    into registry: inout HandlerRegistry,
    context: some InterfaceProviding
  ) {
    registry.register(.handleQuery, reading: context) { request, interfaces in
      let values = try request.values()
      // Folded into the range the interface will run with, so the metadata reports the page
      // that was served rather than the one that was asked for. 100 when absent, which is
      // the reference's `Number.parseInt(body?.limit ?? 100, 10)`; this route's default is
      // not the chat listing's 1000.
      let page = HandleInterface.clampedPage(
        limit: try values.read(HandleQueryInput.limit) ?? 100,
        offset: try values.read(HandleQueryInput.offset) ?? 0
      )
      // `address` and `with` are read from the BODY, which is where the reference reads
      // them and where the Flutter client sends them (its handle API posts
      // `{with, address, offset, limit}`). Both were dropped: an app asking for one
      // correspondent's handle and its chats received an unfiltered page of a thousand
      // handles with no chats on any of them.
      let address = try values.read(HandleQueryInput.address)
      let handles = try await interfaces.handle.query(
        limit: page.limit, offset: page.offset, address: address,
        chats: HandleChats(
          requested: RequestedRelations(try values.read(HandleQueryInput.with)).chats))
      return .page(
        handles.map(interfaces.handle.serialize), page,
        // Counted under the SAME filter as the page, for the reason `/message/query`'s
        // total is: a client pages against this number.
        total: try await interfaces.handle.count(address: address))
    }

    registry.register(.handleCount, reading: context) { _, interfaces in
      return .data(.object(["total": .int(try await interfaces.handle.count())]))
    }

    registry.register(.handleFind, reading: context) { request, interfaces in
      // The path parameter is named `guid` in the route table, but a handle has no
      // GUID; the value is the address. Kept as-is because the route template is part
      // of the compatibility contract.
      let address = try request.require(HandleFindInput.guid)
      let relations = RequestedRelations(commaSeparated: try request.read(HandleFindInput.with))
      guard
        let handle = try await interfaces.handle.find(
          address: address, chats: HandleChats(requested: relations.wants("chat"))
        )
      else {
        throw NotFound(ReferenceMessages.handleNotFound)
      }
      return .data(interfaces.handle.serialize(handle))
    }

    registry.register(.handleIMessageAvailability, reading: context) { request, interfaces in
      let address = try request.require(HandleIMessageAvailabilityInput.address)
      let available = try await interfaces.handle.availability(
        address: address, service: .iMessage
      )
      return .data(.object(["available": .bool(available)]))
    }

    registry.register(.handleFaceTimeAvailability, reading: context) { request, interfaces in
      let address = try request.require(HandleFaceTimeAvailabilityInput.address)
      let available = try await interfaces.handle.availability(
        address: address, service: .faceTime
      )
      return .data(.object(["available": .bool(available)]))
    }

    registry.register(.handleFocusStatus, reading: context) { request, interfaces in
      let address = try request.require(HandleFocusStatusInput.guid)
      let status = try await interfaces.handle.focusStatus(address: address)
      return .data(.object(["status": .string(status)]))
    }
  }

  // MARK: - Attachment

  private static func registerAttachment(
    into registry: inout HandlerRegistry,
    context: some InterfaceProviding
  ) {
    registry.register(.attachmentCount, reading: context) { _, interfaces in
      return .data(.object(["total": .int(try await interfaces.attachment.count())]))
    }

    registry.register(.attachmentFind, reading: context) { request, interfaces in
      let guid = try request.require(AttachmentFindInput.guid)
      guard let attachment = try await interfaces.attachment.find(guid: guid) else {
        throw NotFound(ReferenceMessages.attachmentNotFound)
      }
      return .data(await interfaces.attachment.serialize(attachment))
    }

    // Streamed from disk rather than buffered: a 500 MB video must not enter the heap.
    // Converted first, unless `original=true`; see `AttachmentInterface.download`.
    registry.register(.attachmentDownload, reading: context) { request, interfaces in
      let guid = try request.requirePathParameter("guid")
      let served = try await interfaces.attachment.download(guid: guid) {
        // Validated the way the reference validates this route: `quality` in
        // good/better/best, `width` and `height` numeric and at least 1. Both rejections
        // are 400s the reference already returns. Left un-validated, `?quality=inf`
        // trapped the process. Read in this order, `original` last.
        let quality = try request.read(AttachmentDownloadInput.quality).flatMap(
          AttachmentInterface.DownloadOptions.Quality.init(rawValue:))
        let width = try request.read(AttachmentDownloadInput.width)
        let height = try request.read(AttachmentDownloadInput.height)
        return AttachmentInterface.DownloadOptions(
          original: try request.read(AttachmentDownloadInput.original) ?? false,
          quality: quality, width: width, height: height)
      }
      return .file(path: served.path, filename: served.filename, contentType: served.contentType)
    }

    registry.register(.attachmentBlurhash, reading: context) { request, interfaces in
      let guid = try request.requirePathParameter("guid")
      // `width` and `height` are the reference's parameters; `componentX`/`componentY` are
      // ours, an additive extra the reference's route does not read, with its defaults
      // (3, 3): the component counts are encoded in the hash itself, so a different default
      // would answer the identical request with a different string. `quality` is declared
      // inert (`AttachmentBlurhashInput.quality`): validated, and changes nothing here.
      let requestedEdge = [
        try request.read(AttachmentBlurhashInput.width),
        try request.read(AttachmentBlurhashInput.height),
      ]
      .compactMap { $0 }.filter { $0 > 0 }.max()
      let hash = try await interfaces.attachment.blurhash(
        guid: guid,
        components: (
          try request.read(AttachmentBlurhashInput.componentX) ?? 3,
          try request.read(AttachmentBlurhashInput.componentY) ?? 3
        ),
        maximumEdge: requestedEdge
      )
      return .data(.string(hash))
    }
  }
}
