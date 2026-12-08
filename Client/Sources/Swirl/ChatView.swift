#if canImport(SwiftUI)
import SwiftUI
import SwirlKit

struct ChatView: View {
    @ObservedObject var model: SessionModel
    let roomID: UInt32

    @State private var input = ""
    @State private var editingTopic = false
    @State private var topicDraft = ""
    @FocusState private var inputFocused: Bool

    private var session: WiredSession { model.session }
    private var room: ChatRoom? { session.rooms[roomID] }

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                topicBar
                Divider()
                transcript
                Divider()
                inputBar
            }
            .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)

            UserListView(model: model, roomID: roomID)
                .frame(minWidth: 170, idealWidth: 210, maxWidth: 320)
        }
        .onAppear {
            session.activeRoom = roomID
            session.markRoomRead(roomID)
            inputFocused = true
        }
        .onDisappear {
            if session.activeRoom == roomID { session.activeRoom = nil }
        }
        .alert("Change Topic", isPresented: $editingTopic) {
            TextField("Topic", text: $topicDraft)
            Button("Set Topic") { session.setTopic(topicDraft, in: roomID) }
            Button("Cancel", role: .cancel) {}
        }
        .toolbar {
            ToolbarItem {
                if roomID != Wired.publicChat {
                    Button {
                        session.leave(roomID)
                        model.selection = .chat(1)
                    } label: {
                        Label("Leave Chat", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                    .help("Leave this private chat")
                }
            }
        }
    }

    private var canChangeTopic: Bool {
        roomID != Wired.publicChat || session.privileges.has(.changeTopic)
    }

    private var topicBar: some View {
        HStack(alignment: .firstTextBaseline) {
            if let topic = room?.topic, !topic.text.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Format.linkified(topic.text))
                        .lineLimit(2)
                        .textSelection(.enabled)
                    Text("Set by \(topic.nick)" + (topic.date.map { " on \(Format.dateTime.string(from: $0))" } ?? ""))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            } else {
                Text(roomID == Wired.publicChat ? "No topic" : "Private chat")
                    .foregroundColor(.secondary)
            }
            Spacer()
            if canChangeTopic {
                Button("Edit Topic") {
                    topicDraft = room?.topic?.text ?? ""
                    editingTopic = true
                }
                .buttonStyle(.link)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(room?.lines ?? []) { line in
                        ChatLineView(line: line, myID: session.myID)
                            .id(line.id)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .chatFont()
            }
            .onChange(of: room?.lines.last?.id) { last in
                if let last {
                    withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(last, anchor: .bottom) }
                }
                session.markRoomRead(roomID)
            }
            .onAppear {
                if let last = room?.lines.last?.id { proxy.scrollTo(last, anchor: .bottom) }
            }
        }
    }

    private var inputBar: some View {
        TextField("Message", text: $input, axis: .vertical)
            .spellChecked()
            .chatFont()
            .textFieldStyle(.plain)
            // Nothing can be sent while reconnecting; typed text stays put.
            .disabled(session.status != .connected)
            .lineLimit(1...5)
            .focused($inputFocused)
            .onSubmit(send)
            .padding(10)
    }

    /// Plain text is said in the chat; a few IRC-style commands are understood.
    private func send() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        input = ""
        guard !text.isEmpty else { return }

        if text.hasPrefix("/") && !text.hasPrefix("//") {
            let parts = text.dropFirst().split(separator: " ", maxSplits: 1)
            let command = parts.first.map { $0.lowercased() } ?? ""
            let argument = parts.count > 1 ? String(parts[1]) : ""
            switch command {
            case "me": session.action(argument, in: roomID); return
            case "topic": session.setTopic(argument, in: roomID); return
            case "nick" where !argument.isEmpty: UserDefaults.standard.set(argument, forKey: Preferences.nickKey); return
            case "status", "away": UserDefaults.standard.set(argument, forKey: Preferences.statusKey); return
            case "broadcast": session.broadcast(argument); return
            case "clear": session.clearChat(roomID); return
            default: break
            }
        }
        session.say(text.hasPrefix("//") ? String(text.dropFirst()) : text, in: roomID)
    }
}

struct ChatLineView: View {
    let line: ChatLine
    let myID: UInt32

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(Format.time.string(from: line.date))
                .chatFont(scale: 0.82)
                .monospacedDigit()
                .foregroundColor(.secondary)
            content
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch line.kind {
        case .say(let nick, let userID):
            Text(nick + ": ").bold().foregroundColor(userID == myID ? .accentColor : .primary)
                + Text(Format.linkified(line.text))
        case .action(let nick, _):
            Text("• \(nick) ").italic() + Text(Format.linkified(line.text)).italic()
        case .event:
            Text(line.text).foregroundColor(.secondary)
        case .broadcast(let nick):
            Text("Broadcast from \(nick): ").bold().foregroundColor(.orange) + Text(Format.linkified(line.text))
        }
    }
}

struct UserListView: View {
    @ObservedObject var model: SessionModel
    let roomID: UInt32

    @State private var removal: Removal?
    @State private var reason = ""

    private struct Removal {
        let user: User
        let ban: Bool
    }

    private var session: WiredSession { model.session }

    var body: some View {
        List(session.rooms[roomID]?.users ?? []) { user in
            UserRow(user: user, isMe: user.id == session.myID)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    if user.id != session.myID { model.openConversation(with: user.id) }
                }
                .contextMenu { menu(for: user) }
        }
        .listStyle(.inset(alternatesRowBackgrounds: false))
        .alert(removal.map { "\($0.ban ? "Ban" : "Kick") \($0.user.nick)" } ?? "",
               isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
               presenting: removal) { r in
            TextField("Reason (optional)", text: $reason)
            Button(r.ban ? "Ban" : "Kick", role: .destructive) {
                if r.ban { session.ban(r.user.id, reason: reason) } else { session.kick(r.user.id, reason: reason) }
                reason = ""
            }
            Button("Cancel", role: .cancel) { reason = "" }
        }
    }

    @ViewBuilder
    private func menu(for user: User) -> some View {
        let isMe = user.id == session.myID
        Button("Send Message") { model.openConversation(with: user.id) }
            .disabled(isMe)
        Button("Get Info") { model.showInfo(user.id) }
            .disabled(!session.privileges.has(.getUserInfo))
        Divider()
        Button("Start Private Chat") { session.startPrivateChat(inviting: user.id) }
            .disabled(isMe)
        let otherRooms = session.privateRooms.filter { $0.user(user.id) == nil }
        if !otherRooms.isEmpty && !isMe {
            Menu("Invite to Private Chat") {
                ForEach(otherRooms) { room in
                    Button("Chat \(room.id) (\(room.users.map(\.nick).joined(separator: ", ")))") {
                        session.invite(user.id, to: room.id)
                    }
                }
            }
        }
        if session.privileges.has(.kickUsers) || session.privileges.has(.banUsers) {
            Divider()
            Button("Kick…") { removal = Removal(user: user, ban: false) }
                .disabled(isMe || !session.privileges.has(.kickUsers))
            Button("Ban…") { removal = Removal(user: user, ban: true) }
                .disabled(isMe || !session.privileges.has(.banUsers))
        }
    }
}

struct UserRow: View {
    let user: User
    var isMe = false

    var body: some View {
        HStack(spacing: 8) {
            UserIcon(data: user.image, size: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(user.nick + (isMe ? " (you)" : ""))
                    .foregroundColor(user.admin ? .red : .primary)
                    .lineLimit(1)
                if !user.status.isEmpty {
                    Text(user.status)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .opacity(user.idle ? 0.45 : 1)
        .help(user.idle ? "\(user.nick) is idle" : "\(user.login)@\(user.ip)")
        .padding(.vertical, 2)
    }
}

struct MessagesView: View {
    @ObservedObject var model: SessionModel
    @State private var input = ""

    private var session: WiredSession { model.session }

    var body: some View {
        HSplitView {
            List(selection: $model.selectedConversation) {
                ForEach(session.conversations) { conversation in
                    HStack {
                        UserIcon(data: session.user(conversation.id)?.image, size: 22)
                        Text(conversation.nick).lineLimit(1)
                        Spacer()
                    }
                    .badge(conversation.unread)
                    .tag(conversation.id)
                    .contextMenu {
                        Button("Close Conversation") {
                            if model.selectedConversation == conversation.id { model.selectedConversation = nil }
                            session.closeConversation(conversation.id)
                        }
                    }
                }
            }
            .frame(minWidth: 170, idealWidth: 200, maxWidth: 280)
            .overlay {
                if session.conversations.isEmpty {
                    Text("Double-click someone in the chat's user list to send a message.")
                        .font(.callout)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding()
                }
            }

            thread
                .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { activate(model.selectedConversation) }
        .onChange(of: model.selectedConversation) { activate($0) }
        .onDisappear { session.activeConversation = nil }
    }

    private func activate(_ id: UInt32?) {
        session.activeConversation = id
        if let id { session.markConversationRead(id) }
    }

    @ViewBuilder
    private var thread: some View {
        if let id = model.selectedConversation, let conversation = session.conversations.first(where: { $0.id == id }) {
            let online = session.user(id) != nil
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(conversation.messages) { message in
                                MessageBubble(message: message).id(message.id)
                            }
                        }
                        .padding(12)
                    }
                    .onChange(of: conversation.messages.last?.id) { last in
                        if let last { withAnimation { proxy.scrollTo(last, anchor: .bottom) } }
                        session.markConversationRead(id)
                    }
                    .onAppear {
                        if let last = conversation.messages.last?.id { proxy.scrollTo(last, anchor: .bottom) }
                    }
                }
                Divider()
                if online {
                    TextField("Message to \(conversation.nick)", text: $input, axis: .vertical)
                        .spellChecked()
                        .chatFont()
                        .textFieldStyle(.plain)
                        .lineLimit(1...5)
                        .padding(10)
                        .onSubmit {
                            let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
                            input = ""
                            if !text.isEmpty { session.sendPrivateMessage(text, to: id) }
                        }
                } else {
                    Text("\(conversation.nick) is no longer online.")
                        .foregroundColor(.secondary)
                        .padding(10)
                }
            }
        } else {
            Text("No conversation selected")
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct MessageBubble: View {
    let message: PrivateMessage

    var body: some View {
        HStack {
            if !message.incoming { Spacer(minLength: 60) }
            VStack(alignment: message.incoming ? .leading : .trailing, spacing: 2) {
                Text(Format.linkified(message.text))
                    .chatFont()
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(message.incoming ? Color.secondary.opacity(0.15) : Color.accentColor.opacity(0.85))
                    .foregroundColor(message.incoming ? .primary : .white)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                Text(Format.time.string(from: message.date))
                    .chatFont(scale: 0.75)
                    .foregroundColor(.secondary)
            }
            if message.incoming { Spacer(minLength: 60) }
        }
    }
}
#endif
