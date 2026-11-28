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
            PremiumBackdrop()
            Group {
                if model.token == nil { AuthView() }
                else { ChatHomeView() }
            }
            .transition(.opacity.combined(with: .scale(scale: 0.985)))
        }
        .animation(.spring(response: 0.48, dampingFraction: 0.86), value: model.token == nil)
        .task {
            if model.token != nil {
                await model.refresh()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(4))
                    await model.refresh()
                }
            }
        }
        .alert("nifort.", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("Понятно", role: .cancel) { model.error = nil }
        } message: { Text(model.error ?? "") }
        .tint(Color(red: 0.70, green: 0.92, blue: 0.82))
    }
}

struct PremiumBackdrop: View {
    var body: some View {
        GeometryReader { proxy in
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: false)) { timeline in
                let t = timeline.date.timeIntervalSinceReferenceDate
                ZStack {
                    Color(red: 0.025, green: 0.035, blue: 0.045)
                    Circle()
                        .fill(RadialGradient(colors: [Color(red: 0.22, green: 0.48, blue: 0.39).opacity(0.24), .clear], center: .center, startRadius: 2, endRadius: 310))
                        .frame(width: 620, height: 620)
                        .position(x: proxy.size.width * (0.18 + 0.035 * sin(t * 0.18)), y: proxy.size.height * 0.18)
                    Circle()
                        .fill(RadialGradient(colors: [Color(red: 0.25, green: 0.35, blue: 0.54).opacity(0.16), .clear], center: .center, startRadius: 2, endRadius: 280))
                        .frame(width: 560, height: 560)
                        .position(x: proxy.size.width * (0.86 + 0.025 * cos(t * 0.14)), y: proxy.size.height * 0.88)
                }
                .drawingGroup()
            }
        }
        .ignoresSafeArea()
    }
}

struct GlassCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content
            .background(.ultraThinMaterial.opacity(0.55))
            .background(Color(red: 0.075, green: 0.09, blue: 0.105).opacity(0.78))
            .clipShape(RoundedRectangle(cornerRadius: 25, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 25, style: .continuous).stroke(.white.opacity(0.085), lineWidth: 1))
            .shadow(color: .black.opacity(0.22), radius: 24, x: 0, y: 12)
    }
}

struct AccentButtonStyle: ButtonStyle {
    var compact = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 14 : 16, weight: .semibold, design: .rounded))
            .foregroundStyle(Color(red: 0.035, green: 0.075, blue: 0.06))
            .padding(.horizontal, compact ? 15 : 19)
            .padding(.vertical, compact ? 11 : 15)
            .background(LinearGradient(colors: [Color(red: 0.76, green: 0.96, blue: 0.86), Color(red: 0.48, green: 0.79, blue: 0.68)], startPoint: .topLeading, endPoint: .bottomTrailing))
            .clipShape(RoundedRectangle(cornerRadius: compact ? 14 : 17, style: .continuous))
            .shadow(color: Color.mint.opacity(configuration.isPressed ? 0.08 : 0.20), radius: configuration.isPressed ? 7 : 18, x: 0, y: 7)
            .scaleEffect(configuration.isPressed ? 0.965 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.62), value: configuration.isPressed)
    }
}

struct QuietButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white.opacity(configuration.isPressed ? 0.65 : 0.88))
            .padding(12)
            .background(.white.opacity(configuration.isPressed ? 0.11 : 0.055))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(.white.opacity(0.07), lineWidth: 1))
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(.spring(response: 0.24, dampingFraction: 0.65), value: configuration.isPressed)
    }
}

struct AvatarView: View {
    let title: String
    var size: CGFloat = 48
    var body: some View {
        ZStack {
            Circle().fill(LinearGradient(colors: [Color(red: 0.72, green: 0.93, blue: 0.82), Color(red: 0.25, green: 0.47, blue: 0.43), Color(red: 0.22, green: 0.29, blue: 0.42)], startPoint: .topLeading, endPoint: .bottomTrailing))
            Text(String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased())
                .font(.system(size: size * 0.38, weight: .bold, design: .rounded))
                .foregroundStyle(Color(red: 0.035, green: 0.075, blue: 0.065))
        }
        .frame(width: size, height: size)
        .overlay(Circle().stroke(.white.opacity(0.18), lineWidth: 1))
        .shadow(color: .mint.opacity(0.13), radius: 12, x: 0, y: 5)
    }
}

struct AuthView: View {
    @EnvironmentObject var m: MessengerModel
    @FocusState private var focused: Field?
    enum Field { case node, name, username, password }
    var body: some View {
        ZStack {
            PremiumBackdrop()
            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: 35)
                    ZStack {
                        Circle().fill(.mint.opacity(0.11)).frame(width: 102, height: 102).blur(radius: 18)
                        Image(systemName: "bubble.left.and.bubble.right.fill")
                            .font(.system(size: 35, weight: .light))
                            .foregroundStyle(LinearGradient(colors: [.white, Color(red: 0.61, green: 0.88, blue: 0.77)], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .shadow(color: .mint.opacity(0.4), radius: 22)
                    }.padding(.bottom, 15)
                    Text("nifort.").font(.system(size: 42, weight: .bold, design: .rounded)).tracking(-1.7)
                    Text("YOUR WORLD. YOUR CONVERSATIONS.")
                        .font(.system(size: 9, weight: .semibold, design: .rounded)).tracking(2.4)
                        .foregroundStyle(.white.opacity(0.42)).padding(.top, 6)
                    GlassCard {
                        VStack(alignment: .leading, spacing: 15) {
                            HStack {
                                Text(m.isRegistering ? "Создать аккаунт" : "С возвращением")
                                    .font(.system(size: 23, weight: .semibold, design: .rounded))
                                Spacer()
                                Image(systemName: "lock.shield").foregroundStyle(.mint.opacity(0.85))
                            }.padding(.bottom, 2)
                            Text("АДРЕС УЗЛА").font(.system(size: 9, weight: .bold)).tracking(1.5).foregroundStyle(.white.opacity(0.42))
                            TextField("https://ваш-узел", text: $m.nodeAddress)
                                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                                .focused($focused, equals: .node).premiumField()
                            HStack(spacing: 7) {
                                authTab("Регистрация", selected: m.isRegistering) { withAnimation(.spring(response: 0.32)) { m.isRegistering = true } }
                                authTab("Войти", selected: !m.isRegistering) { withAnimation(.spring(response: 0.32)) { m.isRegistering = false } }
                            }.padding(4).background(.black.opacity(0.22)).clipShape(RoundedRectangle(cornerRadius: 14))
                            if m.isRegistering {
                                Text("ИМЯ").font(.system(size: 9, weight: .bold)).tracking(1.5).foregroundStyle(.white.opacity(0.42))
                                TextField("Как к вам обращаться", text: $m.displayName)
                                    .focused($focused, equals: .name).premiumField()
                                    .transition(.move(edge: .top).combined(with: .opacity))
                            }
                            Text("USERNAME").font(.system(size: 9, weight: .bold)).tracking(1.5).foregroundStyle(.white.opacity(0.42))
                            TextField("@username", text: $m.username)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                                .focused($focused, equals: .username).premiumField()
                            Text("ПАРОЛЬ").font(.system(size: 9, weight: .bold)).tracking(1.5).foregroundStyle(.white.opacity(0.42))
                            SecureField("Минимум 8 символов", text: $m.password)
                                .focused($focused, equals: .password).premiumField()
                            Button {
                                focused = nil
                                Task { await m.authenticate() }
                            } label: {
                                HStack {
                                    Spacer()
                                    Text(m.isRegistering ? "Создать аккаунт" : "Войти в nifort.")
                                    Image(systemName: "arrow.up.right").font(.system(size: 13, weight: .bold))
                                    Spacer()
                                }
                            }.buttonStyle(AccentButtonStyle())
                            Text("Без SMS · Без номера телефона · Ваши чаты")
                                .font(.system(size: 10, weight: .medium)).foregroundStyle(.white.opacity(0.36))
                                .frame(maxWidth: .infinity).padding(.top, 2)
                        }.padding(22)
                    }
                    .frame(maxWidth: 440)
                    .padding(.horizontal, 22)
                    .padding(.top, 28)
                    Spacer(minLength: 40)
                }
            }
        }
    }
    private func authTab(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 12, weight: .semibold))
                .foregroundStyle(selected ? Color(red: 0.06, green: 0.11, blue: 0.09) : .white.opacity(0.62))
                .frame(maxWidth: .infinity).padding(.vertical, 11)
                .background {
                    if selected {
                        RoundedRectangle(cornerRadius: 11).fill(Color(red: 0.72, green: 0.92, blue: 0.82))
                            .matchedGeometryEffect(id: "auth-tab", in: authNamespace)
                    }
                }
        }.buttonStyle(.plain)
    }
    @Namespace private var authNamespace
}

struct ChatHomeView: View {
    @EnvironmentObject var m: MessengerModel
    @State private var showNew = false
    @State private var showGroup = false
    @State private var showChannels = false
    @State private var section = "Чаты"
    @State private var search = ""
    var filteredChats: [Conversation] {
        m.conversations.filter { c in
            let matchesSection = section == "Группы" ? c.kind == "group" : c.kind != "group"
            return matchesSection && (search.isEmpty || c.peer.displayName.localizedCaseInsensitiveContains(search) || c.peer.username.localizedCaseInsensitiveContains(search))
        }
    }
    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                HStack(spacing: 11) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 13).fill(LinearGradient(colors: [.white, Color(red: 0.56, green: 0.85, blue: 0.72)], startPoint: .topLeading, endPoint: .bottomTrailing))
                        Image(systemName: "bubble.left.and.bubble.right.fill").font(.system(size: 17)).foregroundStyle(Color(red: 0.04, green: 0.09, blue: 0.07))
                    }.frame(width: 42, height: 42).shadow(color: .mint.opacity(0.2), radius: 12)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("nifort.").font(.system(size: 24, weight: .bold, design: .rounded)).tracking(-0.7)
                        Text("MESSENGER").font(.system(size: 8, weight: .bold)).tracking(2.1).foregroundStyle(.white.opacity(0.37))
                    }
                    Spacer()
                    Button { showNew = true } label: { Image(systemName: "square.and.pencil").font(.system(size: 17, weight: .medium)) }.buttonStyle(QuietButtonStyle())
                }.padding(.horizontal, 18).padding(.top, 18).padding(.bottom, 17)
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.white.opacity(0.38))
                    TextField("Поиск чатов", text: $search).font(.system(size: 13)).textInputAutocapitalization(.never)
                }.padding(.horizontal, 13).padding(.vertical, 12)
                    .background(.white.opacity(0.055)).clipShape(RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(.white.opacity(0.06), lineWidth: 1))
                    .padding(.horizontal, 16).padding(.bottom, 15)
                HStack(spacing: 4) {
                    sectionTab("Чаты", icon: "bubble.left.and.bubble.right", count: m.conversations.filter { $0.kind != "group" }.count)
                    sectionTab("Группы", icon: "person.2", count: m.conversations.filter { $0.kind == "group" }.count)
                    sectionTab("Каналы", icon: "dot.radiowaves.left.and.right", count: m.channels.count)
                }.padding(4).background(.black.opacity(0.22)).clipShape(RoundedRectangle(cornerRadius: 15))
                    .padding(.horizontal, 16).padding(.bottom, 13)
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 5) {
                        if section == "Каналы" {
                            ForEach(m.channels) { channel in
                                Button { Task { await m.openChannel(channel) } } label: {
                                    HStack(spacing: 12) {
                                        AvatarView(title: channel.title, size: 46)
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(channel.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                                            Text("@\(channel.username ?? "channel") · \(channel.subscribers) подписчиков").font(.system(size: 10)).foregroundStyle(.white.opacity(0.43)).lineLimit(1)
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold)).foregroundStyle(.white.opacity(0.22))
                                    }.padding(10).background(m.selectedChannel?.id == channel.id ? .white.opacity(0.09) : .clear)
                                        .clipShape(RoundedRectangle(cornerRadius: 17))
                                }.buttonStyle(.plain)
                            }
                        } else {
                            ForEach(filteredChats) { c in
                                Button {
                                    withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) { section = c.kind == "group" ? "Группы" : "Чаты" }
                                    Task { await m.open(c) }
                                } label: {
                                    HStack(spacing: 12) {
                                        AvatarView(title: c.peer.displayName, size: 47)
                                        VStack(alignment: .leading, spacing: 5) {
                                            HStack {
                                                Text(c.title ?? c.peer.displayName).font(.system(size: 14, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                                                Spacer(minLength: 4)
                                                Text(c.lastMessage?.createdAt ?? "").font(.system(size: 9, weight: .medium, design: .rounded)).foregroundStyle(.white.opacity(0.28)).lineLimit(1)
                                            }
                                            Text(c.lastMessage?.type == "voice" ? "Голосовое сообщение" : (c.lastMessage?.body ?? "Начните общение"))
                                                .font(.system(size: 11)).foregroundStyle(.white.opacity(0.44)).lineLimit(1)
                                        }
                                        if m.selected?.id == c.id { Circle().fill(Color(red: 0.68, green: 0.92, blue: 0.80)).frame(width: 5, height: 5) }
                                    }.padding(10)
                                        .background(m.selected?.id == c.id ? .white.opacity(0.085) : .clear)
                                        .clipShape(RoundedRectangle(cornerRadius: 17))
                                }.buttonStyle(.plain)
                            }
                        }
                    }.padding(.horizontal, 12).padding(.bottom, 14)
                }
                HStack(spacing: 8) {
                    Button { showGroup = true } label: { Label("Группа", systemImage: "person.2.badge.plus").font(.system(size: 11, weight: .semibold)).frame(maxWidth: .infinity) }.buttonStyle(QuietButtonStyle())
                    Button { showChannels = true } label: { Label("Канал", systemImage: "dot.radiowaves.left.and.right").font(.system(size: 11, weight: .semibold)).frame(maxWidth: .infinity) }.buttonStyle(QuietButtonStyle())
                }.padding(.horizontal, 14).padding(.bottom, 10)
                Button(role: .destructive) { m.logout() } label: {
                    HStack { Image(systemName: "rectangle.portrait.and.arrow.right"); Text("Выйти из аккаунта"); Spacer() }
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.38)).padding(.horizontal, 19).padding(.vertical, 12)
                }.buttonStyle(.plain)
            }
            .background(Color(red: 0.055, green: 0.07, blue: 0.082).opacity(0.91))
            .overlay(alignment: .trailing) { Rectangle().fill(.white.opacity(0.06)).frame(width: 1) }
            .navigationSplitViewColumnWidth(min: 290, ideal: 330, max: 390)
            .sheet(isPresented: $showNew) { NewChatView().environmentObject(m).presentationDetents([.medium, .large]).presentationDragIndicator(.visible) }
            .sheet(isPresented: $showGroup) { GroupCreateSheet().environmentObject(m).presentationDetents([.medium]).presentationDragIndicator(.visible) }
            .sheet(isPresented: $showChannels) { ChannelDirectorySheet().environmentObject(m).presentationDetents([.large]).presentationDragIndicator(.visible) }
        } detail: {
            Group {
                if let channel = m.selectedChannel { ChannelConversationView(channel: channel) }
                else if let c = m.selected { ConversationView(conversation: c) }
                else { EmptyChatView(onNew: { showNew = true }) }
            }
            .background(Color(red: 0.035, green: 0.045, blue: 0.055).opacity(0.82))
        }
        .navigationSplitViewStyle(.balanced)
        .animation(.spring(response: 0.36, dampingFraction: 0.84), value: section)
    }
    private func sectionTab(_ title: String, icon: String, count: Int) -> some View {
        Button {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
                section = title
                m.selectedChannel = nil
                if title == "Каналы" { m.selected = nil }
            }
        } label: {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 14, weight: .medium))
                Text(title).font(.system(size: 10, weight: .semibold))
                Text("\(count)").font(.system(size: 8, weight: .medium, design: .rounded)).foregroundStyle(.white.opacity(0.35))
            }
            .foregroundStyle(section == title ? Color(red: 0.73, green: 0.94, blue: 0.84) : .white.opacity(0.43))
            .frame(maxWidth: .infinity).padding(.vertical, 9)
            .background {
                if section == title {
                    RoundedRectangle(cornerRadius: 12).fill(.white.opacity(0.085))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.075), lineWidth: 1))
                }
            }
        }.buttonStyle(.plain)
    }
}

struct EmptyChatView: View {
    var onNew: () -> Void
    var body: some View {
        VStack(spacing: 16) {
            ZStack {
                Circle().fill(.mint.opacity(0.10)).frame(width: 150, height: 150).blur(radius: 24)
                RoundedRectangle(cornerRadius: 34).fill(.white.opacity(0.045)).frame(width: 104, height: 104)
                    .overlay(RoundedRectangle(cornerRadius: 34).stroke(.white.opacity(0.10), lineWidth: 1))
                Image(systemName: "bubble.left.and.bubble.right.fill").font(.system(size: 38, weight: .light))
                    .foregroundStyle(LinearGradient(colors: [.white, .mint], startPoint: .topLeading, endPoint: .bottomTrailing))
            }
            Text("Ваше пространство общения").font(.system(size: 22, weight: .semibold, design: .rounded))
            Text("Выберите диалог слева или начните новый.\nЛичные сообщения, группы и каналы — в одном месте.")
                .font(.system(size: 13)).foregroundStyle(.white.opacity(0.43)).multilineTextAlignment(.center).lineSpacing(5)
            Button(action: onNew) { Label("Новый диалог", systemImage: "square.and.pencil") }.buttonStyle(AccentButtonStyle(compact: true)).padding(.top, 6)
        }.padding(30).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct GroupCreateSheet: View {
    @EnvironmentObject var m: MessengerModel
    @Environment(\.dismiss) var dismiss
    @State private var title = ""
    @State private var description = ""
    var body: some View {
        NavigationStack {
            ZStack {
                PremiumBackdrop()
                GlassCard {
                    VStack(alignment: .leading, spacing: 15) {
                        Text("Новая группа").font(.system(size: 23, weight: .semibold, design: .rounded))
                        TextField("Название группы", text: $title).premiumField()
                        TextField("Краткое описание", text: $description).premiumField()
                        Button {
                            Task { await m.createGroup(title: title, description: description); dismiss() }
                        } label: { Text("Создать группу").frame(maxWidth: .infinity) }.buttonStyle(AccentButtonStyle())
                            .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
                    }.padding(22)
                }.padding(20)
            }
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Закрыть") { dismiss() }.foregroundStyle(.white.opacity(0.7)) } }
        }.preferredColorScheme(.dark)
    }
}

struct ChannelDirectorySheet: View {
    @EnvironmentObject var m: MessengerModel
    @Environment(\.dismiss) var dismiss
    @State private var query = ""
    @State private var title = ""
    @State private var username = ""
    @State private var description = ""
    var body: some View {
        NavigationStack {
            ZStack {
                PremiumBackdrop()
                ScrollView {
                    VStack(spacing: 16) {
                        GlassCard {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("Найти канал").font(.system(size: 18, weight: .semibold))
                                TextField("Название или @username", text: $query).premiumField()
                                    .onChange(of: query) { _, value in Task { await m.searchChannels(value) } }
                                ForEach(m.channels) { channel in
                                    Button { Task { await m.joinChannel(channel); dismiss() } } label: {
                                        HStack(spacing: 12) {
                                            AvatarView(title: channel.title, size: 42)
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(channel.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                                                Text("@\(channel.username ?? "channel") · \(channel.subscribers) подписчиков").font(.system(size: 10)).foregroundStyle(.white.opacity(0.45))
                                            }
                                            Spacer()
                                            Image(systemName: "arrow.up.right").foregroundStyle(.mint)
                                        }.padding(.vertical, 5)
                                    }.buttonStyle(.plain)
                                }
                            }.padding(20)
                        }
                        GlassCard {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("Создать канал").font(.system(size: 18, weight: .semibold))
                                TextField("Название", text: $title).premiumField()
                                TextField("Username канала", text: $username).textInputAutocapitalization(.never).premiumField()
                                TextField("Описание", text: $description).premiumField()
                                Button {
                                    Task { await m.createChannel(title: title, username: username, description: description); dismiss() }
                                } label: { Text("Опубликовать канал").frame(maxWidth: .infinity) }.buttonStyle(AccentButtonStyle())
                                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty || username.trimmingCharacters(in: .whitespaces).isEmpty)
                            }.padding(20)
                        }
                    }.padding(18)
                }
            }
            .navigationTitle("Каналы")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Готово") { dismiss() }.foregroundStyle(.white.opacity(0.7)) } }
        }.preferredColorScheme(.dark)
    }
}

struct ChannelConversationView: View {
    @EnvironmentObject var m: MessengerModel
    let channel: Channel
    @State private var draft = ""
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                AvatarView(title: channel.title, size: 43)
                VStack(alignment: .leading, spacing: 3) {
                    Text(channel.title).font(.system(size: 16, weight: .semibold))
                    Text("\(channel.subscribers) подписчиков · КАНАЛ").font(.system(size: 9, weight: .bold)).tracking(1).foregroundStyle(.white.opacity(0.42))
                }
                Spacer()
                Image(systemName: "dot.radiowaves.left.and.right").foregroundStyle(.mint)
            }.padding(17)
            Rectangle().fill(.white.opacity(0.06)).frame(height: 1)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(m.channelMessages) { item in
                        VStack(alignment: .leading, spacing: 7) {
                            Text(item.sender.displayName).font(.system(size: 10, weight: .bold)).foregroundStyle(.mint)
                            Text(item.body).font(.system(size: 14)).foregroundStyle(.white.opacity(0.9))
                            Text(item.createdAt).font(.system(size: 9, design: .rounded)).foregroundStyle(.white.opacity(0.3))
                        }
                        .frame(maxWidth: 560, alignment: .leading).padding(15)
                        .background(.white.opacity(0.055))
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 18).stroke(.white.opacity(0.06), lineWidth: 1))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }.padding(18)
            }
            if channel.ownerId == m.currentUserId {
                HStack(spacing: 9) {
                    TextField("Новая публикация…", text: $draft, axis: .vertical).lineLimit(1...4).premiumField()
                    Button {
                        let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !value.isEmpty else { return }
                        draft = ""
                        Task { await m.publishChannelMessage(value) }
                    } label: { Image(systemName: "arrow.up").font(.system(size: 16, weight: .bold)).frame(width: 45, height: 45) }
                        .buttonStyle(AccentButtonStyle(compact: true))
                }.padding(14)
            }
        }
        .background(Color(red: 0.035, green: 0.045, blue: 0.055).opacity(0.85))
        .animation(.spring(response: 0.36, dampingFraction: 0.86), value: m.channelMessages.count)
    }
}

struct ConversationView: View {
    @EnvironmentObject var m: MessengerModel
    let conversation: Conversation
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                AvatarView(title: conversation.title ?? conversation.peer.displayName, size: 43)
                VStack(alignment: .leading, spacing: 3) {
                    Text(conversation.title ?? conversation.peer.displayName).font(.system(size: 16, weight: .semibold))
                    Text("@\(conversation.peer.username) · NIFORT NETWORK").font(.system(size: 9, weight: .bold)).tracking(0.8).foregroundStyle(.white.opacity(0.42))
                }
                Spacer()
                Button {} label: { Image(systemName: "ellipsis").font(.system(size: 16, weight: .bold)) }.buttonStyle(QuietButtonStyle())
            }.padding(17)
            Rectangle().fill(.white.opacity(0.06)).frame(height: 1)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 11) {
                        ForEach(m.messages) { msg in
                            HStack {
                                if msg.senderId == m.currentUserId { Spacer(minLength: 45) }
                                VStack(alignment: .leading, spacing: 8) {
                                    if msg.type == "voice" {
                                        Button { m.play(msg) } label: {
                                            HStack(spacing: 12) {
                                                Image(systemName: "play.fill").font(.system(size: 12, weight: .bold)).frame(width: 32, height: 32).background(.white.opacity(0.14)).clipShape(Circle())
                                                AnimatedWaveform()
                                                Text("\(Int(msg.duration ?? 0))s").font(.system(size: 10, weight: .medium, design: .rounded)).monospacedDigit()
                                            }.foregroundStyle(.white)
                                        }.buttonStyle(.plain)
                                    } else {
                                        Text(msg.body ?? "").font(.system(size: 14)).foregroundStyle(.white.opacity(0.94)).textSelection(.enabled)
                                    }
                                }
                                .padding(.horizontal, 15).padding(.vertical, 12)
                                .background(msg.senderId == m.currentUserId ? LinearGradient(colors: [Color(red: 0.16, green: 0.35, blue: 0.29).opacity(0.92), Color(red: 0.10, green: 0.22, blue: 0.20)], startPoint: .topLeading, endPoint: .bottomTrailing) : LinearGradient(colors: [.white.opacity(0.09), .white.opacity(0.055)], startPoint: .topLeading, endPoint: .bottomTrailing))
                                .clipShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 19).stroke(.white.opacity(0.07), lineWidth: 1))
                                .shadow(color: msg.senderId == m.currentUserId ? .mint.opacity(0.07) : .black.opacity(0.08), radius: 12, x: 0, y: 5)
                                .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity), removal: .opacity))
                                if msg.senderId != m.currentUserId { Spacer(minLength: 45) }
                            }.id(msg.id)
                        }
                    }.padding(18)
                }
                .onChange(of: m.messages.count) { _, _ in
                    if let last = m.messages.last { withAnimation(.spring(response: 0.38, dampingFraction: 0.82)) { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
            }
            HStack(spacing: 9) {
                Button {
                    Task { if m.isRecording { await m.stopVoiceRecording() } else { await m.startVoiceRecording() } }
                } label: {
                    ZStack {
                        Circle().fill(m.isRecording ? Color.red.opacity(0.18) : .white.opacity(0.055)).frame(width: 45, height: 45)
                        if m.isRecording {
                            Circle().stroke(Color.red.opacity(0.75), lineWidth: 1.5).frame(width: 45, height: 45)
                                .scaleEffect(1.18).opacity(0.35)
                                .animation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: m.isRecording)
                        }
                        Image(systemName: m.isRecording ? "stop.fill" : "waveform").font(.system(size: 15, weight: .semibold)).foregroundStyle(m.isRecording ? .red : .white.opacity(0.85))
                    }
                }.buttonStyle(.plain)
                TextField(m.isRecording ? "Запись голосового…" : "Написать сообщение", text: $m.draft, axis: .vertical)
                    .lineLimit(1...5).premiumField()
                Button { Task { await m.send() } } label: {
                    Image(systemName: "arrow.up").font(.system(size: 16, weight: .bold)).frame(width: 45, height: 45)
                }.buttonStyle(AccentButtonStyle(compact: true))
                    .disabled(m.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || m.isRecording)
                    .opacity(m.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.45 : 1)
            }
            .padding(13)
            .background(.black.opacity(0.16))
        }
        .background(Color(red: 0.035, green: 0.045, blue: 0.055).opacity(0.85))
        .animation(.spring(response: 0.35, dampingFraction: 0.84), value: m.messages.count)
    }
}

struct NewChatView: View {
    @EnvironmentObject var m: MessengerModel
    @Environment(\.dismiss) var dismiss
    @State private var username = ""
    var body: some View {
        NavigationStack {
            ZStack {
                PremiumBackdrop()
                GlassCard {
                    VStack(alignment: .leading, spacing: 15) {
                        Text("Новый диалог").font(.system(size: 23, weight: .semibold, design: .rounded))
                        Text("Найдите человека по username и начните общение.")
                            .font(.system(size: 12)).foregroundStyle(.white.opacity(0.48))
                        HStack(spacing: 8) {
                            Image(systemName: "at").foregroundStyle(.mint)
                            TextField("username", text: $username).textInputAutocapitalization(.never).autocorrectionDisabled()
                        }.premiumField()
                        Button {
                            Task { await m.startChat(username: username); dismiss() }
                        } label: { Text("Открыть диалог").frame(maxWidth: .infinity) }.buttonStyle(AccentButtonStyle())
                            .disabled(username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }.padding(22)
                }.padding(20)
            }
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Закрыть") { dismiss() }.foregroundStyle(.white.opacity(0.7)) } }
        }.preferredColorScheme(.dark)
    }
}

extension View {
    func premiumField() -> some View {
        self
            .font(.system(size: 14))
            .foregroundStyle(.white)
            .tint(Color(red: 0.72, green: 0.93, blue: 0.82))
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
            .background(.white.opacity(0.055))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(.white.opacity(0.075), lineWidth: 1))
    }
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
