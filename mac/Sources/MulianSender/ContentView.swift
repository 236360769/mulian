import AppKit
import SwiftUI

struct ContentView: View {
    @StateObject private var model = CastModel()
    @StateObject private var discovery = Discovery()
    @StateObject private var updates = UpdateChecker()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text("幕连投屏")
                    .font(.system(size: 28, weight: .bold))
                Spacer()
                Text("版本 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
                    .foregroundStyle(.secondary)
            }

            if let update = updates.available {
                HStack {
                    Text("发现新版本 \(update.version)")
                    Spacer()
                    Button("下载更新") { updates.openDownload() }
                }
                .padding(10)
                .background(Color.accentColor.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            Text("把这台 Mac 的屏幕投到已安装「幕连投屏」的极光盒子。两边需要在同一局域网。")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            GroupBox("电视") {
                VStack(alignment: .leading, spacing: 10) {
                    if discovery.devices.isEmpty {
                        Text("正在查找局域网里的盒子… 也可以手动填写电视上显示的地址。")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(discovery.devices) { device in
                            Button {
                                model.host = device.ip
                                model.port = String(device.port)
                            } label: {
                                HStack {
                                    Text(device.name)
                                    Spacer()
                                    Text("\(device.ip):\(device.port)")
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    HStack {
                        TextField("盒子 IP", text: $model.host)
                        TextField("端口", text: $model.port)
                            .frame(width: 80)
                    }
                    TextField("电视上的 4 位配对码", text: $model.pin)
                }
                .padding(6)
            }

            GroupBox("清晰度") {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("清晰度", selection: $model.quality) {
                        ForEach(CastQuality.allCases) { quality in
                            Text(quality.rawValue).tag(quality)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(model.casting && !model.supportsLiveQuality)
                    Text(model.quality.detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text("4K 约 45 Mbps，1080p 约 22 Mbps。盒子尽量用网线，或靠近路由器。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(6)
            }

            GroupBox("声音") {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("声音输出", selection: $model.audioMode) {
                        ForEach(AudioOutputMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text(model.audioMode.detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(6)
            }

            HStack {
                Button((model.casting || model.reconnecting) ? "停止投屏" : "开始投屏") {
                    Task { await model.toggle() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.busy)

                if model.busy || model.reconnecting {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer()
                Text(model.status)
                    .foregroundStyle(model.casting || model.reconnecting ? .green : .secondary)
            }

            if let error = model.error {
                Text(error)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("第一次投屏时，请在系统设置的「隐私与安全性 → 屏幕录制」里允许幕连投屏，然后重新打开本应用。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(width: 560)
        .onAppear {
            discovery.start()
            Task { await updates.check() }
        }
        .onDisappear { discovery.stop() }
        .alert("发现新版本 \(updates.available?.version ?? "")", isPresented: $updates.showPrompt) {
            Button("下载更新") { updates.openDownload() }
            Button("稍后", role: .cancel) {}
        } message: {
            Text(updates.available?.notes ?? "有新版本可以下载。")
        }
    }
}

@MainActor
final class CastModel: ObservableObject {
    @Published var host = ""
    @Published var port = "18765"
    @Published var pin = ""
    @Published var quality: CastQuality = .auto {
        didSet {
            guard oldValue != quality else { return }
            qualityChanged()
        }
    }
    @Published var supportsLiveQuality = false
    @Published var audioMode: AudioOutputMode {
        didSet {
            UserDefaults.standard.set(audioMode.rawValue, forKey: "audioMode")
            streamer.setAudioMode(audioMode)
        }
    }
    @Published var status = "未连接"
    @Published var error: String?
    @Published var casting = false
    @Published var busy = false
    @Published var reconnecting = false

    private let client = CastClient()
    private let streamer = ScreenStreamer()
    private var token: String?
    private var boxMaxWidth = 1920
    private var boxMaxHeight = 1080
    private var switchingQuality = false
    private var qualitySwitchPending = false
    private var userStopped = true
    private var reconnectTask: Task<Void, Never>?
    private var sessionGeneration = 0

    init() {
        let savedMode = UserDefaults.standard.string(forKey: "audioMode")
            .flatMap { AudioOutputMode(rawValue: $0) } ?? .both
        self.audioMode = savedMode
        client.onDisconnect = { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.connectionLost()
            }
        }
        streamer.setAudioMode(savedMode)
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.streamer.restoreSystemAudio()
        }
    }

    func toggle() async {
        if casting || reconnecting {
            await stop()
        } else {
            await start()
        }
    }

    private func start() async {
        error = nil
        busy = true
        defer { busy = false }
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            error = "请选择电视，或填写盒子 IP"
            return
        }
        guard pin.count == 4, pin.allSatisfy(\.isNumber) else {
            error = "请输入电视上显示的 4 位配对码"
            return
        }
        userStopped = false
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnecting = false
        sessionGeneration += 1
        let generation = sessionGeneration
        do {
            let plan = try await connectAndStart(
                host: trimmedHost,
                port: UInt16(port) ?? CastProtocol.tcpPort,
                isReconnect: false
            )
            guard generation == sessionGeneration else { return }
            casting = true
            qualitySwitchPending = false
            status = "正在投屏 \(plan.width)×\(plan.height) · \(plan.bitrate / 1_000_000) Mbps"
        } catch {
            await streamer.stop()
            client.close()
            casting = false
            status = "未连接"
            self.error = error.localizedDescription
        }
    }

    private func connectAndStart(host: String, port: UInt16, isReconnect: Bool) async throws -> ScreenStreamer.Plan {
        status = isReconnect ? "正在重新连接 \(host)…" : "正在连接 \(host)…"
        try await client.connect(host: host, port: port)
        try await client.sendLine(CastProtocol.magic)
        let hello = try await client.readLine()
        guard let helloData = hello.data(using: .utf8),
              let helloJSON = try JSONSerialization.jsonObject(with: helloData) as? [String: Any],
              helloJSON["ok"] as? Bool == true else {
            throw CastError.message("电视没有接受连接")
        }
        let maxWidth = helloJSON["maxWidth"] as? Int ?? 1920
        let maxHeight = helloJSON["maxHeight"] as? Int ?? 1080
        boxMaxWidth = maxWidth
        boxMaxHeight = maxHeight
        supportsLiveQuality = helloJSON["live"] as? Bool ?? false
        let plan = try await ScreenStreamer.plan(quality: quality, maxWidth: maxWidth, maxHeight: maxHeight)
        var request: [String: Any] = [
            "pin": pin,
            "width": plan.width,
            "height": plan.height,
            "fps": plan.fps,
            "videoCodec": "video/avc",
            "audio": true,
            "sampleRate": 48000,
            "channels": 2,
            "v": CastProtocol.version,
        ]
        if let token {
            request["token"] = token
        }
        let requestData = try JSONSerialization.data(withJSONObject: request)
        try await client.sendLine(String(decoding: requestData, as: UTF8.self))
        let reply = try await client.readLine()
        guard let replyData = reply.data(using: .utf8),
              let replyJSON = try JSONSerialization.jsonObject(with: replyData) as? [String: Any] else {
            throw CastError.message("电视响应无法识别")
        }
        if replyJSON["ok"] as? Bool != true {
            let message = replyJSON["error"] as? String ?? "电视拒绝了投屏"
            if isReconnect && message == "配对码不正确" {
                token = nil
                throw CastError.message("电视已重置，请重新输入电视上的配对码")
            }
            throw CastError.message(message)
        }
        if let newToken = replyJSON["token"] as? String {
            token = newToken
        }
        client.startControl()
        try await streamer.start(plan: plan, client: client)
        return plan
    }

    private func qualityChanged() {
        guard casting, !reconnecting, supportsLiveQuality else { return }
        qualitySwitchPending = true
        guard !switchingQuality else { return }
        Task { [weak self] in
            await self?.runQualitySwitches()
        }
    }

    private func runQualitySwitches() async {
        guard !switchingQuality else { return }
        switchingQuality = true
        busy = true
        defer {
            switchingQuality = false
            busy = false
        }
        while qualitySwitchPending {
            qualitySwitchPending = false
            let target = quality
            do {
                let plan = try await ScreenStreamer.plan(
                    quality: target,
                    maxWidth: boxMaxWidth,
                    maxHeight: boxMaxHeight
                )
                try await streamer.switchPlan(plan)
                status = "正在投屏 \(plan.width)×\(plan.height) · \(plan.bitrate / 1_000_000) Mbps"
                error = nil
            } catch {
                await streamer.stop()
                client.close()
                casting = false
                reconnecting = false
                status = "未连接"
                self.error = "切换画质失败：\(error.localizedDescription)"
                return
            }
        }
    }

    private func connectionLost() async {
        guard !userStopped, !reconnecting, casting || reconnecting else { return }
        reconnecting = true
        qualitySwitchPending = false
        let generation = sessionGeneration
        status = "连接已断开，正在重连…"
        await streamer.stop()
        client.close()
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            await self?.reconnectLoop(generation: generation)
        }
    }

    private func reconnectLoop(generation: Int) async {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let portValue = UInt16(port) ?? CastProtocol.tcpPort
        var delay: UInt64 = 400_000_000
        for attempt in 0..<25 {
            if Task.isCancelled || userStopped || generation != sessionGeneration { break }
            try? await Task.sleep(nanoseconds: delay)
            if Task.isCancelled || userStopped || generation != sessionGeneration { break }
            do {
                let plan = try await connectAndStart(host: trimmedHost, port: portValue, isReconnect: true)
                guard generation == sessionGeneration else { return }
                reconnecting = false
                casting = true
                error = nil
                status = "已重新连接 \(plan.width)×\(plan.height) · \(plan.bitrate / 1_000_000) Mbps"
                return
            } catch {
                await streamer.stop()
                client.close()
                let message = error.localizedDescription
                if message.contains("配对码") || message.contains("协议不匹配") || message.contains("最高支持") {
                    reconnecting = false
                    casting = false
                    status = "未连接"
                    self.error = message
                    return
                }
                status = "连接已断开，正在重连…（第 \(attempt + 1) 次）"
                delay = min(delay * 2, 2_000_000_000)
            }
        }
        if generation == sessionGeneration && !userStopped {
            reconnecting = false
            casting = false
            status = "未连接"
            error = "无法重新连接到电视，请确认电视上的幕连投屏仍在运行"
        }
    }

    private func stop() async {
        busy = true
        userStopped = true
        sessionGeneration += 1
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnecting = false
        await streamer.stop()
        client.close()
        casting = false
        busy = false
        status = "已停止"
    }
}
