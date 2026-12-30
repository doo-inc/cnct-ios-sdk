import Foundation
import Testing

@testable import CNCT

/// A line that has died without either end being told: the phone changed networks, or slept past what
/// the carrier keeps open. The socket still says it is open, HTTP works, and nothing arrives.

/// What the phone slept through: the clock moved, and no timer ran.
private final class Clock: @unchecked Sendable {
  let slept = Locked<TimeInterval>(0)
  var now: @Sendable () -> Date { { [slept] in Date().addingTimeInterval(slept.get) } }
}

private func client(
  _ inbox: AssistantInbox, pingEvery: TimeInterval = 25, answerWithin: TimeInterval = 10, clock: Clock = Clock(),
  _ change: (inout CnctConfig) -> Void = { _ in }
) -> CnctChatClient {
  var config = inbox.server.config
  change(&config)
  return CnctChatClient(
    config: config, credentials: try! CnctChatPublicKey(visitorKey), transport: inbox.server.transport(),
    socketFactory: inbox.sockets.make,
    patience: CnctPatience(pingEvery: pingEvery, answerWithin: answerWithin, now: clock.now))
}

private func connections(_ log: EventLog<CnctChatEvent>) -> [String] {
  log.events.compactMap {
    switch $0 {
    case .connected: return "connected"
    case .disconnected: return "disconnected"
    case .closed: return "closed"
    default: return nil
    }
  }
}

@Suite("A line that has gone quiet")
struct QuietLineTests {
  private let inbox = AssistantInbox()
  private var lines: [FakeSocket] { inbox.sockets.sockets }

  private func live(_ chat: CnctChatClient) async throws -> EventLog<CnctChatEvent> {
    let log = EventLog(chat.events)
    try await chat.start(displayName: "Layla")
    #expect(await eventually { connections(log) == ["connected"] })
    return log
  }

  @Test("is replaced once a ping goes unanswered")
  func replaced() async throws {
    let chat = client(inbox, pingEvery: 0.2, answerWithin: 0.2)
    let log = try await live(chat)
    lines[0].cut()

    #expect(await eventually { connections(log) == ["connected", "disconnected", "connected"] })
    #expect(lines.count == 2)
    #expect(lines[0].closedByClient == 1000)
    #expect(chat.state.status == .live)
    await chat.dispose()
  }

  @Test("is left alone while the server answers, however long the chat goes on")
  func leftAlone() async throws {
    let chat = client(inbox, pingEvery: 0.02, answerWithin: 5)
    let log = try await live(chat)
    #expect(await eventually { lines[0].pings >= 10 })
    #expect(lines.count == 1)
    #expect(connections(log) == ["connected"])
    await chat.dispose()
  }

  @Test("costs a message nothing but time: it goes again on the next line, once and in order")
  func carriesOver() async throws {
    let chat = client(inbox, answerWithin: 0.2)
    let log = try await live(chat)
    lines[0].cut()

    let first = Task { try await chat.send("Is anybody there?") }
    #expect(await eventually { connections(log) == ["connected", "disconnected"] })
    // Between the two lines: this one waits as well.
    let second = Task { try await chat.send("Hello?") }

    #expect(try await first.value.body == "Is anybody there?")
    #expect(try await second.value.body == "Hello?")
    #expect(chat.state.messages.map(\.body) == ["Is anybody there?", "Hello?"])
    #expect(!chat.state.messages.contains { $0.failed || $0.pending })
    #expect(inbox.asked("messages").isEmpty)
    #expect(lines.count == 2)
    await chat.dispose()
  }

  @Test("fails a message in its own time where no other line opens, and it can be retried")
  func noOtherLine() async throws {
    let chat = client(inbox, answerWithin: 0.1) {
      $0.sendTimeout = 0.5
      $0.connectTimeout = 1
    }
    _ = try await live(chat)
    lines[0].cut()
    inbox.answersSockets = false
    let error = await caughtCnctError { try await chat.send("Is anybody there?") }
    #expect(error?.code == .timeout)
    #expect(error?.isRetryable == true)

    // The line that never signed in is given up on, and from then on HTTP is what there is.
    #expect(await eventually { lines.count == 3 })
    try await chat.retry(try #require(chat.state.failed.first?.clientKey))
    #expect(chat.state.messages.map(\.body) == ["Is anybody there?"])
    #expect(inbox.asked("messages").count == 1)
    await chat.dispose()
  }

  @Test("leaves messages to HTTP on a network that swallows every socket")
  func onlyHTTP() async throws {
    inbox.answersSockets = false
    let chat = client(inbox) { $0.connectTimeout = 0.1 }
    try await chat.start(displayName: "Layla")
    #expect(try await chat.send("One").body == "One")
    #expect(await eventually { lines.count >= 2 })
    #expect(try await chat.send("Two").body == "Two")
    #expect(inbox.asked("messages").count == 2)
    await chat.dispose()
  }

  @Test("reloads until it works, for what was missed is nowhere else")
  func reloads() async throws {
    let chat = client(inbox)
    let log = try await live(chat)
    #expect(await eventually { inbox.asked("session", "GET").count == 1 })
    inbox.stub("GET session", 503, ["error": "No."])
    inbox.sockets.last.serverClose(1006)
    #expect(await eventually { inbox.asked("session", "GET").count == 3 })
    #expect(connections(log) == ["connected", "disconnected", "connected"])
    // It worked, so it is not asked again.
    try await Task.sleep(nanoseconds: 1_500_000_000)
    #expect(inbox.asked("session", "GET").count == 3)
    await chat.dispose()
  }

  @Test("is not what a server slow to store a message has")
  func slowServer() async throws {
    inbox.unanswered = ["Take your time"]
    let chat = client(inbox) { $0.sendTimeout = 0.2 }
    let log = try await live(chat)
    let error = await caughtCnctError { try await chat.send("Take your time") }
    #expect(error?.code == .timeout)
    #expect(lines[0].pings == 1)
    #expect(lines.count == 1)
    #expect(connections(log) == ["connected"])
    await chat.dispose()
  }

  @Test("is replaced by resume at once when nothing was heard for longer than a ping takes")
  func backFromSleep() async throws {
    let clock = Clock()
    let chat = client(inbox, clock: clock)
    let log = try await live(chat)
    lines[0].cut()
    clock.slept.set(300)

    #expect(try await chat.resume())

    #expect(lines.count == 2)
    #expect(await eventually { connections(log) == ["connected", "disconnected", "connected"] })
    #expect(try await chat.send("Back again").body == "Back again")
    await chat.dispose()
  }

  @Test("is replaced by resume even where reading the session back fails")
  func backFromSleepWithNoAnswer() async throws {
    let clock = Clock()
    let chat = client(inbox, clock: clock)
    _ = try await live(chat)
    #expect(await eventually { inbox.asked("session", "GET").count == 1 })
    lines[0].cut()
    clock.slept.set(300)
    inbox.stub("GET session", 503, ["error": "No."])

    await #expect(throws: CnctError.self) { try await chat.resume() }

    #expect(await eventually { lines.count == 2 && chat.state.status == .live })
    await chat.dispose()
  }

  @Test("is asked by resume when it was heard from a moment ago")
  func asked() async throws {
    let chat = client(inbox, answerWithin: 0.3)
    _ = try await live(chat)
    try await chat.resume()
    #expect(lines[0].pings == 1)
    try await Task.sleep(nanoseconds: 500_000_000)
    #expect(lines.count == 1)

    lines[0].cut()
    try await chat.resume()
    #expect(await eventually { lines.count == 2 && chat.state.status == .live })
    await chat.dispose()
  }

  @Test("is given up on when it never signs in")
  func neverSignsIn() async throws {
    inbox.answersSockets = false
    let chat = client(inbox) { $0.connectTimeout = 0.2 }
    try await chat.start(displayName: "Layla")
    #expect(chat.state.status == .connecting)
    inbox.answersSockets = true
    #expect(await eventually { lines.count == 2 && chat.state.status == .live })
    await chat.dispose()
  }

  @Test("may take as long as it likes to sign in where the app set no limit", arguments: [0, .infinity])
  func noLimit(limit: TimeInterval) async throws {
    let chat = client(inbox) { $0.connectTimeout = limit }
    _ = try await live(chat)
    #expect(lines.count == 1)
    await chat.dispose()
  }

  @Test("is let go of while requests are being made, and every one is answered")
  func requestsMeanwhile() async throws {
    let transport = inbox.server.transport()
    let done = Locked(false)
    let renewing = Task.detached { while !done.get { transport.connectAfresh() } }
    let answered = await withTaskGroup(of: Bool.self) { group in
      for _ in 0..<8 {
        group.addTask {
          for _ in 0..<60 {
            do { _ = try await transport.get("/api/chat/public/nowhere") } catch let error as CnctError {
              if error.status == nil { return false }
            } catch { return false }
          }
          return true
        }
      }
      return await group.allSatisfy { $0 }
    }
    done.set(true)
    await renewing.value
    #expect(answered)
  }

  @Test("is not asked anything after disconnect")
  func afterDisconnect() async throws {
    let chat = client(inbox, pingEvery: 0.1, answerWithin: 0.2)
    _ = try await live(chat)
    lines[0].cut()
    await chat.disconnect()
    try await Task.sleep(nanoseconds: 1_200_000_000)
    #expect(lines.count == 1)
    #expect(chat.state.status == .offline)
    await chat.dispose()
  }

  @Test("a conversation stays closed whatever the server says of it a moment later")
  func staysClosed() async throws {
    let chat = client(inbox)
    let log = try await live(chat)
    inbox.take()
    #expect(await eventually { chat.state.conversation?.withPerson == true })
    // Written into just as it closed, and open again on the server by the time it is read back.
    inbox.stub(
      "GET conversations/conv_1", 200,
      [
        "conversation": [
          "id": "conv_1", "status": "OPEN", "withPerson": true, "closedAt": .null, "ratable": true,
          "handover": ["waiting": false, "agentsOnline": true, "position": .null],
        ],
        "messages": [],
      ])
    inbox.endConversation()

    #expect(await eventually { chat.state.conversation?.ratable == true })
    #expect(connections(log).last == "closed")
    #expect(chat.state.status == .ended)
    #expect(chat.state.conversation?.status == .closed)
    #expect(chat.state.conversation?.withPerson == false)
    #expect(chat.state.conversation?.closedAt != nil)
    await chat.dispose()
  }
}
