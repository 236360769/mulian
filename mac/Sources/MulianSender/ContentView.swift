import SwiftUI

struct ContentView: View {
    @StateObject private var model = CastModel()
    @StateObject private var discovery = Discovery()
    @StateObject private var updates = UpdateChecker()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text("幕连")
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
            Text("把这台 Mac 的屏幕投到已安装「幕连」的极光盒子。两边需要在同一局域网。")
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
                    Text(model.quality.detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text("4K 约 45 Mbps，1080p 约 22 Mbps。盒子尽量用网线，或靠近路由器。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(6)
            }

            HStack {
                Button(model.casting ? "停止投屏" : "开始投屏") {
                    Task { await model.toggle() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.busy)

                if model.busy {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer()
                Text(model.status)
                    .foregroundStyle(model.casting ? .green : .secondary)
            }

            if let error = model.error {
                Text(error)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("第一次投屏时，请在系统设置的「隐私与安全性 → 屏幕录制」里允许幕连，然后重新打开本应用。")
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
    @Published var quality: CastQuality = .auto
    @Published var status = "未连接"
    @Published var error: String?
    @Published var casting = false
    @Published var busy = false

    private let client = CastClient()
    private let streamer = ScreenStreamer()

    func toggle() async {
        if casting {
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
        let portValue = UInt16(port) ?? CastProtocol.tcpPort
        do {
            status = "正在连接 \(trimmedHost)…"
            try await client.connect(host: trimmedHost, port: portValue)
            try await client.sendLine(CastProtocol.magic)
            let hello = try await client.readLine()
            guard let helloData = hello.data(using: .utf8),
                  let helloJSON = try JSONSerialization.jsonObject(with: helloData) as? [String: Any],
                  helloJSON["ok"] as? Bool == true else {
                throw CastError.message("电视没有接受连接")
            }
            let maxWidth = helloJSON["maxWidth"] as? Int ?? 1920
            let maxHeight = helloJSON["maxHeight"] as? Int ?? 1080
            let plan = try await ScreenStreamer.plan(quality: quality, maxWidth: maxWidth, maxHeight: maxHeight)
            let request: [String: Any] = [
                "pin": pin,
                "width": plan.width,
                "height": plan.height,
                "fps": plan.fps,
                "videoCodec": "video/avc",
                "audio": true,
                "sampleRate": 48000,
                "channels": 2,
            ]
            let requestData = try JSONSerialization.data(withJSONObject: request)
            try await client.sendLine(String(decoding: requestData, as: UTF8.self))
            let reply = try await client.readLine()
            guard let replyData = reply.data(using: .utf8),
                  let replyJSON = try JSONSerialization.jsonObject(with: replyData) as? [String: Any] else {
                throw CastError.message("电视响应无法识别")
            }
            if replyJSON["ok"] as? Bool != true {
                throw CastError.message(replyJSON["error"] as? String ?? "电视拒绝了投屏")
            }
            try await streamer.start(plan: plan, client: client)
            casting = true
            status = "正在投屏 \(plan.width)×\(plan.height) · \(plan.bitrate / 1_000_000) Mbps"
        } catch {
            client.close()
            await streamer.stop()
            casting = false
            status = "未连接"
            self.error = error.localizedDescription
        }
    }

    private func stop() async {
        busy = true
        await streamer.stop()
        client.close()
        casting = false
        busy = false
        status = "已停止"
    }
}
