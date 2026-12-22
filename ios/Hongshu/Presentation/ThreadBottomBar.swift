import SwiftUI

struct ThreadBottomBar: View {
    @Environment(ReaderStore.self) private var store
    @Environment(ReaderScene.self) private var scene
    @Environment(\.readerReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let thread: ThreadState

    var body: some View {
        VStack(spacing: 0) {
            if thread.canJump {
                Button {
                    withAnimation(reduceMotion ? nil : .snappy) { thread.jumpToLatest() }
                } label: {
                    Label(thread.newMessages ? String(localized: "New message") : String(localized: "Jump to latest"),
                          systemImage: "arrow.down")
                        .frame(minHeight: 44)
                        .padding(.horizontal, 6)
                }
                .buttonBorderShape(.capsule)
                .designSecondaryAction()
                .accessibilityIdentifier("thread.latest")
                .padding(.vertical, 4)
            }
            if let message = store.suggestion, store.shouldShowSuggestion(in: scene.id) {
                ArrivalHint(item: message) {
                    scene.showInbox()
                    scene.inbox.thread = ThreadState(sender: message.sender, focusID: message.id)
                    store.dismissSuggestion()
                }
                .padding(.horizontal)
                .padding(.vertical, 6)
                .readerBarBackground(reduceTransparency: reduceTransparency)
            }
        }
    }
}
