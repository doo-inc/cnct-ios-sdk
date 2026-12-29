import CNCT

/// Which conversations the screen has seen end, so that each is said, and tidied up after, once.
///
/// Most end in front of it: the state says closed. One the visitor replaced from another of their
/// devices never does. The state goes from that conversation, open, straight to the next one, open.
struct CnctChatEndings {
  private var open: String?
  private var said: Set<String> = []

  /// True when this state is how a conversation turns out to have ended, the first time it is seen.
  mutating func ended(by state: CnctChatState) -> Bool {
    guard let conversation = state.conversation else { return false }
    guard conversation.isLive else {
      open = nil
      return said.insert(conversation.id).inserted
    }
    // A server from before conversations had ids says nothing about which one this is.
    guard !conversation.id.isEmpty else { return false }
    let before = open
    open = conversation.id
    guard let before, before != conversation.id else { return false }
    return said.insert(before).inserted
  }

  /// A stranger again: the next conversation does not take the place of the last visitor's.
  mutating func forget() { open = nil }
}
