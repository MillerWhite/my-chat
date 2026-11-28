import SwiftUI
import AVFoundation
import Security

@main
struct NifortApp: App {
    @StateObject private var model = MessengerModel()
    var body: some Scene {
        WindowGroup { RootView().environmentObject(model).preferredColorScheme(.dark) }
    }
}

@MainActor final class MessengerModel: ObservableObject {
    @Published var username = ""
    @Published var password = ""
    @Published var displayName = ""
    @Published var nodeAddress = UserDefaults.standard.string(forKey: "nifort_node_url") ?? ""
    @Published var isRegistering = true
    @Published var token: String? = Keychain.load("token")
    @Published var conversations: [Conversation] = []
    @Published var channels: [Channel] = []
    @Published var selectedChannel: Channel?
    @Published var channelMessages: [ChannelMessage] = []
    @Published var messages: [Message] = []
    @Published var selected: Conversation?
    @Published var draft = ""
    @Published var error: String?
    @Published var isRecording = false
    private var recorder: AVAudioRecorder?
    private var recordStarted: Date?
    private var player: AVPlayer?
    private var base: URL { URL(string: (nodeAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "http://127.0.0.1:3000/" : (nodeAddress.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("/") ? nodeAddress.trimmingCharacters(in: .whitespacesAndNewlines) : nodeAddress.trimmingCharacters(in: .whitespacesAndNewlines) + "/")))! }

    func authenticate() async {
        do {
            let address = nodeAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !address.isEmpty, let node = URL(string: address), ["http", "https"].contains(node.scheme ?? ""), node.host != nil else { throw APIError.message("Укажите адрес узла nifort.") }
            UserDefaults.standard.set(address, forKey: "nifort_node_url")
            let path = isRegistering ? "/api/register" : "/api/login"
            var payload = ["username": username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), "password": password]
            if isRegistering { payload["displayName"] = displayName }
            let result: AuthResponse = try await request(path, body: payload)
            token = result.token
            Keychain.save(result.token, forKey: "token")
            UserDefaults.standard.set(result.user.id, forKey: "user_id")
            password = ""
            error = nil
            await refresh()
        } catch { self.error = error.localizedDescription }
    }
    func startVoiceRecording() async {
        let granted = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            AVAudioSession.sharedInstance().requestRecordPermission { continuation.resume(returning: $0) }
        }
        guard granted else { error = "Разрешите доступ к микрофону в настройках iPhone"; return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth])
            try session.setActive(true)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("nifort-\(UUID().uuidString).m4a")
            let settings: [String: Any] = [AVFormatIDKey: Int(kAudioFormatMPEG4AAC), AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1, AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue]
            recorder = try AVAudioRecorder(url: url, settings: settings)
            recorder?.record()
            recordStarted = Date()
            isRecording = true
            error = nil
        } catch { self.error = error.localizedDescription }
    }
    func stopVoiceRecording() async {
        guard let recorder else { return }
        let duration = Date().timeIntervalSince(recordStarted ?? Date())
        let file = recorder.url
        recorder.stop()
        self.recorder = nil
        isRecording = false
        do {
            let uploaded = try await uploadVoice(file)
            guard let selected else { throw APIError.message("Откройте диалог перед записью") }
            try await requestVoid("/api/messages", body: ["conversationId": selected.id, "type": "voice", "fileUrl": uploaded.url, "duration": String(duration)])
            try? FileManager.default.removeItem(at: file)
            await refresh()
        } catch { self.error = error.localizedDescription }
    }
    private func uploadVoice(_ file: URL) async throws -> UploadResponse {
        let boundary = "nifort-\(UUID().uuidString)"
        var req = URLRequest(url: URL(string: "/api/upload", relativeTo: base)!.absoluteURL)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        var body = Data()
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"voice.m4a\"\r\nContent-Type: audio/mp4\r\n\r\n".data(using: .utf8)!)
        body.append(try Data(contentsOf: file))
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body
        let (data, response) = try await URLSession.shared.data(for: req)
        guard ((response as? HTTPURLResponse)?.statusCode ?? 500) < 300 else { throw APIError.message("Не удалось загрузить голосовое сообщение") }
        return try JSONDecoder().decode(UploadResponse.self, from: data)
    }
    func play(_ message: Message) {
        guard let path = message.fileUrl, let url = URL(string: path, relativeTo: base)?.absoluteURL else { return }
        player = AVPlayer(url: url)
        player?.play()
    }
    func logout() { token = nil; selected = nil; selectedChannel = nil; messages = []; conversations = []; channels = []; channelMessages = []; Keychain.delete("token"); UserDefaults.standard.removeObject(forKey: "user_id") }
    func refresh() async {
        guard token != nil else { return }
        do {
            let result: ConversationsResponse = try await request("/api/conversations")
            conversations = result.conversations
            let channelResult: ChannelsResponse = try await request("/api/channels")
            channels = channelResult.channels
            if let selected { await loadMessages(for: selected) }
            if let selectedChannel { await openChannel(selectedChannel) }
        } catch { self.error = error.localizedDescription }
    }
    func open(_ item: Conversation) async { selectedChannel = nil; selected = item; await loadMessages(for: item) }
    func loadMessages(for item: Conversation) async {
        do { let result: MessagesResponse = try await request("/api/conversations/\(item.id)/messages"); messages = result.messages }
        catch { self.error = error.localizedDescription }
    }
    func send() async {
        guard let selected, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let text = draft; draft = ""
        do {
            try await requestVoid("/api/messages", body: ["conversationId": selected.id, "type": "text", "body": text])
            await refresh()
        } catch { self.error = error.localizedDescription; draft = text }
    }
    func startChat(username: String) async {
        do {
            let found: UsersResponse = try await request("/api/users/search?q=\(username.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? username)")
            guard let user = found.users.first else { throw APIError.message("Пользователь не найден") }
            let created: NewConversationResponse
            if user.remote == true {
                guard let nodeUrl = user.nodeUrl else { throw APIError.message("Узел пользователя не передал адрес") }
                created = try await request("/api/conversations/remote", body: ["nodeUrl": nodeUrl, "remoteUserId": user.id, "username": user.username, "displayName": user.displayName])
            } else {
                created = try await request("/api/conversations", body: ["userId": user.id])
            }
            await refresh()
            if let item = conversations.first(where: { $0.id == created.conversationId }) { await open(item) }
        } catch { self.error = error.localizedDescription }
    }
    func createGroup(title: String, description: String) async { do { let _: Group = try await request("/api/groups", body: ["title": title, "description": description]); await refresh() } catch { self.error = error.localizedDescription } }
    func searchChannels(_ query: String) async { do { let q=query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query; let r: ChannelsResponse=try await request("/api/channels?q="+q); channels=r.channels } catch { self.error=error.localizedDescription } }
    func createChannel(title: String, username: String, description: String) async { do { let _: Channel=try await request("/api/channels",body:["title":title,"username":username,"description":description,"isPublic":"true"]); await refresh() } catch { self.error=error.localizedDescription } }
    func openChannel(_ channel: Channel) async { selectedChannel=channel; do { let r: ChannelMessagesResponse=try await request("/api/channels/"+channel.id+"/messages"); channelMessages=r.messages } catch { self.error=error.localizedDescription } }
    func joinChannel(_ channel: Channel) async { do { try await requestVoid("/api/channels/"+channel.id+"/join",body:[:]); await openChannel(channel); await refresh() } catch { self.error=error.localizedDescription } }
    func publishChannelMessage(_ text: String) async { guard let channel=selectedChannel else{return}; do { let _: ChannelPublishResponse=try await request("/api/channels/"+channel.id+"/messages",body:["body":text]); await openChannel(channel) } catch { self.error=error.localizedDescription } }
    private func request<T: Decodable>(_ path: String, body: [String: String]? = nil) async throws -> T {
        var req = URLRequest(url: URL(string: path, relativeTo: base)!.absoluteURL)
        req.httpMethod = body == nil ? "GET" : "POST"
        if let body { req.httpBody = try JSONSerialization.data(withJSONObject: body); req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await URLSession.shared.data(for: req)
        guard ((response as? HTTPURLResponse)?.statusCode ?? 500) < 300 else {
            let payload = try? JSONDecoder().decode(ErrorResponse.self, from: data)
            throw APIError.message(payload?.error ?? "Ошибка соединения")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
    private func requestVoid(_ path: String, body: [String: String]) async throws {
        var req = URLRequest(url: base.appending(path: path)); req.httpMethod = "POST"
        req.httpBody = try JSONSerialization.data(withJSONObject: body); req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (_, response) = try await URLSession.shared.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode ?? 500 < 300 else { throw APIError.message("Не удалось отправить сообщение") }
    }
}

struct RootView: View {
    @EnvironmentObject var model: MessengerModel
    var body: some View {
        ZStack {
            Color(red: 0.025, green: 0.03, blue: 0.04).ignoresSafeArea()
            if model.token == nil { AuthView() } else { ChatHomeView() }
        }
        .task { if model.token != nil { await model.refresh(); while !Task.isCancelled { try? await Task.sleep(for: .seconds(3)); await model.refresh() } } }
        .alert("nifort", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) { Button("OK") { model.error = nil } } message: { Text(model.error ?? "") }
    }
}
struct AuthView: View {
    @EnvironmentObject var m: MessengerModel
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Spacer()
            Text("nifort.").font(.system(size: 42, weight: .black, design: .rounded)).foregroundStyle(.white)
            Text("Твоя связь без границ").font(.title2.bold())
            Text("Единый аккаунт для личных чатов, групп и каналов").foregroundStyle(.white.opacity(0.55))
            TextField("Адрес узла (например https://...)", text: $m.nodeAddress).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL).fieldStyle()
            HStack(spacing: 0) {
                authTab("Создать аккаунт", selected: m.isRegistering) { m.isRegistering = true }
                authTab("Войти", selected: !m.isRegistering) { m.isRegistering = false }
            }.padding(4).background(.white.opacity(0.07)).clipShape(RoundedRectangle(cornerRadius: 14))
            if m.isRegistering {
                TextField("Имя в nifort.", text: $m.displayName).fieldStyle()
            }
            TextField("@username", text: $m.username)
                .textInputAutocapitalization(.never).autocorrectionDisabled().fieldStyle()
            SecureField("Пароль (от 8 символов)", text: $m.password).fieldStyle()
            Button { Task { await m.authenticate() } } label: {
                Label(m.isRegistering ? "Создать аккаунт" : "Войти в nifort.", systemImage: "arrow.right")
                    .frame(maxWidth: .infinity)
            }.buttonStyle(GlowButton())
            Spacer()
            Text("Без SMS • Без номера телефона • nifort.").font(.caption).foregroundStyle(.white.opacity(0.3))
        }.padding(28)
    }
    private func authTab(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(selected ? .black : .white.opacity(0.65))
                .frame(maxWidth: .infinity).padding(.vertical, 11)
                .background(selected ? Color.mint : Color.clear).clipShape(RoundedRectangle(cornerRadius: 10))
        }.buttonStyle(.plain)
    }
}
struct ChatHomeView: View {
    @EnvironmentObject var m: MessengerModel
    @State private var showNew = false
    @State private var showGroup = false
    @State private var showChannels = false
    @State private var section = "Чаты"
    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                HStack { Text("nifort.").font(.largeTitle.bold()); Spacer(); Button { showGroup = true } label: { Image(systemName: "person.3.fill").foregroundStyle(.mint) }; Button { showChannels = true } label: { Image(systemName: "megaphone.fill").foregroundStyle(.mint) }; Button { showNew = true } label: { Image(systemName: "plus.circle.fill").font(.title2).foregroundStyle(.mint) } }
                    .padding()
                HStack { Button("Чаты") { section = "Чаты" }.foregroundStyle(section == "Чаты" ? .mint : .white.opacity(0.55)); Spacer(); Button("Группы") { section = "Группы" }.foregroundStyle(section == "Группы" ? .mint : .white.opacity(0.55)) }.padding(.horizontal).padding(.bottom, 8)
                List(m.conversations.filter { section == "Группы" ? $0.kind == "group" : $0.kind != "group" }) { c in
                    Button { Task { await m.open(c) } } label: {
                        HStack(spacing: 12) {
                            Circle().fill(LinearGradient(colors: [.mint.opacity(0.8), .blue.opacity(0.35)], startPoint: .topLeading, endPoint: .bottomTrailing)).frame(width: 44,height: 44).overlay(Text(String(c.peer.displayName.prefix(1))).font(.headline).foregroundStyle(.black))
                            VStack(alignment: .leading) { Text(c.peer.displayName).foregroundStyle(.white); Text(c.lastMessage?.body ?? "Начните общение").font(.caption).foregroundStyle(.white.opacity(0.45)).lineLimit(1) }
                        }.padding(.vertical, 4)
                    }.listRowBackground(Color.white.opacity(0.04))
                }.scrollContentBackground(.hidden)
                Button("Выйти из аккаунта", role: .destructive) { m.logout() }.padding()
            }.background(Color.black)
            .sheet(isPresented: $showNew) { NewChatView() }
            .sheet(isPresented: $showGroup) { GroupCreateSheet() }
            .sheet(isPresented: $showChannels) { ChannelDirectorySheet() }
        } detail: {
            if let channel = m.selectedChannel { ChannelConversationView(channel: channel) } else if let c = m.selected { ConversationView(conversation: c) } else { ContentUnavailableView("Твоя связь без границ", systemImage: "bubble.left.and.bubble.right", description: Text("Выбери диалог или начни новый")) }
        }
    }
}
struct GroupCreateSheet: View {
    @EnvironmentObject var m: MessengerModel
    @Environment(\.dismiss) var dismiss
    @State private var title = ""
    @State private var description = ""
    var body: some View { NavigationStack { Form { TextField("Название группы", text: $title); TextField("Описание", text: $description); Button("Создать группу") { Task { await m.createGroup(title: title, description: description); dismiss() } } }.navigationTitle("Новая группа") }.preferredColorScheme(.dark) }
}
struct ChannelDirectorySheet: View {
    @EnvironmentObject var m: MessengerModel
    @Environment(\.dismiss) var dismiss
    @State private var query = ""
    @State private var title = ""
    @State private var username = ""
    @State private var description = ""
    var body: some View { NavigationStack { List { Section("Поиск каналов") { TextField("Название или @username", text: $query).onChange(of: query) { _, value in Task { await m.searchChannels(value) } }; ForEach(m.channels) { channel in Button { Task { await m.joinChannel(channel); dismiss() } } label: { VStack(alignment: .leading) { Text(channel.title); Text("@\(channel.username ?? "") · \(channel.subscribers) подписчиков").font(.caption).foregroundStyle(.secondary) } } } }; Section("Создать канал") { TextField("Название", text: $title); TextField("Username", text: $username); TextField("Описание", text: $description); Button("Создать") { Task { await m.createChannel(title: title, username: username, description: description); dismiss() } } } }.navigationTitle("Каналы") }.preferredColorScheme(.dark) }
}
struct ChannelConversationView: View {
    @EnvironmentObject var m: MessengerModel
    let channel: Channel
    @State private var draft = ""
    var body: some View { VStack(spacing: 0) { Text(channel.title).font(.title2.bold()).frame(maxWidth: .infinity, alignment: .leading).padding(); ScrollView { LazyVStack(alignment: .leading, spacing: 12) { ForEach(m.channelMessages) { item in VStack(alignment: .leading, spacing: 5) { Text(item.sender.displayName).font(.caption.bold()).foregroundStyle(.mint); Text(item.body).foregroundStyle(.white) }.frame(maxWidth: .infinity, alignment: .leading).padding(14).background(.white.opacity(0.06)).clipShape(RoundedRectangle(cornerRadius: 16)) } }.padding() }; if channel.ownerId == m.currentUserId { HStack { TextField("Публикация канала…", text: $draft).fieldStyle(); Button { let value=draft; draft=""; Task { await m.publishChannelMessage(value) } } label: { Image(systemName: "arrow.up").frame(width: 44,height: 44).background(.mint).foregroundStyle(.black).clipShape(Circle()) } }.padding() } }.background(Color(red: 0.04, green: 0.05, blue: 0.06)) }
}
struct ConversationView: View {
    @EnvironmentObject var m: MessengerModel
    let conversation: Conversation
    var body: some View {
        VStack(spacing: 0) {
            HStack { Text(conversation.peer.displayName).font(.headline); Spacer(); Circle().fill(.mint).frame(width: 7,height: 7); Text("NIFORT NETWORK").font(.caption2).foregroundStyle(.mint) }.padding()
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(m.messages) { msg in
                        HStack { if msg.senderId == m.currentUserId { Spacer() }; Group { if msg.type == "voice" { Button { m.play(msg) } label: { HStack(spacing: 10) { Image(systemName: "play.fill"); AnimatedWaveform(); Text("\(Int(msg.duration ?? 0))с").font(.caption.monospacedDigit()) }.foregroundStyle(.white) } } else { Text(msg.body ?? "").foregroundStyle(.white) } }.padding(13).background(msg.senderId == m.currentUserId ? Color.mint.opacity(0.2) : Color.white.opacity(0.08)).clipShape(RoundedRectangle(cornerRadius: 18)); if msg.senderId != m.currentUserId { Spacer() } }
                    }
                }.padding()
            }
            HStack { Button { Task { if m.isRecording { await m.stopVoiceRecording() } else { await m.startVoiceRecording() } } } label: { Image(systemName: m.isRecording ? "stop.fill" : "mic.fill").frame(width: 44,height: 44).background(m.isRecording ? Color.red : Color.white.opacity(0.1)).foregroundStyle(.white).clipShape(Circle()) }; TextField(m.isRecording ? "Идёт запись…" : "Сообщение…", text: $m.draft).fieldStyle(); Button { Task { await m.send() } } label: { Image(systemName: "arrow.up").font(.headline).frame(width: 46,height: 46).background(.mint).foregroundStyle(.black).clipShape(Circle()) } }.padding()
        }.background(Color(red: 0.04, green: 0.05, blue: 0.06))
    }
}
struct NewChatView: View {
    @EnvironmentObject var m: MessengerModel
    @Environment(\.dismiss) var dismiss
    @State private var username = ""
    var body: some View { NavigationStack { Form { TextField("Логин пользователя", text: $username); Button("Начать диалог") { Task { await m.startChat(username: username); dismiss() } } }.navigationTitle("Новый диалог").toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Готово") { dismiss() } } } }.preferredColorScheme(.dark) }
}
struct AnimatedWaveform: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 0.09, paused: false)) { timeline in
            HStack(alignment: .center, spacing: 2) {
                ForEach(0..<22, id: \.self) { index in
                    Capsule().fill(Color.mint.opacity(0.9))
                        .frame(width: 3, height: CGFloat(4 + abs(sin(timeline.date.timeIntervalSinceReferenceDate * 3.2 + Double(index) * 0.72)) * 17))
                }
            }.frame(height: 22)
        }
    }
}
struct GlowButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label.padding(16).background(LinearGradient(colors: [.mint, Color(red: 0.55, green: 0.95, blue: 0.65)], startPoint: .leading, endPoint: .trailing)).foregroundStyle(.black).fontWeight(.bold).clipShape(RoundedRectangle(cornerRadius: 16)).scaleEffect(configuration.isPressed ? 0.98 : 1).shadow(color: .mint.opacity(0.2), radius: 18) }
}
struct Conversation: Decodable, Identifiable { let id: String; let kind: String?; let title: String?; let peer: Peer; let lastMessage: LastMessage? }
struct Peer: Decodable { let id: String; let username: String; let displayName: String }
struct LastMessage: Decodable { let type: String; let body: String?; let createdAt: String }
struct Message: Decodable, Identifiable { let id: String; let senderId: String; let type: String; let body: String?; let fileUrl: String?; let duration: Double? }
struct User: Decodable { let id: String; let username: String; let displayName: String; let nodeUrl: String?; let nodeId: String?; let remote: Bool? }
struct ConversationsResponse: Decodable { let conversations: [Conversation] }
struct Channel: Decodable, Identifiable { let id: String; let username: String?; let title: String; let description: String; let ownerId: String?; let isPublic: Bool; let subscribers: Int }
struct ChannelsResponse: Decodable { let channels: [Channel] }
struct ChannelMessage: Decodable, Identifiable { let id: String; let body: String; let createdAt: String; let sender: ChannelSender }
struct ChannelSender: Decodable { let id: String; let username: String; let displayName: String }
struct ChannelMessagesResponse: Decodable { let messages: [ChannelMessage] }
struct ChannelPublishResponse: Decodable { let message: ChannelMessage }
struct Group: Decodable { let id: String; let title: String; let description: String; let createdAt: String }
struct MessagesResponse: Decodable { let messages: [Message] }
struct UsersResponse: Decodable { let users: [User] }
struct NewConversationResponse: Decodable { let conversationId: String }
struct AuthResponse: Decodable { let token: String; let user: User }
struct ErrorResponse: Decodable { let error: String }
struct UploadResponse: Decodable { let url: String; let mime: String; let size: Int }
enum APIError: LocalizedError { case message(String); var errorDescription: String? { if case .message(let s) = self { return s }; return nil } }
extension MessengerModel { var currentUserId: String { UserDefaults.standard.string(forKey: "user_id") ?? "" } }
extension View { func fieldStyle() -> some View { self.padding(15).background(Color.white.opacity(0.07)).clipShape(RoundedRectangle(cornerRadius: 14)).overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.08))) } }

enum Keychain {
    static func save(_ value: String, forKey key: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: key, kSecValueData as String: data]
        SecItemDelete(query as CFDictionary)
        SecItemAdd(query as CFDictionary, nil)
    }
    static func load(_ key: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: key, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    static func delete(_ key: String) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: key] as CFDictionary)
    }
}
