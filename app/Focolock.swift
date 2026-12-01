// Focolock — app nativa de macOS. É só a interface: quem bloqueia é o serviço
// (daemon root), por isso fechar a app não desbloqueia nada.
import AppKit
import SwiftUI

@main
struct FocolockApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = Model()

    var body: some Scene {
        WindowGroup("Focolock") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 480, minHeight: 560)
        }
        .defaultSize(width: 560, height: 820)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

// MARK: - Comunicação com o serviço

struct AppError: LocalizedError {
    let msg: String
    init(_ msg: String) { self.msg = msg }
    var errorDescription: String? { msg }
}

struct Resp: Decodable {
    let ok: Bool
    let error: String?
    let message: String?
    let now: String?
    let active: [String]?
    let allow: [String]?
    let watcher: WatcherDTO?
    let state: StateDTO?
}

/// Estado do vigia que mede o tempo dos limites diários.
struct WatcherDTO: Decodable {
    let ok: Bool
    let app: String?
    let host: String?
    let problem: String?
}

struct StateDTO: Decodable {
    let locks: [LockDTO]?
    let schedules: [SchedDTO]?
    let timers: [TimerDTO]?
    let budgets: [BudgetDTO]?
    let emergencyUsed: String?

    enum CodingKeys: String, CodingKey {
        case locks, schedules, timers, budgets
        case emergencyUsed = "emergency_used"
    }
}

struct LockDTO: Decodable, Identifiable {
    let id: String
    let sites: [String]
    let allow: [String]?
    let end: String
    var endDate: Date { parseDate(end) ?? .distantPast }
}

struct SchedDTO: Decodable, Identifiable {
    let id: String
    let name: String
    let sites: [String]
    let allow: [String]?
    let days: [Int]
    let from: Int
    let to: Int
    let tz: String
    let delays: [DelayDTO]?
    let removeAfter: String?

    enum CodingKeys: String, CodingKey {
        case id, name, sites, allow, days, from, to, tz, delays
        case removeAfter = "remove_after"
    }
}

struct DelayDTO: Decodable {
    let day: String
    let minutes: Int
}

struct TimerDTO: Decodable, Identifiable {
    let id: String
    let name: String
    let sites: [String]
    let allow: [String]?
    let periods: [PeriodDTO]
    let tz: String
    let uses: [UseDTO]?
    let removeAfter: String?

    enum CodingKeys: String, CodingKey {
        case id, name, sites, allow, periods, tz, uses
        case removeAfter = "remove_after"
    }
}

/// Limite diário (como no iPhone): um saldo de minutos por dia que só gasta
/// enquanto o site está à frente no ecrã.
struct BudgetDTO: Decodable, Identifiable {
    let id: String
    let name: String
    let sites: [String]
    let minutes: Int
    let tz: String
    let used: [String: Int]?
    let removeAfter: String?

    enum CodingKeys: String, CodingKey {
        case id, name, sites, minutes, tz, used
        case removeAfter = "remove_after"
    }

    func day(_ now: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: tz) ?? .current
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: now)
    }
    func usedToday(_ now: Date) -> Int { used?[day(now)] ?? 0 }
    func remaining(_ now: Date) -> Int { max(0, minutes * 60 - usedToday(now)) }
    func matches(_ host: String?) -> Bool {
        guard let h = host?.lowercased(), !h.isEmpty else { return false }
        return sites.contains { h == $0 || h.hasSuffix("." + $0) }
    }
}

struct PeriodDTO: Decodable {
    let from: Int
    let to: Int
    let minutes: Int
}

struct UseDTO: Decodable {
    let period: Int
    let day: String
    let start: String
    let end: String
    var startDate: Date { parseDate(start) ?? .distantFuture }
    var endDate: Date { parseDate(end) ?? .distantPast }
}

/// O Go envia até 9 casas decimais nos segundos; o ISO8601DateFormatter não
/// gosta, então tiramos a fração antes.
func parseDate(_ raw: String?) -> Date? {
    guard var s = raw else { return nil }
    if let dot = s.firstIndex(of: "."),
       let end = s[dot...].firstIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }) {
        s.removeSubrange(dot..<end)
    }
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: s)
}

@MainActor
final class Model: ObservableObject {
    static let tokenPath = "/var/run/focolock.token"
    static let apiURL = URL(string: "http://127.0.0.1:47811/api")!

    @Published var resp: Resp?
    @Published var installed = FileManager.default.fileExists(atPath: Model.tokenPath)
    @Published var connected = true
    @Published var installing = false
    @Published var errorMessage: String?
    @Published var recent: [String] = UserDefaults.standard.stringArray(forKey: "recentSites") ?? []
    @Published var toast: String? {
        didSet {
            guard let t = toast else { return }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 3_500_000_000)
                if self.toast == t { self.toast = nil }
            }
        }
    }

    /// Diferença entre a hora confiável do serviço e o relógio do Mac.
    private var clockOffset: TimeInterval = 0
    var now: Date { Date().addingTimeInterval(clockOffset) }

    init() {
        // Atualiza o estado a cada 5 segundos enquanto a app estiver aberta.
        Task {
            while true {
                await refresh()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    func call(_ body: [String: Any]) async throws -> Resp {
        guard let token = try? String(contentsOfFile: Model.tokenPath, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty
        else { throw AppError("O serviço do Focolock não está instalado.") }

        var req = URLRequest(url: Model.apiURL)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(token, forHTTPHeaderField: "X-Focolock-Token")
        // Uma ligação nova por pedido: se o firewall cortar ligações abertas
        // (início de um bloqueio), a app não fica presa a uma ligação morta.
        req.setValue("close", forHTTPHeaderField: "Connection")
        var payload = body
        payload["tz"] = TimeZone.current.identifier
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw AppError(String(data: data, encoding: .utf8) ?? "Erro \(http.statusCode)")
        }
        let r = try JSONDecoder().decode(Resp.self, from: data)
        if let n = parseDate(r.now) { clockOffset = n.timeIntervalSinceNow }
        if r.state != nil { resp = r }
        if !r.ok { throw AppError(r.error ?? "Erro desconhecido") }
        return r
    }

    func refresh() async {
        installed = FileManager.default.fileExists(atPath: Model.tokenPath)
        guard installed else { connected = false; return }
        do {
            _ = try await call(["cmd": "status"])
            connected = true
        } catch {
            connected = false
        }
    }

    func lock(sites: [String], allow: [String], minutes: Int?, until: String?) async -> Bool {
        var body: [String: Any] = ["cmd": "lock", "sites": sites, "allow": allow]
        if let m = minutes { body["for"] = Int64(m) * 60_000_000_000 }
        if let u = until { body["until"] = u }
        do {
            let r = try await call(body)
            remember(sites + allow)
            toast = r.message ?? "Bloqueado."
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func addSchedule(sites: [String], allow: [String], days: [Int], from: String, to: String, name: String) async -> Bool {
        do {
            _ = try await call(["cmd": "schedule_add", "sites": sites, "allow": allow, "days": days, "from": from, "to": to, "name": name])
            remember(sites + allow)
            toast = "Horário criado."
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func delaySchedule(_ id: String, minutes: Int) async {
        do {
            let r = try await call(["cmd": "schedule_delay", "id": id, "minutes": minutes])
            toast = r.message
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func removeSchedule(_ id: String) async {
        do {
            let r = try await call(["cmd": "schedule_remove", "id": id])
            toast = r.message
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func addTimer(sites: [String], allow: [String], periods: [[String: Any]], name: String) async -> Bool {
        do {
            let r = try await call(["cmd": "timer_add", "sites": sites, "allow": allow, "periods": periods, "name": name])
            remember(sites + allow)
            toast = r.message ?? "Temporizador criado."
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func addBudget(sites: [String], minutes: Int, name: String) async -> Bool {
        do {
            let r = try await call(["cmd": "budget_add", "sites": sites, "minutes": minutes, "name": name])
            toast = r.message
            remember(sites)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func removeBudget(_ id: String) async {
        do {
            let r = try await call(["cmd": "budget_remove", "id": id])
            toast = r.message
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func useTimer(_ id: String, period: Int) async {
        do {
            let r = try await call(["cmd": "timer_use", "id": id, "period": period])
            toast = r.message
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func useEmergency(_ id: String) async {
        do {
            let r = try await call(["cmd": "timer_emergency", "id": id])
            toast = r.message
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func removeTimer(_ id: String) async {
        do {
            let r = try await call(["cmd": "timer_remove", "id": id])
            toast = r.message
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func remember(_ sites: [String]) {
        let sites = sites.filter { !isSpecial($0) }
        recent = Array((sites + recent.filter { !sites.contains($0) }).prefix(12))
        UserDefaults.standard.set(recent, forKey: "recentSites")
    }

    /// Instala o serviço com o binário que vem dentro da app. O macOS mostra a
    /// janela normal de palavra-passe de administrador.
    func installService() {
        guard let bin = Bundle.main.path(forResource: "focolock", ofType: nil) else {
            errorMessage = "Não encontrei o serviço dentro da app. Volte a descarregar a app."
            return
        }
        installing = true
        let source = "do shell script (quoted form of \"\(bin)\") & \" instalar\" with administrator privileges"
        var err: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&err)
        installing = false
        if let err, (err[NSAppleScript.errorNumber] as? Int) != -128 {
            errorMessage = (err[NSAppleScript.errorMessage] as? String) ?? "Não foi possível instalar."
        }
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await refresh()
        }
    }
}

// MARK: - Utilitários

let dayNames = ["Dom", "Seg", "Ter", "Qua", "Qui", "Sex", "Sáb"]

/// O "site" especial que bloqueia toda a internet.
let internet = "*"
/// O "site" especial que bloqueia todos os sites de conteúdo adulto.
let adult = "+adulto"

/// Internet e conteúdo adulto são categorias: aceitam exceções.
func isSpecial(_ s: String) -> Bool { s == internet || s == adult }

func siteLabel(_ s: String) -> String {
    switch s {
    case internet: return "Toda a internet"
    case adult: return "Conteúdo adulto"
    default: return s
    }
}
func sitesLabel(_ list: [String], allow: [String]? = nil) -> String {
    var label = list.map(siteLabel).joined(separator: ", ")
    if list.contains(where: isSpecial), let allow, !allow.isEmpty {
        label += " (exceto " + allow.joined(separator: ", ") + ")"
    }
    return label
}

/// "https://www.YouTube.com/watch?v=1" -> "youtube.com"
func normalizeSite(_ raw: String) -> String? {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if s.isEmpty { return nil }
    if s == internet || s == "internet" { return internet }
    if ["adulto", "adult", "conteúdo adulto", "conteudo adulto", adult].contains(s) { return adult }
    if s.hasPrefix("*.") { s.removeFirst(2) }
    if !s.contains("://") { s = "http://" + s }
    guard var h = URL(string: s)?.host else { return nil }
    if h.hasPrefix("www.") { h.removeFirst(4) }
    if h.hasSuffix(".") { h.removeLast() }
    guard h.contains("."), h.range(of: "^[a-z0-9.-]+$", options: .regularExpression) != nil else { return nil }
    return h
}

func internetWarning(_ allow: [String]) -> String {
    let what = "email, mensagens, chamadas, atualizações"
    if allow.isEmpty { return "Sem internet nada funciona: \(what).\n" }
    return "Só funciona: \(allow.joined(separator: ", ")). O resto (\(what)) fica bloqueado.\n"
}

func formatEnd(_ d: Date) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "pt_PT")
    let cal = Calendar.current
    f.dateFormat = "HH:mm"
    if cal.isDateInToday(d) { return "hoje às " + f.string(from: d) }
    if cal.isDateInTomorrow(d) { return "amanhã às " + f.string(from: d) }
    f.dateFormat = "EEEE, d MMM 'às' HH:mm"
    return f.string(from: d)
}

func formatLeft(_ t: TimeInterval) -> String {
    let s = max(0, Int(t))
    let d = s / 86400, h = s % 86400 / 3600, m = s % 3600 / 60, sec = s % 60
    if d > 0 { return "\(d)d \(h)h \(String(format: "%02d", m))m" }
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
}

func hhmm(_ minutes: Int) -> String { String(format: "%02d:%02d", minutes / 60, minutes % 60) }

func hhmm(_ date: Date) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "HH:mm"
    return f.string(from: date)
}

/// Janela que começa no dia de `day` (com o adiamento desse dia). Mesmas
/// regras do serviço (state.Schedule.Window).
func scheduleWindow(_ s: SchedDTO, day: Date) -> (start: Date, end: Date)? {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: s.tz) ?? .current
    let c = cal.dateComponents([.year, .month, .day, .weekday], from: day)
    guard s.days.contains((c.weekday ?? 1) - 1) else { return nil }
    func at(_ plusDays: Int, _ minutes: Int) -> Date {
        var d = DateComponents()
        d.year = c.year; d.month = c.month; d.day = (c.day ?? 1) + plusDays
        d.hour = minutes / 60; d.minute = minutes % 60
        return cal.date(from: d) ?? day
    }
    var start: Date, end: Date
    if s.from == s.to { start = at(0, 0); end = at(1, 0) }
    else if s.from < s.to { start = at(0, s.from); end = at(0, s.to) }
    else { start = at(0, s.from); end = at(1, s.to) }
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.calendar = cal
    f.timeZone = cal.timeZone
    f.dateFormat = "yyyy-MM-dd"
    let key = f.string(from: day)
    let shift = Double(s.delays?.first { $0.day == key }?.minutes ?? 0) * 60
    return (start.addingTimeInterval(shift), end.addingTimeInterval(shift))
}

func scheduleActive(_ s: SchedDTO, at now: Date) -> Bool {
    for day in [now, now.addingTimeInterval(-86400)] {
        if let w = scheduleWindow(s, day: day), w.start <= now, now < w.end { return true }
    }
    return false
}

/// Pode adiar hoje: a janela de hoje ainda não começou e não foi adiada.
func canDelay(_ s: SchedDTO, at now: Date) -> Bool {
    guard s.removeAfter == nil, (s.delays ?? []).allSatisfy({ !scheduleDelayedToday(s, $0, now) }),
          let w = scheduleWindow(s, day: now) else { return false }
    return now < w.start && !scheduleActive(s, at: now)
}

func scheduleDelayedToday(_ s: SchedDTO, _ d: DelayDTO, _ now: Date) -> Bool {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: s.tz) ?? .current
    f.dateFormat = "yyyy-MM-dd"
    return d.day == f.string(from: now)
}

enum PeriodStatus: Equatable {
    case available
    case inUse(until: Date)
    case used
    case outside
}

/// Mesmas regras do serviço (state.Timer.PeriodStatus); quem decide é o serviço.
func periodStatus(_ t: TimerDTO, _ i: Int, at now: Date) -> PeriodStatus {
    let tz = TimeZone(identifier: t.tz) ?? .current
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.calendar = Calendar(identifier: .gregorian)
    f.timeZone = tz
    f.dateFormat = "yyyy-MM-dd"
    let today = f.string(from: now)
    guard t.periods.indices.contains(i) else { return .outside }
    var used = false
    for u in t.uses ?? [] where u.period == i {
        if u.startDate <= now && now < u.endDate {
            return .inUse(until: u.endDate)
        }
        if u.day == today { used = true }
    }
    if used { return .used }
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = tz
    let c = cal.dateComponents([.hour, .minute], from: now)
    let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
    let p = t.periods[i]
    return m >= p.from && m < p.to ? .available : .outside
}

// MARK: - Componentes

struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, width: CGFloat = 0
        for v in subviews {
            let size = v.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            width = max(width, x - spacing)
        }
        return CGSize(width: width, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for v in subviews {
            let size = v.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

struct Card<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            content
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.primary.opacity(0.07)))
    }
}

struct Chip: View {
    let text: String
    var allowed = false // exceção ao bloqueio da internet
    var onRemove: (() -> Void)? = nil
    var onAdd: (() -> Void)? = nil

    private var tint: Color { onAdd != nil ? .primary : (allowed ? .green : .red) }

    var body: some View {
        HStack(spacing: 5) {
            if onAdd != nil { Image(systemName: "plus").font(.caption2.weight(.bold)) }
            if text == internet { Image(systemName: "globe").font(.caption.weight(.bold)) }
            if text == adult { Image(systemName: "eye.slash").font(.caption.weight(.bold)) }
            Text(siteLabel(text)).font(.callout.weight(.medium))
            if let onRemove {
                Button(action: onRemove) { Image(systemName: "xmark").font(.caption2.weight(.bold)) }
                    .buttonStyle(.plain)
                    .help("Tirar")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(onAdd != nil ? Color.primary.opacity(0.07) : tint.opacity(0.14)))
        .foregroundStyle(tint)
        .contentShape(Capsule())
        .onTapGesture { onAdd?() }
    }
}

struct Row<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        HStack(spacing: 12) { content }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
    }
}

/// Campo para colar links. Aceita vários de uma vez (separados por espaço, vírgula ou linha).
/// Tem três modos: bloquear sites específicos, todo o conteúdo adulto com
/// exceções, ou toda a internet com exceções.
struct SiteInput: View {
    @Binding var sites: [String]
    @Binding var allow: [String]
    @State private var text = ""
    @State private var invalid: String?

    /// "" = sites específicos; internet ou adult = categoria com exceções.
    private var mode: Binding<String> {
        Binding(get: { sites.first(where: isSpecial) ?? "" },
                set: { m in
                    sites = m.isEmpty ? [] : [m]
                    allow = []
                    invalid = nil
                })
    }
    private var exceptionMode: Bool { !mode.wrappedValue.isEmpty }
    private var placeholder: String {
        switch mode.wrappedValue {
        case internet: return "Site que continua a funcionar — ex.: wikipedia.org"
        case adult: return "Site que continua a funcionar — ex.: ivyflash.com"
        default: return "Cola aqui o link — ex.: youtube.com"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("O que bloquear", selection: mode) {
                Text("Sites").tag("")
                Label("Conteúdo adulto", systemImage: "eye.slash").tag(adult)
                Label("Toda a internet", systemImage: "globe").tag(internet)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            if mode.wrappedValue == internet {
                Text("Tudo fica bloqueado, exceto os sites que adicionar aqui.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if mode.wrappedValue == adult {
                Text("Todos os sites de conteúdo adulto ficam bloqueados (lista com ~77 mil), exceto os que adicionar aqui. O resto da internet funciona normalmente. Para ter só uns minutos por dia num destes sites, crie também um temporizador para ele.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                TextField(placeholder, text: $text)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .onSubmit(add)
                Button("Adicionar", action: add)
                    .controlSize(.large)
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if let invalid {
                Text("\"\(invalid)\" não parece um site").font(.caption).foregroundStyle(.red)
            }
            if exceptionMode {
                if !allow.isEmpty {
                    FlowLayout {
                        ForEach(allow, id: \.self) { s in
                            Chip(text: s, allowed: true, onRemove: { allow.removeAll { $0 == s } })
                        }
                    }
                }
            } else if !sites.isEmpty {
                FlowLayout {
                    ForEach(sites, id: \.self) { s in
                        Chip(text: s, onRemove: { sites.removeAll { $0 == s } })
                    }
                }
            }
        }
    }

    private func add() {
        invalid = nil
        for part in text.split(whereSeparator: { $0 == " " || $0 == "," || $0 == "\n" }) {
            if let h = normalizeSite(String(part)), !isSpecial(h) {
                if exceptionMode {
                    if !allow.contains(h) { allow.append(h) }
                } else if !sites.contains(h) {
                    sites.append(h)
                }
            } else {
                invalid = String(part)
            }
        }
        if invalid == nil { text = "" }
    }
}

// MARK: - Ecrãs

struct ContentView: View {
    @EnvironmentObject var model: Model

    var body: some View {
        Group {
            if model.installed {
                ScrollView {
                    VStack(spacing: 16) {
                        Header()
                        if !model.connected {
                            Label("Sem ligação ao serviço. Se acabou de instalar, aguarde uns segundos.", systemImage: "exclamationmark.triangle")
                                .font(.callout)
                                .foregroundStyle(.orange)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        LockCard()
                        ActiveCard()
                        AdultCard()
                        DailyLimitsCard()
                        SchedulesCard()
                        TimersCard()
                    }
                    .padding(20)
                }
            } else {
                InstallView()
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .alert("Atenção", isPresented: Binding(get: { model.errorMessage != nil },
                                               set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
        .overlay(alignment: .bottom) {
            if let t = model.toast {
                Text(t)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Capsule().fill(Color.black.opacity(0.82)))
                    .foregroundStyle(.white)
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: model.toast)
    }
}

struct AppIcon: View {
    var size: CGFloat
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.24)
            .fill(LinearGradient(colors: [Color(red: 1, green: 0.37, blue: 0.23), Color(red: 0.84, green: 0.16, blue: 0.24)],
                                 startPoint: .top, endPoint: .bottom))
            .frame(width: size, height: size)
            .overlay(Image(systemName: "lock.fill").font(.system(size: size * 0.5, weight: .semibold)).foregroundStyle(.white))
    }
}

struct Header: View {
    @EnvironmentObject var model: Model

    var body: some View {
        HStack(spacing: 12) {
            AppIcon(size: 38)
            Text("Focolock").font(.title.weight(.bold))
            Spacer()
            let active = model.resp?.active ?? []
            let n = active.count
            Text(summary(active))
                .font(.callout.weight(n > 0 ? .semibold : .regular))
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(Capsule().fill(n > 0 ? Color.red.opacity(0.14) : Color.primary.opacity(0.06)))
                .foregroundStyle(n > 0 ? Color.red : Color.secondary)
        }
    }

    private func summary(_ active: [String]) -> String {
        if active.contains(internet) {
            let e = model.resp?.allow?.count ?? 0
            if e == 0 { return "Internet bloqueada" }
            return "Internet bloqueada · " + (e == 1 ? "1 exceção" : "\(e) exceções")
        }
        if active.contains(adult) {
            let others = active.count - 1
            return "Conteúdo adulto bloqueado" + (others > 0 ? " · +\(others) " + (others == 1 ? "site" : "sites") : "")
        }
        switch active.count {
        case 0: return "Nada bloqueado"
        case 1: return "1 site bloqueado"
        default: return "\(active.count) sites bloqueados"
        }
    }
}

struct InstallView: View {
    @EnvironmentObject var model: Model

    var body: some View {
        VStack(spacing: 18) {
            AppIcon(size: 96)
            Text("Bem-vindo ao Focolock").font(.title.weight(.bold))
            Text("Para bloquear sites mesmo com a app fechada, o Focolock instala um pequeno serviço que arranca com o Mac. O macOS vai pedir a sua palavra-passe.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 380)
            Button {
                model.installService()
            } label: {
                Text(model.installing ? "A instalar…" : "Instalar serviço").frame(minWidth: 200)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.large)
            .disabled(model.installing)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

enum DurationChoice: Hashable {
    case minutes(Int)
    case until
    case custom
}

struct LockCard: View {
    @EnvironmentObject var model: Model
    @State private var sites: [String] = []
    @State private var allow: [String] = []
    @State private var choice: DurationChoice = .minutes(60)
    @State private var untilTime = Date().addingTimeInterval(3600)
    @State private var customValue = 30
    @State private var customUnit = 1 // multiplicador em minutos
    @State private var confirming = false
    @State private var busy = false

    private var endDate: Date {
        let now = model.now
        switch choice {
        case .minutes(let m):
            return now.addingTimeInterval(Double(m) * 60)
        case .custom:
            return now.addingTimeInterval(Double(max(customValue, 0) * customUnit) * 60)
        case .until:
            let cal = Calendar.current
            let hm = cal.dateComponents([.hour, .minute], from: untilTime)
            var d = cal.date(bySettingHour: hm.hour ?? 0, minute: hm.minute ?? 0, second: 0, of: now) ?? now
            if d <= now { d = cal.date(byAdding: .day, value: 1, to: d) ?? d }
            return d
        }
    }

    private var buttonTitle: String {
        switch sites.count {
        case 0: return "Bloquear"
        case 1 where sites[0] == internet:
            if allow.isEmpty { return "Bloquear toda a internet" }
            return "Bloquear a internet (" + (allow.count == 1 ? "1 exceção" : "\(allow.count) exceções") + ")"
        case 1 where sites[0] == adult:
            if allow.isEmpty { return "Bloquear conteúdo adulto" }
            return "Bloquear conteúdo adulto (" + (allow.count == 1 ? "1 exceção" : "\(allow.count) exceções") + ")"
        case 1: return "Bloquear \(sites[0])"
        default: return "Bloquear \(sites.count) sites"
        }
    }

    var body: some View {
        Card(title: "Bloquear agora") {
            SiteInput(sites: $sites, allow: $allow)

            let isInternet = sites.contains(where: isSpecial)
            let rec = model.recent.filter { !sites.contains($0) && !allow.contains($0) }
            if !rec.isEmpty {
                HStack(alignment: .firstTextBaseline) {
                    Text("Recentes:").font(.caption).foregroundStyle(.secondary)
                    FlowLayout {
                        ForEach(rec, id: \.self) { s in
                            Chip(text: s, onAdd: { if isInternet { allow.append(s) } else { sites.append(s) } })
                        }
                    }
                }
            }

            Text("Durante quanto tempo?").font(.subheadline).foregroundStyle(.secondary).padding(.top, 4)
            Picker("Duração", selection: $choice) {
                Text("25 min").tag(DurationChoice.minutes(25))
                Text("1 h").tag(DurationChoice.minutes(60))
                Text("2 h").tag(DurationChoice.minutes(120))
                Text("4 h").tag(DurationChoice.minutes(240))
                Text("Até às…").tag(DurationChoice.until)
                Text("Outro").tag(DurationChoice.custom)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch choice {
            case .until:
                DatePicker("Até às", selection: $untilTime, displayedComponents: .hourAndMinute)
                    .fixedSize()
            case .custom:
                HStack {
                    TextField("", value: $customValue, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 70)
                    Picker("", selection: $customUnit) {
                        Text("minutos").tag(1)
                        Text("horas").tag(60)
                        Text("dias").tag(1440)
                    }
                    .labelsHidden()
                    .fixedSize()
                    Spacer()
                }
            default:
                EmptyView()
            }

            Text("Fica bloqueado até \(formatEnd(endDate)).").font(.callout).foregroundStyle(.secondary)

            Button {
                confirming = true
            } label: {
                Text(buttonTitle).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.large)
            .disabled(sites.isEmpty || busy || (choice == .custom && customValue < 1))
            .alert("Bloquear \(sitesLabel(sites, allow: allow))?", isPresented: $confirming) {
                Button("Voltar", role: .cancel) {}
                Button("Bloquear", role: .destructive) { Task { await doLock() } }
            } message: {
                Text("Fica bloqueado até \(formatEnd(endDate)).\n"
                     + (sites.contains(internet) ? internetWarning(allow) : "")
                     + "Não é possível cancelar depois.")
            }
        }
    }

    private func doLock() async {
        busy = true
        defer { busy = false }
        let ok: Bool
        switch choice {
        case .minutes(let m):
            ok = await model.lock(sites: sites, allow: allow, minutes: m, until: nil)
        case .custom:
            ok = await model.lock(sites: sites, allow: allow, minutes: customValue * customUnit, until: nil)
        case .until:
            ok = await model.lock(sites: sites, allow: allow, minutes: nil, until: hhmm(untilTime))
        }
        if ok { sites = []; allow = [] }
    }
}

struct ActiveCard: View {
    @EnvironmentObject var model: Model

    var body: some View {
        Card(title: "Bloqueado agora") {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let now = model.now
                let locks = (model.resp?.state?.locks ?? []).filter { $0.endDate > now }
                if locks.isEmpty {
                    Text("Nenhum bloqueio a decorrer.").foregroundStyle(.secondary)
                } else {
                    VStack(spacing: 8) {
                        ForEach(locks) { l in
                            Row {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(sitesLabel(l.sites, allow: l.allow)).fontWeight(.semibold)
                                    Text("até \(formatEnd(l.endDate))").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(formatLeft(l.endDate.timeIntervalSince(now)))
                                    .font(.title3.monospacedDigit().weight(.bold))
                                    .foregroundStyle(.red)
                            }
                        }
                    }
                }
            }
        }
    }
}

struct SchedulesCard: View {
    @EnvironmentObject var model: Model
    @State private var showNew = false
    @State private var removing: SchedDTO?
    @State private var delaying: SchedDTO?

    var body: some View {
        Card(title: "Horários fixos") {
            let scheds = model.resp?.state?.schedules ?? []
            if scheds.isEmpty {
                Text("Sem horários. Cria um para bloquear sempre à mesma hora.").foregroundStyle(.secondary)
            }
            ForEach(scheds) { s in
                Row {
                    Circle()
                        .fill(scheduleActive(s, at: model.now) ? Color.red : Color.secondary.opacity(0.3))
                        .frame(width: 9, height: 9)
                    VStack(alignment: .leading, spacing: 2) {
                        Text((s.name.isEmpty ? "" : s.name + " · ") + sitesLabel(s.sites, allow: s.allow)).fontWeight(.semibold)
                        Text(meta(s)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if canDelay(s, at: model.now) {
                        Button("Adiar") { delaying = s }
                            .help("Adiar o bloqueio de hoje (antes de começar, até 1 hora, uma vez por dia)")
                    }
                    if s.removeAfter == nil {
                        Button("Remover") { removing = s }
                    }
                }
            }
            Button {
                showNew = true
            } label: {
                Label("Novo horário", systemImage: "plus")
            }
            .buttonStyle(.link)
        }
        .sheet(isPresented: $showNew) {
            NewScheduleView().environmentObject(model)
        }
        .alert("Adiar o bloqueio de hoje?",
               isPresented: Binding(get: { delaying != nil }, set: { if !$0 { delaying = nil } }),
               presenting: delaying) { s in
            Button("15 min") { Task { await model.delaySchedule(s.id, minutes: 15) } }
            Button("30 min") { Task { await model.delaySchedule(s.id, minutes: 30) } }
            Button("1 hora") { Task { await model.delaySchedule(s.id, minutes: 60) } }
            Button("Voltar", role: .cancel) {}
        } message: { _ in
            Text("O bloqueio de hoje começa e acaba mais tarde (mantém a duração). Só dá uma vez por dia e só antes de começar.")
        }
        .alert("Remover este horário?",
               isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { s in
            Button("Voltar", role: .cancel) {}
            Button("Pedir remoção", role: .destructive) { Task { await model.removeSchedule(s.id) } }
        } message: { _ in
            Text("Continua a valer durante mais 24 horas (e até ao fim do período de bloqueio, se estiver a decorrer).")
        }
    }

    private func meta(_ s: SchedDTO) -> String {
        var m = s.days.sorted { ($0 + 6) % 7 < ($1 + 6) % 7 }.map { dayNames[$0] }.joined(separator: ", ")
        m += " · \(hhmm(s.from))–\(hhmm(s.to))"
        if (s.delays ?? []).contains(where: { scheduleDelayedToday(s, $0, model.now) }),
           let w = scheduleWindow(s, day: model.now) {
            m += " · hoje adiado para \(hhmm(w.start))–\(hhmm(w.end))"
        }
        if let r = parseDate(s.removeAfter) { m += " · sai \(formatEnd(r))" }
        return m
    }
}

struct NewScheduleView: View {
    @EnvironmentObject var model: Model
    @Environment(\.dismiss) private var dismiss
    @State private var sites: [String] = []
    @State private var allow: [String] = []
    @State private var days: Set<Int> = [1, 2, 3, 4, 5]
    @State private var from = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date()) ?? Date()
    @State private var to = Calendar.current.date(bySettingHour: 18, minute: 0, second: 0, of: Date()) ?? Date()
    @State private var name = ""
    @State private var confirming = false

    private var orderedDays: [Int] { [1, 2, 3, 4, 5, 6, 0].filter { days.contains($0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Novo horário").font(.title2.weight(.bold))
            SiteInput(sites: $sites, allow: $allow)

            Text("Dias").font(.subheadline).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                ForEach([1, 2, 3, 4, 5, 6, 0], id: \.self) { d in
                    Toggle(dayNames[d], isOn: Binding(
                        get: { days.contains(d) },
                        set: { on in if on { days.insert(d) } else { days.remove(d) } }
                    ))
                    .toggleStyle(.button)
                }
            }

            HStack(spacing: 16) {
                DatePicker("Das", selection: $from, displayedComponents: .hourAndMinute).fixedSize()
                DatePicker("às", selection: $to, displayedComponents: .hourAndMinute).fixedSize()
            }

            TextField("Nome (opcional), ex.: trabalho", text: $name).textFieldStyle(.roundedBorder)

            Text("Remover um horário só tem efeito 24 horas depois, e nunca a meio do período de bloqueio.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button("Cancelar") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Criar horário") { confirming = true }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(sites.isEmpty || days.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 520)
        .alert("Bloquear \(sitesLabel(sites, allow: allow))?", isPresented: $confirming) {
            Button("Voltar", role: .cancel) {}
            Button("Criar horário", role: .destructive) {
                Task {
                    let ok = await model.addSchedule(sites: sites, allow: allow, days: orderedDays, from: hhmm(from), to: hhmm(to),
                                                     name: name.trimmingCharacters(in: .whitespaces))
                    if ok { dismiss() }
                }
            }
        } message: {
            Text("\(orderedDays.map { dayNames[$0] }.joined(separator: ", ")), das \(hhmm(from)) às \(hhmm(to)).\nPara remover, demora 24 horas.")
        }
    }
}

// MARK: - Temporizador

struct TimersCard: View {
    @EnvironmentObject var model: Model
    @State private var showNew = false
    @State private var removing: TimerDTO?
    @State private var using: (TimerDTO, Int)?
    @State private var emergency: TimerDTO?

    var body: some View {
        Card(title: "Temporizador") {
            // Os limites por dia têm o seu cartão (e os de conteúdo adulto, o deles).
            let timers = (model.resp?.state?.timers ?? []).filter { !isDailyLimit($0) }
            if timers.isEmpty {
                Text("Sem temporizadores. Os sites ficam sempre bloqueados, com alguns minutos livres em cada período do dia (ex.: 10 min de manhã e 10 min à noite).")
                    .foregroundStyle(.secondary)
            }
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let now = model.now
                VStack(spacing: 8) {
                    ForEach(timers) { t in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text((t.name.isEmpty ? "" : t.name + " · ") + sitesLabel(t.sites, allow: t.allow)).fontWeight(.semibold)
                                    if let r = parseDate(t.removeAfter) {
                                        Text("sai \(formatEnd(r))").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if t.removeAfter == nil {
                                    Button("Remover") { removing = t }
                                }
                            }
                            ForEach(Array(t.periods.enumerated()), id: \.offset) { i, p in
                                periodRow(t, i, p, now: now)
                            }
                            if let u = (t.uses ?? []).first(where: { $0.period == -1 && $0.startDate <= now && now < $0.endDate }) {
                                HStack {
                                    Circle().fill(Color.orange).frame(width: 9, height: 9)
                                    Text("Pausa de emergência")
                                    Spacer()
                                    Text("Livre · " + formatLeft(u.endDate.timeIntervalSince(now)))
                                        .font(.body.monospacedDigit().weight(.bold))
                                        .foregroundStyle(.orange)
                                }
                                .font(.callout)
                            } else if model.resp?.state?.emergencyUsed == nil && t.removeAfter == nil {
                                Button("Pausa de emergência (única, \(t.periods.first?.minutes ?? 10) min)") { emergency = t }
                                    .buttonStyle(.link)
                                    .foregroundStyle(.orange)
                            }
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
                    }
                }
            }
            Button {
                showNew = true
            } label: {
                Label("Novo temporizador com períodos", systemImage: "plus")
            }
            .buttonStyle(.link)
        }
        .sheet(isPresented: $showNew) {
            NewTimerView().environmentObject(model)
        }

        .alert("Usar a pausa de emergência?",
               isPresented: Binding(get: { emergency != nil }, set: { if !$0 { emergency = nil } }),
               presenting: emergency) { t in
            Button("Voltar", role: .cancel) {}
            Button("Usar agora", role: .destructive) { Task { await model.useEmergency(t.id) } }
        } message: { t in
            Text("\(sitesLabel(t.sites)) fica desbloqueado durante \(t.periods.first?.minutes ?? 10) minutos, mesmo fora do horário e com a internet bloqueada.\nSó existe UMA pausa de emergência, para sempre. Depois o botão desaparece.")
        }
        .alert("Remover este temporizador?",
               isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { t in
            Button("Voltar", role: .cancel) {}
            Button("Pedir remoção", role: .destructive) { Task { await model.removeTimer(t.id) } }
        } message: { _ in
            Text("Os sites continuam bloqueados durante mais 24 horas.")
        }
        .alert(using.map { "Usar \($0.0.periods[$0.1].minutes) min agora?" } ?? "",
               isPresented: Binding(get: { using != nil }, set: { if !$0 { using = nil } }),
               presenting: using) { u in
            Button("Voltar", role: .cancel) {}
            Button("Usar agora") { Task { await model.useTimer(u.0.id, period: u.1) } }
        } message: { u in
            Text("\(sitesLabel(u.0.sites)) fica desbloqueado durante \(u.0.periods[u.1].minutes) minutos e depois volta a bloquear sozinho.\nNão dá para pausar nem repetir neste período hoje.")
        }
    }

    @ViewBuilder
    private func periodRow(_ t: TimerDTO, _ i: Int, _ p: PeriodDTO, now: Date) -> some View {
        HStack(spacing: 10) {
            let status = periodStatus(t, i, at: now)
            Circle().fill(color(status)).frame(width: 9, height: 9)
            Text("\(hhmm(p.from))–\(hhmm(p.to)) · \(p.minutes) min").monospacedDigit()
            Spacer()
            switch status {
            case .available:
                Button("Usar \(p.minutes) min") { using = (t, i) }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
            case .inUse(let until):
                Text("Livre · " + formatLeft(until.timeIntervalSince(now)))
                    .font(.body.monospacedDigit().weight(.bold))
                    .foregroundStyle(.green)
            case .used:
                Text("Já usado hoje").foregroundStyle(.secondary)
            case .outside:
                Text("Fora do horário").foregroundStyle(.secondary)
            }
        }
        .font(.callout)
    }

    private func color(_ s: PeriodStatus) -> Color {
        switch s {
        case .available: return .green
        case .inUse: return .green
        case .used: return .red
        case .outside: return Color.secondary.opacity(0.3)
        }
    }
}

struct PeriodDraft: Identifiable {
    let id = UUID()
    var from: Date
    var to: Date
    var minutes: Int
}

func timeToday(_ h: Int, _ m: Int) -> Date {
    Calendar.current.date(bySettingHour: h, minute: m, second: 0, of: Date()) ?? Date()
}

struct NewTimerView: View {
    @EnvironmentObject var model: Model
    @Environment(\.dismiss) private var dismiss
    @State private var sites: [String] = []
    @State private var allow: [String] = []
    @State private var periods = [
        PeriodDraft(from: timeToday(6, 0), to: timeToday(12, 0), minutes: 10),
        PeriodDraft(from: timeToday(18, 0), to: timeToday(23, 59), minutes: 10),
    ]
    @State private var name = ""
    @State private var confirming = false

    private var summary: String {
        periods.map { "\(hhmm($0.from))–\(hhmm($0.to)): \($0.minutes) min" }.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Novo temporizador").font(.title2.weight(.bold))
            Text("Os sites ficam sempre bloqueados. Em cada período pode desbloqueá-los uma vez por dia, durante os minutos escolhidos — mesmo que a internet esteja bloqueada nessa altura.")
                .font(.callout)
                .foregroundStyle(.secondary)
            SiteInput(sites: $sites, allow: $allow)

            Text("Períodos").font(.subheadline).foregroundStyle(.secondary)
            ForEach($periods) { $p in
                HStack(spacing: 12) {
                    DatePicker("Das", selection: $p.from, displayedComponents: .hourAndMinute).fixedSize()
                    DatePicker("às", selection: $p.to, displayedComponents: .hourAndMinute).fixedSize()
                    Stepper("\(p.minutes) min", value: $p.minutes, in: 1...240).fixedSize()
                    Spacer()
                    if periods.count > 1 {
                        Button {
                            periods.removeAll { $0.id == p.id }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.plain)
                        .help("Tirar período")
                    }
                }
            }
            Button {
                periods.append(PeriodDraft(from: timeToday(12, 0), to: timeToday(14, 0), minutes: 10))
            } label: {
                Label("Adicionar período", systemImage: "plus")
            }
            .buttonStyle(.link)

            TextField("Nome (opcional), ex.: redes sociais", text: $name).textFieldStyle(.roundedBorder)

            Text("Cada período só pode ser usado uma vez por dia, sem pausas. Remover um temporizador só tem efeito 24 horas depois.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button("Cancelar") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Criar temporizador") { confirming = true }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(sites.isEmpty || periods.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 560)
        .alert("Bloquear \(sitesLabel(sites, allow: allow))?", isPresented: $confirming) {
            Button("Voltar", role: .cancel) {}
            Button("Criar temporizador", role: .destructive) {
                Task {
                    let body: [[String: Any]] = periods.map { ["from": hhmm($0.from), "to": hhmm($0.to), "minutes": $0.minutes] }
                    let ok = await model.addTimer(sites: sites, allow: allow, periods: body, name: name.trimmingCharacters(in: .whitespaces))
                    if ok { dismiss() }
                }
            }
        } message: {
            Text("Fica bloqueado a partir de agora, com pausas em:\n\(summary)\nPara remover, demora 24 horas.")
        }
    }
}

// MARK: - Conteúdo adulto e limites por dia

/// Nome dos temporizadores criados no cartão "Conteúdo adulto".
let adultTimerPrefix = "Adulto · "

extension Model {
    /// Bloqueio de todo o conteúdo adulto: dia inteiro (00:00–00:00), todos os dias.
    func addAdultBlock(allow: [String]) async -> Bool {
        await addSchedule(sites: [adult], allow: allow, days: [1, 2, 3, 4, 5, 6, 0],
                          from: "00:00", to: "00:00", name: "Conteúdo adulto")
    }

    /// Muda as exceções: cria o bloqueio novo e pede a remoção dos antigos.
    /// Só passa o que todos os bloqueios permitem, por isso tirar uma exceção
    /// vale já e acrescentar só vale quando os antigos saírem (24 horas).
    func replaceAdultBlock(old: [SchedDTO], allow: [String]) async -> Bool {
        guard await addAdultBlock(allow: allow) else { return false }
        for s in old { await removeSchedule(s.id) }
        await refresh()
        return true
    }

    /// Limite por dia (como no iPhone): N minutos por dia, gastos aos
    /// bocados, só enquanto o site está à frente no ecrã.
    func addDailyLimit(site: String, minutes: Int, adultSite: Bool) async -> Bool {
        await addBudget(sites: [site], minutes: minutes, name: (adultSite ? adultTimerPrefix : "") + site)
    }
}

struct AdultCard: View {
    @EnvironmentObject var model: Model
    @State private var showSetup = false
    @State private var adding: AddMode?
    @State private var dropping: String?
    @State private var turningOff = false
    @State private var using: TimerDTO?
    @State private var removing: TimerDTO?
    @State private var removingBudget: BudgetDTO?

    enum AddMode: String, Identifiable {
        case free, limited
        var id: String { rawValue }
    }

    private var schedules: [SchedDTO] { (model.resp?.state?.schedules ?? []).filter { $0.sites.contains(adult) } }
    /// O bloqueio atual: horários de conteúdo adulto sem pedido de remoção.
    private var current: [SchedDTO] { schedules.filter { $0.removeAfter == nil } }
    /// Abrem agora sem limite: só o que todos os bloqueios permitem.
    private var freeNow: [String] {
        guard let first = schedules.first else { return [] }
        return schedules.dropFirst().reduce(Set(first.allow ?? [])) { $0.intersection($1.allow ?? []) }.sorted()
    }
    /// Exceções do bloqueio mais recente que ainda esperam pelas 24 horas.
    private var freeLater: [String] { (current.last?.allow ?? []).filter { !freeNow.contains($0) }.sorted() }
    /// Limites antigos (temporizador com botão "Usar"), de versões anteriores.
    private var limited: [TimerDTO] {
        (model.resp?.state?.timers ?? []).filter { $0.name.hasPrefix(adultTimerPrefix) && $0.removeAfter == nil }
    }
    private var budgets: [BudgetDTO] {
        (model.resp?.state?.budgets ?? []).filter { $0.name.hasPrefix(adultTimerPrefix) && $0.removeAfter == nil }
    }

    var body: some View {
        Card(title: "Conteúdo adulto") {
            if current.isEmpty {
                Text(verbatim: schedules.isEmpty
                     ? "Bloqueie todos os sites de conteúdo adulto (lista com ~77 mil) e escolha os que continuam a abrir: sem limite, ou com alguns minutos por dia. O resto da internet não muda."
                     : "O bloqueio do conteúdo adulto foi desligado e sai 24 horas depois do pedido.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if schedules.isEmpty {
                    Button { showSetup = true } label: {
                        Label("Bloquear todo o conteúdo adulto…", systemImage: "eye.slash")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }
            } else {
                Label("Bloqueado sempre, todos os dias", systemImage: "eye.slash")
                    .fontWeight(.semibold)
                    .foregroundStyle(.red)

                VStack(alignment: .leading, spacing: 6) {
                    Text("Abrem sem limite").font(.subheadline).foregroundStyle(.secondary)
                    if freeNow.isEmpty {
                        Text("Nenhum").foregroundStyle(.secondary)
                    } else {
                        FlowLayout {
                            ForEach(freeNow, id: \.self) { s in
                                Chip(text: s, allowed: true, onRemove: { dropping = s })
                            }
                        }
                    }
                    if !freeLater.isEmpty {
                        Text("Passam a abrir 24 horas depois do pedido: " + freeLater.joined(separator: ", "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Com limite de tempo").font(.subheadline).foregroundStyle(.secondary)
                    if limited.isEmpty && budgets.isEmpty {
                        Text("Nenhum").foregroundStyle(.secondary)
                    } else {
                        if !budgets.isEmpty { WatcherBanner() }
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            let now = model.now
                            VStack(spacing: 8) {
                                ForEach(budgets) { b in
                                    BudgetRow(budget: b, now: now, onRemove: { removingBudget = b })
                                }
                                ForEach(limited) { t in
                                    DailyLimitRow(timer: t, now: now, onUse: { using = t }, onRemove: { removing = t })
                                }
                            }
                        }
                    }
                }

                HStack {
                    Button { adding = .free } label: { Label("Site sem limite", systemImage: "plus") }
                    Button { adding = .limited } label: { Label("Site com limite de tempo", systemImage: "timer") }
                    Spacer()
                    Button("Desligar…") { turningOff = true }
                        .buttonStyle(.link)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .sheet(isPresented: $showSetup) {
            AdultSetupView().environmentObject(model)
        }
        .sheet(item: $adding) { mode in
            AddAdultSiteView(limited: mode == .limited, current: current, taken: freeNow + freeLater + limited.flatMap { $0.sites } + budgets.flatMap { $0.sites })
                .environmentObject(model)
        }
        .alert("Tirar \(dropping ?? "") dos sites sem limite?",
               isPresented: Binding(get: { dropping != nil }, set: { if !$0 { dropping = nil } }),
               presenting: dropping) { s in
            Button("Voltar", role: .cancel) {}
            Button("Tirar", role: .destructive) {
                Task {
                    let base = current.last?.allow ?? freeNow
                    _ = await model.replaceAdultBlock(old: current, allow: base.filter { $0 != s })
                }
            }
        } message: { _ in
            Text("Passa a ficar bloqueado já. Para voltar a pô-lo sem limite, demora 24 horas.")
        }
        .modifier(DailyLimitAlerts(using: $using, removing: $removing))
        .modifier(BudgetRemoveAlert(removing: $removingBudget))
        .alert("Desligar o bloqueio do conteúdo adulto?", isPresented: $turningOff) {
            Button("Voltar", role: .cancel) {}
            Button("Pedir remoção", role: .destructive) {
                Task {
                    for s in current { await model.removeSchedule(s.id) }
                    await model.refresh()
                }
            }
        } message: {
            Text("Continua tudo bloqueado durante mais 24 horas.")
        }
    }
}

/// Uma linha do assistente: um site que continua a abrir, com ou sem limite.
struct AdultException: Identifiable {
    let id = UUID()
    var site: String
    var limited: Bool
    var minutes: Int
}

struct AdultSetupView: View {
    @EnvironmentObject var model: Model
    @Environment(\.dismiss) private var dismiss
    @State private var items: [AdultException] = []
    @State private var text = ""
    @State private var invalid: String?
    @State private var confirming = false
    @State private var busy = false

    private var summary: String {
        let free = items.filter { !$0.limited }.map(\.site)
        let lim = items.filter(\.limited).map { "\($0.site) (\($0.minutes) min/dia)" }
        var out = "Todos os sites de conteúdo adulto ficam bloqueados, sempre."
        if !free.isEmpty { out += "\nSem limite: " + free.joined(separator: ", ") }
        if !lim.isEmpty { out += "\nCom limite: " + lim.joined(separator: ", ") }
        return out + "\nPara desligar, demora 24 horas."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Bloquear todo o conteúdo adulto").font(.title2.weight(.bold))
            Text("Ficam bloqueados todos os sites de uma lista com ~77 mil sites de conteúdo adulto, todos os dias, o dia inteiro. O resto da internet funciona normalmente. Adicione os que devem continuar a abrir: sem limite, ou com alguns minutos por dia.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                TextField("Site que continua a abrir — ex.: ivyflash.com", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(add)
                Button("Adicionar", action: add)
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if let invalid {
                Text("\"\(invalid)\" não parece um site").font(.caption).foregroundStyle(.red)
            }

            ForEach($items) { $it in
                HStack(spacing: 12) {
                    Text(it.site).fontWeight(.medium).frame(minWidth: 150, alignment: .leading)
                    Picker("", selection: $it.limited) {
                        Text("Sem limite").tag(false)
                        Text("Com limite").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    if it.limited {
                        Stepper("\(it.minutes) min por dia", value: $it.minutes, in: 1...240, step: 5).fixedSize()
                    }
                    Spacer()
                    Button {
                        items.removeAll { $0.id == it.id }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain)
                    .help("Tirar")
                }
            }

            Text("Os minutos de um site com limite gastam-se aos bocados, como no iPhone: só contam enquanto o site está à frente no ecrã (pode usar 1 min agora e 3 mais logo). Acabados, fica bloqueado até à meia-noite. Tirar um site da lista vale logo; acrescentar ou desligar o bloqueio demora 24 horas.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Cancelar") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Bloquear") { confirming = true }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(busy)
            }
        }
        .padding(24)
        .frame(width: 600)
        .alert("Bloquear todo o conteúdo adulto?", isPresented: $confirming) {
            Button("Voltar", role: .cancel) {}
            Button("Bloquear", role: .destructive) { Task { await save() } }
        } message: {
            Text(summary)
        }
    }

    private func add() {
        invalid = nil
        for part in text.split(whereSeparator: { $0 == " " || $0 == "," || $0 == "\n" }) {
            if let h = normalizeSite(String(part)), !isSpecial(h) {
                if !items.contains(where: { $0.site == h }) {
                    items.append(AdultException(site: h, limited: false, minutes: 20))
                }
            } else {
                invalid = String(part)
            }
        }
        if invalid == nil { text = "" }
    }

    private func save() async {
        busy = true
        defer { busy = false }
        let free = items.filter { !$0.limited }.map(\.site)
        guard await model.addAdultBlock(allow: free) else { return }
        for it in items where it.limited {
            _ = await model.addDailyLimit(site: it.site, minutes: it.minutes, adultSite: true)
        }
        await model.refresh()
        dismiss()
    }
}

/// Acrescenta um site ao bloqueio do conteúdo adulto já ativo.
struct AddAdultSiteView: View {
    @EnvironmentObject var model: Model
    @Environment(\.dismiss) private var dismiss
    let limited: Bool
    let current: [SchedDTO]
    let taken: [String]
    @State private var text = ""
    @State private var minutes = 20
    @State private var confirming = false

    private var site: String? {
        guard let h = normalizeSite(text), !isSpecial(h) else { return nil }
        return h
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: limited ? "Site com limite de tempo" : "Site sem limite").font(.title2.weight(.bold))
            Text(verbatim: limited
                 ? "O site abre, com alguns minutos por dia que só contam enquanto está à frente no ecrã (como no iPhone). Acabados, fica bloqueado até à meia-noite. Começa a valer já."
                 : "O site passa a abrir sempre, sem limite. Para evitar decisões de impulso, só passa a abrir 24 horas depois.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Site — ex.: ivyflash.com", text: $text)
                .textFieldStyle(.roundedBorder)
            if limited {
                Stepper("\(minutes) min por dia", value: $minutes, in: 1...240, step: 5).fixedSize()
            }
            if let s = site, taken.contains(s) {
                Text("\(s) já está na lista.").font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("Cancelar") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Adicionar") { confirming = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(site == nil || taken.contains(site ?? ""))
            }
        }
        .padding(24)
        .frame(width: 520)
        .alert("Adicionar \(site ?? "")?", isPresented: $confirming) {
            Button("Voltar", role: .cancel) {}
            Button("Adicionar") { Task { await save() } }
        } message: {
            Text(verbatim: limited
                 ? "Fica com \(minutes) minutos por dia. Para remover o limite, demora 24 horas."
                 : "Passa a abrir sem limite daqui a 24 horas.")
        }
    }

    private func save() async {
        guard let s = site else { return }
        let ok: Bool
        if limited {
            ok = await model.addDailyLimit(site: s, minutes: minutes, adultSite: true)
        } else {
            ok = await model.replaceAdultBlock(old: current, allow: (current.last?.allow ?? []) + [s])
        }
        if ok { dismiss() }
    }
}

/// Limite por dia num site qualquer (a versão simples do temporizador).
struct DailyLimitView: View {
    @EnvironmentObject var model: Model
    @Environment(\.dismiss) private var dismiss
    @State private var sites: [String] = []
    @State private var text = ""
    @State private var invalid: String?
    @State private var minutes = 30
    @State private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Limite por dia").font(.title2.weight(.bold))
            Text("Como no iPhone: o site abre normalmente e o tempo em que está à frente no ecrã desconta dos minutos do dia (pode usar 1 min agora, 3 mais logo…). Acabados, fica bloqueado até à meia-noite. Serve para qualquer site (ex.: chatgpt.com, youtube.com, instagram.com).")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                TextField("Cola aqui o link — ex.: youtube.com", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(add)
                Button("Adicionar", action: add)
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if let invalid {
                Text("\"\(invalid)\" não parece um site").font(.caption).foregroundStyle(.red)
            }
            if !sites.isEmpty {
                FlowLayout {
                    ForEach(sites, id: \.self) { s in
                        Chip(text: s, onRemove: { sites.removeAll { $0 == s } })
                    }
                }
            }
            Stepper("\(minutes) min por dia, para cada site", value: $minutes, in: 1...240, step: 5).fixedSize()
            Text("Cada site fica com o seu próprio limite. Remover um limite demora 24 horas.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancelar") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Criar limite") { confirming = true }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(sites.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 540)
        .alert("Limitar \(sites.joined(separator: ", ")) a \(minutes) min por dia?", isPresented: $confirming) {
            Button("Voltar", role: .cancel) {}
            Button("Criar limite", role: .destructive) {
                Task {
                    var ok = true
                    for s in sites {
                        ok = await model.addDailyLimit(site: s, minutes: minutes, adultSite: false) && ok
                    }
                    await model.refresh()
                    if ok { dismiss() }
                }
            }
        } message: {
            Text("Os minutos começam a contar já, sempre que o site estiver à frente no ecrã.")
        }
    }

    private func add() {
        invalid = nil
        for part in text.split(whereSeparator: { $0 == " " || $0 == "," || $0 == "\n" }) {
            if let h = normalizeSite(String(part)), !isSpecial(h) {
                if !sites.contains(h) { sites.append(h) }
            } else {
                invalid = String(part)
            }
        }
        if invalid == nil { text = "" }
    }
}

/// Temporizador de "limite por dia": um só período, o dia inteiro.
func isDailyLimit(_ t: TimerDTO) -> Bool {
    t.periods.count == 1 && t.periods[0].from == 0 && t.periods[0].to >= 23 * 60 + 59
}

/// Uma linha de um site com limite por dia: minutos, estado e botão "Usar".
struct DailyLimitRow: View {
    let timer: TimerDTO
    let now: Date
    var onUse: () -> Void
    var onRemove: (() -> Void)? = nil

    var body: some View {
        let minutes = timer.periods.first?.minutes ?? 0
        let status = periodStatus(timer, 0, at: now)
        HStack(spacing: 10) {
            Circle().fill(dot(status)).frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 2) {
                Text(timer.sites.map(siteLabel).joined(separator: ", ")).fontWeight(.semibold)
                if let r = parseDate(timer.removeAfter) {
                    Text("\(minutes) min por dia · sai \(formatEnd(r))").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("\(minutes) min por dia").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            switch status {
            case .available:
                Button("Usar \(minutes) min", action: onUse)
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
            case .inUse(let until):
                Text("Livre · " + formatLeft(until.timeIntervalSince(now)))
                    .font(.body.monospacedDigit().weight(.bold))
                    .foregroundStyle(.green)
            case .used:
                Text("Já usado hoje").foregroundStyle(.secondary)
            case .outside:
                Text("Volta às 00:00").foregroundStyle(.secondary)
            }
            if let onRemove, timer.removeAfter == nil {
                Button(action: onRemove) { Image(systemName: "trash") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Remover o limite (demora 24 horas)")
            }
        }
        .font(.callout)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
    }

    private func dot(_ s: PeriodStatus) -> Color {
        switch s {
        case .available, .inUse: return .green
        case .used: return .red
        case .outside: return Color.secondary.opacity(0.3)
        }
    }
}

/// Confirmações partilhadas: usar os minutos de hoje e remover um limite.
struct DailyLimitAlerts: ViewModifier {
    @EnvironmentObject var model: Model
    @Binding var using: TimerDTO?
    @Binding var removing: TimerDTO?

    func body(content: Content) -> some View {
        content
            .alert("Usar \(using?.periods.first?.minutes ?? 0) min agora?",
                   isPresented: Binding(get: { using != nil }, set: { if !$0 { using = nil } }),
                   presenting: using) { t in
                Button("Voltar", role: .cancel) {}
                Button("Usar agora") { Task { await model.useTimer(t.id, period: 0) } }
            } message: { t in
                Text("\(sitesLabel(t.sites)) fica desbloqueado durante \(t.periods.first?.minutes ?? 0) minutos seguidos e depois volta a bloquear sozinho.\nNão dá para pausar nem repetir hoje.")
            }
            .alert("Remover este limite?",
                   isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                   presenting: removing) { t in
                Button("Voltar", role: .cancel) {}
                Button("Pedir remoção", role: .destructive) { Task { await model.removeTimer(t.id) } }
            } message: { _ in
                Text("O limite continua durante mais 24 horas.")
            }
    }
}

/// Limite de tempo por dia em sites normais (ex.: chatgpt.com, youtube.com).
struct DailyLimitsCard: View {
    @EnvironmentObject var model: Model
    @State private var showNew = false
    @State private var using: TimerDTO?
    @State private var removing: TimerDTO?
    @State private var removingBudget: BudgetDTO?

    /// Limites antigos (temporizador com botão "Usar"), de versões anteriores.
    private var limits: [TimerDTO] {
        (model.resp?.state?.timers ?? []).filter { isDailyLimit($0) && !$0.name.hasPrefix(adultTimerPrefix) }
    }
    private var budgets: [BudgetDTO] {
        (model.resp?.state?.budgets ?? []).filter { !$0.name.hasPrefix(adultTimerPrefix) }
    }

    var body: some View {
        Card(title: "Limite de tempo por dia") {
            if limits.isEmpty && budgets.isEmpty {
                Text("Ponha um limite em qualquer site (ex.: chatgpt.com, youtube.com, instagram.com), como no iPhone: o tempo em que o site está à frente no ecrã desconta dos minutos do dia. Acabados, fica bloqueado até à meia-noite.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !budgets.isEmpty { WatcherBanner() }
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let now = model.now
                VStack(spacing: 8) {
                    ForEach(budgets) { b in
                        BudgetRow(budget: b, now: now, onRemove: { removingBudget = b })
                    }
                    ForEach(limits) { t in
                        DailyLimitRow(timer: t, now: now, onUse: { using = t }, onRemove: { removing = t })
                    }
                }
            }
            Button {
                showNew = true
            } label: {
                Label("Adicionar site com limite", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
        }
        .sheet(isPresented: $showNew) {
            DailyLimitView().environmentObject(model)
        }
        .modifier(DailyLimitAlerts(using: $using, removing: $removing))
        .modifier(BudgetRemoveAlert(removing: $removingBudget))
    }
}

/// m:ss
func mmss(_ secs: Int) -> String { String(format: "%d:%02d", secs / 60, secs % 60) }

/// Uma linha de um limite diário: barra com o tempo usado e o que resta.
struct BudgetRow: View {
    @EnvironmentObject var model: Model
    let budget: BudgetDTO
    let now: Date
    var onRemove: (() -> Void)? = nil

    var body: some View {
        let used = budget.usedToday(now)
        let total = max(1, budget.minutes * 60)
        let left = budget.remaining(now)
        let watcher = model.resp?.watcher
        let counting = left > 0 && (watcher?.ok ?? false) && budget.matches(watcher?.host)
        let color: Color = left == 0 ? .red : (watcher?.ok ?? false) ? .green : .orange
        HStack(spacing: 10) {
            Circle().fill(color).frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(budget.sites.map(siteLabel).joined(separator: ", ")).fontWeight(.semibold)
                    Spacer()
                    if left == 0 {
                        Text("Acabou por hoje · volta às 00:00").foregroundStyle(.red)
                    } else if !(watcher?.ok ?? false) {
                        Text("Bloqueado · vigia parado").foregroundStyle(.orange)
                    } else {
                        Text((counting ? "A contar · " : "") + "restam " + mmss(left))
                            .font(.body.monospacedDigit().weight(counting ? .bold : .regular))
                            .foregroundStyle(counting ? .green : .primary)
                    }
                }
                ProgressView(value: Double(min(used, total)), total: Double(total))
                    .tint(color)
                HStack {
                    Text("Usado \(mmss(used)) de \(budget.minutes) min por dia")
                    if let r = parseDate(budget.removeAfter) {
                        Text("· sai \(formatEnd(r))")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            if let onRemove, budget.removeAfter == nil {
                Button(action: onRemove) { Image(systemName: "trash") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Remover o limite (demora 24 horas)")
            }
        }
        .font(.callout)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
    }
}

/// Aviso quando o vigia não consegue medir o tempo (e os limites bloqueiam).
struct WatcherBanner: View {
    @EnvironmentObject var model: Model

    var body: some View {
        if let w = model.resp?.watcher, !w.ok, let p = w.problem {
            Label(p, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct BudgetRemoveAlert: ViewModifier {
    @EnvironmentObject var model: Model
    @Binding var removing: BudgetDTO?

    func body(content: Content) -> some View {
        content
            .alert("Remover este limite?",
                   isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                   presenting: removing) { b in
                Button("Voltar", role: .cancel) {}
                Button("Pedir remoção", role: .destructive) { Task { await model.removeBudget(b.id) } }
            } message: { _ in
                Text("O limite continua durante mais 24 horas.")
            }
    }
}
