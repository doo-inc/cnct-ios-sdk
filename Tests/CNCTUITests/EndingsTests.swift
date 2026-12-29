import CNCT
import Foundation
import Testing

@testable import CNCTUI

@Suite("Seeing a conversation end")
struct EndingsTests {
  private func state(_ id: String?, _ status: CnctConversationStatus = .open) -> CnctChatState {
    CnctChatState(
      status: .live,
      conversation: id.map { CnctChatConversation(id: $0, status: status, startedAt: Date(), withPerson: false) })
  }

  private func watch(_ endings: inout CnctChatEndings, _ states: [CnctChatState]) -> [Bool] {
    var said: [Bool] = []
    for state in states { said.append(endings.ended(by: state)) }
    return said
  }

  @Test("each one is said once, however often it is drawn")
  func once() {
    var endings = CnctChatEndings()
    let seen = [state("a"), state("a"), state("a", .closed), state("a", .closed), state("b"), state("b", .closed)]
    let said = watch(&endings, seen)
    #expect(said == [false, false, true, false, false, true])
  }

  @Test("one replaced from another device ended too, and so does the one after it")
  func replaced() {
    var endings = CnctChatEndings()
    let seen = [state("a"), state("b"), state("b"), state("b", .closed)]
    let said = watch(&endings, seen)
    #expect(said == [false, true, false, true])
  }

  @Test("signing in goes through no conversation at all, and is not an ending by itself")
  func signedIn() {
    var endings = CnctChatEndings()
    let same = watch(&endings, [state("a"), state(nil), state("a")])
    #expect(same == [false, false, false])
    // But the person signed in may have been in another.
    let another = watch(&endings, [state(nil), state("b")])
    #expect(another == [false, true])
  }

  @Test("a stranger's next conversation replaces nothing")
  func forgotten() {
    var endings = CnctChatEndings()
    _ = watch(&endings, [state("a")])
    endings.forget()
    let next = watch(&endings, [state("b")])
    #expect(next == [false])
  }

  @Test("a server without conversation ids says nothing")
  func noIds() {
    var endings = CnctChatEndings()
    let said = watch(&endings, [state(""), state("")])
    #expect(said == [false, false])
  }
}
