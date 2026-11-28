import SwiftUI
import UIKit
import Security

@main
struct OutsideApp: App {
    @StateObject private var model = OutsideModel()
    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .preferredColorScheme(.dark)
                .tint(OutsideStyle.silver)
        }
    }
}

enum OutsideStyle {
    static let background = Color(red: 0.025, green: 0.027, blue: 0.032)
    static let panel = Color(red: 0.075, green: 0.080, blue: 0.090)
    static let silver = Color(red: 0.82, green: 0.85, blue: 0.90)
    static let muted = Color(red: 0.56, green: 0.58, blue: 0.62)
    static let border = Color.white.opacity(0.09)
}

struct Listing: Codable, Identifiable {
    let id: UUID
    let owner_id: UUID
    var title: String
    var description: String
    var category: String
    var city: String
    var district: String?
    var metro: String?
    var price_from: Int?
    var hourly_rate: Int?
    var two_hour_rate: Int?
    var day_rate: Int?
    var night_rate: Int?
    var extras: [String]?
    var price_to: Int?
    var created_at: String?
    var is_active: Bool
}

struct AuthEnvelope: Decodable {
    let access_token: String?
    let refresh_token: String?
}

struct StoredSession: Codable {
    let accessToken: String
    let refreshToken: String
}

enum OutsideError: LocalizedError {
    case configuration
    case server(String)
    case invalidResponse
    var errorDescription: String? {
        switch self {
        case .configuration: return "Сначала настройте подключение к Supabase."
        case .server(let message): return message
        case .invalidResponse: return "Сервер вернул неожиданный ответ."
        }
    }
}

enum SessionStore {
    private static let key = "outside.session"
    static func load() -> StoredSession? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: key, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(StoredSession.self, from: data)
    }
    static func save(_ session: StoredSession) {
        guard let data = try? JSONEncoder().encode(session) else { return }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: key]
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = data
        SecItemAdd(item as CFDictionary, nil)
    }
    static func clear() {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: key] as CFDictionary)
    }
}

@MainActor
final class OutsideModel: ObservableObject {
    @Published var session = SessionStore.load()
    @Published var listings: [Listing] = []
    @Published var myListings: [Listing] = []
    @Published var isBusy = false
    @Published var error: String?
    @Published var notice: String?
    @Published var searchText = ""
    @Published var selectedCategory = "Все"
    @Published var selectedTab = 0
    @Published var favorites: Set<UUID> = Set((UserDefaults.standard.stringArray(forKey: "outside.favorites") ?? []).compactMap(UUID.init))

    private let base = (Bundle.main.object(forInfoDictionaryKey: "OUTSIDE_SUPABASE_URL") as? String ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
    private let apiKey = (Bundle.main.object(forInfoDictionaryKey: "OUTSIDE_SUPABASE_ANON_KEY") as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

    var configured: Bool { URL(string: base)?.host != nil && !apiKey.isEmpty }
    var filteredListings: [Listing] {
        listings.filter { item in
            let matchesCategory = selectedCategory == "Все" || item.category == selectedCategory
            let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let matchesText = q.isEmpty || [item.title, item.description, item.city, item.district ?? "", item.metro ?? ""].contains { $0.lowercased().contains(q) }
            return matchesCategory && matchesText
        }
    }

    private func request(path: String, method: String = "GET", body: Data? = nil, authenticated: Bool = true, prefer: String? = nil) async throws -> Data {
        guard configured, let url = URL(string: base + path) else { throw OutsideError.configuration }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(apiKey, forHTTPHeaderField: "apikey")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if authenticated, let token = session?.accessToken { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        else { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        if let prefer { request.setValue(prefer, forHTTPHeaderField: "Prefer") }
        request.httpBody = body
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw OutsideError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            let text = String(data: data, encoding: .utf8) ?? "Ошибка запроса (\(http.statusCode))"
            throw OutsideError.server(Self.readableError(text))
        }
        return data
    }

    private static func readableError(_ text: String) -> String {
        if let data = text.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return (object["msg"] as? String) ?? (object["message"] as? String) ?? (object["error_description"] as? String) ?? (object["error"] as? String) ?? text
        }
        return text
    }

    func signIn(email: String, password: String) async {
        await authenticate(path: "/auth/v1/token?grant_type=password", payload: ["email": email, "password": password], successMessage: nil)
    }

    func signUp(email: String, password: String, invitation: String) async {
        await authenticate(path: "/auth/v1/signup", payload: ["email": email, "password": password, "data": ["invitation_code": invitation.uppercased()]], successMessage: "Проверьте почту и подтвердите адрес. После подтверждения войдите в приложение.")
    }

    private func authenticate(path: String, payload: [String: Any], successMessage: String?) async {
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { error = "Не удалось подготовить запрос."; return }
        isBusy = true
        defer { isBusy = false }
        do {
            let response = try await request(path: path, method: "POST", body: data, authenticated: false)
            if let envelope = try? JSONDecoder().decode(AuthEnvelope.self, from: response),
               let access = envelope.access_token, let refresh = envelope.refresh_token {
                let value = StoredSession(accessToken: access, refreshToken: refresh)
                SessionStore.save(value)
                session = value
                notice = "Вход выполнен."
                await loadListings()
            } else {
                notice = successMessage ?? "Проверьте данные для входа."
            }
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    func restoreSession() async {
        guard let current = session else { return }
        do {
            let payload = try JSONSerialization.data(withJSONObject: ["refresh_token": current.refreshToken])
            let data = try await request(path: "/auth/v1/token?grant_type=refresh_token", method: "POST", body: payload, authenticated: false)
            let envelope = try JSONDecoder().decode(AuthEnvelope.self, from: data)
            if let access = envelope.access_token, let refresh = envelope.refresh_token {
                let updated = StoredSession(accessToken: access, refreshToken: refresh)
                SessionStore.save(updated)
                session = updated
                await loadListings()
            } else { logout() }
        } catch {
            logout()
            self.error = "Сессия завершилась. Войдите снова."
        }
    }

    func logout() {
        SessionStore.clear()
        session = nil
        listings = []
        myListings = []
    }

    func toggleFavorite(_ item: Listing) {
        if favorites.contains(item.id) { favorites.remove(item.id) } else { favorites.insert(item.id) }
        UserDefaults.standard.set(favorites.map(\.uuidString), forKey: "outside.favorites")
    }
    var favoriteListings: [Listing] { listings.filter { favorites.contains($0.id) } }

    func loadListings() async {
        guard session != nil else { return }
        do {
            let data = try await request(path: "/rest/v1/listings?select=*&is_active=eq.true&order=created_at.desc&limit=100")
            listings = try JSONDecoder().decode([Listing].self, from: data)
            let own = try await request(path: "/rest/v1/listings?select=*&order=created_at.desc")
            myListings = try JSONDecoder().decode([Listing].self, from: own)
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    func createListing(title: String, description: String, category: String, city: String, district: String, metro: String, price: String, hourly: String = "", twoHour: String = "", day: String = "", night: String = "", extrasText: String = "") async {
        let priceValue = price.isEmpty ? nil : Int(price)
        if !price.isEmpty && (priceValue == nil || priceValue! < 0) { error = "Укажите корректную цену."; return }
        let payload: [String: Any] = [
            "title": title, "description": description, "category": category, "city": city,
            "district": district.isEmpty ? (NSNull() as Any) : (district as Any),
            "metro": metro.isEmpty ? (NSNull() as Any) : (metro as Any),
            "price_from": priceValue.map { $0 as Any } ?? (NSNull() as Any),
            "hourly_rate": Int(hourly).map { $0 as Any } ?? (NSNull() as Any),
            "two_hour_rate": Int(twoHour).map { $0 as Any } ?? (NSNull() as Any),
            "day_rate": Int(day).map { $0 as Any } ?? (NSNull() as Any),
            "night_rate": Int(night).map { $0 as Any } ?? (NSNull() as Any),
            "extras": extrasText.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty },
            "is_active": true
        ]
        do {
            let data = try JSONSerialization.data(withJSONObject: payload)
            _ = try await request(path: "/rest/v1/listings", method: "POST", body: data, prefer: "return=representation")
            notice = "Публикация добавлена."
            await loadListings()
        } catch { self.error = error.localizedDescription }
    }

    func setActive(_ item: Listing, active: Bool) async {
        do {
            let body = try JSONSerialization.data(withJSONObject: ["is_active": active])
            _ = try await request(path: "/rest/v1/listings?id=eq.\(item.id.uuidString)", method: "PATCH", body: body, prefer: "return=minimal")
            await loadListings()
        } catch { self.error = error.localizedDescription }
    }

    func delete(_ item: Listing) async {
        do {
            _ = try await request(path: "/rest/v1/listings?id=eq.\(item.id.uuidString)", method: "DELETE")
            await loadListings()
        } catch { self.error = error.localizedDescription }
    }
}

struct RootView: View {
    @EnvironmentObject private var model: OutsideModel
    var body: some View {
        ZStack {
            OutsideStyle.background.ignoresSafeArea()
            if !model.configured {
                ConfigurationView()
            } else if model.session == nil {
                AuthView()
            } else {
                MainView()
            }
        }
        .task {
            if model.configured && model.session != nil { await model.restoreSession() }
        }
        .alert("OUTSIDE", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("Понятно", role: .cancel) { model.error = nil }
        } message: { Text(model.error ?? "") }
        .alert("OUTSIDE", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("Хорошо", role: .cancel) { model.notice = nil }
        } message: { Text(model.notice ?? "") }
    }
}

struct ConfigurationView: View {
    var body: some View {
        VStack(spacing: 18) {
            BrandMark()
            Text("Подключение не настроено").font(.title2.bold())
            Text("Добавьте URL и публичный ключ Supabase в переменные сборки Codemagic, затем повторите сборку.")
                .font(.subheadline).foregroundStyle(OutsideStyle.muted).multilineTextAlignment(.center)
        }.padding(30)
    }
}

struct BrandMark: View {
    var body: some View {
        VStack(spacing: 7) {
            Text("OUTSIDE").font(.system(size: 34, weight: .black, design: .rounded)).tracking(5)
            Text("YOUR CITY. YOUR SPACE.").font(.system(size: 9, weight: .semibold)).tracking(3).foregroundStyle(OutsideStyle.muted)
        }.foregroundStyle(OutsideStyle.silver)
    }
}

struct AuthView: View {
    @EnvironmentObject private var model: OutsideModel
    @State private var isRegistering = false
    @State private var email = ""
    @State private var password = ""
    @State private var invitation = ""
    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                Spacer(minLength: 55)
                BrandMark()
                VStack(alignment: .leading, spacing: 8) {
                    Text(isRegistering ? "Создать аккаунт" : "С возвращением").font(.largeTitle.bold())
                    Text(isRegistering ? "Доступ по персональному приглашению." : "Войдите, чтобы продолжить.")
                        .foregroundStyle(OutsideStyle.muted)
                }.frame(maxWidth: .infinity, alignment: .leading)
                VStack(spacing: 12) {
                    input("Email", text: $email, content: .emailAddress)
                    SecureField("Пароль", text: $password).textContentType(isRegistering ? .newPassword : .password).fieldStyle()
                    if isRegistering { input("Код приглашения", text: $invitation, content: .never) }
                }
                Button {
                    Task {
                        if isRegistering { await model.signUp(email: email.trimmingCharacters(in: .whitespacesAndNewlines), password: password, invitation: invitation.trimmingCharacters(in: .whitespacesAndNewlines)) }
                        else { await model.signIn(email: email.trimmingCharacters(in: .whitespacesAndNewlines), password: password) }
                    }
                } label: {
                    HStack { if model.isBusy { ProgressView().tint(.black) }; Text(isRegistering ? "Зарегистрироваться" : "Войти") }
                        .frame(maxWidth: .infinity).padding(.vertical, 16)
                }.buttonStyle(PrimaryButton()).disabled(model.isBusy || email.isEmpty || password.count < 8 || (isRegistering && invitation.isEmpty))
                Button(isRegistering ? "Уже есть аккаунт? Войти" : "Есть приглашение? Создать аккаунт") {
                    withAnimation(.easeInOut(duration: 0.2)) { isRegistering.toggle() }
                }.font(.subheadline.weight(.medium)).foregroundStyle(OutsideStyle.silver)
                Spacer(minLength: 35)
            }.padding(24).frame(maxWidth: 480).frame(maxWidth: .infinity)
        }
    }
    private func input(_ title: String, text: Binding<String>, content: UITextContentType) -> some View {
        TextField(title, text: text).textContentType(content).textInputAutocapitalization(.never).keyboardType(content == .emailAddress ? .emailAddress : .default).autocorrectionDisabled().fieldStyle()
    }
}

extension View {
    func fieldStyle() -> some View {
        self.padding(15).background(OutsideStyle.panel).clipShape(RoundedRectangle(cornerRadius: 15))
            .overlay(RoundedRectangle(cornerRadius: 15).stroke(OutsideStyle.border, lineWidth: 1))
            .foregroundStyle(.white)
    }
}

struct PrimaryButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 15, weight: .bold)).foregroundStyle(.black)
            .background(OutsideStyle.silver.opacity(configuration.isPressed ? 0.75 : 1))
            .clipShape(RoundedRectangle(cornerRadius: 15)).scaleEffect(configuration.isPressed ? 0.98 : 1)
    }
}

struct MainView: View {
    @EnvironmentObject private var model: OutsideModel
    var body: some View {
        TabView(selection: $model.selectedTab) {
            HomeView().tabItem { Label("Главная", systemImage: "house") }.tag(0)
            SearchView().tabItem { Label("Поиск", systemImage: "magnifyingglass") }.tag(1)
            FavoritesView().tabItem { Label("Избранное", systemImage: "heart") }.tag(2)
            CreateListingView().tabItem { Label("Разместить", systemImage: "plus.circle") }.tag(3)
            AccountView().tabItem { Label("Профиль", systemImage: "person.crop.circle") }.tag(4)
        }.task {
            await model.loadListings()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                if !Task.isCancelled { await model.loadListings() }
            }
        }
    }
}

struct HomeView: View {
    @EnvironmentObject private var model: OutsideModel
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    BrandMark().frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .leading, spacing: 7) {
                        Text("Откройте возможности города").font(.system(size: 27, weight: .bold))
                        Text("Каталог независимых специалистов и легальных услуг Москвы и области.")
                            .font(.subheadline).foregroundStyle(OutsideStyle.muted)
                    }
                    HStack {
                        Image(systemName: "location").foregroundStyle(OutsideStyle.silver)
                        Text("Москва и Московская область").font(.caption.weight(.semibold))
                    }.padding(13).frame(maxWidth: .infinity, alignment: .leading).background(OutsideStyle.panel).clipShape(RoundedRectangle(cornerRadius: 14))
                    HStack {
                        Text("Недавние публикации").font(.title3.bold())
                        Spacer()
                        Button("Обновить") { Task { await model.loadListings() } }.font(.caption).foregroundStyle(OutsideStyle.silver)
                    }
                    if model.listings.isEmpty {
                        EmptyState(title: "Пока нет публикаций", subtitle: "Новые профили появятся здесь после размещения.")
                    } else {
                        ForEach(model.listings) { ListingCard(item: $0) }
                    }
                }.padding(20)
            }
            .background(OutsideStyle.background)
            .toolbar(.hidden, for: .navigationBar)
        }
    }
}

struct SearchView: View {
    @EnvironmentObject private var model: OutsideModel
    private let categories = ["Все", "Красота", "Фото и видео", "Обучение", "Ремонт", "Уборка", "Уход за животными", "Мероприятия", "Другое"]
    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                TextField("Имя, услуга, район или метро", text: $model.searchText).fieldStyle().padding(.horizontal, 18)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(categories, id: \.self) { category in
                            Button(category) { model.selectedCategory = category }
                                .font(.caption.weight(.semibold)).padding(.horizontal, 13).padding(.vertical, 9)
                                .background(model.selectedCategory == category ? OutsideStyle.silver : OutsideStyle.panel)
                                .foregroundStyle(model.selectedCategory == category ? .black : .white)
                                .clipShape(Capsule())
                        }
                    }.padding(.horizontal, 18)
                }
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(model.filteredListings) { ListingCard(item: $0) }
                        if model.filteredListings.isEmpty { EmptyState(title: "Ничего не найдено", subtitle: "Измените запрос или выберите другую категорию.") }
                    }.padding(.horizontal, 18).padding(.bottom, 20)
                }
            }
            .padding(.top, 14)
            .background(OutsideStyle.background)
            .navigationTitle("Поиск")
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
    }
}

struct ListingCard: View {
    @EnvironmentObject private var model: OutsideModel
    let item: Listing
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(item.title).font(.headline)
                    Text(item.category).font(.caption.weight(.medium)).foregroundStyle(OutsideStyle.silver)
                }
                Spacer()
                if let price = item.hourly_rate ?? item.price_from { Text("от \(price) ₽").font(.subheadline.bold()).foregroundStyle(OutsideStyle.silver) }
                Button { model.toggleFavorite(item) } label: {
                    Image(systemName: model.favorites.contains(item.id) ? "heart.fill" : "heart")
                        .foregroundStyle(model.favorites.contains(item.id) ? .pink : OutsideStyle.muted)
                }.buttonStyle(.plain)
            }
            Text(item.description).font(.subheadline).foregroundStyle(OutsideStyle.muted).lineLimit(3)
            HStack(spacing: 7) {
                if let value = item.hourly_rate { Label("1 ч · \\(value) ₽", systemImage: "clock").font(.caption2).foregroundStyle(OutsideStyle.silver) }
                if let value = item.two_hour_rate { Label("2 ч · \\(value) ₽", systemImage: "clock").font(.caption2).foregroundStyle(OutsideStyle.silver) }
                if let value = item.day_rate { Label("День · \\(value) ₽", systemImage: "sun.max").font(.caption2).foregroundStyle(OutsideStyle.silver) }
                if let value = item.night_rate { Label("Ночь · \\(value) ₽", systemImage: "moon").font(.caption2).foregroundStyle(OutsideStyle.silver) }
            }
            if let extras = item.extras, !extras.isEmpty {
                Text("Дополнительно: " + extras.joined(separator: " · ")).font(.caption).foregroundStyle(OutsideStyle.muted).lineLimit(2)
            }
            HStack(spacing: 7) {
                Image(systemName: "mappin.and.ellipse")
                Text([item.city, item.district, item.metro].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
            }.font(.caption).foregroundStyle(OutsideStyle.muted)
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(OutsideStyle.panel).clipShape(RoundedRectangle(cornerRadius: 19))
            .overlay(RoundedRectangle(cornerRadius: 19).stroke(OutsideStyle.border, lineWidth: 1))
    }
}

struct FavoritesView: View {
    @EnvironmentObject private var model: OutsideModel
    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 12) {
                    ForEach(model.favoriteListings) { ListingCard(item: $0) }
                    if model.favoriteListings.isEmpty { EmptyState(title: "Пока пусто", subtitle: "Нажимайте на сердечко в карточках, чтобы сохранять предложения.") }
                }.padding(18)
            }.background(OutsideStyle.background).navigationTitle("Избранное").toolbarColorScheme(.dark, for: .navigationBar)
        }
    }
}

struct CreateListingView: View {
    @EnvironmentObject private var model: OutsideModel
    @State private var hourly = ""
    @State private var twoHour = ""
    @State private var day = ""
    @State private var night = ""
    @State private var extras = ""
    @State private var title = ""
    @State private var description = ""
    @State private var category = "Красота"
    @State private var city = "Москва"
    @State private var district = ""
    @State private var metro = ""
    @State private var price = ""
    private let categories = ["Красота", "Фото и видео", "Обучение", "Ремонт", "Уборка", "Уход за животными", "Мероприятия", "Другое"]
    var body: some View {
        NavigationStack {
            Form {
                Section("Публикация") {
                    TextField("Название услуги", text: $title)
                    TextField("Описание", text: $description, axis: .vertical).lineLimit(3...6)
                    Picker("Категория", selection: $category) { ForEach(categories, id: \.self) { Text($0) } }
                }
                Section("Местоположение") {
                    TextField("Город", text: $city)
                    TextField("Район", text: $district)
                    TextField("Ближайшее метро", text: $metro)
                }
                Section("Тарифы, ₽") {
                    TextField("За 1 час", text: $hourly).keyboardType(.numberPad)
                    TextField("За 2 часа", text: $twoHour).keyboardType(.numberPad)
                    TextField("За день", text: $day).keyboardType(.numberPad)
                    TextField("За ночь", text: $night).keyboardType(.numberPad)
                    TextField("Цена от (необязательно)", text: $price).keyboardType(.numberPad)
                }
                Section("Дополнительные платные опции") {
                    TextField("Каждая опция с новой строки", text: $extras, axis: .vertical).lineLimit(3...7)
                    Text("Указывайте стоимость и описание каждой дополнительной разрешённой услуги.").font(.caption).foregroundStyle(OutsideStyle.muted)
                }
                Section {
                    Text("Публикация появляется в каталоге сразу после отправки. Нарушающие правила материалы могут быть скрыты модерацией.")
                        .font(.footnote).foregroundStyle(OutsideStyle.muted)
                    Button("Опубликовать") {
                        Task { await model.createListing(title: title, description: description, category: category, city: city, district: district, metro: metro, price: price, hourly: hourly, twoHour: twoHour, day: day, night: night, extrasText: extras) }
                    }.disabled(title.trimmingCharacters(in: .whitespaces).count < 3 || description.trimmingCharacters(in: .whitespaces).count < 10 || city.isEmpty)
                }
            }
            .scrollContentBackground(.hidden)
            .background(OutsideStyle.background)
            .navigationTitle("Новая публикация")
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
    }
}

struct AccountView: View {
    @EnvironmentObject private var model: OutsideModel
    var body: some View {
        NavigationStack {
            List {
                Section("Мои публикации") {
                    if model.myListings.isEmpty {
                        Text("У вас пока нет публикаций.").foregroundStyle(OutsideStyle.muted)
                    } else {
                        ForEach(model.myListings) { item in
                            VStack(alignment: .leading, spacing: 7) {
                                Text(item.title).font(.headline)
                                HStack {
                                    Text(item.is_active ? "Опубликована" : "Скрыта").font(.caption).foregroundStyle(item.is_active ? .green : OutsideStyle.muted)
                                    Spacer()
                                    Button(item.is_active ? "Скрыть" : "Показать") { Task { await model.setActive(item, active: !item.is_active) } }.font(.caption)
                                    Button(role: .destructive) { Task { await model.delete(item) } } label: { Image(systemName: "trash") }
                                }
                            }.padding(.vertical, 5)
                        }
                    }
                }
                Section("Аккаунт") {
                    Button("Обновить данные") { Task { await model.loadListings() } }
                    Button("Выйти", role: .destructive) { model.logout() }
                }
            }
            .scrollContentBackground(.hidden)
            .background(OutsideStyle.background)
            .navigationTitle("Профиль")
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
    }
}

struct EmptyState: View {
    let title: String
    let subtitle: String
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "square.grid.2x2").font(.system(size: 28)).foregroundStyle(OutsideStyle.muted)
            Text(title).font(.headline)
            Text(subtitle).font(.caption).foregroundStyle(OutsideStyle.muted).multilineTextAlignment(.center)
        }.frame(maxWidth: .infinity).padding(28)
    }
}
