import CryptoKit
import Foundation
import Observation
import SwiftUI

private enum UpdateFailure: LocalizedError, Sendable {
    case invalid
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .invalid:
            return String(localized: "Invalid update response")
        case .http(let status):
            return String(localized: "Update server returned HTTP \(status)")
        }
    }
}

@MainActor @Observable final class Updater {
    static let repository = "IGNGserver/hongshu"

    struct Release: Codable, Sendable {
        let tag_name: String
        let version: String
        let prerelease: Bool
        let assets: [Asset]
    }

    struct Asset: Codable, Sendable {
        let name: String
        let size: Int
        let browser_download_url: String
        let digest: String?
    }

    struct Feed: Codable, Sendable {
        let schemaVersion: Int
        let repository: String
        let releases: [Release]
    }

    private let prefs = UserDefaults.standard
    private var feed: Feed?
    var release: Release?
    var file: URL?
    var state = ""
    var loading = false
    var channel = UserDefaults.standard.string(forKey: "updates.channel") == "preview" ? "preview" : "stable" {
        didSet {
            prefs.set(channel, forKey: "updates.channel")
            select()
        }
    }

    var current: String {
        Bundle.main.object(forInfoDictionaryKey: "HongshuVersion") as? String ?? "0.0.0"
    }

    nonisolated static func versionKey(_ version: String) -> [Int]? {
        let parts = version.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard parts.count <= 2 else { return nil }
        let fields = parts[0].components(separatedBy: ".")
        guard fields.count == 3 else { return nil }
        var base: [Int] = []
        for field in fields {
            guard let n = Int(field), n >= 0, String(n) == field else { return nil }
            base.append(n)
        }
        if parts.count == 1 {
            return base + [4, 0]
        }
        let pre = parts[1].components(separatedBy: ".")
        guard pre.count == 2, let n = Int(pre[1]), n > 0, String(n) == pre[1] else { return nil }
        let rank: Int
        switch pre[0] {
        case "alpha": rank = 0
        case "beta": rank = 1
        case "rc": rank = 2
        case "rev": rank = 3
        default: return nil
        }
        return base + [rank, n]
    }

    static func asset(_ release: Release) -> Asset? {
        guard versionKey(release.version) != nil, release.tag_name == "v" + release.version else { return nil }
        let filename = "hongshu-ios-v\(release.version).ipa"
        let url = "https://github.com/\(repository)/releases/download/\(release.tag_name)/\(filename)"
        return release.assets.first { asset in
            guard asset.name == filename, asset.browser_download_url == url, asset.size > 0,
                  let digest = asset.digest, digest.hasPrefix("sha256:"), digest.count == 71 else { return false }
            return digest.dropFirst(7).allSatisfy { $0.isHexDigit && $0.isASCII }
        }
    }

    private func select() {
        file = nil
        release = nil
        guard let feed, let installed = Self.versionKey(current) else {
            state = ""
            return
        }
        var best = installed
        for item in feed.releases {
            guard !item.prerelease || channel == "preview",
                  let key = Self.versionKey(item.version), best.lexicographicallyPrecedes(key),
                  Self.asset(item) != nil else { continue }
            best = key
            release = item
        }
        state = release == nil ? String(localized: "Up to date") : String(localized: "Update available")
    }

    private func decode(_ data: Data) throws -> Feed {
        guard data.count <= 4 * 1024 * 1024 else { throw UpdateFailure.invalid }
        let doc = try JSONDecoder().decode(Feed.self, from: data)
        guard doc.schemaVersion == 1, doc.repository == Self.repository else { throw UpdateFailure.invalid }
        return doc
    }

    func check(manual: Bool) async {
        guard !loading else { return }
        let now = Date.now.timeIntervalSince1970
        let cache = URL.cachesDirectory.appendingPathComponent("hongshu-updates.json")
        let cached = try? Data(contentsOf: cache)
        if feed == nil, let cached, let parsed = try? decode(cached) {
            feed = parsed
            select()
        }
        if now < prefs.double(forKey: "updates.retry") || now < prefs.double(forKey: "updates.attempt") + 60 {
            if manual { state = String(localized: "Retry later") }
            return
        }
        if !manual, feed != nil, now < prefs.double(forKey: "updates.next") { return }
        loading = true
        defer { loading = false }
        prefs.set(now, forKey: "updates.attempt")
        var retry: TimeInterval = 0
        do {
            let url = URL(string: "https://raw.githubusercontent.com/\(Self.repository)/updates/updates.json")!
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
            if let cached, (try? decode(cached)) != nil {
                request.setValue(prefs.string(forKey: "updates.etag"), forHTTPHeaderField: "If-None-Match")
            }
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw UpdateFailure.invalid }
            if http.statusCode == 304, let cached {
                feed = try decode(cached)
            } else if http.statusCode == 200 {
                let doc = try decode(data)
                try data.write(to: cache, options: .atomic)
                prefs.set(http.value(forHTTPHeaderField: "ETag"), forKey: "updates.etag")
                feed = doc
            } else {
                let wait = Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 0
                let reset = Double(http.value(forHTTPHeaderField: "X-RateLimit-Reset") ?? "") ?? 0
                retry = max(wait, reset - now)
                throw UpdateFailure.http(http.statusCode)
            }
            select()
            prefs.set(0, forKey: "updates.failures")
            prefs.set(now + 21600 + Double.random(in: 0...1800), forKey: "updates.next")
        } catch {
            if Task.isCancelled { return }
            let count = min(10, prefs.integer(forKey: "updates.failures") + 1)
            prefs.set(count, forKey: "updates.failures")
            prefs.set(now + max(retry, min(21600, 60 * pow(2.0, Double(count - 1)))), forKey: "updates.retry")
            state = error.localizedDescription
        }
    }

    func download() async {
        guard !loading, let release, let asset = Self.asset(release),
              let url = URL(string: asset.browser_download_url) else { return }
        loading = true
        file = nil
        defer { loading = false }
        do {
            let (local, response) = try await URLSession.shared.download(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200, response.url?.scheme == "https",
                  try local.resourceValues(forKeys: [.fileSizeKey]).fileSize == asset.size else { throw UpdateFailure.invalid }
            let digest = try await Task.detached {
                let data = try Data(contentsOf: local, options: .mappedIfSafe)
                return "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            }.value
            guard self.release?.tag_name == release.tag_name, asset.digest?.lowercased() == digest else {
                throw UpdateFailure.invalid
            }
            let target = FileManager.default.temporaryDirectory.appendingPathComponent(asset.name)
            if FileManager.default.fileExists(atPath: target.path) {
                try FileManager.default.removeItem(at: target)
            }
            try FileManager.default.moveItem(at: local, to: target)
            file = target
            state = String(localized: "Download verified")
        } catch {
            state = error.localizedDescription
        }
    }
}

struct UpdateCard: View {
    @Environment(Updater.self) private var updater
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        @Bindable var model = updater
        VStack(alignment: .leading, spacing: 12) {
            Picker("Channel", selection: $model.channel) {
                Text("Stable").tag("stable")
                Text("Preview").tag("preview")
            }
            .designChoicePicker(accessibilitySize: dynamicTypeSize.isAccessibilitySize)
            Text(verbatim: updater.current)
                .font(.caption)
                .foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    statusRow
                }
                VStack(alignment: .leading, spacing: 8) {
                    statusRow
                }
            }
            if let file = updater.file {
                ShareLink(item: file) {
                    Label("Share IPA", systemImage: "square.and.arrow.up")
                }
            } else if let release = updater.release {
                Button {
                    Task { await updater.download() }
                } label: {
                    Text(String(localized: "Download") + " " + release.version)
                }
            }
        }
        .disabled(updater.loading)
        .buttonStyle(.borderless)
    }

    @ViewBuilder
    private var statusRow: some View {
        Text(verbatim: updater.state.isEmpty ? String(localized: "Not checked") : updater.state)
        Spacer(minLength: 8)
        ZStack {
            Text("Check")
                .hidden()
                .accessibilityHidden(true)
            if updater.loading {
                ProgressView()
                    .controlSize(.small)
            } else {
                Button("Check") {
                    Task { await updater.check(manual: true) }
                }
            }
        }
        .frame(minHeight: 32)
    }
}
