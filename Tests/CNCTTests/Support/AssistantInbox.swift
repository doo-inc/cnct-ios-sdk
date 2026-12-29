import Foundation

@testable import CNCT

/// The platform as an app with its own assistant meets it: one open conversation per visitor, a
/// closed one that refuses to be written in over either transport, and a hand-over with a place in
/// line. A socket belongs to the conversation that was open when it signed in, as the real one does.
final class AssistantInbox: @unchecked Sendable {
  private let lock = NSRecursiveLock()
  private var number = 0
  private var closed = false
  private var withPerson = false
  private var asked = false
  private var stored: [CnctJSON] = []
  private var bound: [ObjectIdentifier: Int] = [:]
  private var stubs: [String: [(Int, CnctJSON)]] = [:]

  /// False on an inbox that is not set up for one, which then says nothing about it.
  var takesHandover = true
  /// False is the moment between connections, when everything goes over HTTP.
  var answersSockets = true
  /// Every socket refused, by a server whose sessions are otherwise fine.
  var refusesSockets = false
  /// Closed again the moment it opens.
  var closesAtOnce = false
  /// Bodies the socket takes and never answers, as when the connection dies under a send.
  var unanswered: Set<String> = []

  // Weak, because a client reads the conversation back a moment after a close, which can be after the
  // test that made this has finished with it.
  lazy var server = FakeServer { [weak self] in self?.answer($0) ?? (503, .null) }
  lazy var sockets = FakeSocketFactory { [weak self] in self?.heard($0, $1) }

  func client(store: any CnctTokenStore = CnctMemoryTokenStore()) -> CnctChatClient {
    CnctChatClient(
      config: server.config, credentials: try! CnctChatPublicKey(visitorKey), tokenStore: store,
      transport: server.transport(), socketFactory: sockets.make)
  }

  /// Answer the next request to a path with this instead, once.
  func stub(_ path: String, _ status: Int, _ body: CnctJSON) {
    locked { stubs[path, default: []].append((status, body)) }
  }

  /// Close the conversation. `silently` is a close nobody was connected to hear.
  func endConversation(silently: Bool = false) {
    locked { closed = true }
    if !silently { hearOfTheClose() }
  }

  /// Somebody on the team takes it. Only from here does the platform call it a person's, and it goes
  /// on doing so after the close.
  func take() {
    locked { withPerson = true }
    sockets.last.push([
      "type": "chat.conversation.updated",
      "payload": [
        "status": "OPEN", "withPerson": true, "assignee": ["kind": "person", "name": "Sara"],
        "handover": ["waiting": false, "agentsOnline": true, "position": .null],
      ],
    ])
  }

  /// The platform's order: the status, the close, and then it hangs up.
  private func hearOfTheClose() {
    let socket = sockets.last
    socket.push([
      "type": "chat.conversation.updated", "payload": ["status": "CLOSED", "withPerson": .bool(withPerson)],
    ])
    socket.push(["type": "chat.closed", "payload": [:]])
    socket.serverClose(1000)
  }

  /// Another of the visitor's devices starts the next conversation.
  func moveOn() { locked { open() } }

  func asked(_ path: String, _ method: String = "POST") -> [CnctJSON] {
    server.requests.filter { $0.method == method && $0.url.path == "/api/chat/public/\(path)" }.map(\.json)
  }
  /// Every attempt to write a message, over either transport.
  var sends: [CnctJSON] {
    asked("messages") + sockets.sockets.flatMap(\.frames).filter { $0["type"]?.stringValue == "send" }
  }
  var sessions: Int { asked("\(visitorKey)/session").count }

  private func locked<T>(_ body: () -> T) -> T {
    lock.lock()
    defer { lock.unlock() }
    return body()
  }

  private func open() {
    number += 1
    closed = false
    withPerson = false
    asked = false
    stored = []
  }

  private var waiting: Bool { asked && !withPerson && !closed }

  private var conversation: CnctJSON {
    var fields = conversationJson(id: "conv_\(number)", status: closed ? "CLOSED" : "OPEN").objectValue!
    fields["withPerson"] = .bool(withPerson)
    fields["assignee"] = .null
    if takesHandover {
      fields["handover"] = [
        "waiting": .bool(waiting), "agentsOnline": true, "position": waiting ? 3 : .null,
      ]
    }
    return .object(fields)
  }

  private func write(_ body: CnctJSON) -> CnctJSON {
    if let key = body["clientKey"]?.stringValue, let same = stored.first(where: { $0["clientKey"]?.stringValue == key }) {
      return same
    }
    var fields = messageJson(
      id: "msg_\(number)_\(stored.count)", speaker: "CALLER", body: body["body"]?.stringValue ?? "",
      clientKey: body["clientKey"]?.stringValue,
      attachments: (body["attachmentIds"]?.arrayValue ?? []).map { ["id": $0, "mimeType": "image/png", "sizeBytes": 20] }
    ).objectValue!
    if takesHandover, let from = body["from"] { fields["from"] = from }
    stored.append(.object(fields))
    return .object(fields)
  }

  private func answer(_ request: FakeServer.Request) -> (Int, CnctJSON) {
    locked {
      let path = request.url.path.replacingOccurrences(of: "/api/chat/public/", with: "")
      if stubs["\(request.method) \(path)"]?.isEmpty == false { return stubs["\(request.method) \(path)"]!.removeFirst() }
      let ended: (Int, CnctJSON) = (409, ["error": "This conversation has ended."])
      switch (request.method, path) {
      case ("POST", "\(visitorKey)/session"):
        if number == 0 || closed || request.headers["x-chat-token"] == nil { open() }
        let opened = conversation
        if closesAtOnce, number > 1 { closed = true }
        return (
          200,
          [
            "token": "visitor-token-1", "visitor": ["displayName": "Layla"], "conversation": opened,
            "messages": .array(stored),
          ]
        )
      case ("GET", "session"):
        return (200, ["visitor": ["displayName": "Layla"], "conversation": conversation, "messages": .array(stored)])
      case ("GET", "conversations/conv_\(number)"):
        return (200, ["conversation": conversation, "messages": .array(stored)])
      case ("POST", "\(visitorKey)/identify"):
        return (200, ["token": "signed-in-token", "visitor": ["displayName": "Layla", "identified": true]])
      case ("POST", "messages"):
        return closed ? ended : (200, write(request.json))
      case ("POST", "attachments"):
        return closed ? ended : (200, ["attachment": ["id": .string("att_\(number)"), "mimeType": "image/png", "sizeBytes": 20]])
      case ("POST", "close"):
        closed = true
        hearOfTheClose()
        return (200, ["ok": true])
      case ("POST", "handover"):
        guard takesHandover else { return (409, ["error": "Not here.", "code": "handover_unavailable"]) }
        guard !closed else { return (409, ["error": "This conversation has ended.", "code": "conversation_closed"]) }
        asked = true
        return (200, ["conversation": conversation])
      default:
        return (404, ["error": "not found"])
      }
    }
  }

  private func heard(_ socket: FakeSocket, _ frame: CnctJSON) {
    locked {
      guard answersSockets else { return }
      switch frame["type"]?.stringValue {
      case "auth":
        // The platform will not sign a socket in to a conversation that has closed, and says so with
        // the code it uses for a dead token.
        if closed || refusesSockets { return socket.serverClose(1008) }
        bound[ObjectIdentifier(socket)] = number
        socket.push(["type": "authenticated", "accepts": ["ping", "typing", "send"]])
      case "send":
        if unanswered.contains(frame["body"]?.stringValue ?? "") { return }
        let id = frame["id"] ?? .null
        if bound[ObjectIdentifier(socket)] != number {
          socket.push(["type": "error", "id": id, "code": "conversation_changed", "error": "It moved on."])
        } else if closed {
          socket.push(["type": "error", "id": id, "code": "conversation_closed", "error": "It has ended."])
        } else {
          socket.push(["type": "ack", "id": id, "message": write(frame)])
        }
      default:
        return
      }
    }
  }
}
