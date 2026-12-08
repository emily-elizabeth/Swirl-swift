#if canImport(SwiftUI)
import SwiftUI
import SwirlKit

struct NewsView: View {
    @ObservedObject var model: SessionModel
    @State private var composing = false
    @State private var draft = ""
    @State private var confirmClear = false

    private var session: WiredSession { model.session }

    var body: some View {
        List {
            // The session keeps the news oldest first; the newest goes on top.
            ForEach(session.news.reversed()) { post in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(post.nick).bold()
                        Spacer()
                        Text(Format.date(post.date))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Text(Format.linkified(post.text))
                        .chatFont()
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 6)
            }
        }
        .overlay {
            if session.news.isEmpty {
                Text("No news yet.").foregroundColor(.secondary)
            }
        }
        .toolbar {
            ToolbarItemGroup {
                Button {
                    session.reloadNews()
                } label: {
                    Label("Reload", systemImage: "arrow.clockwise")
                }
                if session.privileges.has(.clearNews) {
                    Button {
                        confirmClear = true
                    } label: {
                        Label("Clear News", systemImage: "trash")
                    }
                }
                Button {
                    composing = true
                } label: {
                    Label("Post", systemImage: "square.and.pencil")
                }
                .disabled(!session.privileges.has(.postNews))
            }
        }
        .confirmationDialog("Clear all news on this server?", isPresented: $confirmClear) {
            Button("Clear News", role: .destructive) { session.clearNews() }
        } message: {
            Text("This removes every post for everyone and can't be undone.")
        }
        .sheet(isPresented: $composing) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Post News").font(.headline)
                TextEditor(text: $draft)
                    .spellChecked()
                    .chatFont()
                    .frame(minWidth: 420, minHeight: 180)
                    .border(Color.secondary.opacity(0.3))
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { composing = false }
                        .keyboardShortcut(.cancelAction)
                    Button("Post") {
                        session.postNews(draft.trimmingCharacters(in: .whitespacesAndNewlines))
                        draft = ""
                        composing = false
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(20)
        }
    }
}
#endif
