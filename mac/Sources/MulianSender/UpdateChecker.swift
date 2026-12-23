import AppKit
import Foundation

struct AppUpdate {
    let version: String
    let notes: String
    let downloadURL: URL
}

@MainActor
final class UpdateChecker: ObservableObject {
    @Published var available: AppUpdate?
    @Published var showPrompt = false

    private let currentVersion: String = {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }()

    func check() async {
        let release = await fetchRelease()
        let remote: AppUpdate?
        if let release {
            remote = release
        } else {
            remote = await fetchManifest()
        }
        guard let remote, isNewer(remote.version, currentVersion) else { return }
        available = remote
        showPrompt = true
    }

    func openDownload() {
        guard let url = available?.downloadURL else { return }
        NSWorkspace.shared.open(url)
    }

    private func fetchRelease() async -> AppUpdate? {
        guard let json = await get("https://api.github.com/repos/236360769/mulian/releases/latest"),
              let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            return nil
        }
        let version = ((root["tag_name"] as? String) ?? "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
        let notes = (root["body"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let assets = root["assets"] as? [[String: Any]] ?? []
        let match = assets.first { (($0["name"] as? String) ?? "").hasSuffix(".dmg") }
        guard let urlText = match?["browser_download_url"] as? String,
              let url = URL(string: urlText),
              !version.isEmpty else {
            return nil
        }
        return AppUpdate(
            version: version,
            notes: (notes?.isEmpty == false ? notes! : "发现新版本，建议下载更新。"),
            downloadURL: url
        )
    }

    private func fetchManifest() async -> AppUpdate? {
        guard let json = await get("https://raw.githubusercontent.com/236360769/mulian/main/updates.json"),
              let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let version = root["version"] as? String,
              let urlText = root["mac"] as? String,
              let url = URL(string: urlText) else {
            return nil
        }
        let notes = (root["notes"] as? String) ?? "发现新版本，建议下载更新。"
        return AppUpdate(version: version, notes: notes, downloadURL: url)
    }

    private func get(_ urlText: String) async -> Data? {
        guard let url = URL(string: urlText) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Mulian-Mac", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code) else { return nil }
            return data
        } catch {
            return nil
        }
    }

    private func isNewer(_ remote: String, _ local: String) -> Bool {
        let left = parts(remote)
        let right = parts(local)
        let count = max(left.count, right.count)
        for index in 0..<count {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            if a != b { return a > b }
        }
        return false
    }

    private func parts(_ version: String) -> [Int] {
        version.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
            .split(whereSeparator: { $0 == "." || $0 == "-" || $0 == "_" })
            .compactMap { Int($0.prefix(while: \.isNumber)) }
    }
}
