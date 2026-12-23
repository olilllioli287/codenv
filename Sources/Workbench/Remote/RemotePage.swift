import SwiftUI
import AppKit
import CoreImage.CIFilterBuiltins

// ⌘ , 的「手機」頁：開關、設密碼＋驗證碼（TOTP）、網址設定、裝置清單。
// 密碼和驗證碼秘密只在這一頁顯示一次，不存進 Prefs／紀錄。

struct RemotePage: View {
    @ObservedObject private var service = RemoteService.shared
    @ObservedObject private var prefs = Prefs.shared
    @State private var password = ""
    @State private var password2 = ""
    @State private var enrollment: RemoteEnrollment?
    @State private var message: String?
    @State private var devices: [RemoteDevice] = []
    @State private var tick = 0
    @State private var confirmReset = false
    /// 按過「重設」：顯示輸入新密碼的表單（舊的設定到真的產生新的才作廢）
    @State private var resetting = false
    @State private var portText = ""
    @State private var originText = ""
    @State private var addressMessage: String?

    private var auth: RemoteAuth { service.auth }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                Divider()
                loginSection
                Divider()
                addressSection
                if auth.hasAccount { Divider(); devicesSection }
            }
            .padding(20)
        }
        .onAppear { reload() }
        .onAppear { service.checkAccount { reload() } }      // 設過的才問；對不上就不能顯示成已設定
        .task(id: service.running) {      // 開著才需要更新裝置清單；關著不跑計時器
            while service.running, !Task.isCancelled { try? await Task.sleep(for: .seconds(3)); reload() }
        }
        .alert(L("重設手機版登入？"), isPresented: $confirmReset) {
            Button(L("重設"), role: .destructive) { enrollment = nil; password = ""; password2 = ""; resetting = true }
            Button(L("取消"), role: .cancel) {}
        } message: { Text(L("舊的密碼、驗證碼、復原碼都會作廢，所有手機會被登出。")) }
    }

    // MARK: 開關

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Toggle(isOn: Binding(get: { service.isOn }, set: { message = service.setEnabled($0); reload() })) {
                    Text(L("開啟手機版")).font(.headline)
                }.disabled(service.busy)
                if service.busy { ProgressView().controlSize(.small); Text(L("正在處理，等鑰匙圈回應…")).font(.caption).foregroundStyle(.secondary) }
            }
            Text(L("開了之後，這台 Mac 會在 127.0.0.1:\(String(prefs.remotePort)) 提供一個網頁，手機用瀏覽器加到主畫面就能看訊息、回訊息、新增聊天室。預設關閉；沒設好密碼和驗證碼不能開。")).font(.callout).foregroundStyle(.secondary)
            if service.running && !service.busy {
                Label(L("執行中（只聽 127.0.0.1）"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                if let e = service.uploadProblem { Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            } else if let e = service.lastError {
                Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            Toggle(isOn: $prefs.remoteAllowBypass) { Text(L("允許手機操作全部不問的聊天室")) }
            Text(L("關著（預設）時，權限是「全部不問」的聊天室（包含 Copilot 的「全都不問」，和 agy 除了「只規劃」以外的模式）手機只能看，不能送訊息，也不能新增。打開後，手機送的訊息會在完全不詢問的情況下執行，風險自己評估。手機不能更改任何聊天室的權限。")).font(.caption).foregroundStyle(.secondary)
            Text(L("這個功能等於讓有密碼和驗證碼的人從手機遙控你的聊天室（它們能讀寫你的檔案、跑指令）。請用夠長的密碼，驗證碼 App 要鎖好。有人從很多地方一直亂試時，新的登入可能一直被要求再等；已經登入的手機不受影響，在下面按「解除鎖定」後可以馬上登入。在外面要用的話，對外連線（建議 Tailscale）要自己另外設定，codenv 本身不會連到外面。")).font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: 登入設定

    private var loginSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("登入")).font(.headline)
            if let e = enrollment {
                enrollmentView(e)
            } else if auth.hasAccount && !resetting {
                HStack {
                    if auth.secretUnreadable { Label(RemoteService.unreadable, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    else if auth.needsConfirmation { Label(L("新的驗證碼還沒確認：用手機登入一次就算完成。沒掃到 QR code 的話，按「重設…」重來。沒完成就結束 codenv，下次要重新設定。"), systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    else { Label(L("已設定密碼和驗證碼"), systemImage: "lock.shield.fill").foregroundStyle(.green) }
                    Spacer()
                    Button(L("重設…")) { confirmReset = true }.disabled(service.busy)
                }
                Text(L("剩下 \(auth.recoveryCodesRemaining) 組復原碼"))
                    .font(.caption).foregroundStyle(.secondary)
                let lock = auth.lockStatus
                if lock.locked {
                    HStack {
                        Label((lock.sources > 0 ? L("有 \(lock.sources) 個來源輸錯太多次，暫停登入 15 分鐘") : L("登入已鎖定（連續輸錯 \(lock.failures) 次）")) + (lock.until.map { "，" + $0.formatted(date: .omitted, time: .shortened) + L(" 以前") } ?? ""), systemImage: "lock.fill").foregroundStyle(.orange)
                        Spacer()
                        Button(L("解除鎖定")) { auth.unlock(); reload() }
                    }
                } else if lock.failures > 0 {
                    Text(L("最近有 \(lock.failures) 次登入失敗")).font(.caption).foregroundStyle(.orange)
                }
            } else if let paused = service.accountPaused, !resetting {
                Label(paused, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            } else {
                if auth.needsReset { Label(L("驗證碼的設定不完整，現在怎麼輸入都登不進去。要重新設定密碼和驗證碼。"), systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                Text(L("先設一個密碼（至少 12 個字元）。接著會產生要掃進驗證碼 App 的 QR code 和 10 組復原碼，只顯示這一次。")).font(.callout).foregroundStyle(.secondary)
                SecureField(L("密碼（至少 12 個字元）"), text: $password).textFieldStyle(.roundedBorder).frame(maxWidth: 320)
                SecureField(L("再輸入一次"), text: $password2).textFieldStyle(.roundedBorder).frame(maxWidth: 320)
                HStack {
                    Button(L("產生驗證碼和復原碼")) { startEnrollment() }
                        .disabled(password.count < 12 || password != password2 || service.busy)
                    if resetting { Button(L("取消重設")) { resetting = false; password = ""; password2 = "" } }
                }
            }
            if let m = message { Text(m).font(.caption).foregroundStyle(.orange) }
        }
    }

    private func startEnrollment() {
        guard password.count >= 12, password == password2 else { message = L("兩次密碼要一樣，而且至少 12 個字元。"); return }
        message = nil
        service.enroll(password: password) { result in
            switch result {
            case .success(let e): enrollment = e; resetting = false; password = ""; password2 = ""
            case .failure(let error): message = L("設定失敗：") + error.localizedDescription
            }
            reload()
        }
    }

    private func enrollmentView(_ e: RemoteEnrollment) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("1. 用驗證碼 App（1Password、Google Authenticator、Authy…）掃這個 QR code，或手動輸入下面的金鑰")).font(.callout)
            HStack(alignment: .top, spacing: 16) {
                if let img = Self.qr(e.otpauthURI) { Image(nsImage: img).interpolation(.none).resizable().frame(width: 160, height: 160) }
                VStack(alignment: .leading, spacing: 6) {
                    Text(L("金鑰")).font(.caption).foregroundStyle(.secondary)
                    Text(e.totpSecretBase32).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                }
            }
            Text(L("2. 把這 10 組復原碼抄到安全的地方（手機掉了、驗證碼 App 壞了才用得到；每組只能用一次）")).font(.callout)
            Text(e.recoveryCodes.joined(separator: "\n")).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                .padding(8).background(Color.secondary.opacity(0.12)).clipShape(RoundedRectangle(cornerRadius: 6))
            Text(L("關掉這個畫面就看不到了。沒按「我記好了」、手機也還沒登入就結束 codenv，下次要重新設定。")).font(.caption).foregroundStyle(.orange)
            Button(L("我記好了")) {
                message = nil
                service.confirmEnrollment(e) { ok in
                    if ok { enrollment = nil } else { message = L("沒有存好（磁碟滿了或沒有權限）。先不要關這個畫面，處理好再按一次「我記好了」。") }
                    reload()
                }
            }.keyboardShortcut(.defaultAction).disabled(service.busy)
        }
    }

    private static func qr(_ text: String) -> NSImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(text.utf8); f.correctionLevel = "M"
        guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: out)
        let img = NSImage(size: rep.size); img.addRepresentation(rep)
        return img
    }

    // MARK: 網址

    private var addressSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("網址")).font(.headline)
            HStack {
                Text(L("本機埠")); TextField("8899", text: $portText).textFieldStyle(.roundedBorder).frame(width: 80)
                Button(L("套用")) { applyPort() }.disabled(service.busy)
            }
            Text(L("本機網址：http://127.0.0.1:\(String(prefs.remotePort))（只有這台 Mac 連得到）")).font(.caption).foregroundStyle(.secondary)
            HStack {
                Text(L("對外網址")); TextField("https://my-mac.example.ts.net", text: $originText).textFieldStyle(.roundedBorder).frame(maxWidth: 320)
                Button(L("套用")) { applyOrigin() }
            }
            if let m = addressMessage { Text(m).font(.caption).foregroundStyle(.orange) }
            Text(L("對外網址只是告訴 codenv「哪個網址來的請求可以收」（要 https），不填就只收本機的。codenv 不會自己執行 Tailscale 或 Cloudflare 的指令，也不改它們的設定。")).font(.caption).foregroundStyle(.secondary)
            DisclosureGroup(L("在外面用手機連：Tailscale（建議）")) {
                Text([
                    L("只有登入同一個 Tailscale 帳號的裝置連得到，不會公開在網路上。"),
                    L("1. Mac 和手機都裝 Tailscale App，登入同一個帳號。"),
                    L("2. 在 Tailscale 管理網頁的 DNS 頁打開 MagicDNS 和 HTTPS 憑證。這台 Mac 的裝置名稱會出現在公開的憑證紀錄裡，不想讓人看到就先改名。"),
                    L("3. 在這台 Mac 的終端機執行：tailscale serve --bg \(String(prefs.remotePort))"),
                    L("4. 把它顯示的 https://….ts.net 網址貼到上面「對外網址」，按「套用」。手機要開著 Tailscale 才連得上。"),
                    L("不要用 Tailscale Funnel：那會把這個網址公開給整個網際網路。"),
                    L("不用了就執行 tailscale serve reset（會清掉這台 Mac 上全部的 serve 設定）。"),
                ].joined(separator: "\n")).font(.caption).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
            }.font(.callout)
            DisclosureGroup(L("備選：Cloudflare Tunnel")) {
                Text(L("手機不能裝 Tailscale 時才用。登入頁會公開在網路上，誰都連得到，建議前面再加 Cloudflare Access。要有自己的網域：建一條 Tunnel 指到 http://127.0.0.1:\(String(prefs.remotePort))，再把那個 https 網址貼到上面。")).font(.caption).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
            }.font(.callout)
        }
        .onAppear { portText = String(prefs.remotePort); originText = prefs.remotePublicOrigin }
    }

    private func applyOrigin() {
        switch RemoteService.publicOrigin(originText) {
        case .success(let origin): prefs.remotePublicOrigin = origin ?? ""; originText = origin ?? ""; addressMessage = L("已更新，下次連線生效。")
        case .failure(let e): addressMessage = e.message
        }
    }

    private func applyPort() {
        guard let p = Int(portText), p >= 1024, p < 65536 else { message = L("埠號要在 1024 到 65535 之間。"); return }
        let on = service.running || prefs.remoteEnabled
        message = service.changePort(p) ?? (on ? L("已用新的埠重新啟動。") : nil)
    }

    // MARK: 裝置

    private var devicesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("登入過的裝置")).font(.headline)
            if devices.isEmpty { Text(service.running ? L("還沒有裝置登入過。") : L("打開手機版之後才看得到。")).font(.callout).foregroundStyle(.secondary) }
            ForEach(devices, id: \.deviceID) { d in
                HStack {
                    VStack(alignment: .leading) {
                        Text(d.name).fontWeight(.medium)
                        Text(d.userAgentShort + " · " + L("最後使用 ") + d.lastSeen.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(L("踢除")) { service.kick(deviceID: d.deviceID) { if !$0 { message = L("撤銷沒有存好，手機版會先關掉。") }; reload() } }.disabled(service.busy)
                }
            }
        }
    }

    private func reload() {
        devices = auth.hasAccount ? auth.devices(currentToken: nil) : []
        tick += 1
    }
}
