import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Live chat with a CNCT inbox, as a visitor.
///
/// **Headless on purpose.** There is no view in here, not one, and that is the reason to reach for
/// this rather than an embedded web view: a business building their own app has a design system
/// already, and shipping them a bubble to restyle answers a question they did not ask. This ships
/// state and events; the interface is yours.
///
/// Three properties are load-bearing and you get them without having to know:
///
/// **A reconnect reloads.** The platform's fan-out replays nothing after a drop — deliberately — so
/// this client refetches the whole transcript on every reconnect rather than splicing a gap it
/// cannot measure. A UI that renders ``state`` is always rendering the truth.
///
/// **A send is idempotent.** Every message carries a `clientKey` that is unique per conversation on
/// the server, so a frame replayed across a reconnect returns the row it already wrote instead of
/// writing a second one. That is what makes ``send(_:clientKey:)`` safe to reject on a timeout and
/// ``retry(_:)`` safe to call.
///
/// **It degrades rather than breaks.** The server announces what it accepts on the handshake. Sends
/// go over the socket where that is offered and fall back to HTTP where it is not — which covers
/// both an older server and the ordinary case of the socket being between connections.
///
/// **Nothing typed after a close is lost.** The server refuses to write into a conversation that has
/// ended. A message sent then starts a new one for the same visitor and goes there.
///
/// It is an actor, so it is safe to call from anywhere. ``state``, ``states`` and ``events`` need no
/// `await`, so a view can read and subscribe synchronously.
///
/// ```swift
/// let chat = CnctChatClient(
///   config: CnctConfig(), // https://app.doo.ooo
///   credentials: try CnctChatPublicKey("the-inbox-public-key")
/// )
/// Task { for await state in chat.states { render(state) } }
/// let inbox = try await chat.boot()
/// if inbox.isActive {
///   try await chat.start(displayName: "Layla")
///   try await chat.send("Do you open on Fridays?")
/// }
/// ```
public actor CnctChatClient {
  private let config: CnctConfig
  private let publicKey: String
  /// The public key's redacted form. The client describes itself with this and the state, never
  /// with its stored properties — one of them is the visitor's session token.
  private let redacted: String
  private let store: any CnctTokenStore
  private let storageKey: String
  private let transport: CnctTransport
  private let socketFactory: CnctSocketFactory

  private let stateBroadcast = CnctBroadcast(replaying: CnctChatState())
  private let eventBroadcast = CnctBroadcast<CnctChatEvent>()

  /// Frame id → the sends waiting for its `ack`. More than one when a retry is pressed while the
  /// first attempt is still in flight; one ack answers both.
  private var awaiting: [String: [CheckedContinuation<CnctChatMessage, any Error>]] = [:]
  private var awaitingTimers: [String: Task<Void, Never>] = [:]
  /// What they sent, in order, for a socket that has to be sent it again.
  private var awaitingFrames: [(id: String, frame: CnctJSON)] = []

  private var current = CnctChatState()
  private var token: String?
  private var tokenLoaded = false
  private var socket: (any CnctSocket)?
  /// Bumped whenever a socket is opened or torn down, so a frame from a socket this client has
  /// already let go of is recognised and ignored.
  private var socketGeneration = 0
  private var readerTask: Task<Void, Never>?
  private var reconnectTask: Task<Void, Never>?
  private var keepAliveTask: Task<Void, Never>?
  /// Runs while the server owes this socket an answer: to the handshake, or to a ping.
  private var answerTask: Task<Void, Never>?
  /// From a socket that took sends going quiet to the next one signing in. What is sent waits for it.
  private var replacing = false
  /// When this socket last said anything, or was opened.
  private var heardAt = Date.distantPast
  private let patience: CnctPatience
  private var typingClearTask: Task<Void, Never>?
  private var lastTypingSentAt: Date?
  private var reconnectAttempt = 0
  private var socketSendSupported = false
  private var closedByUs = false
  /// The conversation the visitor ended themselves, by its ``chapter``.
  private var left: Int?
  private var disposed = false
  /// The start in flight, shared by everything that needs a session at once — a message and a file
  /// picked in the same moment start one conversation, not two.
  private var starting: Task<Void, any Error>?
  /// The `replyId` each unsent message carries, so a retry sends the same choice again.
  private var replyIds: [String: String] = [:]
  /// Counts conversations, so a send can tell whether another has already begun the next one.
  private var chapter = 0
  /// The newest conversation announced as having begun because something was sent to it.
  private var announced = 0
  /// The conversation last known to be open, until its end has been announced. A session read back is
  /// compared with it, so a close nobody here heard is still said, whatever happened to state since.
  private var open: String?
  /// Counts the server's own announcements about the conversation, so an answer that took longer to
  /// arrive can tell it has been overtaken.
  private var heard = 0

  /// The newest value announced for each field of the conversation, and the count of ``heard`` it came with.
  private var news: [String: (heard: Int, value: CnctJSON)] = [:]
  /// Which conversation each file was uploaded to. It can go with a message there and nowhere else.
  private var uploadedTo: [String: String] = [:]
  /// Per conversation, the newest reply already reported as read — so each is reported once.
  private var reportedRead: [String: String] = [:]
  /// Attachment bytes by id, fetched or sent from this device. A thread is redrawn whenever anything
  /// moves, and without this every photo in it would be downloaded again each time.
  private var attachmentCache: [String: Data] = [:]
  private var attachmentCacheOrder: [String] = []
  private var attachmentCacheBytes = 0
  private static let attachmentCacheLimit = 64 * 1024 * 1024

  /// - Parameters:
  ///   - tokenStore: Where the visitor's session token is kept between launches. The default keeps
  ///     it in memory, which means a returning customer arrives as a stranger — pass a
  ///     `CnctKeychainTokenStore` in an app.
  ///   - storageKey: The key the token is stored under. Defaults to one per inbox.
  ///   - transport: Defaults to one on `URLSession.shared` for `config`.
  ///   - socketFactory: Defaults to ``CnctURLSessionSocket``. Swappable so tests can drive a fake one
  ///     without a server.
  public init(
    config: CnctConfig,
    credentials: CnctChatPublicKey,
    tokenStore: (any CnctTokenStore)? = nil,
    storageKey: String? = nil,
    transport: CnctTransport? = nil,
    socketFactory: CnctSocketFactory? = nil
  ) {
    self.init(
      config: config, credentials: credentials, tokenStore: tokenStore, storageKey: storageKey,
      transport: transport, socketFactory: socketFactory, patience: CnctPatience())
  }

  init(
    config: CnctConfig,
    credentials: CnctChatPublicKey,
    tokenStore: (any CnctTokenStore)? = nil,
    storageKey: String? = nil,
    transport: CnctTransport? = nil,
    socketFactory: CnctSocketFactory? = nil,
    patience: CnctPatience
  ) {
    self.patience = patience
    self.config = config
    self.publicKey = credentials.publicKey
    self.redacted = credentials.redacted
    self.store = tokenStore ?? CnctMemoryTokenStore()
    self.storageKey = storageKey ?? "cnct_chat_\(credentials.publicKey)"
    self.transport = transport ?? CnctTransport(config: config)
    self.socketFactory = socketFactory ?? { request in CnctURLSessionSocket(request: request) }
  }

  deinit {
    readerTask?.cancel()
    reconnectTask?.cancel()
    keepAliveTask?.cancel()
    answerTask?.cancel()
    typingClearTask?.cancel()
    for timer in awaitingTimers.values { timer.cancel() }
    socket?.close(code: 1000, reason: "Client closed")
    stateBroadcast.finish()
    eventBroadcast.finish()
  }

  /// The current snapshot. Never half-applied.
  public nonisolated var state: CnctChatState { stateBroadcast.latest ?? CnctChatState() }

  /// Every state change, starting with the current snapshot. Each access is a new stream of its
  /// own: subscribe from as many views as you like. Ends after ``dispose()``.
  ///
  /// The current snapshot comes first because an `AsyncStream` has nothing like a Flutter
  /// `StreamBuilder`'s `initialData`, and reading ``state`` and then subscribing would leave a gap
  /// between the two for a change to fall into.
  public nonisolated var states: AsyncStream<CnctChatState> { stateBroadcast.stream() }

  /// Things that happened, for the parts of a UI that act rather than render. Only what happens
  /// after you subscribe; each access is a new stream of its own. Ends after ``dispose()``.
  public nonisolated var events: AsyncStream<CnctChatEvent> { eventBroadcast.stream() }

  /// True when a session token is held — the visitor has been here before and ``resume()`` will
  /// work.
  public var hasSession: Bool { token != nil }

  // MARK: - The front door

  /// What this inbox says before anybody has typed: the greeting, whether it is switched on, and
  /// whether it wants a phone number first.
  ///
  /// Readable without a session, and worth calling before you draw anything — an inbox with
  /// ``CnctChatInbox/isActive`` false will refuse a session, and saying so up front is better than
  /// letting somebody type into a composer that cannot deliver.
  @discardableResult
  public func boot() async throws -> CnctChatInbox {
    let json = try await transport.get("/api/chat/public/\(CnctConfig.pathSegment(publicKey))")
    let inbox = CnctChatInbox(json: .object(try json.requireObject()))
    var next = current
    next.inbox = inbox
    next.error = nil
    patch(next)
    return inbox
  }

  /// Begin, or come back as the same person.
  ///
  /// Sending a stored token reuses that visitor rather than minting a stranger, so somebody who
  /// chatted last week is still attached to the contact record the business has for them.
  ///
  /// Pass `phone` whenever you know it. A visitor is anonymous until they volunteer a number: if
  /// your app has already signed this person in, passing the number you hold is the difference
  /// between a thread that joins their history and one that starts a second record for them.
  public func start(displayName: String? = nil, phone: String? = nil) async throws {
    try await loadToken()
    let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
    let number = phone?.trimmingCharacters(in: .whitespacesAndNewlines)
    let body: [String: CnctJSON?] = [
      "displayName": name.flatMap { $0.isEmpty ? nil : .string($0) },
      "phone": number.flatMap { $0.isEmpty ? nil : .string($0) },
      // The visitor's own clock, so the team's "back at nine" and the business's hours are said in
      // it rather than in the server's.
      "timezone": .string(Self.timeZone),
    ]
    let json = try await transport.post(
      "/api/chat/public/\(CnctConfig.pathSegment(publicKey))/session",
      body: .object(body.compacted()),
      headers: tokenHeader()
    )
    let data = try json.requireObject()
    // After a closed conversation this is a new one, for the same visitor.
    let fresh = hasEnded
    let id = data["conversation"]?["id"]?.stringValue
    let replaced = Self.differ(open, id)
    if fresh || id != current.conversation?.id { chapter += 1 }
    // The old socket was subscribed to the old conversation.
    if fresh || replaced { teardownSocket(Self.conversationOver) }
    if fresh {
      var next = current
      next.status = .idle
      next.theyAreTyping = false
      // The old transcript stays behind. What the server never got comes along: still on its way, or
      // failed, whose retry is the only way back for the words somebody typed.
      next.messages = current.messages.filter { $0.pending || $0.failed }
      next.conversation = nil
      current = next
    }
    await adoptSession(data)
    if replaced { announceTheNext(after: true) }
    connect()
  }

  /// Pick up where a restart left off. Answers false when there is no session to pick up — which is
  /// not an error, just a first-time visitor.
  ///
  /// A refused token is cleared here rather than thrown: the visitor's thirty days ran out or the
  /// business closed the conversation, and neither is something an app can act on beyond going back
  /// to its pre-chat screen.
  @discardableResult
  public func resume() async throws -> Bool {
    // First, because the read may go over a connection that died with the socket, and wait on it.
    doubtTheLine()
    guard try await readBack() else { return false }
    if !hasEnded { connect() }
    return true
  }

  /// The session as the server has it, into the state. False when there is none, or its token is dead,
  /// and forgotten. `connected` is a socket that has just signed in, and so belongs to whatever this
  /// reads; any other belongs to the conversation that was here before.
  private func readBack(connected: Bool = false) async throws -> Bool {
    try await loadToken()
    guard token != nil else { return false }
    let reading = chapter
    let asked = token
    let since = heard
    let over = hasEnded
    do {
      let json = try await transport.get(
        "/api/chat/public/session", query: ["timezone": Self.timeZone], headers: tokenHeader())
      // A new conversation began while this was being read, or the visitor signed in. What it read is
      // about before.
      guard reading == chapter, asked == token else { return token != nil }
      let data = try json.requireObject()
      let known = open
      let last = known ?? current.conversation?.id
      // They wrote from another of their devices, and that began the next one.
      let replaced = Self.differ(last, data["conversation"]?["id"]?.stringValue)
      // It closed while this was being read, so an answer that still calls it open is the older word.
      if hasEnded, !over, !replaced { return true }
      await adoptSession(replaced ? data : withNews(data, since: since))
      let closed = current.conversation?.status == .closed
      if replaced { chapter += 1 }
      if closed || (replaced && !connected) { teardownSocket(Self.conversationOver) }
      if closed {
        closedByUs = true
        open = nil
      }
      if closed || current.status == .ended {
        var next = current
        next.status = closed ? .ended : .offline
        patch(next)
      }
      // It closed while nobody was connected to hear so. Said now, or an app that acts on `closed`
      // would leave the customer talking to somebody who has gone.
      if replaced, !closed {
        announceTheNext(after: known != nil)
      } else if closed, known != nil {
        emit(.closed)
      }
      return true
    } catch let error as CnctError where error.isUnauthenticated {
      // It is the token that went out with the request that is dead, which may not be the one held now.
      guard asked == token else { return token != nil }
      await forgetSession()
      return false
    }
  }

  /// A session read back, with what was announced of its conversation while it was being read.
  private func withNews(_ data: [String: CnctJSON], since: Int) -> [String: CnctJSON] {
    guard let conversation = data["conversation"]?.objectValue else { return data }
    let newer = news.filter { $0.value.heard > since }.mapValues(\.value)
    var data = data
    data["conversation"] = .object(conversation.merging(newer) { $1 })
    return data
  }

  /// Another conversation has taken the place of the one that was here. `closed` is for one this client
  /// had not yet said was over.
  private func announceTheNext(after closed: Bool) {
    announced = chapter
    if closed { emit(.closed) }
    if let conversation = current.conversation { emit(.conversationUpdated(conversation)) }
  }

  /// Two conversations, as far as their ids say. A server from before they had ids says nothing.
  private static func differ(_ one: String?, _ other: String?) -> Bool {
    guard let one, let other, !one.isEmpty, !other.isEmpty else { return false }
    return one != other
  }

  /// Make sure there is a conversation to write in, starting one if there is not.
  ///
  /// For an inbox that lets visitors type first: the conversation starts with their first message
  /// or their first file, whichever comes first, and the two share one start rather than racing to
  /// make two. A no-op while a live conversation is open.
  public func ensureSession(displayName: String? = nil, phone: String? = nil) async throws {
    if token != nil, let conversation = current.conversation, conversation.isLive,
      current.status != .idle, current.status != .ended
    {
      return
    }
    if let starting { return try await starting.value }
    let task = Task { try await self.start(displayName: displayName, phone: phone) }
    starting = task
    defer { starting = nil }
    try await task.value
  }

  /// Sign the visitor in as one of your app's users.
  ///
  /// The current session token goes with the call, so a chat this person started anonymously before
  /// signing in moves across to them. The token that comes back replaces it, in the store as well.
  /// If a conversation was open it is picked up again under the new token.
  ///
  /// Fails with ``CnctErrorCode/conflict`` (`409`) when the inbox has no identity secret set up, and
  /// ``CnctErrorCode/unauthenticated`` (`401`) when `userHash` did not verify. Neither touches the
  /// session this client already had, so an app can carry on with an anonymous chat.
  @discardableResult
  public func identify(_ identity: CnctChatIdentity) async throws -> CnctChatVisitor {
    try await loadToken()
    let json = try await transport.post(
      "/api/chat/public/\(CnctConfig.pathSegment(publicKey))/identify",
      body: identity.json,
      headers: tokenHeader()
    )
    let data = try json.requireObject()
    guard let token = data["token"]?.stringValue, !token.isEmpty else {
      throw CnctError("The server signed the visitor in without a session token.", code: .badResponse)
    }
    let visitor = data["visitor"].flatMap { $0.objectValue == nil ? nil : CnctChatVisitor(json: $0) }
    let hadConversation = current.conversation != nil || socket != nil

    teardownSocket()
    reportedRead = [:]
    self.token = token
    tokenLoaded = true
    do {
      try await store.write(storageKey, value: token)
    } catch {
      config.logger?(.warning, "Could not store the chat session token", error)
    }
    var next = CnctChatState(inbox: current.inbox, visitor: visitor ?? current.visitor)
    next.status = .idle
    patch(next)
    if hadConversation { _ = try? await resume() }
    return visitor ?? current.visitor ?? CnctChatVisitor(displayName: "")
  }

  // MARK: - Saying something

  /// Say something — words, files, or both. Answers once the server has it.
  ///
  /// The optimistic bubble goes into ``state`` immediately and is replaced in place when the real
  /// row arrives — matched on `clientKey`, which is also the frame id and also the server's
  /// idempotency key, so the three can never disagree about which message this is.
  ///
  /// On failure the bubble stays, marked ``CnctChatMessage/failed``, and the error is thrown. Do not
  /// clear it: the words somebody typed vanishing is worse than a retry button.
  ///
  /// - Parameters:
  ///   - attachments: Files already uploaded with ``upload(_:progress:)``. Up to ten.
  ///   - replyId: The ``CnctChatFlow/Choice/id`` of a flow choice the visitor tapped, with the
  ///     choice's title as `body`. The flow then follows the button exactly rather than reading the
  ///     title as typing.
  ///   - from: ``CnctChatAuthor/assistant`` marks a line of the app's own assistant, copied in so that
  ///     the team can read the whole exchange. It counts only on an inbox set up for one.
  ///
  /// **After the conversation has closed, a new one is started and the message goes there**, under the
  /// same `clientKey`. Where the refusal is how this client learns of the close,
  /// ``CnctChatEvent/closed`` is announced first. A message with files is the exception: they belong
  /// to the conversation they were uploaded to, so it fails with
  /// ``CnctErrorCode/conversationClosed`` and they have to be uploaded again.
  @discardableResult
  public func send(
    _ body: String = "",
    attachments: [CnctChatAttachment] = [],
    replyId: String? = nil,
    clientKey: String? = nil,
    from: CnctChatAuthor = .visitor
  ) async throws -> CnctChatMessage {
    try await loadToken()
    guard token != nil else {
      throw CnctError("Start a conversation first.", code: .noSession)
    }
    let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty || !attachments.isEmpty else {
      throw CnctError("Nothing to send.", code: .empty)
    }
    if text.utf16.count > Self.maxBody {
      throw CnctError("A message can be up to \(Self.maxBody) characters.", code: .tooLarge)
    }
    if attachments.count > CnctChatAttachments.maxFiles {
      throw CnctError("Up to \(CnctChatAttachments.maxFiles) files at a time.", code: .tooMany)
    }
    let key = clientKey ?? Self.uid()
    if let replyId { replyIds[key] = replyId }

    var next = current
    if let existing = next.messages.firstIndex(where: { $0.clientKey == key }) {
      next.messages[existing].pending = true
      next.messages[existing].failed = false
    } else {
      next.messages.append(
        .optimistic(
          clientKey: key, body: text, attachments: attachments, from: from == .assistant ? from : nil))
    }
    patch(next)

    // One body for both paths, because they are one endpoint behind two doors.
    var payload: [String: CnctJSON] = ["body": .string(text), "clientKey": .string(key)]
    if !attachments.isEmpty { payload["attachmentIds"] = .array(attachments.map { .string($0.id) }) }
    if let replyId = replyIds[key] { payload["replyId"] = .string(replyId) }
    // Said only when it is not the customer: that is what a message without it already means.
    if from == .assistant { payload["from"] = .string(from.rawValue) }

    do {
      let message: CnctChatMessage
      if attachments.isEmpty {
        let wire = payload
        message = try await inAnOpenConversation { try await self.post(key, wire) }
      } else {
        // Files stay with the conversation they were uploaded to, so what carries them cannot move.
        // Said here where it is known: the server would keep the words and drop the files in silence.
        let here = current.conversation?.id ?? ""
        let elsewhere = attachments.contains { !here.isEmpty && uploadedTo[$0.id] ?? here != here }
        if hasEnded || elsewhere {
          throw CnctError("These files were uploaded to a conversation that has ended.", code: .conversationClosed)
        }
        let wire = payload
        message = try await noticingTheEnd { try await self.post(key, wire) }
      }
      replyIds[key] = nil
      return message
    } catch let error as CnctError {
      markFailed(key)
      fail(error)
      throw error
    } catch {
      // A cancelled task, most often — a view that went away mid-send. The words still stay, with a
      // way back.
      markFailed(key)
      throw error
    }
  }

  private func post(_ key: String, _ payload: [String: CnctJSON]) async throws -> CnctChatMessage {
    if replacing || (socketSendSupported && socket != nil) { return try await sendOverSocket(key, payload) }
    // The fallback, and a real path rather than a formality: it runs against a server that predates
    // socket sends, and whenever the socket happens to be between connections. Same endpoint, same
    // idempotency key.
    let json: CnctJSON
    do {
      json = try await transport.post("/api/chat/public/messages", body: .object(payload), headers: tokenHeader())
    } catch let error as CnctError {
      throw Self.named(error, [409: .conversationClosed])
    }
    let message = CnctChatMessage(json: .object(try json.requireObject()))
    absorb(message)
    return message
  }

  /// Do something to the conversation, in a new one if this one is over — whether that is known
  /// already or the server's refusal is how it comes out. Once: refused again, it fails.
  private func inAnOpenConversation<T: Sendable>(_ act: () async throws -> T) async throws -> T {
    if !hasEnded {
      do {
        return try await noticingTheEnd(act)
      } catch let error as CnctError where error.code.isOver {
        // On to the next one.
      }
    }
    try await nextConversation()
    return try await noticingTheEnd(act)
  }

  /// Do something to the conversation. Where it is refused because the conversation is over, and that
  /// is the first anybody here has heard of it, `closed` is announced before the refusal is passed on.
  ///
  /// Where it was the visitor who ended it, what was on its way fails as undelivered instead: that is
  /// not a reason to begin another.
  private func noticingTheEnd<T: Sendable>(_ act: () async throws -> T) async throws -> T {
    let before = chapter
    do {
      return try await act()
    } catch let error as CnctError where error.code.isOver {
      if before == chapter, current.conversation != nil, !hasEnded { heardItClosed() }
      if before == left { throw CnctError("The conversation was ended before that was sent.", code: .offline) }
      throw error
    }
  }

  /// The conversation after the one that has ended. Several messages refused together share one: the
  /// first to get here starts it, and the rest wait for that or find it begun.
  private func nextConversation() async throws {
    try await ensureSession()
    if announced != chapter, let conversation = current.conversation {
      announced = chapter
      emit(.conversationUpdated(conversation))
    }
  }

  /// True once this client knows the conversation is over.
  private var hasEnded: Bool { current.status == .ended || current.conversation?.status == .closed }

  /// **Ask for a person from the team**, where the app's own assistant answers. The chat goes to the
  /// front of the line, and ``CnctChatConversation/handover`` says whether anybody is online and where
  /// the customer is in it, kept up to date until somebody takes the chat.
  ///
  /// CNCT says nothing to the customer: what they read while they wait is yours. Safe to repeat.
  /// Starts a conversation where there is none, or where the last one has closed.
  /// ``CnctErrorCode/handoverUnavailable`` where this inbox does not take one, or the server is older
  /// than the call.
  ///
  /// - Parameters:
  ///   - reason: A line for whoever takes it.
  ///   - phone: Shown to them as given and unchecked, and not matched to anybody's history.
  @discardableResult
  public func handOver(reason: String? = nil, phone: String? = nil) async throws -> CnctChatConversation {
    try await loadToken()
    if token == nil || current.conversation == nil { try await ensureSession() }
    let body: [String: CnctJSON?] = [
      "reason": Self.said(reason).map { .string($0) },
      "phone": Self.said(phone).map { .string($0) },
    ]
    let wire = CnctJSON.object(body.compacted())
    var asked = (chapter: chapter, heard: heard)
    let json = try await inAnOpenConversation {
      asked = (self.chapter, self.heard)
      do {
        return try await self.transport.post(
          "/api/chat/public/handover", body: wire, headers: self.tokenHeader())
      } catch let error as CnctError {
        throw Self.named(error, [404: .handoverUnavailable, 409: .conversationClosed])
      }
    }
    guard let raw = json["conversation"], raw.objectValue != nil else {
      throw CnctError("The server answered a hand-over without the conversation.", code: .badResponse)
    }
    let conversation = current.conversation?.patched(with: raw) ?? CnctChatConversation(json: raw)
    // The socket is often quicker than this answer. Somebody may have taken the chat by now, or closed
    // it, and what was announced since is the newer word.
    let overtaken = asked.heard != heard && current.conversation?.withPerson == true
    if asked.chapter != chapter || hasEnded || overtaken { return current.conversation ?? conversation }
    var next = current
    next.conversation = conversation
    patch(next)
    let settled = current.conversation ?? conversation
    emit(.conversationUpdated(settled))
    return settled
  }

  private static func said(_ text: String?) -> String? {
    let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed?.isEmpty == false ? trimmed : nil
  }

  /// A refusal named for what its status means at this endpoint, unless the server named it itself.
  private static func named(_ error: CnctError, _ codes: [Int: CnctErrorCode]) -> CnctError {
    guard let status = error.status, let code = codes[status], error.details?["code"]?.stringValue == nil
    else { return error }
    return CnctError(error.message, code: code, status: status, details: error.details)
  }

  /// Answer a flow's question by tapping one of its choices: the choice's title goes as the
  /// visitor's words and its id as `replyId`, so the flow follows the button exactly rather than
  /// reading the title as typing. The server keeps the id only if this conversation was offered it.
  @discardableResult
  public func choose(_ choice: CnctChatFlow.Choice) async throws -> CnctChatMessage {
    try await send(choice.title, replyId: choice.id)
  }

  /// Re-send a message that failed. The same `clientKey`, so the server cannot write it twice.
  @discardableResult
  public func retry(_ clientKey: String) async throws -> CnctChatMessage {
    guard let message = current.messages.first(where: { $0.clientKey == clientKey }) else {
      throw CnctError("No message with that key.", code: .notFound)
    }
    return try await send(
      message.body, attachments: message.attachments, clientKey: clientKey, from: message.from ?? .visitor)
  }

  /// Tell the other side somebody is typing. Throttled to one frame every three seconds here, and
  /// again on the server — call it on every keystroke without thinking about it.
  public func typing() {
    let now = Date()
    if let last = lastTypingSentAt, now.timeIntervalSince(last) < 3 { return }
    guard socket != nil else { return }
    lastTypingSentAt = now
    say(["type": "typing"])
  }

  /// The visitor ends it. Their own conversation, so there is nothing to identify.
  public func end() async throws {
    try await loadToken()
    guard token != nil else { return }
    let before = chapter
    left = before
    do {
      _ = try await transport.post("/api/chat/public/close", headers: tokenHeader())
    } catch {
      if left == before { left = nil }
      throw error
    }
    // `chat.closed` can get here before the answer does, and the next conversation may have begun on it.
    guard before == chapter else { return }
    closedByUs = true
    let unsaid = current.status != .ended
    if unsaid { closeConversation() }
    teardownSocket()
    // Or after it, when nobody is listening to that socket any more, so it is said here.
    if unsaid { emit(.closed) }
    await refreshConversation()
  }

  // MARK: - After the conversation

  /// Tell the team the visitor has their reply on screen — the ticks in the business's console.
  ///
  /// Call it whenever a reply is visible and the app is in the foreground; it reports each reply
  /// once. The newest reply from the team or the assistant is remembered once reported, and the next
  /// report waits for a newer one. A report that fails is forgotten, so the next call retries it.
  /// Answers whether anything was sent.
  @discardableResult
  public func read() async -> Bool {
    guard token != nil, let conversation = current.conversation, !conversation.id.isEmpty,
      let reply = current.messages.last(where: \.isReply)
    else { return false }
    if reportedRead[conversation.id] == reply.id { return false }
    reportedRead[conversation.id] = reply.id
    do {
      try await read(conversationId: conversation.id)
      return true
    } catch {
      if reportedRead[conversation.id] == reply.id { reportedRead[conversation.id] = nil }
      return false
    }
  }

  /// The raw call behind ``read()``, for any of this visitor's conversations: `204`, nothing to
  /// read back.
  public func read(conversationId: String) async throws {
    try await loadToken()
    guard token != nil else { throw CnctError("Start a conversation first.", code: .noSession) }
    _ = try await transport.post(
      "/api/chat/public/conversations/\(CnctConfig.pathSegment(conversationId))/read",
      headers: tokenHeader()
    )
  }

  /// Rate a closed conversation, one to five, worst to best — and, in a second call with the same
  /// score, add a comment.
  ///
  /// The face is the answer, so it is worth sending the moment it is tapped: somebody who taps and
  /// closes the app has still told the business something. Answers the conversation as the server
  /// now has it. ``CnctErrorCode/conflict`` once it can no longer be rated.
  ///
  /// - Parameter conversationId: Defaults to the conversation in ``state``.
  @discardableResult
  public func rate(_ score: Int, comment: String? = nil, conversationId: String? = nil) async throws
    -> CnctChatConversation
  {
    try await loadToken()
    guard token != nil else { throw CnctError("Start a conversation first.", code: .noSession) }
    guard (1...5).contains(score) else {
      throw CnctError("A rating is from 1 to 5.", code: .invalid)
    }
    guard let id = conversationId ?? current.conversation?.id, !id.isEmpty else {
      throw CnctError("There is no conversation to rate.", code: .notFound)
    }
    var body: [String: CnctJSON] = ["score": .int(score)]
    if let comment { body["comment"] = .string(comment.trimmingCharacters(in: .whitespacesAndNewlines)) }
    let json = try await transport.post(
      "/api/chat/public/conversations/\(CnctConfig.pathSegment(id))/rating",
      body: .object(body),
      headers: tokenHeader()
    )
    guard let raw = json["conversation"], raw.objectValue != nil else {
      throw CnctError("The server answered a rating without the conversation.", code: .badResponse)
    }
    var rated = CnctChatConversation(json: raw)
    if current.conversation?.id == id, let known = current.conversation {
      // The answer is the server's view of the conversation; laid over what is known, so a field it
      // leaves out of this answer is not wiped.
      rated = known.patched(with: raw)
      var next = current
      next.conversation = rated
      patch(next)
    }
    return rated
  }

  /// Give the visitor a name — what a UI asks for in the thread when somebody typed before saying
  /// who they are. Answers the visitor as the server now has them.
  @discardableResult
  public func updateProfile(displayName: String, phone: String? = nil) async throws -> CnctChatVisitor {
    try await loadToken()
    guard token != nil else { throw CnctError("Start a conversation first.", code: .noSession) }
    let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { throw CnctError("A name cannot be empty.", code: .invalid) }
    var body: [String: CnctJSON] = ["displayName": .string(name)]
    if let number = phone?.trimmingCharacters(in: .whitespacesAndNewlines), !number.isEmpty {
      body["phone"] = .string(number)
    }
    let json = try await transport.post("/api/chat/public/profile", body: .object(body), headers: tokenHeader())
    guard let raw = json["visitor"], raw.objectValue != nil else {
      throw CnctError("The server answered without the visitor.", code: .badResponse)
    }
    let visitor = CnctChatVisitor(json: raw)
    var next = current
    next.visitor = visitor
    patch(next)
    return visitor
  }

  // MARK: - Past conversations

  /// The visitor's conversations, newest first, up to fifty, each with its last message in
  /// ``CnctChatConversation/preview``. Empty for somebody who has not been here before.
  public func conversations() async throws -> [CnctChatConversation] {
    try await loadToken()
    guard token != nil else { return [] }
    let json = try await transport.get("/api/chat/public/conversations", headers: tokenHeader())
    adoptVisitor(json["visitor"])
    return json.objects("conversations").map(CnctChatConversation.init(json:))
  }

  /// One of the visitor's conversations, with its messages, oldest first. Any of theirs — an old
  /// one included — but never anybody else's: a stranger's id is a `404`.
  public func conversation(_ id: String) async throws -> CnctChatTranscript {
    try await loadToken()
    guard token != nil else { throw CnctError("Start a conversation first.", code: .noSession) }
    let json = try await transport.get(
      "/api/chat/public/conversations/\(CnctConfig.pathSegment(id))", headers: tokenHeader())
    adoptVisitor(json["visitor"])
    guard let raw = json["conversation"], raw.objectValue != nil else {
      throw CnctError("The server answered without the conversation.", code: .badResponse)
    }
    return CnctChatTranscript(
      conversation: CnctChatConversation(json: raw),
      messages: json.objects("messages").map(CnctChatMessage.init(json:))
    )
  }

  // MARK: - Files

  /// The bytes of a file an operator sent. Scoped to this visitor's own conversation by the server;
  /// an id from anywhere else is a 404 rather than a refusal, so a stranger learns nothing.
  ///
  /// Any of this visitor's conversations, so a past chat's files open too. Kept in memory by id, so
  /// asking again — a thread redrawn, a photo opened full screen — is free.
  public func downloadAttachment(_ attachmentId: String) async throws -> Data {
    if let cached = attachmentCache[attachmentId] { return cached }
    try await loadToken()
    guard token != nil else {
      throw CnctError("Start a conversation first.", code: .noSession)
    }
    let data = try await transport.bytes(
      "/api/chat/public/attachments/\(CnctConfig.pathSegment(attachmentId))",
      headers: tokenHeader()
    )
    remember(data, for: attachmentId)
    return data
  }

  /// The bytes of an attachment already on this device — downloaded before, or sent from it — or
  /// nil. Never touches the network.
  public func cachedAttachment(_ attachmentId: String) -> Data? {
    attachmentCache[attachmentId]
  }

  /// Upload one file, for a message to carry with ``send(_:attachments:replyId:clientKey:)``.
  ///
  /// **Photos are made ready first** — HEIC converted to JPEG, anything over 2560 px scaled down —
  /// by ``CnctChatAttachments/prepare(_:)``, and then **checked**, so a file the server would
  /// refuse is refused here before a byte of it is sent: ``CnctErrorCode/tooLarge`` over 50 MB,
  /// ``CnctErrorCode/unsupportedType`` for a kind of file the chat does not take. One file per call,
  /// as the server takes them; upload several side by side.
  ///
  /// `progress` hears 0 to 1 as the file goes, on a background queue. The server's refusals arrive
  /// as ``CnctErrorCode/attachmentsDisabled`` (the inbox or the deployment takes no files),
  /// ``CnctErrorCode/conversationClosed``, ``CnctErrorCode/tooLarge`` and
  /// ``CnctErrorCode/unsupportedType``, with the server's sentence as the message.
  ///
  /// After a conversation that has closed, a new one is started for it.
  public func upload(_ file: CnctUploadFile, progress: (@Sendable (Double) -> Void)? = nil) async throws
    -> CnctChatAttachment
  {
    try await loadToken()
    guard token != nil else {
      throw CnctError("Start a conversation first.", code: .noSession)
    }
    // Off the actor: redrawing a 48-megapixel photo takes long enough that a chat waiting behind it
    // would notice.
    let prepared = await Task.detached(priority: .userInitiated) { CnctChatAttachments.prepare(file) }.value
    try CnctChatAttachments.check(prepared)
    if hasEnded { try await nextConversation() }
    let conversationId = current.conversation?.id
    let multipart = CnctMultipart(field: "file", file: prepared)
    progress?(0)
    let json = try await noticingTheEnd {
      do {
        return try await self.transport.upload(
          "/api/chat/public/attachments",
          body: multipart.body,
          contentType: multipart.contentType,
          headers: self.tokenHeader(),
          progress: progress
        )
      } catch let error as CnctError {
        throw Self.uploadRefusal(error)
      }
    }
    guard let raw = json["attachment"], let id = raw["id"]?.stringValue, !id.isEmpty else {
      throw CnctError("The server took the file without saying what it stored.", code: .badResponse)
    }
    // The server's copy, when it comes back on the message, is drawn from the bytes on this device.
    remember(prepared.data, for: id)
    if let conversationId, !conversationId.isEmpty { uploadedTo[id] = conversationId }
    return CnctChatAttachment(json: raw)
  }

  /// The request that fetches an attachment, with the headers it needs.
  ///
  /// What a custom image loader wants — `AsyncImage` cannot carry the session header on its own, so
  /// this hands back a request that will not 401 in a view somebody spent an afternoon debugging.
  public func attachmentRequest(_ attachmentId: String) -> URLRequest {
    var request = URLRequest(
      url: config.resolve("/api/chat/public/attachments/\(CnctConfig.pathSegment(attachmentId))"))
    for (name, value) in config.headers.merging(tokenHeader(), uniquingKeysWith: { _, ours in ours }) {
      request.setValue(value, forHTTPHeaderField: name)
    }
    return request
  }

  // MARK: - The socket

  /// Open the socket. Called for you by ``start(displayName:phone:)`` and ``resume()``; public for
  /// an app that disconnects while backgrounded and wants to come back.
  public func connect() {
    guard !disposed, let token, socket == nil else { return }
    closedByUs = false
    var next = current
    next.status = current.status == .live ? .live : .connecting
    patch(next)

    let opened: any CnctSocket
    do {
      opened = try socketFactory(socketRequest())
    } catch {
      config.logger?(.warning, "Could not open the chat socket", error)
      failAllAwaiting(Self.notSent)
      scheduleReconnect()
      return
    }
    socketGeneration += 1
    let generation = socketGeneration
    socket = opened

    readerTask = Task { [weak self] in
      for await event in opened.events {
        guard let self else { return }
        await self.receive(event, generation: generation)
      }
      // A socket whose stream ended without saying how is a socket that closed.
      await self?.receive(.closed(code: nil), generation: generation)
    }

    // The handshake. Five seconds to authenticate or the server closes the connection, so this goes
    // out the moment the socket exists rather than after any await.
    say(["type": "auth", "token": .string(token)])
    startKeepAlive()
    heardAt = patience.now()
    // Requests take zero and an endless one for no limit. The first ping has a deadline of its own.
    if config.connectTimeout > 0, config.connectTimeout < 86_400 { expectAnswer(within: config.connectTimeout) }
  }

  /// Close the socket and stop reconnecting. The session survives — ``resume()`` picks it up again.
  public func disconnect() {
    closedByUs = true
    teardownSocket()
    if current.status != .ended {
      var next = current
      next.status = .offline
      patch(next)
    }
  }

  /// Release everything: the socket, the timers, and the ``states`` and ``events`` streams, which
  /// end. The client is unusable afterwards.
  public func dispose() {
    disposed = true
    disconnect()
    stateBroadcast.finish()
    eventBroadcast.finish()
  }

  // MARK: - Internals

  private func receive(_ event: CnctSocketEvent, generation: Int) {
    guard generation == socketGeneration, socket != nil else { return }
    switch event {
    case .message(let text):
      heardFromTheServer()
      handleFrame(text)
    case .closed(let code): handleSocketClosed(code)
    }
  }

  private func handleFrame(_ raw: String) {
    guard
      let decoded = try? JSONDecoder().decode(CnctJSON.self, from: Data(raw.utf8)),
      case .object = decoded
    else { return }
    let frame = decoded

    switch frame["type"]?.text ?? "" {
    case "authenticated":
      reconnectAttempt = 0
      socketSendSupported = (frame["accepts"]?.arrayValue ?? []).contains { $0.text == "send" }
      var next = current
      next.status = .live
      next.error = nil
      patch(next)
      // **The reload that makes this client safe to render directly.** Pub/sub replays nothing, so
      // anything said while the socket was down is missing and there is no way to know how much.
      // Refetching is the only answer that cannot be subtly wrong.
      let generation = socketGeneration
      Task { [weak self] in
        var attempt = 0
        while let wait = await self?.reloadAfterConnecting(generation, attempt: attempt) {
          try? await Task.sleep(nanoseconds: wait)
          attempt += 1
        }
      }
      sendWhatWaited()

    case "pong":
      return

    case "ack":
      let id = frame["id"]?.stringValue
      let message = frame["message"]?.objectValue.map { CnctChatMessage(json: .object($0)) }
      if let message { absorb(message) }
      if let id {
        let waiting = awaiting.removeValue(forKey: id) ?? []
        awaitingTimers.removeValue(forKey: id)?.cancel()
        for continuation in waiting {
          if let message {
            continuation.resume(returning: message)
          } else {
            continuation.resume(
              throwing: CnctError("The server acknowledged without a message.", code: .badResponse))
          }
        }
      }

    case "error":
      let id = frame["id"]?.stringValue
      let error = CnctError(
        frame["error"]?.stringValue ?? "That did not work.",
        code: CnctErrorCode(rawValue: frame["code"]?.stringValue ?? CnctErrorCode.requestFailed.rawValue)
      )
      let waiting = id.flatMap { awaiting.removeValue(forKey: $0) } ?? []
      if let id {
        awaitingTimers.removeValue(forKey: id)?.cancel()
        if !waiting.isEmpty, error.code.isOver {
          // Not a failure yet: the send that is waiting takes it to a new conversation.
          for continuation in waiting { continuation.resume(throwing: error) }
          return
        }
        // Leave the optimistic bubble in place but mark it, so a UI can offer a retry rather than
        // making the words the person typed disappear.
        markFailed(id)
      }
      if waiting.isEmpty {
        fail(error)
      } else {
        // The send that was waiting reports this itself, once, as it throws.
        for continuation in waiting { continuation.resume(throwing: error) }
      }

    case "chat.message":
      if let payload = frame["payload"]?["message"], payload.objectValue != nil {
        let message = CnctChatMessage(json: payload)
        absorb(message)
        emit(.messageReceived(message))
      }

    case "chat.typing":
      var next = current
      next.theyAreTyping = true
      patch(next)
      typingClearTask?.cancel()
      typingClearTask = Task { [weak self] in
        try? await Task.sleep(nanoseconds: 4_000_000_000)
        guard !Task.isCancelled else { return }
        await self?.clearTheirTyping()
      }
      emit(.typingReceived)

    case "chat.message.updated":
      // Edited, deleted, or a file that finished storing: the same row, changed. Replaced where it
      // stands rather than appended, so the thread does not grow a second copy.
      if let payload = frame["payload"]?["message"], payload.objectValue != nil {
        let message = CnctChatMessage(json: payload)
        if let at = current.messages.firstIndex(where: { $0.id == message.id && !message.id.isEmpty }) {
          var next = current
          next.messages[at] = message
          patch(next)
          emit(.messageUpdated(message))
        }
      }

    case "chat.read":
      if let at = CnctDates.parse(frame["payload"]?["at"]?.stringValue), var conversation = current.conversation {
        conversation.seenAt = max(conversation.seenAt ?? at, at)
        var next = current
        next.conversation = conversation
        patch(next)
        emit(.read(at))
      }

    case "chat.conversation.updated":
      // Two shapes in the wild: the change under `conversation`, and the changed fields as the
      // payload itself. Either way only what it carries moves.
      guard let payload = frame["payload"], payload.objectValue != nil else { return }
      let change = payload["conversation"].flatMap { $0.objectValue == nil ? nil : $0 } ?? payload
      let conversation = current.conversation?.patched(with: change) ?? CnctChatConversation(json: change)
      var next = current
      next.conversation = conversation
      patch(next)
      heard += 1
      for (field, value) in change.objectValue ?? [:] { news[field] = (heard, value) }
      emit(.conversationUpdated(current.conversation ?? conversation))
      // The platform says it this way first, and `chat.closed` straight after.
      if conversation.status == .closed { heardItClosed() }

    case "chat.closed":
      heardItClosed()

    default:
      // An unknown frame is a newer server talking, not an error. Ignored on purpose.
      return
    }
  }

  /// Refetch, then say so — unless the refetch found the token dead, or the socket went while it
  /// ran, in which case there is no longer a connection to announce.
  /// Answers how long to wait before another attempt, and nil once it has worked or this socket is no
  /// longer the one in use. What killed the last socket may have killed the connections HTTP keeps as
  /// well, and the first request on one of those only times out.
  private func reloadAfterConnecting(_ generation: Int, attempt: Int) async -> UInt64? {
    guard generation == socketGeneration, socket != nil else { return nil }
    let read = try? await readBack(connected: true)
    guard generation == socketGeneration, socket != nil else { return nil }
    if attempt == 0 { emit(.connected) }
    return read == nil ? Self.pause(attempt) : nil
  }

  private func clearTheirTyping() {
    guard !disposed else { return }
    var next = current
    next.theyAreTyping = false
    patch(next)
  }

  private func handleSocketClosed(_ code: Int?) {
    forgetSocket()
    failAllAwaiting(Self.notSent)
    if code == 1008 {
      Task { [weak self] in await self?.afterRefusal() }
      return
    }
    lineLost()
  }

  private func forgetSocket() {
    stopKeepAlive()
    readerTask = nil
    socket = nil
    socketGeneration += 1
    socketSendSupported = false
  }

  private func lineLost() {
    if current.status != .ended {
      var next = current
      next.status = .offline
      patch(next)
    }
    emit(.disconnected)
    scheduleReconnect()
  }

  /// **1008 is the server refusing the handshake, and it does that for two reasons**: the token is
  /// dead, or the conversation closed while nobody was connected. Only reading the session back tells
  /// them apart. A dead token is forgotten, a close is announced, and anything else is tried again after
  /// a pause rather than at once, because whatever refused this one may refuse the next.
  private func afterRefusal() async {
    if current.status != .ended {
      var next = current
      next.status = .offline
      patch(next)
    }
    do {
      guard try await readBack() else { return emit(.unauthenticated) }
    } catch {
      // Could not ask. The next attempt will.
    }
    if socket == nil, !hasEnded { scheduleReconnect() }
  }

  private func scheduleReconnect() {
    guard !closedByUs, !disposed, reconnectTask == nil else { return }
    let wait = Self.pause(reconnectAttempt)
    reconnectAttempt += 1
    reconnectTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: wait)
      guard !Task.isCancelled else { return }
      await self?.reconnectNow()
    }
  }

  /// Before another attempt, in nanoseconds: exponential with a ceiling and jitter. A thousand phones
  /// recovering from the same blip should not all arrive in the same millisecond.
  private static func pause(_ attempt: Int) -> UInt64 {
    let base = min(30_000, 500 << min(attempt, 16))
    return UInt64(Double(base) * (0.7 + Double.random(in: 0..<0.6)) * 1_000_000)
  }

  private func reconnectNow() {
    reconnectTask = nil
    connect()
  }

  private func startKeepAlive() {
    stopKeepAlive()
    let pause = UInt64(patience.pingEvery * 1_000_000_000)
    // Quiet connections get closed by proxies long before they get closed by anybody's intent.
    keepAliveTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: pause)
        guard !Task.isCancelled, let self else { return }
        await self.ping()
      }
    }
  }

  private func stopKeepAlive() {
    keepAliveTask?.cancel()
    keepAliveTask = nil
    answerTask?.cancel()
    answerTask = nil
  }

  /// **A connection can die without either end being told**: a phone changes networks, or sleeps past
  /// what the carrier keeps open. The socket goes on calling itself open, whatever is sent on it is
  /// lost, and nothing arrives. So the server owes an answer to the handshake and to every ping, and a
  /// socket that does not give one in time is let go of and replaced.
  private func expectAnswer(within seconds: TimeInterval) {
    answerTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
      await self?.noAnswerCame()
    }
  }

  private func noAnswerCame() {
    // Asked here, where nothing can answer in between.
    guard !Task.isCancelled else { return }
    lineWentQuiet()
  }

  private func heardFromTheServer() {
    heardAt = patience.now()
    answerTask?.cancel()
    answerTask = nil
  }

  /// Asks for a sign of life, unless one is owed already: the earlier question keeps its deadline.
  private func ping() {
    guard socket != nil, answerTask == nil else { return }
    say(["type": "ping"])
    expectAnswer(within: patience.answerWithin)
  }

  /// What was being sent on it is sent again on the next one, under the same `clientKey`, rather than
  /// failed: a retry would go over HTTP, on a connection that may well have died with this one. Not where
  /// it never signed in. Some networks swallow every socket, and HTTP is what works there.
  private func lineWentQuiet() {
    guard let quiet = socket else { return }
    config.logger?(.warning, "The chat socket stopped answering; opening another", nil)
    let tookSends = socketSendSupported
    readerTask?.cancel()
    forgetSocket()
    if tookSends { replacing = true } else { failAllAwaiting(Self.notSent) }
    quiet.close(code: 1000, reason: "Stopped answering")
    transport.connectAfresh()
    lineLost()
  }

  /// What a socket that went quiet never answered, and what was sent until this one signed in.
  private func sendWhatWaited() {
    replacing = false
    awaitingFrames.removeAll { awaiting[$0.id] == nil }
    guard !awaitingFrames.isEmpty else { return }
    for waiting in awaitingFrames { say(waiting.frame) }
    ping()
  }

  /// **Back from the background**, where no timer runs. A socket not heard from for longer than a ping
  /// and its answer take is replaced at once; one that spoke more recently is asked.
  private func doubtTheLine() {
    let quietFor = patience.now().timeIntervalSince(heardAt)
    if quietFor > patience.pingEvery + patience.answerWithin { lineWentQuiet() } else { ping() }
  }

  private static let notSent = CnctError("The connection dropped before that was sent.", code: .offline)
  private static let conversationOver = CnctError("This conversation has ended.", code: .conversationClosed)

  /// `reason` is what a send still waiting on this socket fails with.
  private func teardownSocket(_ reason: CnctError = CnctError("Disconnected.", code: .offline)) {
    reconnectTask?.cancel()
    reconnectTask = nil
    typingClearTask?.cancel()
    typingClearTask = nil
    stopKeepAlive()
    failAllAwaiting(reason)
    readerTask?.cancel()
    readerTask = nil
    socketGeneration += 1
    let closing = socket
    socket = nil
    socketSendSupported = false
    closing?.close(code: 1000, reason: "Client closed")
  }

  private func sendOverSocket(_ key: String, _ payload: [String: CnctJSON]) async throws -> CnctChatMessage {
    try await withCheckedThrowingContinuation { continuation in
      awaiting[key, default: []].append(continuation)
      awaitingTimers.removeValue(forKey: key)?.cancel()
      let timeout = config.sendTimeout
      awaitingTimers[key] = Task { [weak self] in
        try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
        guard !Task.isCancelled else { return }
        await self?.sendTimedOut(key)
      }
      var frame = payload
      frame["type"] = "send"
      frame["id"] = .string(key)
      awaitingFrames.removeAll { awaiting[$0.id] == nil || $0.id == key }
      awaitingFrames.append((key, .object(frame)))
      if replacing { return }
      say(.object(frame))
      // Answered at once by a server that is only slow to store it, so a dead line is told from that.
      ping()
    }
  }

  private func sendTimedOut(_ key: String) {
    awaitingTimers[key] = nil
    guard let waiting = awaiting.removeValue(forKey: key) else { return }
    markFailed(key)
    // Safe to say "retry": the clientKey means a second attempt cannot double-post.
    for continuation in waiting {
      continuation.resume(throwing: CnctError("That message has not been acknowledged yet.", code: .timeout))
    }
  }

  private func say(_ frame: CnctJSON) {
    guard let socket else { return }
    do {
      socket.send(String(decoding: try JSONEncoder().encode(frame), as: UTF8.self))
    } catch {
      config.logger?(.warning, "Could not write to the chat socket", error)
    }
  }

  private func failAllAwaiting(_ error: CnctError) {
    replacing = false
    awaitingFrames = []
    for timer in awaitingTimers.values { timer.cancel() }
    awaitingTimers = [:]
    let waiting = awaiting
    awaiting = [:]
    for continuation in waiting.values.joined() { continuation.resume(throwing: error) }
  }

  /// Merge a server message in, replacing the optimistic one it answers.
  private func absorb(_ message: CnctChatMessage) {
    var next = current
    let at =
      message.clientKey != nil
      ? next.messages.firstIndex { $0.clientKey == message.clientKey }
      : next.messages.firstIndex { $0.id == message.id }
    if let at {
      next.messages[at] = message
    } else if !next.messages.contains(where: { $0.id == message.id }) {
      next.messages.append(message)
    }
    // Stable, so two messages written in the same millisecond keep the order they arrived in.
    next.messages.sort { $0.createdAt < $1.createdAt }
    next.error = nil
    patch(next)
  }

  private func markFailed(_ clientKey: String) {
    var next = current
    for index in next.messages.indices where next.messages[index].clientKey == clientKey {
      next.messages[index].pending = false
      next.messages[index].failed = true
    }
    patch(next)
  }

  private func adoptSession(_ data: [String: CnctJSON]) async {
    var next = current
    if let visitor = data["visitor"], visitor.objectValue != nil {
      next.visitor = CnctChatVisitor(json: visitor)
    }
    if let conversation = data["conversation"], conversation.objectValue != nil {
      next.conversation = CnctChatConversation(json: conversation)
    }
    if let messages = data["messages"]?.arrayValue {
      let transcript = messages.filter { $0.objectValue != nil }.map(CnctChatMessage.init(json:))
      // The transcript is the truth, with one exception: words the visitor typed that the server
      // has not got yet. A reload that lands mid-send must not take an optimistic or failed bubble
      // with it — its retry button is the only way back for what somebody typed.
      let stored = Set(transcript.compactMap(\.clientKey))
      let unsent = current.messages.filter { message in
        guard let key = message.clientKey, message.pending || message.failed else { return false }
        return !stored.contains(key)
      }
      next.messages = transcript + unsent
    }
    next.error = nil
    patch(next)

    if let token = data["token"]?.stringValue, !token.isEmpty {
      self.token = token
      tokenLoaded = true
      do {
        try await store.write(storageKey, value: token)
      } catch {
        // A store that fails to keep the token costs the visitor their thread on the next launch,
        // not this conversation — so it is not a reason to fail the call it happened during.
        config.logger?(.warning, "Could not store the chat session token", error)
      }
    }
  }

  /// It closed, and a frame said so, or something said to it was refused. What was still in flight went
  /// to a conversation that is over, which is what its sender needs to hear to send it to the next one.
  private func heardItClosed() {
    closedByUs = true
    closeConversation()
    emit(.closed)
    teardownSocket(Self.conversationOver)
    // The server's view of it — above all whether it can be rated — a moment later.
    Task { [weak self] in await self?.refreshConversation() }
  }

  /// The conversation is over: say so in state now, before the server has been asked anything.
  private func closeConversation() {
    var next = current
    next.status = .ended
    if var conversation = next.conversation {
      conversation.status = .closed
      conversation.closedAt = conversation.closedAt ?? Date()
      next.conversation = conversation
    }
    open = nil
    patch(next)
  }

  /// Read the conversation in state again, after it closed, to learn whether it can be rated. A
  /// failure leaves state as it is: the thread is already right, and the rating waits for the next
  /// load.
  private func refreshConversation() async {
    guard token != nil, let id = current.conversation?.id, !id.isEmpty,
      let transcript = try? await conversation(id), current.conversation?.id == id
    else { return }
    var next = current
    var conversation = transcript.conversation
    // Closed stays closed: a read that races the close must not reopen it on screen.
    conversation.status = .closed
    conversation.closedAt = conversation.closedAt ?? current.conversation?.closedAt
    next.conversation = conversation
    let stored = Set(transcript.messages.compactMap(\.clientKey))
    next.messages = transcript.messages + current.messages.filter { message in
      guard let key = message.clientKey, message.pending || message.failed else { return false }
      return !stored.contains(key)
    }
    patch(next)
  }

  private func adoptVisitor(_ json: CnctJSON?) {
    guard let json, json.objectValue != nil else { return }
    var next = current
    next.visitor = CnctChatVisitor(json: json)
    patch(next)
  }

  private func remember(_ data: Data, for id: String) {
    if attachmentCache[id] == nil {
      attachmentCacheOrder.append(id)
      attachmentCacheBytes += data.count
    }
    attachmentCache[id] = data
    // Oldest out first, past a budget, so a long thread full of photos cannot grow without end.
    while attachmentCacheBytes > Self.attachmentCacheLimit, attachmentCacheOrder.count > 1 {
      let oldest = attachmentCacheOrder.removeFirst()
      attachmentCacheBytes -= attachmentCache.removeValue(forKey: oldest)?.count ?? 0
    }
  }

  /// The attachments endpoint's refusals, named for what they mean there. A code the server sent
  /// itself is kept as it is.
  static func uploadRefusal(_ error: CnctError) -> CnctError {
    guard let status = error.status, error.details?["code"]?.stringValue == nil else { return error }
    let code: CnctErrorCode
    switch status {
    case 403, 503: code = .attachmentsDisabled
    case 409: code = .conversationClosed
    case 413: code = .tooLarge
    case 415, 422: code = .unsupportedType
    default: return error
    }
    return CnctError(error.message, code: code, status: status, details: error.details)
  }

  private func forgetSession() async {
    reportedRead = [:]
    open = nil
    token = nil
    tokenLoaded = true
    teardownSocket()
    patch(CnctChatState(inbox: current.inbox))
    // A store that fails to forget is not a reason to fail the call it happened during.
    try? await store.clear(storageKey)
  }

  private func loadToken() async throws {
    if tokenLoaded { return }
    let stored = try await store.read(storageKey)
    // Another call may have adopted a session while this one waited on the store.
    if tokenLoaded { return }
    token = stored
    tokenLoaded = true
  }

  /// Never `Authorization`. The platform's rate limiter keys on `ip + authorization`, so a visitor
  /// who sent that header would be minting themselves a fresh budget by inventing one.
  private func tokenHeader() -> [String: String] {
    token.map { ["x-chat-token": $0] } ?? [:]
  }

  /// The upgrade request: `/ws/chat` under the socket origin, with the configured headers — a proxy
  /// that wants its header on every request wants it on this one too.
  private func socketRequest() -> URLRequest {
    var components = URLComponents(url: config.socketBaseURL, resolvingAgainstBaseURL: false)!
    components.percentEncodedPath += "/ws/chat"
    var request = URLRequest(url: components.url!)
    request.setValue(config.userAgent, forHTTPHeaderField: "user-agent")
    for (name, value) in config.headers { request.setValue(value, forHTTPHeaderField: name) }
    return request
  }

  private func patch(_ next: CnctChatState) {
    current = next
    current.conversation?.settle()
    if !hasEnded, let conversation = current.conversation { open = conversation.id }
    stateBroadcast.yield(current)
  }

  private func fail(_ error: CnctError) {
    var next = current
    next.error = error
    patch(next)
    emit(.errored(error))
  }

  private func emit(_ event: CnctChatEvent) {
    eventBroadcast.yield(event)
  }

  /// The longest body a message can carry, in UTF-16 code units — what the server counts.
  static let maxBody = 4000

  /// The device's IANA time zone, sent with every session call.
  static var timeZone: String { TimeZone.current.identifier }

  private static func uid() -> String {
    let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyz")
    let stamp = String(UInt64(Date().timeIntervalSince1970 * 1_000_000), radix: 36)
    let noise = String((0..<10).map { _ in alphabet.randomElement()! })
    return "k\(stamp)\(noise)"
  }
}

extension CnctErrorCode {
  /// The conversation being written to is not the visitor's any more: it closed, or a newer one has
  /// taken its place on another of their devices.
  fileprivate var isOver: Bool { self == .conversationClosed || self == .conversationChanged }
}

// MARK: - Printing without the session token

extension CnctChatClient: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  public nonisolated var description: String { "CnctChatClient(\(redacted), \(state.status.rawValue))" }
  public nonisolated var debugDescription: String { description }
  public nonisolated var customMirror: Mirror {
    Mirror(self, children: ["credentials": redacted, "state": state])
  }
}

/// How long a quiet connection is believed. Only the tests change it.
struct CnctPatience: Sendable {
  var pingEvery: TimeInterval = 25
  /// How long the server has to answer a ping before the connection is taken for dead.
  var answerWithin: TimeInterval = 10
  var now: @Sendable () -> Date = { Date() }
}
