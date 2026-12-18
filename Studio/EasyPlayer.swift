import SwiftUI
import Security

/* ═══════════ IPTV Easy Player Pro + Exabox + Barq lines (easyplayerpro.com/panel.html, natively) ═══════════
   The panel key lives in the Keychain (its own entry, apart from Dawwirli's password) and goes in the
   X-Admin-Key header. Barq's own key never reaches the phone: the server makes every Barq call.
   Anything that spends points is priced first (nothing spent) and only written after «أكّد». */

enum EPVault {
    private static let svc = "watch.dawwirli.studio", acc = "iep-admin"
    static func get() -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: svc, kSecAttrAccount as String: acc,
                                kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    static func set(_ v: String) {
        clear()
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: svc, kSecAttrAccount as String: acc,
                                kSecValueData as String: Data(v.utf8), kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        SecItemAdd(q as CFDictionary, nil)
    }
    static func clear() {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: svc, kSecAttrAccount as String: acc]
        SecItemDelete(q as CFDictionary)
    }
}

enum EP {
    static let base = "https://easyplayerpro.com"
    static let orange = Color(hex: 0xFF8A12)
    static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 30; c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.httpAdditionalHeaders = ["User-Agent": "Studio/2.3"]
        return URLSession(configuration: c)
    }()
    enum Err: Error { case auth, msg(String) }

    /// GET without a body, POST (JSON) with one
    static func call(_ path: String, _ body: J? = nil, key: String? = EPVault.get()) async throws -> J {
        guard let k = key, let u = URL(string: base + path) else { throw Err.auth }
        var r = URLRequest(url: u)
        r.setValue(k, forHTTPHeaderField: "X-Admin-Key")
        if let b = body {
            r.httpMethod = "POST"; r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONSerialization.data(withJSONObject: b)
        }
        let d: Data, resp: URLResponse
        do { (d, resp) = try await session.data(for: r) } catch { throw Err.msg("ما وصلنا للسيرفر") }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let j = (try? JSONSerialization.jsonObject(with: d) as? J) ?? [:]
        if code == 401 { throw Err.auth }
        if code == 429 { throw Err.msg("محاولات كثيرة، انتظر ربع ساعة") }
        guard (200..<300).contains(code) else { throw Err.msg(why(j)) }
        return j
    }
    static func why(_ j: J) -> String {
        switch jstr(j, "error") {
        case "not_set": return "لوحة برق مو مربوطة بعد"
        case "unreachable": return "لوحة برق ما ترد"
        case "refused": let w = jstr(j, "why"); return "برق رفض" + (w.isEmpty ? "" : ": " + w)
        case "preview_gone": return "السعر قديم، احسبه مرّة ثانية"
        case "bad_base": return "العنوان مو بالشكل الصحيح"
        case "bad_title": return "الاسم قصير أو غلط"
        case "bad_whatsapp": return "رقم الواتساب ناقص"
        default: return "صار خطأ"
        }
    }
    static func text(_ e: Error) -> String { if case Err.msg(let m) = e { return m }; return "المفتاح انرفض" }
    static func date(_ t: Double) -> String {
        guard t > 0 else { return "—" }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy/M/d"
        return f.string(from: Date(timeIntervalSince1970: t))
    }
    static func num(_ v: Double) -> String { v == v.rounded() ? String(Int(v)) : String(format: "%.2f", v) }
}

/// Barq's state, shared by every screen of this panel
@MainActor
final class EPModel: ObservableObject {
    @Published var state: J = [:]       // /api/admin/state: iep numbers, picks, exabox
    @Published var barq: J = [:]        // /api/admin/barq/state
    @Published var soon: [J] = []
    @Published var log: [J] = []
    @Published var active: Int? = nil
    @Published var total: Int? = nil
    @Published var err = ""
    @Published var keyBad = false
    var linked: Bool { jbool(barq, "set") }
    var me: J { jobj(barq, "me") }
    var packs: [J] { jarr(barq, "packs") }
    var credits: Double { jdbl(me, "credits") }

    func load() async {
        do {
            state = try await EP.call("/api/admin/state"); err = ""
            barq = (try? await EP.call("/api/admin/barq/state")) ?? [:]
            if linked {
                async let s = EP.call("/api/admin/barq/lines", ["soon": 1, "filter": 1, "limit": 100])
                async let l = EP.call("/api/admin/barq/log")
                async let a = EP.call("/api/admin/barq/lines", ["limit": 1, "filter": 1])
                async let t = EP.call("/api/admin/barq/lines", ["limit": 1])
                let now = Date().timeIntervalSince1970
                soon = jarr((try? await s) ?? [:], "rows").filter { jdbl($0, "exp") > 0 && jdbl($0, "exp") - now < 3 * 86400 }
                log = jarr((try? await l) ?? [:], "rows")
                if let x = try? await a { active = jint(x, "total") }
                if let x = try? await t { total = jint(x, "total") }
            }
        } catch EP.Err.auth { keyBad = true }
        catch { err = EP.text(error) }
    }
    func refreshBarq() async { barq = (try? await EP.call("/api/admin/barq/state")) ?? barq }
}

// MARK: - the card on «مشاريعي»
struct EPCard: View {
    @State private var s: J = [:]
    @State private var b: J = [:]
    @State private var hasKey = EPVault.get() != nil
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 14).fill(EP.orange.gradient).frame(width: 48, height: 48)
                    .overlay(Image(systemName: "play.fill").font(.system(size: 20, weight: .bold)).foregroundStyle(Color(hex: 0x111111)))
                VStack(alignment: .leading, spacing: 2) {
                    Text("إيزي بلير برو").font(.cairo(20, .bold)).foregroundStyle(ST.tx)
                    Text("التطبيق · إكسابوكس · خطوط برق").font(.cairo(12)).foregroundStyle(ST.tx2)
                }
                Spacer()
                Image(systemName: "chevron.left").foregroundStyle(ST.tx3)
            }
            if hasKey {
                HStack(spacing: 10) {
                    Tile(value: s.isEmpty ? "—" : "\(jint(jobj(s, "iep"), "playing"))", label: "يشغّلون هسّه", icon: "play.tv.fill", tint: EP.orange)
                    Tile(value: jbool(b, "set") ? EP.num(jdbl(jobj(b, "me"), "credits")) : "—", label: "رصيد برق", icon: "bolt.fill", tint: ST.gold)
                    Tile(value: s.isEmpty ? "—" : "\(jint(jobj(s, "iep"), "accounts"))", label: "حسابات", icon: "person.crop.circle", tint: ST.blue)
                }
            } else {
                Text("اضغط وادخل مفتاح لوحة إيزي بلير حتى تطلع الأرقام هنا.").font(.cairo(12.5)).foregroundStyle(ST.tx3)
            }
        }
        .padding(16)
        .background(ZStack { ST.s1; RadialGradient(colors: [EP.orange.opacity(0.18), Color.clear], center: .topTrailing, startRadius: 0, endRadius: 260) }.clipShape(RoundedRectangle(cornerRadius: 24)))
        .overlay(RoundedRectangle(cornerRadius: 24).stroke(EP.orange.opacity(0.3)))
        .onAppear { hasKey = EPVault.get() != nil }
        .task {
            while !Task.isCancelled {
                hasKey = EPVault.get() != nil
                if hasKey {
                    if let x = try? await EP.call("/api/admin/state") { s = x }
                    if let x = try? await EP.call("/api/admin/barq/state") { b = x }
                }
                try? await Task.sleep(nanoseconds: 20_000_000_000)
            }
        }
    }
}

// MARK: - key gate
struct EPGate: View {
    @State private var hasKey = EPVault.get() != nil
    var body: some View {
        Group {
            if hasKey { EPHome(onLogout: { EPVault.clear(); hasKey = false }) }
            else { EPKeyView { hasKey = true } }
        }
        .navigationTitle("إيزي بلير برو").navigationBarTitleDisplayMode(.inline)
    }
}

struct EPKeyView: View {
    let done: () -> Void
    @State private var k = ""
    @State private var busy = false
    @State private var msg = ""
    var body: some View {
        ZStack {
            STBackground()
            VStack(spacing: 16) {
                RoundedRectangle(cornerRadius: 22).fill(EP.orange.gradient).frame(width: 76, height: 76)
                    .overlay(Image(systemName: "key.fill").font(.system(size: 28, weight: .bold)).foregroundStyle(Color(hex: 0x111111)))
                Text("مفتاح لوحة إيزي بلير").font(.cairo(20, .bold)).foregroundStyle(ST.tx)
                Text("نفس المفتاح اللي تدخل بيه على لوحة الموقع. ينحفظ بخزنة الآيفون بس.").font(.cairo(13)).foregroundStyle(ST.tx2).multilineTextAlignment(.center)
                SecureField("", text: $k, prompt: Text("المفتاح").foregroundColor(ST.tx3))
                    .font(.system(size: 16)).foregroundStyle(ST.tx).multilineTextAlignment(.center)
                    .padding(14).background(ST.s2, in: RoundedRectangle(cornerRadius: 14))
                    .submitLabel(.go).onSubmit(go)
                if !msg.isEmpty { Text(msg).font(.cairo(12.5)).foregroundStyle(ST.red) }
                Button(action: go) {
                    HStack { if busy { ProgressView().tint(.black) }; Text("دخول").font(.cairo(16, .heavy)) }
                        .foregroundStyle(Color(hex: 0x111111)).frame(maxWidth: .infinity).frame(height: 50).background(EP.orange, in: Capsule())
                }.buttonStyle(.plain).disabled(busy || k.isEmpty)
            }.padding(28).frame(maxWidth: 420)
        }
    }
    private func go() {
        let v = k.trimmingCharacters(in: .whitespacesAndNewlines); guard !v.isEmpty else { return }
        busy = true; msg = ""
        Task {
            do { _ = try await EP.call("/api/admin/state", key: v); EPVault.set(v); done() }
            catch EP.Err.auth { msg = "المفتاح غلط" } catch { msg = EP.text(error) }
            busy = false
        }
    }
}

// MARK: - home
struct EPHome: View {
    let onLogout: () -> Void
    @StateObject private var m = EPModel()
    private let cols2 = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]
    private let cols3 = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if !m.err.isEmpty { Toast(text: m.err, bad: true) }
                tiles
                ForEach(Array(groups.enumerated()), id: \.offset) { _, g in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(g.0).font(.cairo(16, .heavy)).foregroundStyle(ST.tx)
                        LazyVGrid(columns: cols3, spacing: 10) { ForEach(g.1) { t in ToolTile(t: t) } }
                    }
                }
                if m.linked { soonCard }
            }.padding(16)
        }
        .background(STBackground())
        .refreshable { await m.load() }
        .task { while !Task.isCancelled { await m.load(); try? await Task.sleep(nanoseconds: 20_000_000_000) } }
        .onChange(of: m.keyBad) { bad in if bad { onLogout() } }
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu { Button(role: .destructive) { onLogout() } label: { Label("انسَ المفتاح", systemImage: "key.slash") } }
                label: { Image(systemName: "ellipsis.circle").foregroundStyle(ST.tx2) }
            }
        }
    }
    private var tiles: some View {
        let iep = jobj(m.state, "iep"), ex = jarr(jobj(m.state, "exa"), "stats"), today = ex.last ?? [:]
        return LazyVGrid(columns: cols2, spacing: 10) {
            Tile(value: m.linked ? EP.num(m.credits) : "—", label: m.linked ? "رصيد برق (نقطة)" : "برق مو مربوط", icon: "bolt.fill", tint: ST.gold)
            Tile(value: m.active.map { "\($0)" } ?? "—", label: m.total.map { "خطوط شغّالة من \($0)" } ?? "خطوط شغّالة", icon: "checkmark.circle.fill", tint: ST.green)
            Tile(value: "\(jint(iep, "playing"))", label: "يشغّلون بالتطبيق هسّه · \(jint(iep, "open")) متّصل", icon: "play.tv.fill", tint: EP.orange)
            Tile(value: today.isEmpty ? "—" : "\(jint(today, "pv"))", label: today.isEmpty ? "زيارات المتجر اليوم" : "زيارات المتجر اليوم · \(jint(today, "uv")) زائر", icon: "cube.fill", tint: ST.violet)
        }
    }
    private var groups: [(String, [ToolItem])] {
        [
            ("برق", [
                ToolItem(id: "lines", icon: "list.bullet.rectangle", name: "الخطوط", tint: ST.green, badge: m.soon.count, dest: AnyView(EPLinesView(m: m))),
                ToolItem(id: "new", icon: "plus.circle.fill", name: "خطّ جديد", tint: EP.orange, dest: AnyView(EPNewLineView(m: m))),
                ToolItem(id: "log", icon: "clock.arrow.circlepath", name: "حركات الرصيد", tint: ST.gold, dest: AnyView(EPLogView(m: m))),
                ToolItem(id: "link", icon: "link", name: "ربط برق", tint: ST.blue, dest: AnyView(EPLinkView(m: m))),
            ]),
            ("التطبيق", [
                ToolItem(id: "picks", icon: "rectangle.stack.fill", name: "الصور الكبيرة", tint: EP.orange, dest: AnyView(EPPicksView(m: m))),
                ToolItem(id: "app", icon: "number", name: "أرقام التطبيق", tint: ST.blue, dest: AnyView(EPAppNumbers(m: m))),
            ]),
            ("إكسابوكس", [
                ToolItem(id: "visits", icon: "chart.bar.fill", name: "الزيارات", tint: ST.violet, dest: AnyView(EPVisitsView(m: m))),
                ToolItem(id: "store", icon: "slider.horizontal.3", name: "إعدادات المتجر", tint: ST.am, dest: AnyView(EPStoreView(m: m))),
            ]),
        ]
    }
    private var soonCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                Head(icon: "hourglass", title: "تنتهي خلال ٣ أيام", sub: m.soon.isEmpty ? "ولا خطّ" : "\(m.soon.count) خطّ", tint: ST.gold)
                ForEach(Array(m.soon.prefix(8).enumerated()), id: \.offset) { _, x in
                    NavigationLink { EPLineDetail(m: m, line: x) } label: { EPLineRow(x: x) }.buttonStyle(.plain)
                }
            }
        }
    }
}

// MARK: - one line
struct EPLeft: View {
    let exp: Double
    var body: some View {
        let s = exp - Date().timeIntervalSince1970, d = Int((s / 86400).rounded(.up))
        if exp <= 0 { Pill(text: "بلا تاريخ", tint: ST.tx3) }
        else if s <= 0 { Pill(text: "منتهي", tint: ST.red) }
        else if s < 86400 { Pill(text: "أقلّ من يوم", tint: ST.red) }
        else if d <= 3 { Pill(text: "\(d) يوم", tint: ST.gold) }
        else { Pill(text: "\(d) يوم", tint: ST.green) }
    }
}

struct EPLineRow: View {
    let x: J
    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(jstr(x, "u")).font(.system(size: 15, weight: .bold, design: .monospaced)).foregroundStyle(ST.tx).lineLimit(1)
                    if jbool(x, "trial") { Pill(text: "تجريبي", tint: ST.gold) }
                    if !jbool(x, "on") { Pill(text: "موقوف", tint: ST.red) }
                }
                Text([jstr(x, "pack"), jstr(x, "note")].filter { !$0.isEmpty }.joined(separator: " · ")).font(.cairo(12)).foregroundStyle(ST.tx3).lineLimit(1)
            }
            Spacer(minLength: 6)
            VStack(alignment: .trailing, spacing: 3) {
                EPLeft(exp: jdbl(x, "exp"))
                Text(EP.date(jdbl(x, "exp"))).font(.system(size: 11, design: .rounded)).foregroundStyle(ST.tx3)
            }
            Image(systemName: "chevron.left").font(.system(size: 11)).foregroundStyle(ST.tx3)
        }
        .padding(.vertical, 6).contentShape(Rectangle())
    }
}

@MainActor func epCustomerText(_ L: J, _ m: EPModel) -> String {
    var dns = jstr(m.me, "dns")
    if !dns.isEmpty && !dns.hasPrefix("http") { dns = "http://" + dns }
    var t = "أهلًا 🌟 اشتراكك جاهز\n\n"
    if !dns.isEmpty { t += "السيرفر: " + dns + "\n" }
    t += "اسم المستخدم: " + jstr(L, "u") + "\nالرمز: " + jstr(L, "p") + "\n"
    if jdbl(L, "exp") > 0 { t += "ينتهي: " + EP.date(jdbl(L, "exp")) + "\n" }
    t += "\nشغّله بتطبيق آي بي تي في إيزي بلير برو:\nhttps://easyplayerpro.com\n(اختار «إكستريم» والصق المعلومات)"
    return t
}

struct EPLineDetail: View {
    @ObservedObject var m: EPModel
    @State var line: J
    @State private var extendOpen = false
    @State private var askToggle = false
    @State private var toast = ""
    @State private var bad = false
    @State private var busy = false
    var body: some View {
        ToolPage(title: jstr(line, "u")) {
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    HStack { Text(jstr(line, "u")).font(.system(size: 20, weight: .heavy, design: .monospaced)).foregroundStyle(ST.tx); Spacer(); EPLeft(exp: jdbl(line, "exp")) }
                    KV(k: "الحالة", v: jbool(line, "on") ? "شغّال" : "موقوف", tint: jbool(line, "on") ? ST.green : ST.red)
                    KV(k: "الباقة", v: jstr(line, "pack").isEmpty ? "—" : jstr(line, "pack"))
                    KV(k: "ينتهي", v: EP.date(jdbl(line, "exp")))
                    KV(k: "الشاشات", v: "\(max(1, jint(line, "conn")))")
                    if jint(line, "live") > 0 { KV(k: "يشوف هسّه", v: "\(jint(line, "live"))", tint: ST.green) }
                    if !jstr(line, "note").isEmpty { KV(k: "ملاحظة", v: jstr(line, "note")) }
                }
            }
            Toast(text: toast, bad: bad)
            HStack(spacing: 8) {
                ActBtn(title: "تمديد", tint: EP.orange, icon: "calendar.badge.plus") { extendOpen = true }
                ActBtn(title: jbool(line, "on") ? "إيقاف" : "تشغيل", tint: jbool(line, "on") ? ST.red : ST.green, icon: jbool(line, "on") ? "pause.fill" : "play.fill", disabled: busy) { askToggle = true }
            }
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Head(icon: "text.bubble.fill", title: "رسالة الزبون", sub: "معلومات الدخول ورابط تطبيقنا", tint: ST.blue)
                    Text(epCustomerText(line, m)).font(.cairo(13.5)).foregroundStyle(ST.tx2).textSelection(.enabled)
                    HStack(spacing: 8) {
                        ShareLink(item: epCustomerText(line, m)) { Label("شارك", systemImage: "square.and.arrow.up").font(.cairo(13, .bold)) }
                        Spacer()
                        ActBtn(title: "انسخ", tint: ST.blue, icon: "doc.on.doc") { UIPasteboard.general.string = epCustomerText(line, m); toast = "انتسخت"; bad = false }
                    }
                }
            }
        }
        .sheet(isPresented: $extendOpen) {
            EPExtendSheet(m: m, line: line) { newExp in line["exp"] = newExp; toast = "تمّ التمديد، ينتهي " + EP.date(newExp); bad = false }
        }
        .confirmationDialog(jbool(line, "on") ? "توقف الخطّ «\(jstr(line, "u"))»؟" : "تشغّل الخطّ «\(jstr(line, "u"))»؟", isPresented: $askToggle, titleVisibility: .visible) {
            Button(jbool(line, "on") ? "أوقفه" : "شغّله", role: jbool(line, "on") ? .destructive : nil) { toggle() }
        }
    }
    private func toggle() {
        let on = !jbool(line, "on"); busy = true
        Task {
            do { _ = try await EP.call("/api/admin/barq/toggle", ["id": jint(line, "id"), "on": on]); line["on"] = on; toast = on ? "اشتغل" : "انوقف"; bad = false }
            catch { toast = EP.text(error); bad = true }
            busy = false
        }
    }
}

// MARK: - price first, then confirm
struct EPPriceSheet: View {
    let title: String
    let body0: J
    let done: (J) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var p: J = [:]
    @State private var err = ""
    @State private var busy = false
    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                if p.isEmpty && err.isEmpty { ProgressView().tint(EP.orange).frame(maxWidth: .infinity).padding(.top, 40) }
                if !err.isEmpty { Toast(text: err, bad: true) }
                if !p.isEmpty {
                    Card {
                        VStack(spacing: 10) {
                            KV(k: "الباقة", v: jstr(p, "pack"))
                            KV(k: "السعر", v: EP.num(jdbl(p, "cost")) + " نقطة", tint: EP.orange)
                            KV(k: "رصيدك بعدها", v: EP.num(jdbl(p, "after")) + " نقطة")
                        }
                    }
                    let w = (p["warnings"] as? [String]) ?? []
                    if !w.isEmpty { Text("ملاحظات برق: " + w.joined(separator: "، ")).font(.cairo(12)).foregroundStyle(ST.tx3) }
                    Button { confirm() } label: {
                        HStack { if busy { ProgressView().tint(.black) }; Text("أكّد وانصرف " + EP.num(jdbl(p, "cost")) + " نقطة").font(.cairo(16, .heavy)) }
                            .foregroundStyle(Color(hex: 0x111111)).frame(maxWidth: .infinity).frame(height: 50).background(EP.orange, in: Capsule())
                    }.buttonStyle(.plain).disabled(busy)
                    Text("لحدّ ما تضغط أكّد ما ينصرف شي.").font(.cairo(12)).foregroundStyle(ST.tx3).frame(maxWidth: .infinity)
                }
                Spacer()
            }
            .padding(16).background(STBackground())
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("إلغاء") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .task {
            do { p = try await EP.call("/api/admin/barq/preview", body0) } catch { err = EP.text(error) }
        }
    }
    private func confirm() {
        busy = true
        Task {
            do { let r = try await EP.call("/api/admin/barq/confirm", ["pid": jstr(p, "pid")]); done(r); dismiss() }
            catch { err = EP.text(error); p = [:] }
            busy = false
        }
    }
}

struct EPExtendSheet: View {
    @ObservedObject var m: EPModel
    let line: J
    let done: (Double) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var pk = 0
    @State private var price = false
    var body: some View {
        let P = m.packs.filter { jbool($0, "paid") }
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                Text("اختار المدّة اللي تنضاف على «\(jstr(line, "u"))»").font(.cairo(14)).foregroundStyle(ST.tx2)
                Picker("الباقة", selection: $pk) {
                    ForEach(P.indices, id: \.self) { i in Text(jstr(P[i], "n") + " — " + EP.num(jdbl(P[i], "cr")) + " نقطة").tag(jint(P[i], "id")) }
                }.pickerStyle(.wheel)
                Button { price = true } label: {
                    Text("احسب السعر").font(.cairo(16, .heavy)).foregroundStyle(Color(hex: 0x111111)).frame(maxWidth: .infinity).frame(height: 50).background(EP.orange, in: Capsule())
                }.buttonStyle(.plain).disabled(pk == 0)
                Spacer()
            }
            .padding(16).background(STBackground())
            .navigationTitle("تمديد").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("إلغاء") { dismiss() } } }
            .onAppear { if pk == 0, let f = P.first { pk = jint(f, "id") } }
            .sheet(isPresented: $price) {
                EPPriceSheet(title: "تمديد " + jstr(line, "u"), body0: ["op": "extend", "id": jint(line, "id"), "package": pk]) { r in
                    done(jdbl(jobj(r, "line"), "exp")); Task { await m.load() }; dismiss()
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - all lines
struct EPLinesView: View {
    @ObservedObject var m: EPModel
    @State private var rows: [J] = []
    @State private var q = ""
    @State private var filter = ""        // "", 1 active, 5 trial, 4 expired, 2 disabled, soon
    @State private var more = false
    @State private var err = ""
    @State private var loading = false
    @State private var gen = 0
    @State private var qTok = 0
    private let F: [(String, String)] = [("", "الكلّ"), ("1", "شغّالة"), ("5", "تجريبيّة"), ("4", "منتهية"), ("2", "موقوفة"), ("soon", "تنتهي قريبًا")]
    var body: some View {
        ToolPage(title: "الخطوط") {
            if !m.linked {
                Card { VStack(alignment: .leading, spacing: 10) {
                    Text("لوحة برق مو مربوطة").font(.cairo(15, .bold)).foregroundStyle(ST.tx)
                    NavigationLink { EPLinkView(m: m) } label: { Text("اربطها").font(.cairo(14, .bold)).foregroundStyle(EP.orange) }
                } }
            } else {
                Field(hint: "ابحث باسم المستخدم", text: $q)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) { ForEach(F.indices, id: \.self) { i in Chip(text: F[i].1, on: filter == F[i].0) { filter = F[i].0; reload() } } }
                }
                Text("الرصيد " + EP.num(m.credits) + " نقطة").font(.cairo(12)).foregroundStyle(ST.tx3)
                if !err.isEmpty { Toast(text: err, bad: true) }
                Card {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if rows.isEmpty && !loading { Text("ماكو خطوط").font(.cairo(14)).foregroundStyle(ST.tx3).frame(maxWidth: .infinity).padding(20) }
                        ForEach(Array(rows.enumerated()), id: \.offset) { i, x in
                            NavigationLink { EPLineDetail(m: m, line: x) } label: { EPLineRow(x: x) }.buttonStyle(.plain)
                            if i < rows.count - 1 { Divider().overlay(ST.line) }
                        }
                        if loading { ProgressView().tint(EP.orange).frame(maxWidth: .infinity).padding(12) }
                    }
                }
                if more && !loading { ActBtn(title: "المزيد", tint: ST.tx2) { page(false) }.frame(maxWidth: .infinity) }
            }
        }
        .toolbar { ToolbarItem(placement: .navigationBarTrailing) { NavigationLink { EPNewLineView(m: m) } label: { Image(systemName: "plus") } } }
        .onChange(of: q) { _ in qTok += 1; let t = qTok; Task { try? await Task.sleep(nanoseconds: 450_000_000); if t == qTok { reload() } } }
        .task { if rows.isEmpty { reload() } }
        .refreshable { reload() }
    }
    private func reload() { rows = []; page(true) }
    private func page(_ reset: Bool) {
        gen += 1; let my = gen; loading = true
        var b: J = ["start": reset ? 0 : rows.count, "limit": 50, "q": q.trimmingCharacters(in: .whitespaces)]
        if filter == "soon" { b["soon"] = 1; b["filter"] = 1 } else if !filter.isEmpty { b["filter"] = Int(filter) ?? 0 }
        Task {
            do {
                let j = try await EP.call("/api/admin/barq/lines", b)
                guard my == gen else { return }
                rows = (reset ? [] : rows) + jarr(j, "rows"); more = jbool(j, "more"); err = ""
            } catch { if my == gen { err = EP.text(error) } }
            if my == gen { loading = false }
        }
    }
}

// MARK: - new line
struct EPNewLineView: View {
    @ObservedObject var m: EPModel
    @State private var trial = false
    @State private var pk = 0
    @State private var u = ""
    @State private var pw = ""
    @State private var conn = 1
    @State private var note = ""
    @State private var price = false
    @State private var made: J? = nil
    var body: some View {
        let P = m.packs.filter { trial ? jbool($0, "trial") : jbool($0, "paid") }
        let maxc = max(1, jint(P.first { jint($0, "id") == pk } ?? [:], "maxc"))
        ToolPage(title: "خطّ جديد") {
            if !m.linked { Toast(text: "اربط لوحة برق أوّل", bad: true) }
            HStack(spacing: 6) {
                Chip(text: "مدفوع", on: !trial) { trial = false; conn = 1; pk = jint(m.packs.first { jbool($0, "paid") } ?? [:], "id") }
                Chip(text: "تجريبي", on: trial) { trial = true; conn = 1; pk = jint(m.packs.first { jbool($0, "trial") } ?? [:], "id") }
                Spacer()
                Text("الرصيد " + EP.num(m.credits)).font(.cairo(12.5, .bold)).foregroundStyle(ST.gold)
            }
            Card {
                VStack(alignment: .leading, spacing: 12) {
                    Text("الباقة").font(.cairo(12.5)).foregroundStyle(ST.tx3)
                    Menu {
                        ForEach(P.indices, id: \.self) { i in Button(jstr(P[i], "n") + " — " + EP.num(jdbl(P[i], "cr")) + " نقطة") { pk = jint(P[i], "id"); conn = 1 } }
                    } label: {
                        HStack {
                            Text(P.first { jint($0, "id") == pk }.map { jstr($0, "n") + " — " + EP.num(jdbl($0, "cr")) + " نقطة" } ?? (P.isEmpty ? "ماكو باقات" : "اختار باقة"))
                                .font(.cairo(14, .bold)).foregroundStyle(ST.tx)
                            Spacer(); Image(systemName: "chevron.down").foregroundStyle(ST.tx3)
                        }.padding(12).background(ST.s2, in: RoundedRectangle(cornerRadius: 12))
                    }
                    Text("اسم المستخدم والرمز (اختياري، يتعبّون تلقائيًّا)").font(.cairo(12.5)).foregroundStyle(ST.tx3)
                    HStack(spacing: 8) { Field(hint: "اسم المستخدم", text: $u); Field(hint: "الرمز", text: $pw) }
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    if !trial && maxc > 1 {
                        Stepper(value: $conn, in: 1...maxc) { Text("الشاشات: \(conn)").font(.cairo(14, .bold)).foregroundStyle(ST.tx) }
                    }
                    Field(hint: "ملاحظة (اسم الزبون مثلًا)", text: $note)
                }
            }
            Button { price = true } label: {
                Text("احسب السعر").font(.cairo(16, .heavy)).foregroundStyle(Color(hex: 0x111111)).frame(maxWidth: .infinity).frame(height: 50).background(EP.orange, in: Capsule())
            }.buttonStyle(.plain).disabled(pk == 0 || !m.linked).opacity(pk == 0 ? 0.5 : 1)
            Text("بعد ما ينعمل الخطّ تطلع رسالة جاهزة للزبون تنسخها أو تشاركها.").font(.cairo(12)).foregroundStyle(ST.tx3)
        }
        .onAppear { if pk == 0, let f = P.first { pk = jint(f, "id") } }
        .sheet(isPresented: $price) {
            EPPriceSheet(title: trial ? "خطّ تجريبي" : "خطّ مدفوع", body0: ["op": "create", "package": pk, "trial": trial ? 1 : 0, "u": u, "pw": pw, "conn": conn, "note": note]) { r in
                let L = jobj(r, "line"); u = ""; pw = ""; note = ""; Task { await m.load() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { made = L }   // after the price sheet has gone
            }
        }
        .sheet(isPresented: Binding(get: { made != nil }, set: { if !$0 { made = nil } })) {
            if let L = made { EPMadeSheet(m: m, line: L) }
        }
    }
}

struct EPMadeSheet: View {
    @ObservedObject var m: EPModel
    let line: J
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Image(systemName: "checkmark.seal.fill").font(.system(size: 44)).foregroundStyle(ST.green).frame(maxWidth: .infinity)
                    Text(epCustomerText(line, m)).font(.cairo(14)).foregroundStyle(ST.tx).textSelection(.enabled)
                        .padding(14).frame(maxWidth: .infinity, alignment: .leading).background(ST.s1, in: RoundedRectangle(cornerRadius: 14))
                    HStack(spacing: 10) {
                        ShareLink(item: epCustomerText(line, m)) {
                            Label("شارك", systemImage: "square.and.arrow.up").font(.cairo(15, .heavy)).foregroundStyle(Color(hex: 0x111111))
                                .frame(maxWidth: .infinity).frame(height: 48).background(EP.orange, in: Capsule())
                        }
                        Button { UIPasteboard.general.string = epCustomerText(line, m); copied = true } label: {
                            Label(copied ? "انتسخت" : "انسخ", systemImage: "doc.on.doc").font(.cairo(15, .bold)).foregroundStyle(ST.tx)
                                .frame(maxWidth: .infinity).frame(height: 48).background(ST.s2, in: Capsule())
                        }.buttonStyle(.plain)
                    }
                }.padding(16)
            }
            .background(STBackground())
            .navigationTitle("الخطّ جاهز").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("تمّ") { dismiss() } } }
        }
    }
}

// MARK: - credits log
struct EPLogView: View {
    @ObservedObject var m: EPModel
    var body: some View {
        ToolPage(title: "حركات الرصيد") {
            Tile(value: EP.num(m.credits), label: "الرصيد الحالي (نقطة)", icon: "bolt.fill", tint: ST.gold)
            Card {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if m.log.isEmpty { Text("ماكو حركات").font(.cairo(14)).foregroundStyle(ST.tx3).padding(16) }
                    ForEach(Array(m.log.enumerated()), id: \.offset) { i, x in
                        let c = jstr(x, "c")
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(jstr(x, "d")).font(.cairo(13)).foregroundStyle(ST.tx).lineLimit(2)
                                Text(EP.date(jdbl(x, "t")) + (jstr(x, "left").isEmpty ? "" : " · باقي " + jstr(x, "left"))).font(.cairo(11.5)).foregroundStyle(ST.tx3)
                            }
                            Spacer()
                            Text(c).font(.system(size: 14, weight: .bold, design: .rounded)).foregroundStyle(c.hasPrefix("-") ? ST.red : ST.green)
                        }.padding(.vertical, 8)
                        if i < m.log.count - 1 { Divider().overlay(ST.line) }
                    }
                }
            }
        }
        .refreshable { await m.load() }
    }
}

// MARK: - link Barq
struct EPLinkView: View {
    @ObservedObject var m: EPModel
    @State private var base = ""
    @State private var toast = ""
    @State private var bad = false
    @State private var busy = false
    var body: some View {
        ToolPage(title: "ربط برق") {
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Head(icon: m.linked ? "checkmark.seal.fill" : "link", title: m.linked ? "مربوط بحساب " + jstr(m.me, "name") : "مو مربوط", sub: "مفتاح الحساب محفوظ بالسيرفر بس", tint: m.linked ? ST.green : ST.tx3)
                    Text("بلوحة برق افتح «مفتاح API» وانسخ السطر اللي تحت «عنوان الوصول».").font(.cairo(12.5)).foregroundStyle(ST.tx3)
                    Field(hint: "عنوان الوصول", text: $base).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    ActBtn(title: busy ? "يجرّب…" : "احفظ وجرّب", tint: EP.orange, icon: "checkmark", disabled: busy || base.isEmpty) { save() }
                }
            }
            Toast(text: toast, bad: bad)
        }
        .onAppear { if base.isEmpty { base = jstr(m.barq, "base") } }
    }
    private func save() {
        busy = true
        Task {
            do { _ = try await EP.call("/api/admin/barq/base", ["base": base.trimmingCharacters(in: .whitespacesAndNewlines)]); toast = "انربط"; bad = false; await m.load() }
            catch { toast = EP.text(error); bad = true }
            busy = false
        }
    }
}

// MARK: - the app: hero picks + numbers
struct EPPicksView: View {
    @ObservedObject var m: EPModel
    @State private var n = ""
    @State private var y = ""
    @State private var series = false
    @State private var toast = ""
    @State private var bad = false
    var body: some View {
        let P = jarr(m.state, "picks")
        ToolPage(title: "الصور الكبيرة") {
            Text("الأعمال اللي تختارها تطلع أوّل شي بأعلى الرئيسيّة عند كلّ واحد عنده نفس العمل بقائمته.").font(.cairo(12.5)).foregroundStyle(ST.tx3)
            Card {
                VStack(alignment: .leading, spacing: 0) {
                    if P.isEmpty { Text("ما اخترت شي. تطلع تلقائيًّا من الأحدث والأعلى تقييمًا.").font(.cairo(13)).foregroundStyle(ST.tx3).padding(.vertical, 10) }
                    ForEach(Array(P.enumerated()), id: \.offset) { i, x in
                        HStack(spacing: 10) {
                            Poster(url: URL(string: jstr(x, "i")), w: 40)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(jstr(x, "n")).font(.cairo(14, .bold)).foregroundStyle(ST.tx).lineLimit(2)
                                Text((jstr(x, "t") == "series" ? "مسلسل" : "فلم") + (jstr(x, "y").isEmpty ? "" : " · " + jstr(x, "y"))).font(.cairo(11.5)).foregroundStyle(ST.tx3)
                            }
                            Spacer()
                            Button { op(["op": "move", "i": i, "dir": "up"]) } label: { Image(systemName: "chevron.up") }.disabled(i == 0)
                            Button { op(["op": "move", "i": i, "dir": "down"]) } label: { Image(systemName: "chevron.down") }.disabled(i == P.count - 1)
                            Button(role: .destructive) { op(["op": "del", "i": i]) } label: { Image(systemName: "trash").foregroundStyle(ST.red) }
                        }
                        .buttonStyle(.borderless).foregroundStyle(ST.tx2).padding(.vertical, 8)
                        if i < P.count - 1 { Divider().overlay(ST.line) }
                    }
                }
            }
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Head(icon: "plus", title: "أضف عمل", tint: EP.orange)
                    Field(hint: "الاسم مثل ما يطلع بالتطبيق", text: $n)
                    HStack(spacing: 8) {
                        Chip(text: "فلم", on: !series) { series = false }
                        Chip(text: "مسلسل", on: series) { series = true }
                        Field(hint: "السنة", text: $y).keyboardType(.numberPad)
                    }
                    ActBtn(title: "أضف", tint: EP.orange, icon: "plus", disabled: n.trimmingCharacters(in: .whitespaces).isEmpty) {
                        op(["op": "add", "t": series ? "series" : "vod", "n": n.trimmingCharacters(in: .whitespaces), "y": y.trimmingCharacters(in: .whitespaces)]) { n = ""; y = "" }
                    }
                }
            }
            Toast(text: toast, bad: bad)
        }
    }
    private func op(_ b: J, ok: (() -> Void)? = nil) {
        Task {
            do { let j = try await EP.call("/api/admin/picks", b); m.state["picks"] = j["picks"]; ok?(); toast = ""; bad = false }
            catch { toast = EP.text(error); bad = true }
        }
    }
}

struct EPAppNumbers: View {
    @ObservedObject var m: EPModel
    private let cols2 = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]
    var body: some View {
        let iep = jobj(m.state, "iep")
        ToolPage(title: "أرقام التطبيق") {
            LazyVGrid(columns: cols2, spacing: 10) {
                Tile(value: "\(jint(iep, "open"))", label: "متّصلين آخر ١٠ دقايق", icon: "person.2.fill", tint: ST.green)
                Tile(value: "\(jint(iep, "playing"))", label: "يشغّلون هسّه", icon: "play.tv.fill", tint: EP.orange)
                Tile(value: "\(jint(iep, "accounts"))", label: "حسابات مسجّلة", icon: "person.crop.circle", tint: ST.blue)
                Tile(value: "\(jint(iep, "lists"))", label: "اشتراكات انفتحت", icon: "list.bullet", tint: ST.violet)
            }
            Text("أرقام حيّة من السيرفر، بلا أيّ معلومة شخصيّة. تتحدّث كلّ ٢٠ ثانية.").font(.cairo(12)).foregroundStyle(ST.tx3)
            Link(destination: URL(string: EP.base + "/app/")!) { Label("افتح التطبيق", systemImage: "arrow.up.forward.square").font(.cairo(14, .bold)).foregroundStyle(EP.orange) }
        }
    }
}


// MARK: - Exabox
struct EPVisitsView: View {
    @ObservedObject var m: EPModel
    var body: some View {
        let S = Array(jarr(jobj(m.state, "exa"), "stats").reversed())
        ToolPage(title: "زيارات المتجر") {
            Text("آخر ١٤ يوم، من سجلّ ضغطات المتجر.").font(.cairo(12)).foregroundStyle(ST.tx3)
            Card {
                VStack(spacing: 0) {
                    HStack { Text("اليوم").frame(width: 56, alignment: .leading); Spacer(); Text("زيارات"); Spacer(); Text("زوّار"); Spacer(); Text("باقات"); Spacer(); Text("تواصل") }
                        .font(.cairo(11.5, .bold)).foregroundStyle(ST.tx3).padding(.bottom, 8)
                    if S.isEmpty { Text("ماكو أرقام بعد").font(.cairo(13)).foregroundStyle(ST.tx3).padding(12) }
                    ForEach(Array(S.enumerated()), id: \.offset) { _, d in
                        let pl = (d["plan"] as? [String: Any] ?? [:]).values.reduce(0) { $0 + ((($1 as? NSNumber)?.intValue) ?? 0) }
                        let ev = (d["ev"] as? [String: Any] ?? [:]).filter { $0.key.hasPrefix("contact") || $0.key.hasPrefix("send") || $0.key.hasPrefix("trial") }.values.reduce(0) { $0 + ((($1 as? NSNumber)?.intValue) ?? 0) }
                        Divider().overlay(ST.line)
                        HStack {
                            Text(String(jstr(d, "d").dropFirst(5)).replacingOccurrences(of: "-", with: "/")).frame(width: 56, alignment: .leading)
                            Spacer(); Text("\(jint(d, "pv"))"); Spacer(); Text("\(jint(d, "uv"))"); Spacer(); Text("\(pl)"); Spacer(); Text("\(ev)")
                        }.font(.system(size: 14, weight: .semibold, design: .rounded)).foregroundStyle(ST.tx).padding(.vertical, 8)
                    }
                }
            }
            Link(destination: URL(string: "https://exabox.store")!) { Label("افتح المتجر", systemImage: "arrow.up.forward.square").font(.cairo(14, .bold)).foregroundStyle(EP.orange) }
        }
    }
}

struct EPPay: Identifiable { let id = UUID(); var name: String; var note: String }
struct EPRev: Identifiable { let id = UUID(); var name: String; var city: String; var text: String; var stars: Int }

struct EPStoreView: View {
    @ObservedObject var m: EPModel
    @State private var wa = ""
    @State private var trial = ""
    @State private var pay: [EPPay] = []
    @State private var revs: [EPRev] = []
    @State private var loaded = false
    @State private var toast = ""
    @State private var bad = false
    @State private var busy = false
    var body: some View {
        ToolPage(title: "إعدادات المتجر") {
            if !jbool(jobj(m.state, "exa"), "on") { Toast(text: "ملفّ إعدادات إكسابوكس ما موجود", bad: true) }
            Text("أيّ خانة تبقى فارغة، قسمها يختفي من المتجر. الحفظ يتطبّق فورًا.").font(.cairo(12.5)).foregroundStyle(ST.tx3)
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Text("رقم الواتساب (دوليّ، بلا علامة زائد)").font(.cairo(12.5)).foregroundStyle(ST.tx3)
                    Field(hint: "رقم الواتساب", text: $wa).keyboardType(.numberPad)
                    Text("التجربة المجانيّة بالساعات (٠ = بلا تجربة)").font(.cairo(12.5)).foregroundStyle(ST.tx3)
                    Field(hint: "الساعات", text: $trial).keyboardType(.numberPad)
                }
            }
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Head(icon: "creditcard.fill", title: "طرق الدفع", tint: ST.green)
                    ForEach($pay) { $p in
                        HStack(spacing: 6) {
                            Field(hint: "الطريقة", text: $p.name); Field(hint: "ملاحظة", text: $p.note)
                            Button { pay.removeAll { $0.id == p.id } } label: { Image(systemName: "minus.circle.fill").foregroundStyle(ST.red) }.buttonStyle(.plain)
                        }
                    }
                    ActBtn(title: "طريقة دفع", tint: ST.green, icon: "plus") { pay.append(EPPay(name: "", note: "")) }
                }
            }
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Head(icon: "star.bubble.fill", title: "آراء الزبائن", sub: "حقيقيّة فقط", tint: ST.gold)
                    ForEach($revs) { $r in
                        VStack(spacing: 6) {
                            HStack(spacing: 6) {
                                Field(hint: "الاسم", text: $r.name); Field(hint: "المدينة", text: $r.city)
                                Button { revs.removeAll { $0.id == r.id } } label: { Image(systemName: "minus.circle.fill").foregroundStyle(ST.red) }.buttonStyle(.plain)
                            }
                            Field(hint: "كلامه", text: $r.text, lines: 2)
                            Stepper(value: $r.stars, in: 1...5) { Text(String(repeating: "★", count: r.stars)).foregroundStyle(ST.gold) }
                        }.padding(10).background(ST.bg.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
                    }
                    ActBtn(title: "رأي", tint: ST.gold, icon: "plus") { revs.append(EPRev(name: "", city: "", text: "", stars: 5)) }
                }
            }
            Toast(text: toast, bad: bad)
            Button { save() } label: {
                HStack { if busy { ProgressView().tint(.black) }; Text("احفظ").font(.cairo(16, .heavy)) }
                    .foregroundStyle(Color(hex: 0x111111)).frame(maxWidth: .infinity).frame(height: 50).background(EP.orange, in: Capsule())
            }.buttonStyle(.plain).disabled(busy)
        }
        .onAppear(perform: fill)
    }
    private func fill() {
        guard !loaded else { return }
        let c = jobj(jobj(m.state, "exa"), "cfg"); guard !c.isEmpty else { return }
        loaded = true
        wa = jstr(c, "whatsapp"); trial = "\(jint(c, "trialHours"))"
        pay = jarr(c, "pay").map { EPPay(name: jstr($0, "name"), note: jstr($0, "note")) }
        revs = jarr(c, "reviews").map { EPRev(name: jstr($0, "name"), city: jstr($0, "city"), text: jstr($0, "text"), stars: max(1, min(5, jint($0, "stars")))) }
    }
    private func save() {
        busy = true
        let b: J = ["whatsapp": wa, "trialHours": trial,
                    "pay": pay.map { ["name": $0.name, "note": $0.note] },
                    "reviews": revs.map { ["name": $0.name, "city": $0.city, "text": $0.text, "stars": $0.stars] }]
        Task {
            do {
                let j = try await EP.call("/api/admin/exa", b)
                var e = jobj(m.state, "exa"); e["cfg"] = j["cfg"]; m.state["exa"] = e
                loaded = false; fill(); toast = "انحفظ وتطبّق على المتجر"; bad = false
            } catch { toast = EP.text(error); bad = true }
            busy = false
        }
    }
}
