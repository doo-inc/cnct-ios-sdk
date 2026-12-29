import Foundation
import Testing

@testable import CNCT

/// What 1.1 adds: an app whose own assistant answers hands a chat to the team, says which lines are
/// the assistant's, and never loses what is written after a chat has closed.

private func started(_ inbox: AssistantInbox) async throws -> CnctChatClient {
  let chat = inbox.client()
  let log = EventLog(chat.events)
  try await chat.start(displayName: "Layla")
  if inbox.answersSockets { #expect(await eventually { log.count { $0 == .connected } == 1 }) }
  return chat
}

/// Everything announced that an app acts on, in order, and everything that was ever drawn as failed.
private final class Watch: @unchecked Sendable {
  private let events: EventLog<CnctChatEvent>
  private let states: EventLog<CnctChatState>

  init(_ chat: CnctChatClient) {
    events = EventLog(chat.events)
    states = EventLog(chat.states)
  }

  var said: [String] {
    events.events.compactMap { event in
      switch event {
      case .closed: return "closed"
      case .conversationUpdated(let conversation): return "conversation \(conversation.id)"
      case .errored(let error): return "error \(error.code.rawValue)"
      default: return nil
      }
    }
  }
  var snapshots: [CnctChatState] { states.events }
  var failed: [String] { snapshots.flatMap(\.failed).map(\.body) }

  /// Streams deliver a moment later than the calls that fed them.
  func hears(_ expected: [String]) async -> Bool {
    guard await eventually(within: 5, { said.count >= expected.count }) else { return false }
    try? await Task.sleep(nanoseconds: 30_000_000)
    return said == expected
  }
}

private let bill = CnctUploadFile(data: Data(repeating: 7, count: 20), filename: "bill.png", mimeType: "image/png")

@Suite("Handing over to the team")
struct HandOverTests {
  @Test("asks with the reason and the number, and keeps where the customer stands")
  func asks() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    let watch = Watch(chat)
    #expect(chat.state.canHandOver)
    #expect(chat.state.conversation?.withPerson == false)

    let conversation = try await chat.handOver(reason: " Wants a refund ", phone: "3311 2233")

    #expect(inbox.asked("handover") == [["reason": "Wants a refund", "phone": "3311 2233"]])
    #expect(conversation.handover == CnctChatHandover(waiting: true, agentsOnline: true, position: 3))
    #expect(chat.state.conversation == conversation)
    #expect(conversation.withPerson)
    #expect(await watch.hears(["conversation conv_1"]))
    await chat.dispose()
  }

  @Test("needs neither a reason nor a number")
  func bare() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    try await chat.handOver()
    try await chat.handOver(reason: "  ", phone: "")
    #expect(inbox.asked("handover") == [[:], [:]])
    await chat.dispose()
  }

  @Test("follows the line as it moves, and forgets it when the chat closes")
  func follows() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    try await chat.handOver()
    inbox.sockets.last.push([
      "type": "chat.conversation.updated",
      "payload": [
        "status": "OPEN", "withPerson": false, "assignee": .null,
        "handover": ["waiting": true, "agentsOnline": false, "position": 1],
      ],
    ])
    let moved = CnctChatHandover(waiting: true, agentsOnline: false, position: 1)
    #expect(await eventually { chat.state.conversation?.handover == moved })

    let watch = Watch(chat)
    inbox.endConversation()
    #expect(await eventually { watch.snapshots.contains { $0.status == .ended } })
    // The first thing drawn as closed is already out of the line, before the server is asked again.
    let atClose = watch.snapshots.first { $0.status == .ended }?.conversation?.handover
    #expect(atClose == CnctChatHandover(waiting: false, agentsOnline: false))
    await chat.dispose()
  }

  @Test("keeps what was announced while its own answer was on the way")
  func overtaken() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    let letGo = inbox.server.hold { $0.url.path == "/api/chat/public/handover" }
    async let asking = chat.handOver()
    #expect(await eventually { inbox.asked("handover").count == 1 })
    inbox.take()
    #expect(await eventually { chat.state.conversation?.assignee?.name == "Sara" })
    letGo()
    let conversation = try await asking
    #expect(conversation.handover?.waiting == false)
    #expect(conversation.assignee?.name == "Sara")
    #expect(chat.state.conversation == conversation)
    await chat.dispose()
  }

  @Test("but not what was announced before the team had it")
  func notOvertaken() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    let letGo = inbox.server.hold { $0.url.path == "/api/chat/public/handover" }
    async let asking = chat.handOver()
    #expect(await eventually { inbox.asked("handover").count == 1 })
    inbox.sockets.last.push([
      "type": "chat.conversation.updated",
      "payload": ["withPerson": false, "handover": ["waiting": false, "agentsOnline": false]],
    ])
    #expect(await eventually { chat.state.conversation?.handover?.agentsOnline == false })
    letGo()
    #expect(try await asking.handover?.position == 3)
    #expect(chat.state.conversation?.withPerson == true)
    await chat.dispose()
  }

  @Test("does not reopen a chat that closed while its answer was on the way")
  func closedMeanwhile() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    let letGo = inbox.server.hold { $0.url.path == "/api/chat/public/handover" }
    async let asking = chat.handOver()
    #expect(await eventually { inbox.asked("handover").count == 1 })
    inbox.endConversation()
    #expect(await eventually { chat.state.status == .ended })
    letGo()
    #expect(try await asking.status == .closed)
    #expect(chat.state.conversation?.status == .closed)
    #expect(chat.state.conversation?.handover?.waiting == false)
    await chat.dispose()
  }

  @Test("the team no longer has it once it closes, whatever the server goes on saying")
  func handedBack() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    try await chat.handOver()
    #expect(chat.state.conversation?.withPerson == true, "from the hand-over, whatever the wait")
    inbox.take()
    #expect(await eventually { chat.state.conversation?.assignee?.name == "Sara" })
    let watch = Watch(chat)
    inbox.endConversation(silently: true)
    // Found out by a refusal, so no frame said so first.
    _ = await caughtCnctError { _ = try await chat.upload(bill) }
    #expect(chat.state.conversation?.withPerson == false)
    #expect(await eventually { inbox.asked("conversations/conv_1", "GET").count == 1 })
    try await Task.sleep(nanoseconds: 30_000_000)
    let closed = watch.snapshots.filter { $0.conversation?.status == .closed }
    #expect(!closed.isEmpty && closed.allSatisfy { $0.conversation?.withPerson == false })
    await chat.dispose()
  }

  @Test("starts a conversation first where there is none")
  func startsOne() async throws {
    let inbox = AssistantInbox()
    let chat = inbox.client()
    try await chat.handOver(reason: "Straight to a person")
    #expect(inbox.sessions == 1)
    #expect(chat.state.conversation?.handover?.waiting == true)
    await chat.dispose()
  }

  @Test("starts a new one where the last has closed")
  func afterClose() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    let watch = Watch(chat)
    inbox.endConversation(silently: true)
    let conversation = try await chat.handOver()
    #expect(conversation.id == "conv_2")
    #expect(conversation.handover?.waiting == true)
    #expect(await watch.hears(["closed", "conversation conv_2", "conversation conv_2"]))
    await chat.dispose()
  }

  @Test("is refused where the inbox does not take one, and the state says so beforehand")
  func unavailable() async throws {
    let inbox = AssistantInbox()
    inbox.takesHandover = false
    let chat = try await started(inbox)
    #expect(chat.state.conversation?.handover == nil)
    #expect(!chat.state.canHandOver)
    #expect(await caughtCnctError { try await chat.handOver() }?.code == .handoverUnavailable)
    #expect(inbox.sessions == 1, "nothing was started over it")
    await chat.dispose()
  }

  @Test("gives a server older than the call the same answer")
  func olderServer() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    inbox.stub("POST handover", 404, ["error": "Not Found"])
    #expect(await caughtCnctError { try await chat.handOver() }?.code == .handoverUnavailable)
    await chat.dispose()
  }
}

@Suite("Saying who is speaking")
struct AuthorTests {
  @Test("marks the assistant's lines, and only those", arguments: [true, false])
  func marks(socket: Bool) async throws {
    let inbox = AssistantInbox()
    inbox.answersSockets = socket
    let chat = try await started(inbox)
    let watch = Watch(chat)

    let sent = try await chat.send("Your bill is due on Sunday.", from: .assistant)
    #expect(sent.speaker == .caller)
    #expect(sent.from == .assistant)
    #expect(!sent.isVisitors)
    try await chat.send("Thanks")
    try await chat.send("Really", from: .visitor)

    let wire =
      socket
      ? inbox.sockets.last.frames.filter { $0["type"]?.stringValue == "send" } : inbox.asked("messages")
    #expect(wire.map { $0["from"]?.stringValue } == ["assistant", nil, nil])
    #expect(chat.state.messages.map(\.from) == [.assistant, nil, nil])
    // The bubble says so from the first moment, before the server has answered.
    #expect(await eventually { watch.snapshots.contains { $0.messages.first?.pending == true } })
    #expect(watch.snapshots.first { $0.messages.first?.pending == true }?.messages.first?.from == .assistant)
    await chat.dispose()
  }

  @Test("says it again on a retry")
  func retry() async throws {
    let inbox = AssistantInbox()
    inbox.answersSockets = false
    let chat = try await started(inbox)
    inbox.stub("POST messages", 500, ["error": "No."])
    _ = await caughtCnctError { try await chat.send("Let me check.", clientKey: "k1", from: .assistant) }
    try await chat.retry("k1")
    let once: CnctJSON = ["body": "Let me check.", "clientKey": "k1", "from": "assistant"]
    #expect(inbox.asked("messages") == [once, once])
    await chat.dispose()
  }
}

@Suite("Writing after the conversation has closed")
struct AfterCloseTests {
  @Test("finds out, says so, and sends it to a new one", arguments: [true, false])
  func discovered(socket: Bool) async throws {
    let inbox = AssistantInbox()
    inbox.answersSockets = socket
    let chat = try await started(inbox)
    try await chat.send("The first conversation")
    let watch = Watch(chat)
    inbox.endConversation(silently: true)

    let message = try await chat.send("Are you there?", clientKey: "k2")

    #expect(message.body == "Are you there?")
    #expect(message.clientKey == "k2")
    #expect(chat.state.conversation?.id == "conv_2")
    #expect(chat.state.conversation?.status == .open)
    #expect(chat.state.messages.map(\.body) == ["Are you there?"])
    #expect(inbox.sessions == 2)
    #expect(chat.state.error == nil)
    #expect(await watch.hears(["closed", "conversation conv_2"]))
    #expect(watch.failed == [], "it never looked like a failure")
    let onScreen = watch.snapshots.map { $0.messages.contains { $0.clientKey == "k2" } }
    #expect(onScreen.drop { !$0 }.allSatisfy { $0 }, "and never left the screen")

    #expect(await eventually { chat.state.status == (socket ? .live : .connecting) })
    try await chat.send("Still here")
    #expect(inbox.sessions == 2, "the next one goes where this one did")
    await chat.dispose()
  }

  @Test("does not ask the old conversation once it is known to be over")
  func known() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    inbox.endConversation()
    #expect(await eventually { chat.state.status == .ended })
    let watch = Watch(chat)
    try await chat.send("One more thing")
    #expect(chat.state.conversation?.id == "conv_2")
    #expect(await watch.hears(["conversation conv_2"]), "closed was said when it closed")
    #expect(inbox.sends.count == 1, "whichever way it went")
    await chat.dispose()
  }

  @Test("starts one conversation for several messages at once", arguments: [false, true])
  func several(silently: Bool) async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    let watch = Watch(chat)
    inbox.endConversation(silently: silently)
    if !silently { #expect(await eventually { chat.state.status == .ended }) }
    async let first = chat.send("My bill is wrong")
    async let second = chat.send("Let me look at that.", from: .assistant)
    async let third = chat.send("Hello?")
    _ = try await (first, second, third)
    #expect(inbox.sessions == 2)
    #expect(chat.state.messages.map(\.body).sorted() == ["Hello?", "Let me look at that.", "My bill is wrong"])
    let before = silently ? [] : ["conversation conv_1"]
    #expect(await watch.hears(before + ["closed", "conversation conv_2"]))
    #expect(watch.failed == [])
    await chat.dispose()
  }

  @Test("joins the conversation another message has begun, when its own refusal comes late")
  func lateRefusal() async throws {
    let inbox = AssistantInbox()
    inbox.answersSockets = false
    let chat = try await started(inbox)
    let watch = Watch(chat)
    inbox.endConversation(silently: true)
    let letGo = inbox.server.hold { $0.json["body"]?.stringValue == "Slow" }
    async let slow = chat.send("Slow")
    #expect(await eventually { inbox.asked("messages").count == 1 })
    try await chat.send("Quick")
    #expect(chat.state.conversation?.id == "conv_2")
    // Twice: once for the refusal, once for the answer to sending it again.
    letGo()
    letGo()
    _ = try await slow
    #expect(inbox.sessions == 2)
    #expect(await watch.hears(["closed", "conversation conv_2"]))
    #expect(chat.state.messages.map(\.body).sorted() == ["Quick", "Slow"])
    await chat.dispose()
  }

  @Test("takes along a message the old connection never answered")
  func unanswered() async throws {
    let inbox = AssistantInbox()
    inbox.unanswered = ["Into the void"]
    let chat = try await started(inbox)
    let watch = Watch(chat)
    async let unheard = chat.send("Into the void")
    #expect(await eventually { inbox.sockets.last.frames.contains { $0["body"]?.stringValue == "Into the void" } })
    inbox.unanswered = []
    inbox.endConversation(silently: true)
    try await chat.send("Hello?")
    #expect(try await unheard.body == "Into the void")
    #expect(watch.failed == [])
    #expect(chat.state.conversation?.id == "conv_2")
    #expect(chat.state.messages.count == 2)
    await chat.dispose()
  }

  @Test("goes to a new one when the message and the close cross")
  func crossing() async throws {
    let inbox = AssistantInbox()
    inbox.unanswered = ["And one more thing"]
    let chat = try await started(inbox)
    let watch = Watch(chat)
    async let crossed = chat.send("And one more thing")
    #expect(await eventually { inbox.sends.count == 1 })
    inbox.unanswered = []
    inbox.endConversation()
    #expect(try await crossed.body == "And one more thing")
    #expect(chat.state.conversation?.id == "conv_2")
    #expect(await watch.hears(["conversation conv_1", "closed", "conversation conv_2"]))
    #expect(watch.failed == [])
    await chat.dispose()
  }

  @Test("does not begin another for a visitor who ended it with something on its way")
  func endedByThem() async throws {
    let inbox = AssistantInbox()
    inbox.unanswered = ["Never mind"]
    let chat = try await started(inbox)
    let sending = Task { await caughtCnctError { _ = try await chat.send("Never mind") } }
    #expect(await eventually { inbox.sends.count == 1 })
    try await chat.end()
    #expect(await sending.value?.code == .offline)
    #expect(chat.state.status == .ended)
    #expect(inbox.sessions == 1)
    await chat.dispose()
  }

  @Test("nor where that is refused only after they have ended it")
  func endedByThemOverHTTP() async throws {
    let inbox = AssistantInbox()
    inbox.answersSockets = false
    let chat = try await started(inbox)
    inbox.stub("POST messages", 409, ["error": "This conversation has ended."])
    let letGo = inbox.server.hold { $0.url.path == "/api/chat/public/messages" }
    let sending = Task { await caughtCnctError { _ = try await chat.send("Never mind", clientKey: "k5") } }
    #expect(await eventually { inbox.sends.count == 1 })
    try await chat.end()
    letGo()
    #expect(await sending.value?.code == .offline)
    #expect(inbox.sessions == 1)
    #expect(chat.state.status == .ended)
    // Theirs to send after all, if they want to.
    letGo()
    try await chat.retry("k5")
    #expect(chat.state.conversation?.id == "conv_2")
    await chat.dispose()
  }

  @Test("still moves a message on where the visitor's own end() did not get through")
  func endFailed() async throws {
    let inbox = AssistantInbox()
    inbox.answersSockets = false
    let chat = try await started(inbox)
    inbox.stub("POST close", 500, ["error": "No."])
    #expect(await caughtCnctError { try await chat.end() } != nil)
    inbox.endConversation(silently: true)
    try await chat.send("Hello?")
    #expect(chat.state.conversation?.id == "conv_2")
    await chat.dispose()
  }

  @Test("announces the visitor's own end() where the answer gets here before the frame")
  func ownEndAnnounced() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    let watch = Watch(chat)
    // Answered with no frame sent yet, which is an order a real network gives too.
    inbox.endConversation(silently: true)
    inbox.stub("POST close", 200, ["ok": true])
    try await chat.end()
    #expect(await watch.hears(["closed"]))
    inbox.endConversation()
    #expect(await watch.hears(["closed"]))
    #expect(chat.state.status == .ended)
    await chat.dispose()
  }

  @Test("and once where the frame gets here first")
  func ownEndAnnouncedOnce() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    let watch = Watch(chat)
    let letGo = inbox.server.hold { $0.url.path == "/api/chat/public/close" }
    let ending = Task { try await chat.end() }
    #expect(await eventually { chat.state.status == .ended })
    letGo()
    try await ending.value
    #expect(await watch.hears(["conversation conv_1", "closed"]))
    await chat.dispose()
  }

  @Test("is not closed by the answer to an end() that the next conversation overtook")
  func overtaken() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    let letGo = inbox.server.hold { $0.url.path == "/api/chat/public/close" }
    let ending = Task { try await chat.end() }
    #expect(await eventually { chat.state.status == .ended })
    try await chat.send("Something else")
    letGo()
    try await ending.value
    #expect(chat.state.conversation?.id == "conv_2")
    #expect(chat.state.conversation?.status == .open)
    #expect(await eventually { chat.state.status == .live })
    await chat.dispose()
  }

  @Test("starts yet another where the next one has closed as well by the time it is refused")
  func lateTwice() async throws {
    let inbox = AssistantInbox()
    inbox.answersSockets = false
    let chat = try await started(inbox)
    inbox.endConversation(silently: true)
    let letGo = inbox.server.hold { $0.json["body"]?.stringValue == "Slow" }
    async let slow = chat.send("Slow")
    #expect(await eventually { inbox.sends.count == 1 })
    try await chat.send("Quick")
    inbox.endConversation(silently: true)
    try await chat.resume()
    #expect(chat.state.status == .ended)
    letGo()
    letGo()
    #expect(try await slow.body == "Slow")
    #expect(chat.state.conversation?.id == "conv_3")
    await chat.dispose()
  }

  @Test("is not undone by a reading of the old conversation that arrives after")
  func lateReading() async throws {
    let inbox = AssistantInbox()
    inbox.answersSockets = false
    let chat = try await started(inbox)
    let watch = Watch(chat)
    inbox.endConversation(silently: true)
    let letGo = inbox.server.hold { $0.method == "GET" }
    async let reading = chat.resume()
    #expect(await eventually { inbox.asked("session", "GET").count == 1 })
    try await chat.send("Hello?")
    letGo()
    #expect(try await reading)
    #expect(chat.state.conversation?.id == "conv_2")
    #expect(chat.state.conversation?.status == .open)
    #expect(chat.state.messages.map(\.body) == ["Hello?"])
    #expect(await watch.hears(["closed", "conversation conv_2"]))
    await chat.dispose()
  }

  @Test("is not reopened by a reading from before it closed")
  func readBeforeClose() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    let watch = Watch(chat)
    let before = inbox.asked("session", "GET").count
    let letGo = inbox.server.hold { $0.url.path == "/api/chat/public/session" }
    async let reading = chat.resume()
    #expect(await eventually { inbox.asked("session", "GET").count == before + 1 })
    // The close alone, with no status before it to be laid over the reading.
    inbox.endConversation(silently: true)
    inbox.sockets.last.push(["type": "chat.closed", "payload": [:]])
    #expect(await eventually { chat.state.status == .ended })
    letGo()
    #expect(try await reading)
    #expect(chat.state.status == .ended)
    #expect(chat.state.conversation?.status == .closed)
    try await chat.send("Hello?")
    #expect(await watch.hears(["closed", "conversation conv_2"]))
    await chat.dispose()
  }

  @Test("keeps who took it, over a reading from before they did")
  func readBeforeTaken() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    try await chat.handOver()
    let before = inbox.asked("session", "GET").count
    let letGo = inbox.server.hold { $0.url.path == "/api/chat/public/session" }
    async let reading = chat.resume()
    #expect(await eventually { inbox.asked("session", "GET").count == before + 1 })
    inbox.take()
    #expect(await eventually { chat.state.conversation?.assignee?.name == "Sara" })
    letGo()
    #expect(try await reading)
    #expect(chat.state.conversation?.assignee?.name == "Sara")
    #expect(chat.state.conversation?.handover?.waiting == false)
    // What was said before a reading is not news to it.
    inbox.stub("GET session", 200, ["conversation": ["id": "conv_1", "status": "OPEN", "assignee": .null], "messages": []])
    letGo()
    try await chat.resume()
    #expect(chat.state.conversation?.assignee == nil)
    await chat.dispose()
  }

  @Test("has no session once another reading has forgotten it")
  func forgottenTwice() async throws {
    let inbox = AssistantInbox()
    inbox.answersSockets = false
    let chat = try await started(inbox)
    for _ in 0..<2 { inbox.stub("GET session", 401, ["error": "Expired."]) }
    let letGo = inbox.server.hold { $0.method == "GET" }
    async let one = chat.resume()
    async let other = chat.resume()
    #expect(await eventually { inbox.asked("session", "GET").count == 2 })
    letGo()
    letGo()
    #expect(try await [one, other] == [false, false])
    #expect(await chat.hasSession == false)
    await chat.dispose()
  }

  @Test("follows the visitor when another of their devices has moved on")
  func movedOn() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    inbox.moveOn()
    try await chat.send("From the first phone")
    #expect(chat.state.conversation?.id == "conv_2")
    #expect(chat.state.messages.map(\.body) == ["From the first phone"])
    await chat.dispose()
  }

  @Test("tries once: refused in the new one as well, it fails and can be retried")
  func once() async throws {
    let inbox = AssistantInbox()
    inbox.answersSockets = false
    inbox.closesAtOnce = true
    let chat = try await started(inbox)
    inbox.endConversation(silently: true)
    let refused = await caughtCnctError { try await chat.send("Hello", clientKey: "k3") }
    #expect(refused?.code == .conversationClosed)
    #expect(inbox.sessions == 2)
    #expect(chat.state.messages.last?.failed == true)
    inbox.closesAtOnce = false
    try await chat.retry("k3")
    #expect(chat.state.conversation?.id == "conv_3")
    #expect(chat.state.messages.map(\.clientKey) == ["k3"])
    await chat.dispose()
  }

  @Test("fails with why, where a new conversation cannot be started")
  func cannotStart() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    inbox.endConversation()
    #expect(await eventually { chat.state.status == .ended })
    inbox.stub("POST \(visitorKey)/session", 409, ["error": "This chat is not accepting messages right now."])
    let why = await caughtCnctError { try await chat.send("Hello", clientKey: "k4") }
    #expect(why?.message == "This chat is not accepting messages right now.")
    #expect(chat.state.messages.last?.failed == true)
    try await chat.retry("k4")
    #expect(chat.state.conversation?.id == "conv_2")
    await chat.dispose()
  }

  @Test("brings along what never got there, with its way back")
  func failedStays() async throws {
    let inbox = AssistantInbox()
    inbox.answersSockets = false
    let chat = try await started(inbox)
    inbox.stub("POST messages", 500, ["error": "No."])
    _ = await caughtCnctError { try await chat.send("Lost") }
    inbox.endConversation(silently: true)
    try await chat.send("New")
    #expect(chat.state.messages.map(\.body).sorted() == ["Lost", "New"])
    let lost = try #require(chat.state.failed.first?.clientKey)
    try await chat.retry(lost)
    #expect(chat.state.failed == [])
    #expect(chat.state.conversation?.id == "conv_2")
    await chat.dispose()
  }
}

@Suite("Files and a conversation that has closed")
struct FilesAfterCloseTests {
  @Test("does not move them, wherever the conversation went in the meantime", arguments: [true, false])
  func stay(socket: Bool) async throws {
    let inbox = AssistantInbox()
    inbox.answersSockets = socket
    let chat = try await started(inbox)
    let stale = try await chat.upload(bill)
    let watch = Watch(chat)
    inbox.endConversation(silently: true)
    let refused = await caughtCnctError { try await chat.send("The bill", attachments: [stale]) }
    #expect(refused?.code == .conversationClosed)
    #expect(inbox.sessions == 1, "and starts nothing over it")
    #expect(await watch.hears(["closed", "error conversation_closed"]), "but the close is news")

    try await chat.send("Hello?")
    #expect(chat.state.conversation?.id == "conv_2")
    let before = inbox.sends.count
    let again = await caughtCnctError { try await chat.send("The bill", attachments: [stale]) }
    #expect(again?.code == .conversationClosed)
    #expect(inbox.sends.count == before, "not even asked")
    #expect(chat.state.conversation?.status == .open, "and the new one is not over")
    await chat.dispose()
  }

  @Test("does not send them after the visitor ended it, and says why")
  func filesAfterTheirOwnEnd() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    let file = try await chat.upload(bill)
    try await chat.end()
    let refused = await caughtCnctError { _ = try await chat.send("The bill", attachments: [file]) }
    #expect(refused?.code == .conversationClosed)
    #expect(inbox.sessions == 1)
    await chat.dispose()
  }

  @Test("says it has closed when an upload is how it finds out")
  func uploadFindsOut() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    let watch = Watch(chat)
    inbox.endConversation(silently: true)
    #expect(await caughtCnctError { _ = try await chat.upload(bill) }?.code == .conversationClosed)
    #expect(chat.state.status == .ended)
    // The frame that crossed with the refusal is not a second close, and nothing signs in again.
    inbox.endConversation()
    #expect(await watch.hears(["closed"]))
    #expect(chat.state.status == .ended)
    _ = try await chat.upload(bill)
    #expect(chat.state.conversation?.id == "conv_2")
    await chat.dispose()
  }

  @Test("uploads into a new one, and the message goes with it")
  func uploads() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    inbox.endConversation()
    #expect(await eventually { chat.state.status == .ended })
    let attachment = try await chat.upload(bill)
    #expect(chat.state.conversation?.id == "conv_2")
    let message = try await chat.send("The bill", attachments: [attachment])
    #expect(message.attachments.count == 1)
    #expect(inbox.sessions == 2)
    await chat.dispose()
  }
}

@Suite("A close nobody was connected to hear")
struct MissedCloseTests {
  @Test("is announced when the connection comes back and is refused, and the visitor is kept")
  func refusedBack() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    let watch = Watch(chat)
    let log = EventLog(chat.events)
    inbox.endConversation(silently: true)
    inbox.sockets.last.serverClose(1006)
    #expect(await eventually { chat.state.status == .ended })
    #expect(await watch.hears(["closed"]))
    #expect(log.count { $0 == .unauthenticated } == 0)
    #expect(await chat.hasSession)
    try await chat.send("Still me")
    #expect(chat.state.conversation?.id == "conv_2")
    await chat.dispose()
  }

  @Test("is announced once where the status is all that arrived")
  func statusOnly() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    let watch = Watch(chat)
    inbox.endConversation(silently: true)
    inbox.sockets.last.push(["type": "chat.conversation.updated", "payload": ["status": "CLOSED"]])
    #expect(await watch.hears(["conversation conv_1", "closed"]))
    #expect(chat.state.status == .ended)
    await chat.dispose()
  }

  @Test("tries again after a pause when the refusal was about neither")
  func triesAgain() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    inbox.refusesSockets = true
    let before = inbox.asked("session", "GET").count
    inbox.sockets.last.serverClose(1006)
    #expect(await eventually { inbox.asked("session", "GET").count > before })
    try await Task.sleep(nanoseconds: 60_000_000)
    #expect(chat.state.status == .offline)
    #expect(await chat.hasSession)
    #expect(inbox.asked("session", "GET").count == before + 1, "not at once")
    inbox.refusesSockets = false
    #expect(await eventually { chat.state.status == .live })
    await chat.dispose()
  }

  @Test("is announced when the session is read back, once")
  func announced() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    let watch = Watch(chat)
    inbox.endConversation(silently: true)
    try await chat.resume()
    #expect(chat.state.status == .ended)
    try await chat.resume()
    // Nor when the frame that was on its way turns up.
    inbox.endConversation()
    #expect(await watch.hears(["closed"]))
    await chat.dispose()
  }

  @Test("is announced when another of their devices has begun the next one")
  func replaced() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    let watch = Watch(chat)
    inbox.moveOn()
    inbox.sockets.last.serverClose(1006)
    #expect(await watch.hears(["closed", "conversation conv_2"]))
    #expect(chat.state.status == .live)
    try await chat.send("Here now")
    #expect(inbox.sockets.sockets.count == 2, "the new connection is already the new conversation's")
    #expect(inbox.asked("messages").isEmpty, "and still in use")
    #expect(inbox.sessions == 1)
    #expect(chat.state.conversation?.id == "conv_2")
    await chat.dispose()
  }

  @Test("lets go of a connection that belongs to the one that was replaced")
  func replacedUnderTheSocket() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    let watch = Watch(chat)
    inbox.moveOn()
    try await chat.resume()
    #expect(await eventually { chat.state.status == .live && inbox.sockets.sockets.count == 2 })
    try await chat.send("Here now")
    #expect(await watch.hears(["closed", "conversation conv_2"]))
    #expect(inbox.sessions == 1)
    await chat.dispose()
  }

  @Test("is announced when starting is how the next one turns up")
  func replacedByStart() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    let watch = Watch(chat)
    inbox.moveOn()
    try await chat.start()
    #expect(await eventually { chat.state.status == .live && inbox.sockets.sockets.count == 2 })
    try await chat.send("Here now")
    #expect(await watch.hears(["closed", "conversation conv_2"]))
    #expect(inbox.sessions == 2)
    await chat.dispose()
  }

  @Test("a late refusal by the replaced one is not a close of the next")
  func refusedByTheReplaced() async throws {
    let inbox = AssistantInbox()
    inbox.answersSockets = false
    let chat = try await started(inbox)
    let watch = Watch(chat)
    inbox.stub("POST messages", 409, ["error": "This conversation has ended."])
    let letGo = inbox.server.hold { $0.url.path == "/api/chat/public/messages" }
    async let sending = chat.send("Slow")
    #expect(await eventually { inbox.sends.count == 1 })
    inbox.moveOn()
    try await chat.resume()
    // Once for the refusal, once for the one it goes to.
    letGo()
    letGo()
    #expect(try await sending.body == "Slow")
    #expect(await watch.hears(["closed", "conversation conv_2"]))
    #expect(inbox.sessions == 1)
    #expect(chat.state.conversation?.status == .open)
    await chat.dispose()
  }

  @Test("comes back to life where the next one was begun elsewhere, with nothing said twice")
  func replacedAfterClose() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    let watch = Watch(chat)
    inbox.endConversation()
    #expect(await eventually { chat.state.status == .ended })
    inbox.moveOn()
    try await chat.resume()
    #expect(await eventually { chat.state.status == .live })
    #expect(await watch.hears(["conversation conv_1", "closed", "conversation conv_2"]))
    await chat.dispose()
  }

  @Test("is announced when signing in is how it comes out")
  func signedIn() async throws {
    let inbox = AssistantInbox()
    let chat = try await started(inbox)
    let watch = Watch(chat)
    inbox.endConversation(silently: true)
    try await chat.identify(CnctChatIdentity(userId: "u1", userHash: "hash"))
    #expect(chat.state.status == .ended)
    #expect(await watch.hears(["closed"]))
    await chat.dispose()
  }

  @Test("an answer about a token no longer held is let go", arguments: [200, 401])
  func lateAnswer(status: Int) async throws {
    let inbox = AssistantInbox()
    inbox.answersSockets = false
    let chat = try await started(inbox)
    let log = EventLog(chat.events)
    let old = conversationJson(id: "conv_0", status: "CLOSED")
    inbox.stub("GET session", status, status == 200 ? ["conversation": old, "messages": []] : ["error": "Expired."])
    let letGo = inbox.server.hold { $0.method == "GET" && $0.headers["x-chat-token"] == "visitor-token-1" }
    async let reading = chat.resume()
    #expect(await eventually { inbox.asked("session", "GET").count == 1 })
    try await chat.identify(CnctChatIdentity(userId: "u1", userHash: "hash"))
    letGo()
    #expect(try await reading)
    #expect(await chat.hasSession)
    #expect(chat.state.conversation?.id == "conv_1")
    #expect(chat.state.conversation?.status == .open)
    #expect(log.count { $0 == .closed || $0 == .unauthenticated } == 0)
    await chat.dispose()
  }

  @Test("is not news about a conversation this client never knew")
  func neverKnown() async throws {
    let inbox = AssistantInbox()
    let store = CnctMemoryTokenStore()
    let first = inbox.client(store: store)
    try await first.start(displayName: "Layla")
    await first.dispose()
    inbox.endConversation(silently: true)

    let chat = inbox.client(store: store)
    let watch = Watch(chat)
    try await chat.resume()
    #expect(chat.state.status == .ended)
    #expect(await watch.hears([]))
    await chat.dispose()
  }

  @Test("starts over from a stored session nobody has read back")
  func startsOver() async throws {
    let inbox = AssistantInbox()
    let store = CnctMemoryTokenStore()
    let first = inbox.client(store: store)
    try await first.start(displayName: "Layla")
    await first.dispose()
    inbox.endConversation(silently: true)

    let chat = inbox.client(store: store)
    let watch = Watch(chat)
    async let back = chat.send("I am back")
    async let hello = chat.send("Hello?")
    _ = try await (back, hello)
    #expect(chat.state.conversation?.id == "conv_2")
    #expect(inbox.sessions == 2)
    #expect(await watch.hears(["conversation conv_2"]))
    await chat.dispose()
  }
}
