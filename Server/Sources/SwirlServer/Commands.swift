import Foundation
import NIOCore
import NIOSSL

/// Command handling (RFC 2 §6). Runs on the server's event loop.
extension WiredServer {
    /// Commands allowed before a successful login.
    private static let preLoginCommands: Set<String> = [
        "HELLO", "NICK", "ICON", "STATUS", "CLIENT", "USER", "PASS", "PING", "BANNER",
    ]

    private static let knownCommands: Set<String> = [
        "BAN", "BANNER", "BROADCAST", "CLEARNEWS", "CLIENT", "COMMENT", "CREATEUSER", "CREATEGROUP",
        "DECLINE", "DELETE", "DELETEUSER", "DELETEGROUP", "EDITUSER", "EDITGROUP", "FOLDER", "GET",
        "GROUPS", "HELLO", "ICON", "INFO", "INVITE", "JOIN", "KICK", "LEAVE", "LIST", "LISTRECURSIVE",
        "ME", "MOVE", "MSG", "NEWS", "NICK", "PASS", "PING", "POST", "PRIVCHAT", "PRIVILEGES", "PUT", "READUSER",
        "READGROUP", "SAY", "SEARCH", "STAT", "STATUS", "TOPIC", "TRANSFER", "TYPE", "USER", "USERS", "WHO",
    ]

    func handle(_ command: Command, from client: Client) {
        // A client that was dropped may still have commands on the way.
        guard clients[client.id] === client else { return }
        // RFC 2 §6.2.32: PING must not affect the idle time.
        if command.name != "PING" { touch(client) }

        guard Self.knownCommands.contains(command.name) else {
            client.sendError(.commandNotRecognized)
            return
        }
        // RFC 2 §3.1: HELLO starts the conversation. Like the original server,
        // every other command sent before it is ignored, except PING.
        guard client.saidHello || command.name == "HELLO" || command.name == "PING" else { return }
        guard client.loggedIn || Self.preLoginCommands.contains(command.name) else {
            client.sendError(.permissionDenied)
            return
        }
        do {
            try dispatch(command, client)
        } catch let error as WiredError {
            client.sendError(error.message)
        } catch {
            Log.info("\(command.name) from \(client.nick) failed: \(error)")
            client.sendError(.commandFailed)
        }
    }

    private func dispatch(_ cmd: Command, _ c: Client) throws {
        switch cmd.name {
        // Login & session
        case "HELLO": hello(c)
        case "NICK": try nick(cmd, c)
        case "ICON": icon(cmd, c)
        case "STATUS": status(cmd, c)
        // The login name and client version are fixed once logged in; other
        // clients are shown them as facts about the session.
        case "CLIENT": if !c.loggedIn { c.clientVersion = cmd[0] }
        case "USER": if !c.loggedIn { c.login = cmd[0] }
        case "PASS": pass(cmd, c)
        case "PING": c.send(.pingReply, ["Pong"])
        case "BANNER": c.send(.serverBanner, [bannerBase64])
        case "PRIVILEGES": c.send(.privilegesSpecification, c.privileges.fields)

        // Chat & messaging
        case "WHO": try who(cmd, c)
        case "SAY": try say(cmd, c, action: false)
        case "ME": try say(cmd, c, action: true)
        case "MSG": try msg(cmd, c)
        case "BROADCAST": try broadcast(cmd, c)
        case "TOPIC": try topic(cmd, c)
        case "PRIVCHAT": privchat(c)
        case "INVITE": try invite(cmd, c)
        case "JOIN": try join(cmd, c)
        case "DECLINE": try decline(cmd, c)
        case "LEAVE": try leave(cmd, c)
        case "INFO": try info(cmd, c)
        case "KICK": try kick(cmd, c, ban: false)
        case "BAN": try kick(cmd, c, ban: true)

        // News
        case "NEWS": newsList(c)
        case "POST": try post(cmd, c)
        case "CLEARNEWS": try require(c, .clearNews); news.clear()

        // Files
        case "LIST": try list(cmd, c, recursive: false)
        case "LISTRECURSIVE": try list(cmd, c, recursive: true)
        case "STAT": try stat(cmd, c)
        case "SEARCH": search(cmd, c)
        case "FOLDER": try folder(cmd, c)
        case "DELETE": try delete(cmd, c)
        case "MOVE": try move(cmd, c)
        case "TYPE": try setType(cmd, c)
        case "COMMENT": try comment(cmd, c)
        case "GET": try get(cmd, c)
        case "PUT": try put(cmd, c)
        case "TRANSFER": break // only meaningful on the transfer port

        // Accounts
        case "CREATEUSER": try createUser(cmd, c)
        case "CREATEGROUP": try createGroup(cmd, c)
        case "EDITUSER": try editUser(cmd, c)
        case "EDITGROUP": try editGroup(cmd, c)
        case "DELETEUSER": try deleteUser(cmd, c)
        case "DELETEGROUP": try deleteGroup(cmd, c)
        case "READUSER": try readUser(cmd, c)
        case "READGROUP": try readGroup(cmd, c)
        case "USERS": try listUsers(c)
        case "GROUPS": try listGroups(c)

        default: c.sendError(.commandNotImplemented)
        }
    }

    // MARK: Helpers

    private func require(_ c: Client, _ key: Privileges.Key) throws {
        guard c.privileges.has(key) else { throw WiredError(.permissionDenied) }
    }

    private func id(_ cmd: Command, _ index: Int) throws -> UInt32 {
        guard let v = cmd.id(index) else { throw WiredError(.syntaxError) }
        return v
    }

    private func loggedInClient(_ id: UInt32) throws -> Client {
        guard let target = clients[id], target.loggedIn else { throw WiredError(.clientNotFound) }
        return target
    }

    /// To a client that may not look into drop boxes, nothing inside one
    /// exists: 520, whether the path is there or not. This comes before any
    /// look at the path itself, so that both cases also take the same time.
    private func hideDropBoxContents(_ path: String, from c: Client) throws {
        if !c.privileges.has(.viewDropboxes) && files.isInDropBox(path, includingSelf: false) {
            throw WiredError(.fileNotFound)
        }
    }

    /// A chat the client is in.
    private func memberChat(_ id: UInt32, _ c: Client) throws -> Chat {
        guard let chat = chats[id], chat.contains(c) else { throw WiredError(.permissionDenied) }
        return chat
    }

    // MARK: Login & session

    private func hello(_ c: Client) {
        guard !c.saidHello else { return }
        if isBanned(c.ip) {
            c.sendError(.banned)
            drop(c)
            return
        }
        c.saidHello = true
        c.send(.serverInfo, [appVersion, Wired.protocolVersion, config.name, config.description,
                             WiredDate.string(startTime), String(filesCount), String(filesSize)])
        c.channel.nioSSL_tlsVersion().whenSuccess { version in
            switch version {
            case .tlsv1: c.cipherName = "TLSv1"
            case .tlsv11: c.cipherName = "TLSv1.1"
            case .tlsv12: c.cipherName = "TLSv1.2"
            case .tlsv13: c.cipherName = "TLSv1.3"
            default: c.cipherName = ""
            }
        }
    }

    private func nick(_ cmd: Command, _ c: Client) throws {
        let new = cmd[0].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !new.isEmpty else { throw WiredError(.syntaxError) }
        guard new != c.nick else { return }
        c.nick = new
        if c.loggedIn { broadcastToAll(.statusChange, c.statusFields) }
    }

    private func icon(_ cmd: Command, _ c: Client) {
        c.icon = Int(cmd[0]) ?? 0
        var imageChanged = false
        if cmd.fields.count > 1, cmd[1] != c.image {
            c.image = cmd[1]
            imageChanged = true
        }
        guard c.loggedIn else { return }
        broadcastToAll(.statusChange, c.statusFields)
        if imageChanged { broadcastToAll(.clientImageChange, [String(c.id), c.image]) }
    }

    private func status(_ cmd: Command, _ c: Client) {
        c.status = cmd[0]
        if c.loggedIn { broadcastToAll(.statusChange, c.statusFields) }
    }

    private func pass(_ cmd: Command, _ c: Client) {
        guard !c.loggedIn else { return }
        if isBanned(c.ip) {
            c.sendError(.banned)
            drop(c)
            return
        }
        if c.login.isEmpty { c.login = "guest" }
        guard let account = accounts.authenticate(login: c.login, password: cmd[0]) else {
            Log.info("Login as \"\(c.login)\" from \(c.ip) failed")
            c.sendError(.loginFailed)
            return
        }

        c.account = account
        c.privileges = accounts.effectivePrivileges(for: account)
        c.loggedIn = true
        c.loginTime = Date()
        c.lastActive = Date()
        if c.nick.isEmpty { c.nick = c.login }

        c.send(.loginSucceeded, [String(c.id)])
        publicChat.broadcast(.clientJoin, c.userListFields(chat: Wired.publicChat))
        publicChat.members.append(c)
        if let topic = publicChat.topic { c.send(.chatTopic, topic.fields(chat: Wired.publicChat)) }

        Log.info("\(c.nick) (\(c.login)) logged in from \(c.ip) using \(c.clientVersion.isEmpty ? "an unknown client" : c.clientVersion)")
    }

    /// Ends a client's session at once and closes its connection. The TLS
    /// shutdown goes out behind what was already written to the client; if the
    /// peer isn't reading, the TLS handler gives up after its shutdown timeout
    /// (5 seconds) and closes anyway.
    private func drop(_ client: Client) {
        clientDisconnected(client)
        // Nothing that was just sent to it may still be waiting for a flush.
        client.channel.flush()
        client.channel.close(promise: nil)
    }

    // MARK: Chat & messaging

    private func who(_ cmd: Command, _ c: Client) throws {
        let chatID = try id(cmd, 0)
        let chat = try memberChat(chatID, c)
        c.reply {
            // Join order, oldest first, so it matches how 302 joins append.
            for member in chat.members { c.send(.userList, member.userListFields(chat: chatID)) }
            c.send(.userListDone, [String(chatID)])
        }
    }

    private func say(_ cmd: Command, _ c: Client, action: Bool) throws {
        let chatID = try id(cmd, 0)
        let chat = try memberChat(chatID, c)
        let message = cmd.fields.dropFirst().joined(separator: Wired.fs)
        guard !message.isEmpty else { return }
        chat.broadcast(action ? .actionChat : .chat, [String(chatID), String(c.id), message])
    }

    private func msg(_ cmd: Command, _ c: Client) throws {
        let target = try loggedInClient(try id(cmd, 0))
        let message = cmd.fields.dropFirst().joined(separator: Wired.fs)
        guard !message.isEmpty else { return }
        target.send(.privateMessage, [String(c.id), message])
    }

    private func broadcast(_ cmd: Command, _ c: Client) throws {
        try require(c, .broadcast)
        let message = cmd.fields.joined(separator: Wired.fs)
        guard !message.isEmpty else { return }
        broadcastToAll(.broadcast, [String(c.id), message])
    }

    private func topic(_ cmd: Command, _ c: Client) throws {
        let chatID = try id(cmd, 0)
        let chat = try memberChat(chatID, c)
        if chatID == Wired.publicChat { try require(c, .changeTopic) }
        let text = cmd.fields.dropFirst().joined(separator: Wired.fs)
        let topic = ChatTopic(nick: c.nick, login: c.login, ip: c.ip, time: Date(), topic: text)
        chat.topic = topic
        chat.broadcast(.chatTopic, topic.fields(chat: chatID))
    }

    private func privchat(_ c: Client) {
        // RFC 2 §2.1: private chat ids are random, so they can't be guessed.
        // Not above Int32.max, like the original server's: the classic Mac
        // client reads ids as signed numbers and can't address a higher one.
        var chatID: UInt32
        repeat { chatID = UInt32.random(in: 2...UInt32(Int32.max)) } while chats[chatID] != nil
        let chat = Chat(id: chatID)
        chat.members.append(c)
        chats[chatID] = chat
        c.send(.privateChatCreated, [String(chatID)])
    }

    private func invite(_ cmd: Command, _ c: Client) throws {
        let target = try loggedInClient(try id(cmd, 0))
        let chatID = try id(cmd, 1)
        let chat = try memberChat(chatID, c)
        guard chatID != Wired.publicChat, !chat.contains(target) else { return }
        chat.invited.insert(target.id)
        target.send(.privateChatInvitation, [String(chatID), String(c.id)])
    }

    private func join(_ cmd: Command, _ c: Client) throws {
        let chatID = try id(cmd, 0)
        guard let chat = chats[chatID] else { throw WiredError(.permissionDenied) }
        guard !chat.contains(c) else { return }
        guard chat.invited.contains(c.id) else { throw WiredError(.permissionDenied) }
        chat.invited.remove(c.id)
        chat.broadcast(.clientJoin, c.userListFields(chat: chatID))
        chat.members.append(c)
        if let topic = chat.topic { c.send(.chatTopic, topic.fields(chat: chatID)) }
    }

    private func decline(_ cmd: Command, _ c: Client) throws {
        let chatID = try id(cmd, 0)
        guard let chat = chats[chatID], chat.invited.contains(c.id) else { return }
        chat.invited.remove(c.id)
        chat.broadcast(.privateChatDeclined, [String(chatID), String(c.id)])
    }

    private func leave(_ cmd: Command, _ c: Client) throws {
        let chatID = try id(cmd, 0)
        guard chatID != Wired.publicChat, let chat = chats[chatID], chat.contains(c) else { return }
        chat.remove(c)
        chat.broadcast(.clientLeave, [String(chatID), String(c.id)])
        if chat.members.isEmpty { chats[chatID] = nil }
    }

    private func info(_ cmd: Command, _ c: Client) throws {
        try require(c, .getUserInfo)
        let t = try loggedInClient(try id(cmd, 0))
        let viewDropBoxes = c.privileges.has(.viewDropboxes)
        let mine = transfers.filter { $0.client === t && $0.state == .running && (viewDropBoxes || !$0.inDropBox) }
        let downloads = mine.filter { $0.kind == .download }.map(\.infoField).joined(separator: Wired.gs)
        let uploads = mine.filter { $0.kind == .upload }.map(\.infoField).joined(separator: Wired.gs)
        c.send(.clientInfo, [
            String(t.id), Encode.bool(t.idle), Encode.bool(t.admin), String(t.icon), t.nick, t.login,
            t.ip, t.host, t.clientVersion, t.cipherName, String(t.cipherBits),
            WiredDate.string(t.loginTime), WiredDate.string(t.lastActive),
            downloads, uploads, t.status, t.image,
        ])
    }

    private func kick(_ cmd: Command, _ c: Client, ban: Bool) throws {
        try require(c, ban ? .banUsers : .kickUsers)
        let target = try loggedInClient(try id(cmd, 0))
        guard !target.privileges.has(.cannotBeKicked) else { throw WiredError(.cannotBeDisconnected) }
        let message = cmd.fields.dropFirst().joined(separator: Wired.fs)

        broadcastToAll(ban ? .clientBanned : .clientKicked, [String(target.id), String(c.id), message])
        // The 306/307 already told everyone, so the public chat gets no 303.
        publicChat.remove(target)
        if ban { bans[target.ip] = Date().addingTimeInterval(TimeInterval(config.banTime)) }
        Log.info("\(c.nick) \(ban ? "banned" : "kicked") \(target.nick) (\(target.ip))\(message.isEmpty ? "" : ": \(message)")")
        drop(target)
    }

    // MARK: News

    private func newsList(_ c: Client) {
        // RFC 2 §7.3.13 says "ascending", but the original server sends the
        // newest post first and classic clients show the posts as they arrive.
        c.reply {
            for post in news.posts.reversed() { c.send(.news, post.fields) }
            c.send(.newsDone, ["Done"])
        }
    }

    private func post(_ cmd: Command, _ c: Client) throws {
        try require(c, .postNews)
        let text = cmd.fields.joined(separator: Wired.fs)
        guard !text.isEmpty else { return }
        let post = NewsPost(nick: c.nick, date: Date(), post: text)
        news.add(post)
        broadcastToAll(.newsPosted, post.fields)
    }

    // MARK: Files

    /// LIST, and LISTRECURSIVE, which is not in RFC 2. The original server has
    /// it since 1.3, and its clients send it for folder transfers whatever
    /// version the server announces. Its reply is that of LIST, with
    /// everything below the folder in it.
    private func list(_ cmd: Command, _ c: Client, recursive: Bool) throws {
        let (path, url) = try files.resolve(cmd[0])
        let files = self.files
        let privileges = c.privileges
        let viewDropBoxes = privileges.has(.viewDropboxes)
        offload(for: c, { () -> ([FileEntry], Int64) in
            // A drop box, and any path below it, is an empty folder to a client
            // that may not look into it, whether that path exists or not. The
            // free space is that of the box, which is there in either case.
            let box = viewDropBoxes ? nil : files.dropBox(containing: path, includingSelf: true)
            guard box != nil || files.exists(url).isDirectory else { throw WiredError(.fileNotFound) }
            let entries = box != nil ? []
                : recursive ? files.listRecursive(path: path, includeDropBoxes: viewDropBoxes)
                : files.list(path: path, viewDropBoxes: viewDropBoxes)
            let free = files.canUpload(into: path, privileges: privileges)
                ? files.freeSpace(at: box.map(files.url(for:)) ?? url) : 0
            return (entries, free)
        }) { result in
            guard case .success(let (entries, free)) = result else { c.sendError(.fileNotFound); return }
            c.reply {
                for e in entries { c.send(.fileListing, e.listingFields) }
                c.send(.fileListingDone, [path, String(free)])
            }
        }
    }

    private func stat(_ cmd: Command, _ c: Client) throws {
        let (path, url) = try files.resolve(cmd[0])
        try hideDropBoxContents(path, from: c)
        guard files.exists(url).exists else { throw WiredError(.fileNotFound) }
        let files = self.files
        let viewDropBoxes = c.privileges.has(.viewDropboxes)
        offload(for: c, { () -> (FileEntry, String, String)? in
            guard let e = files.entry(path: path, url: url, viewDropBoxes: viewDropBoxes) else { return nil }
            let checksum = e.type == .file ? FileStore.wiredChecksum(of: url) : ""
            return (e, checksum, files.comment(for: url))
        }) { result in
            guard case .success(let value?) = result else { c.sendError(.fileNotFound); return }
            let (e, checksum, comment) = value
            c.send(.fileInfo, [e.path, String(e.type.rawValue), String(e.size), WiredDate.string(e.created),
                               WiredDate.string(e.modified), checksum, comment])
        }
    }

    private func search(_ cmd: Command, _ c: Client) {
        let query = cmd[0]
        guard !query.isEmpty else {
            c.send(.searchListingDone, ["Done"])
            return
        }
        let files = self.files
        let includeDropBoxes = c.privileges.has(.viewDropboxes)
        offload(for: c, { files.search(query, includeDropBoxes: includeDropBoxes) }) { result in
            c.reply {
                if case .success(let entries) = result {
                    for e in entries { c.send(.searchListing, e.listingFields) }
                }
                c.send(.searchListingDone, ["Done"])
            }
        }
    }

    private func folder(_ cmd: Command, _ c: Client) throws {
        let (path, url) = try files.resolve(cmd[0])
        guard path != "/" else { throw WiredError(.fileExists) }
        let parent = FileStore.parent(of: path)
        // Before looking at the parent, so that an account that may not create
        // folders here learns nothing about what exists.
        guard c.privileges.has(.createFolders) || files.canUpload(into: parent, privileges: c.privileges) else {
            throw WiredError(.permissionDenied)
        }
        guard files.exists(files.url(for: parent)).isDirectory else { throw WiredError(.fileNotFound) }
        guard !files.exists(url).exists else { throw WiredError(.fileExists) }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        // A folder made in an uploads folder or a drop box is one too. The
        // original server does this, and goes by a folder's own type alone
        // where this one also looks at the folders above. The folder is
        // there either way, so not being able to note its type is no error.
        let type = files.folderType(of: files.url(for: parent))
        if type != .directory {
            do { try files.setFolderType(type, of: url) } catch { Log.info("Could not set the type of \(path): \(error)") }
        }
    }

    private func delete(_ cmd: Command, _ c: Client) throws {
        try require(c, .deleteFiles)
        let (path, url) = try files.resolve(cmd[0])
        guard path != "/" else { throw WiredError(.permissionDenied) }
        try hideDropBoxContents(path, from: c)
        guard files.exists(url).exists else { throw WiredError(.fileNotFound) }
        let files = self.files
        offload(for: c, {
            try FileManager.default.removeItem(at: url)
            files.removeComment(for: url)
        }) { [weak self] result in
            if case .failure(let error) = result {
                Log.info("DELETE \(path) failed: \(error)")
                c.sendError(.commandFailed)
            } else {
                Log.info("\(c.nick) deleted \(path)")
                self?.refreshStatistics()
            }
        }
    }

    private func move(_ cmd: Command, _ c: Client) throws {
        try require(c, .alterFiles)
        let (fromPath, fromURL) = try files.resolve(cmd[0])
        let (toPath, toURL) = try files.resolve(cmd[1])
        guard fromPath != "/", toPath != "/" else { throw WiredError(.permissionDenied) }
        try hideDropBoxContents(fromPath, from: c)
        try hideDropBoxContents(toPath, from: c)
        guard files.exists(fromURL).exists else { throw WiredError(.fileNotFound) }
        guard files.exists(files.url(for: FileStore.parent(of: toPath))).isDirectory else { throw WiredError(.fileNotFound) }
        // Into itself. Compared as bytes: a "/" next to a combining mark is
        // part of one Character and would hide the prefix.
        guard !toPath.utf8.starts(with: (fromPath + "/").utf8) else { throw WiredError(.permissionDenied) }

        if files.exists(toURL).exists {
            // On a volume that ignores case (the macOS default), a new
            // spelling of the item's own name "exists" already. That is a
            // rename, and it goes through a temporary name. Anything else
            // at the destination is in the way: another item, a hard link
            // to this one, or the item itself under the name it has.
            guard fromPath != toPath, FileStore.isSameEntry(fromURL, toURL) else { throw WiredError(.fileExists) }
            let temp = fromURL.deletingLastPathComponent().appendingPathComponent(".swirl-rename-\(UUID().uuidString)")
            try FileManager.default.moveItem(at: fromURL, to: temp)
            do {
                try FileManager.default.moveItem(at: temp, to: toURL)
            } catch {
                // Not left under a name no client can reach.
                try? FileManager.default.moveItem(at: temp, to: fromURL)
                throw error
            }
        } else {
            try FileManager.default.moveItem(at: fromURL, to: toURL)
        }
        files.moveComment(from: fromURL, to: toURL)
    }

    private func setType(_ cmd: Command, _ c: Client) throws {
        try require(c, .alterFiles)
        let (path, url) = try files.resolve(cmd[0])
        try hideDropBoxContents(path, from: c)
        guard files.exists(url).isDirectory else { throw WiredError(.fileNotFound) }
        // Retyping a drop box would open it.
        if !c.privileges.has(.viewDropboxes) && files.folderType(of: url) == .dropBox { throw WiredError(.permissionDenied) }
        guard let n = Int(cmd[1]), let type = FileType(rawValue: n), type != .file else { throw WiredError(.syntaxError) }
        try files.setFolderType(type, of: url)
    }

    private func comment(_ cmd: Command, _ c: Client) throws {
        try require(c, .alterFiles)
        let (path, url) = try files.resolve(cmd[0])
        try hideDropBoxContents(path, from: c)
        guard path != "/", files.exists(url).exists else { throw WiredError(.fileNotFound) }
        try files.setComment(cmd.fields.dropFirst().joined(separator: Wired.fs), for: url)
    }

    // MARK: Transfers

    private func get(_ cmd: Command, _ c: Client) throws {
        try require(c, .download)
        let (path, url) = try files.resolve(cmd[0])
        try hideDropBoxContents(path, from: c)
        let (exists, isDir) = files.exists(url)
        guard exists, !isDir else { throw WiredError(.fileNotFound) }
        let limit = c.privileges[.downloadLimit]
        if limit > 0 && transferCount(for: c, kind: .download) >= limit { throw WiredError(.queueLimitExceeded) }
        let size = FileStore.size(of: url)
        let offset = min(max(cmd.int64(1) ?? 0, 0), size)
        let transfer = Transfer(kind: .download, client: c, path: path, url: url, finalURL: nil,
                                size: size, offset: offset, speedLimit: c.privileges[.downloadSpeed])
        transfer.inDropBox = files.isInDropBox(path, includingSelf: false)
        enqueue(transfer)
    }

    private func put(_ cmd: Command, _ c: Client) throws {
        guard c.privileges.has(.upload) || c.privileges.has(.uploadAnywhere) else { throw WiredError(.permissionDenied) }
        let (path, url) = try files.resolve(cmd[0])
        guard path != "/", let size = cmd.int64(1), size >= 0 else { throw WiredError(.syntaxError) }
        let parent = FileStore.parent(of: path)
        guard files.exists(files.url(for: parent)).isDirectory else { throw WiredError(.fileNotFound) }
        guard files.canUpload(into: parent, privileges: c.privileges) else { throw WiredError(.permissionDenied) }
        guard !files.exists(url).exists else { throw WiredError(.fileExists) }
        let limit = c.privileges[.uploadLimit]
        if limit > 0 && transferCount(for: c, kind: .upload) >= limit { throw WiredError(.queueLimitExceeded) }
        let partial = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + Wired.partialSuffix)
        let claims = Set([url, partial].map(FileStore.collisionKey))
        guard !transfers.contains(where: { !$0.claims.isDisjoint(with: claims) }) else { throw WiredError(.fileExists) }

        let clientChecksum = cmd[2].lowercased()
        // Registered before the partial file is checked off the loop, so that a
        // second PUT for this file, and the client's upload limit, see it.
        let transfer = Transfer(kind: .upload, client: c, path: path, url: partial, finalURL: url, size: size,
                                offset: 0, speedLimit: c.privileges[.uploadSpeed], state: .preparing, claims: claims)
        transfer.inDropBox = files.isInDropBox(path, includingSelf: false)
        transfers.append(transfer)

        offload(for: c, { () -> Int64? in
            // A partial file shorter than the checksummed first megabyte is
            // simply restarted.
            let partialSize = FileStore.size(of: partial)
            guard FileManager.default.fileExists(atPath: partial.path),
                  partialSize >= Int64(Wired.checksumLength) else { return 0 }
            // Any other is resumed, or left alone if it can't be the start of this file.
            guard partialSize <= size, FileStore.wiredChecksum(of: partial) == clientChecksum else { return nil }
            return partialSize
        }) { [weak self] result in
            // Removed already if its client disconnected in the meantime.
            guard let self, !transfer.finished else { return }
            switch result {
            case .success(let offset?):
                self.enqueuePrepared(transfer, at: offset)
            case .success(nil):
                self.removeTransfer(transfer)
                c.sendError(.checksumMismatch)
            case .failure:
                self.removeTransfer(transfer)
                c.sendError(.commandFailed)
            }
        }
    }

    // MARK: Accounts

    /// Without "elevate-privileges", an account editor can't hand out more than
    /// they hold. `granted` is every privilege set the command puts into effect
    /// or stores: for a user that includes the group's, which are the ones that
    /// apply to a member (RFC 2 §5).
    private func checkElevation(_ c: Client, _ granted: [Privileges]) throws {
        guard c.privileges.has(.elevatePrivileges) || granted.allSatisfy(c.privileges.covers) else {
            throw WiredError(.permissionDenied)
        }
    }

    /// The group a user account command names: nil for none, 513 if it doesn't exist.
    private func namedGroup(_ name: String) throws -> GroupAccount? {
        guard !name.isEmpty else { return nil }
        guard let group = accounts.group(name) else { throw WiredError(.accountNotFound) }
        return group
    }

    private func createUser(_ cmd: Command, _ c: Client) throws {
        try require(c, .createAccounts)
        let name = cmd[0]
        guard AccountStore.validName(name) else { throw WiredError(.syntaxError) }
        let group = try namedGroup(cmd[2])
        let privileges = Privileges(fields: cmd.fields.dropFirst(3))
        try checkElevation(c, [privileges] + (group.map { [$0.privileges] } ?? []))
        try accounts.createUser(UserAccount(name: name, password: AccountStore.normalizePassword(cmd[1]),
                                            group: group?.name ?? "", privileges: privileges))
        Log.info("\(c.nick) created user account \"\(name)\"")
    }

    private func createGroup(_ cmd: Command, _ c: Client) throws {
        try require(c, .createAccounts)
        let name = cmd[0]
        guard AccountStore.validName(name) else { throw WiredError(.syntaxError) }
        let privileges = Privileges(fields: cmd.fields.dropFirst(1))
        try checkElevation(c, [privileges])
        try accounts.createGroup(GroupAccount(name: name, privileges: privileges))
        Log.info("\(c.nick) created group account \"\(name)\"")
    }

    private func editUser(_ cmd: Command, _ c: Client) throws {
        try require(c, .editAccounts)
        let name = cmd[0]
        guard let existing = accounts.user(name) else { throw WiredError(.accountNotFound) }
        let group = try namedGroup(cmd[2])
        let privileges = Privileges(fields: cmd.fields.dropFirst(3))
        try checkElevation(c, [privileges] + (group.map { [$0.privileges] } ?? []))
        let password = cmd[1] == existing.password ? existing.password : AccountStore.normalizePassword(cmd[1])
        try accounts.editUser(UserAccount(name: name, password: password, group: group?.name ?? "", privileges: privileges))
        refreshPrivileges { $0.name == name }
    }

    private func editGroup(_ cmd: Command, _ c: Client) throws {
        try require(c, .editAccounts)
        let name = cmd[0]
        guard accounts.group(name) != nil else { throw WiredError(.accountNotFound) }
        let privileges = Privileges(fields: cmd.fields.dropFirst(1))
        try checkElevation(c, [privileges])
        try accounts.editGroup(GroupAccount(name: name, privileges: privileges))
        refreshPrivileges { $0.group == name }
    }

    private func deleteUser(_ cmd: Command, _ c: Client) throws {
        try require(c, .deleteAccounts)
        let name = cmd[0]
        try accounts.deleteUser(name)
        Log.info("\(c.nick) deleted user account \"\(name)\"")
        // Whoever is logged in with the account loses it there and then.
        for client in loggedInClients where client.account?.name == name {
            client.account = nil
            client.privileges = .none
            client.send(.privilegesSpecification, client.privileges.fields)
            drop(client)
        }
    }

    private func deleteGroup(_ cmd: Command, _ c: Client) throws {
        try require(c, .deleteAccounts)
        let name = cmd[0]
        // Members fall back to the privileges stored in their own accounts.
        let members = accounts.users.filter { $0.group == name }
        try checkElevation(c, members.map(\.privileges))
        try accounts.deleteGroup(name)
        let memberNames = Set(members.map(\.name))
        refreshPrivileges { memberNames.contains($0.name) }
        Log.info("\(c.nick) deleted group account \"\(name)\"")
    }

    private func readUser(_ cmd: Command, _ c: Client) throws {
        try require(c, .editAccounts)
        guard let u = accounts.user(cmd[0]) else { throw WiredError(.accountNotFound) }
        // The 600 carries the password checksum, which is all a client needs to
        // log in as that account, so it falls under the same rule as granting.
        try checkElevation(c, [u.privileges, accounts.effectivePrivileges(for: u)])
        c.send(.userSpecification, [u.name, u.password, u.group] + u.privileges.fields)
    }

    private func readGroup(_ cmd: Command, _ c: Client) throws {
        try require(c, .editAccounts)
        guard let g = accounts.group(cmd[0]) else { throw WiredError(.accountNotFound) }
        c.send(.groupSpecification, [g.name] + g.privileges.fields)
    }

    private func listUsers(_ c: Client) throws {
        try require(c, .editAccounts)
        c.reply {
            for u in accounts.users { c.send(.userListing, [u.name]) }
            c.send(.userListingDone, ["Done"])
        }
    }

    private func listGroups(_ c: Client) throws {
        try require(c, .editAccounts)
        c.reply {
            for g in accounts.groups { c.send(.groupListing, [g.name]) }
            c.send(.groupListingDone, ["Done"])
        }
    }
}
