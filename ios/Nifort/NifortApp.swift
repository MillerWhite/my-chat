import SwiftUI
import AVFoundation
import Security

@main
struct NifortApp: App {
    @StateObject private var model = MessengerModel()
    var body: some Scene {
        WindowGroup { RootView().environmentObject(model).preferredColorScheme(.dark).frame(maxWidth: .infinity, maxHeight: .infinity) }
    }
}

@MainActor final class MessengerModel: ObservableObject {
    @Published var username = ""
    @Published var password = ""
    @Published var displayName = ""
    @Published var nodeAddress = (Bundle.main.object(forInfoDictionaryKey: "NIFORT_API_BASE_URL") as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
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
    private var base: URL { URL(string: nodeAddress.hasSuffix("/") ? nodeAddress : nodeAddress + "/") ?? URL(string: "https://invalid.nifort.app/")! }

    func authenticate() async {
        do {
            let address = nodeAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !address.isEmpty, let node = URL(string: address), ["http", "https"].contains(node.scheme ?? ""), node.host != nil else { throw APIError.message("Сервис nifort ещё не подключён. Попробуйте позже.") }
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
    func createGroup(title: String, description: String) async { do { let _: GroupResponse = try await request("/api/groups", body: ["title": title, "description": description]); await refresh() } catch { self.error = error.localizedDescription } }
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
                if model.token == nil || model.nodeAddress.isEmpty { AuthView() }
                else { ChatHomeView() }
            }
            .transition(.opacity.combined(with: .scale(scale: 0.985)))
        }
        .animation(.spring(response: 0.48, dampingFraction: 0.86), value: model.token == nil)
        .task {
            if model.token != nil && !model.nodeAddress.isEmpty {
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
        .tint(Color(red: 0.82, green: 0.85, blue: 0.90))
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
                        .fill(RadialGradient(colors: [Color(red: 0.70, green: 0.75, blue: 0.84).opacity(0.16), .clear], center: .center, startRadius: 2, endRadius: 310))
                        .frame(width: 620, height: 620)
                        .position(x: proxy.size.width * (0.18 + 0.035 * sin(t * 0.18)), y: proxy.size.height * 0.18)
                    Circle()
                        .fill(RadialGradient(colors: [Color(red: 0.43, green: 0.47, blue: 0.55).opacity(0.12), .clear], center: .center, startRadius: 2, endRadius: 280))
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
            .background(.ultraThinMaterial)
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
            .foregroundStyle(Color(red: 0.045, green: 0.05, blue: 0.06))
            .padding(.horizontal, compact ? 15 : 19)
            .padding(.vertical, compact ? 11 : 15)
            .background(LinearGradient(colors: [Color(red: 0.97, green: 0.98, blue: 1.0), Color(red: 0.63, green: 0.67, blue: 0.74)], startPoint: .topLeading, endPoint: .bottomTrailing))
            .clipShape(RoundedRectangle(cornerRadius: compact ? 14 : 17, style: .continuous))
            .shadow(color: Color.white.opacity(configuration.isPressed ? 0.06 : 0.15), radius: configuration.isPressed ? 7 : 18, x: 0, y: 7)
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
            Circle().fill(LinearGradient(colors: [Color(red: 0.94, green: 0.95, blue: 0.98), Color(red: 0.55, green: 0.59, blue: 0.66), Color(red: 0.22, green: 0.24, blue: 0.29)], startPoint: .topLeading, endPoint: .bottomTrailing))
            Text(String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased())
                .font(.system(size: size * 0.38, weight: .bold, design: .rounded))
                .foregroundStyle(Color(red: 0.035, green: 0.04, blue: 0.05))
        }
        .frame(width: size, height: size)
        .overlay(Circle().stroke(.white.opacity(0.18), lineWidth: 1))
        .shadow(color: .white.opacity(0.10), radius: 12, x: 0, y: 5)
    }
}

struct AuthView: View {
    @EnvironmentObject var m: MessengerModel
    @FocusState private var focused: Field?
    @State private var revealPassword = false
    enum Field { case name, username, password }

    private let silver = Color(red: 0.84, green: 0.87, blue: 0.91)
    private let muted = Color(red: 0.48, green: 0.51, blue: 0.57)

    var body: some View {
        ZStack {
            Color(red: 0.018, green: 0.02, blue: 0.027).ignoresSafeArea()
            GeometryReader { proxy in
                Circle().fill(.white.opacity(0.055)).frame(width: 300, height: 300).blur(radius: 90)
                    .position(x: proxy.size.width * 0.84, y: proxy.size.height * 0.13)
                Circle().fill(Color(red: 0.43, green: 0.49, blue: 0.58).opacity(0.12)).frame(width: 340, height: 340).blur(radius: 100)
                    .position(x: proxy.size.width * 0.08, y: proxy.size.height * 0.82)
            }.ignoresSafeArea()
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        HStack(spacing: 9) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 13).fill(LinearGradient(colors: [.white, Color(red: 0.57, green: 0.61, blue: 0.69)], startPoint: .topLeading, endPoint: .bottomTrailing))
                                Image(systemName: "bubble.left.and.bubble.right.fill").font(.system(size: 17, weight: .semibold)).foregroundStyle(Color.black.opacity(0.85))
                            }.frame(width: 39, height: 39)
                            Text("nifort").font(.system(size: 24, weight: .bold, design: .rounded)).tracking(-1.1)
                            Text(".").font(.system(size: 24, weight: .bold)).foregroundStyle(.white.opacity(0.45)).padding(.leading, -8)
                        }
                        Spacer()
                        Text("PRIVATE MESSENGER").font(.system(size: 8, weight: .bold, design: .rounded)).tracking(1.7).foregroundStyle(muted)
                    }
                    .padding(.top, 14)

                    VStack(alignment: .leading, spacing: 13) {
                        Text("ТВОЁ\nПРОСТРАНСТВО.")
                            .font(.system(size: 39, weight: .bold, design: .rounded))
                            .tracking(-1.9).lineSpacing(-3).foregroundStyle(silver)
                        Text("Общение без лишнего шума.")
                            .font(.system(size: 15, weight: .regular)).foregroundStyle(muted)
                    }
                    .padding(.top, 58).padding(.bottom, 34)

                    VStack(alignment: .leading, spacing: 22) {
                        HStack(spacing: 8) {
                            authMode("Регистрация", active: m.isRegistering) { withAnimation(.easeInOut(duration: 0.2)) { m.isRegistering = true } }
                            authMode("Войти", active: !m.isRegistering) { withAnimation(.easeInOut(duration: 0.2)) { m.isRegistering = false } }
                        }
                        VStack(alignment: .leading, spacing: 16) {
                            if m.isRegistering {
                                authInputLabel("ИМЯ")
                                TextField("Как тебя называть", text: $m.displayName)
                                    .focused($focused, equals: .name).premiumField()
                                    .textContentType(.name).textInputAutocapitalization(.words)
                            }
                            authInputLabel("USERNAME")
                            HStack(spacing: 8) {
                                Text("@").foregroundStyle(muted)
                                TextField("твой ник", text: $m.username)
                                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                                    .focused($focused, equals: .username).textContentType(.username)
                            }.premiumField()
                            authInputLabel("ПАРОЛЬ")
                            HStack(spacing: 8) {
                                Group {
                                    if revealPassword {
                                        TextField("Не менее 8 символов", text: $m.password)
                                    } else {
                                        SecureField("Не менее 8 символов", text: $m.password)
                                    }
                                }
                                .textContentType(m.isRegistering ? .newPassword : .password)
                                .focused($focused, equals: .password)
                                Button { revealPassword.toggle() } label: {
                                    Image(systemName: revealPassword ? "eye.slash" : "eye").foregroundStyle(muted)
                                }.buttonStyle(.plain)
                            }.premiumField()
                        }

                        Button {
                            focused = nil
                            Task { await m.authenticate() }
                        } label: {
                            HStack {
                                Spacer()
                                Text(m.isRegistering ? "Создать аккаунт" : "Продолжить")
                                    .font(.system(size: 15, weight: .semibold))
                                Image(systemName: "arrow.right").font(.system(size: 13, weight: .semibold))
                                Spacer()
                            }.foregroundStyle(.black).padding(.vertical, 17)
                                .background(LinearGradient(colors: [.white, Color(red: 0.72, green: 0.76, blue: 0.82)], startPoint: .topLeading, endPoint: .bottomTrailing))
                                .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
                        }.buttonStyle(.plain)

                        HStack(spacing: 7) {
                            Image(systemName: "lock.fill").font(.system(size: 10))
                            Text("Без номера телефона · Без SMS")
                                .font(.system(size: 11, weight: .medium))
                        }.foregroundStyle(muted).frame(maxWidth: .infinity)
                    }
                    .padding(22)
                    .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 25, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 25, style: .continuous).stroke(.white.opacity(0.09), lineWidth: 1))
                    .shadow(color: .black.opacity(0.35), radius: 28, x: 0, y: 16)

                    HStack {
                        Spacer()
                        Text("NIFORT  ·  YOUR SPACE")
                            .font(.system(size: 8, weight: .bold, design: .rounded)).tracking(2.2).foregroundStyle(.white.opacity(0.22))
                        Spacer()
                    }.padding(.top, 28).padding(.bottom, 30)
                }
                .padding(.horizontal, 24)
                .frame(maxWidth: 480)
                .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.018, green: 0.02, blue: 0.027).ignoresSafeArea())
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .preferredColorScheme(.dark)
    }

    private func authInputLabel(_ value: String) -> some View {
        Text(value).font(.system(size: 9, weight: .bold, design: .rounded)).tracking(1.8).foregroundStyle(muted)
    }
    private func authMode(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 12, weight: .semibold))
                .foregroundStyle(active ? .black : .white.opacity(0.58))
                .frame(maxWidth: .infinity).padding(.vertical, 13)
                .background {
                    if active { RoundedRectangle(cornerRadius: 13).fill(LinearGradient(colors: [.white, Color(red: 0.72, green: 0.76, blue: 0.82)], startPoint: .top, endPoint: .bottom)) }
                }
        }.buttonStyle(.plain)
    }
}

struct ChatHomeView: View {
    @EnvironmentObject var m: MessengerModel
    @State private var showNew = false
    @State private var showGroup = false
    @State private var showChannels = false
    @State private var showConversation = false
    @State private var section = "Чаты"
    @State private var search = ""
    @State private var showProfile = false

    private let silver = Color(red: 0.84, green: 0.87, blue: 0.91)
    private let muted = Color(red: 0.48, green: 0.51, blue: 0.57)

    var filteredChats: [Conversation] {
        m.conversations.filter { c in
            let matchesSection = section == "Группы" ? c.kind == "group" : c.kind != "group"
            return matchesSection && (search.isEmpty || c.peer.displayName.localizedCaseInsensitiveContains(search) || c.peer.username.localizedCaseInsensitiveContains(search))
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color(red: 0.018, green: 0.02, blue: 0.027).ignoresSafeArea()
                VStack(spacing: 0) {
                    header
                    searchBar
                    categoryBar
                    if section == "Каналы" { channelList }
                    else { chatList }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { bottomDock }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(isPresented: $showConversation) {
                Group {
                    if let channel = m.selectedChannel { ChannelConversationView(channel: channel) }
                    else if let conversation = m.selected { ConversationView(conversation: conversation) }
                    else { EmptyChatView(onNew: { showNew = true }) }
                }
                .toolbar(.hidden, for: .navigationBar)
            }
            .sheet(isPresented: $showNew) { NewChatView().environmentObject(m).presentationDetents([.medium, .large]).presentationDragIndicator(.visible) }
            .sheet(isPresented: $showGroup) { GroupCreateSheet().environmentObject(m).presentationDetents([.medium]).presentationDragIndicator(.visible) }
            .sheet(isPresented: $showChannels) { ChannelDirectorySheet().environmentObject(m).presentationDetents([.large]).presentationDragIndicator(.visible) }
            .sheet(isPresented: $showProfile) { profileSheet }
        }
        .tint(silver)
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        HStack(spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous).fill(LinearGradient(colors: [.white, Color(red: 0.57, green: 0.61, blue: 0.69)], startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: "bubble.left.and.bubble.right.fill").font(.system(size: 16, weight: .semibold)).foregroundStyle(.black)
            }.frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 1) {
                Text("nifort.").font(.system(size: 23, weight: .bold, design: .rounded)).tracking(-1)
                Text("MESSENGER").font(.system(size: 8, weight: .bold, design: .rounded)).tracking(2.2).foregroundStyle(muted)
            }
            Spacer()
            Button { showNew = true } label: {
                Image(systemName: "square.and.pencil").font(.system(size: 17, weight: .medium))
                    .foregroundStyle(silver).frame(width: 42, height: 42)
                    .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 14))
            }.buttonStyle(.plain)
            Button { showProfile = true } label: {
                ZStack {
                    Circle().fill(LinearGradient(colors: [.white, Color(red: 0.48, green: 0.52, blue: 0.59)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    Image(systemName: "person.fill").font(.system(size: 15)).foregroundStyle(.black.opacity(0.8))
                }.frame(width: 40, height: 40)
            }.buttonStyle(.plain)
        }
        .padding(.horizontal, 21).padding(.top, 8).padding(.bottom, 20)
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").font(.system(size: 14, weight: .medium)).foregroundStyle(muted)
            TextField(section == "Каналы" ? "Найти канал" : "Поиск по диалогам", text: $search)
                .font(.system(size: 14)).textInputAutocapitalization(.never).autocorrectionDisabled()
        }
        .padding(.horizontal, 15).frame(height: 48)
        .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 15).stroke(.white.opacity(0.065), lineWidth: 1))
        .padding(.horizontal, 20).padding(.bottom, 18)
        .onChange(of: search) { _, value in if section == "Каналы" { Task { await m.searchChannels(value) } } }
    }

    private var categoryBar: some View {
        HStack(spacing: 5) {
            category("Чаты", count: m.conversations.filter { $0.kind != "group" }.count)
            category("Группы", count: m.conversations.filter { $0.kind == "group" }.count)
            category("Каналы", count: m.channels.count)
        }
        .padding(5).background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 17))
        .padding(.horizontal, 20).padding(.bottom, 13)
    }

    private func category(_ name: String, count: Int) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                section = name
                m.selected = nil
                m.selectedChannel = nil
            }
        } label: {
            VStack(spacing: 4) {
                Text(name).font(.system(size: 12, weight: .semibold))
                Text("\(count)").font(.system(size: 9, weight: .medium, design: .rounded)).foregroundStyle(.white.opacity(0.34))
            }
            .foregroundStyle(section == name ? .black : muted)
            .frame(maxWidth: .infinity).padding(.vertical, 10)
            .background {
                if section == name {
                    RoundedRectangle(cornerRadius: 13).fill(LinearGradient(colors: [.white, Color(red: 0.72, green: 0.76, blue: 0.82)], startPoint: .top, endPoint: .bottom))
                }
            }
        }.buttonStyle(.plain)
    }

    private var chatList: some View {
        ScrollView(showsIndicators: false) {
            LazyVStack(spacing: 3) {
                if filteredChats.isEmpty {
                    emptyState(title: search.isEmpty ? "Пока тихо" : "Ничего не найдено",
                               subtitle: search.isEmpty ? "Начни новый диалог — он появится здесь." : "Попробуй изменить запрос.")
                } else {
                    ForEach(filteredChats) { item in
                        Button {
                            Task {
                                await m.open(item)
                                showConversation = true
                            }
                        } label: {
                            HStack(spacing: 13) {
                                AvatarView(title: item.title ?? item.peer.displayName, size: 52)
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack(spacing: 8) {
                                        Text(item.title ?? item.peer.displayName).font(.system(size: 15, weight: .semibold)).foregroundStyle(silver).lineLimit(1)
                                        Spacer(minLength: 4)
                                        Text(item.lastMessage?.createdAt ?? "").font(.system(size: 9, weight: .medium, design: .rounded)).foregroundStyle(muted).lineLimit(1)
                                    }
                                    Text(item.lastMessage?.type == "voice" ? "Голосовое сообщение" : (item.lastMessage?.body ?? "Начните общение"))
                                        .font(.system(size: 12)).foregroundStyle(muted).lineLimit(1)
                                }
                            }.padding(.horizontal, 13).padding(.vertical, 12)
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        Rectangle().fill(.white.opacity(0.045)).frame(height: 1).padding(.leading, 78)
                    }
                }
            }.padding(.horizontal, 15).padding(.bottom, 18)
        }
    }

    private var channelList: some View {
        ScrollView(showsIndicators: false) {
            LazyVStack(spacing: 3) {
                if m.channels.isEmpty {
                    emptyState(title: "Каналов пока нет", subtitle: "Найди интересный канал или создай свой.")
                } else {
                    ForEach(m.channels) { channel in
                        Button {
                            Task {
                                await m.openChannel(channel)
                                showConversation = true
                            }
                        } label: {
                            HStack(spacing: 13) {
                                AvatarView(title: channel.title, size: 52)
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(channel.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(silver)
                                    Text("@\(channel.username ?? "channel") · \(channel.subscribers) подписчиков").font(.system(size: 11)).foregroundStyle(muted).lineLimit(1)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(muted.opacity(0.6))
                            }.padding(.horizontal, 13).padding(.vertical, 12)
                        }.buttonStyle(.plain)
                        Rectangle().fill(.white.opacity(0.045)).frame(height: 1).padding(.leading, 78)
                    }
                }
            }.padding(.horizontal, 15).padding(.bottom, 18)
        }
    }

    private var bottomDock: some View {
        HStack(spacing: 0) {
            dockItem("Чаты", icon: "bubble.left.and.bubble.right", action: { section = "Чаты" })
            dockItem("Группы", icon: "person.2", action: { section = "Группы" })
            dockItem("Каналы", icon: "dot.radiowaves.left.and.right", action: { section = "Каналы" })
            dockItem("Создать", icon: "plus", action: { showNew = true })
        }
        .padding(.top, 10).padding(.bottom, 5)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) { Rectangle().fill(.white.opacity(0.075)).frame(height: 1) }
    }

    private func dockItem(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 17, weight: .medium))
                Text(title).font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle((section == title || (title == "Создать" && showNew)) ? silver : muted)
            .frame(maxWidth: .infinity).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private var profileSheet: some View {
        NavigationStack {
            ZStack {
                Color(red: 0.018, green: 0.02, blue: 0.027).ignoresSafeArea()
                VStack(spacing: 16) {
                    AvatarView(title: m.displayName.isEmpty ? m.username : m.displayName, size: 82)
                    Text(m.displayName.isEmpty ? "@\(m.username)" : m.displayName).font(.system(size: 21, weight: .semibold))
                    Text("@\(m.username)").font(.system(size: 13)).foregroundStyle(muted)
                    Button(role: .destructive) { showProfile = false; m.logout() } label: {
                        Label("Выйти из аккаунта", systemImage: "rectangle.portrait.and.arrow.right")
                            .frame(maxWidth: .infinity).padding(.vertical, 14)
                    }.buttonStyle(.bordered).tint(.red).padding(.top, 12)
                }.padding(28)
            }.toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Готово") { showProfile = false }.foregroundStyle(silver) } }
        }.presentationDetents([.medium])
    }

    private func emptyState(title: String, subtitle: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "bubble.left.and.bubble.right").font(.system(size: 31, weight: .ultraLight)).foregroundStyle(.white.opacity(0.45)).padding(.bottom, 5)
            Text(title).font(.system(size: 17, weight: .semibold)).foregroundStyle(silver)
            Text(subtitle).font(.system(size: 12)).foregroundStyle(muted).multilineTextAlignment(.center)
        }.frame(maxWidth: .infinity).padding(.top, 80).padding(.horizontal, 30)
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
    @Environment(\.dismiss) private var dismiss
    let channel: Channel
    @State private var draft = ""
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.left").font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.82)).frame(width: 38, height: 42)
                        .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 13))
                }.buttonStyle(.plain)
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
    @Environment(\.dismiss) private var dismiss
    let conversation: Conversation
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.left").font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.82)).frame(width: 38, height: 42)
                        .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 13))
                }.buttonStyle(.plain)
                AvatarView(title: conversation.title ?? conversation.peer.displayName, size: 43)
                VStack(alignment: .leading, spacing: 3) {
                    Text(conversation.title ?? conversation.peer.displayName).font(.system(size: 16, weight: .semibold))
                    Text("@\(conversation.peer.username) · NIFORT NETWORK").font(.system(size: 9, weight: .bold)).tracking(0.8).foregroundStyle(.white.opacity(0.42))
                }
                Spacer()
                Image(systemName: "lock.shield").font(.system(size: 16, weight: .medium)).foregroundStyle(.mint.opacity(0.8))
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
struct GroupResponse: Decodable { let id: String; let title: String; let description: String; let createdAt: String }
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
