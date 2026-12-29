import Foundation
import VeloxKit

/// Loads the snapshot the whole app reads.
///
/// Order of truth: cached download in Application Support, else the seed
/// bundled with the app. A failed refresh keeps the previous snapshot and
/// surfaces the error; it never falls back to an empty snapshot, because an
/// empty snapshot renders as an all-clear.
@MainActor
@Observable
final class SnapshotProvider {
    private(set) var snapshot: Snapshot?
    private(set) var errorMessage: String?
    private(set) var didRefreshFail = false
    private var isRefreshing = false

    private let remoteBase = URL(string:
        "https://tfcfun.github.io/ftc-autovelox/data/latest/")!

    private var cacheDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
        return base.appendingPathComponent("snapshot", isDirectory: true)
    }

    var stalenessDays: Int? { snapshot?.index.ageInDays() }

    /// Whether what the user is looking at is still good, regardless of whether
    /// the last refresh attempt succeeded.
    var isDataCurrent: Bool {
        guard let days = stalenessDays else { return snapshot != nil }
        return days <= 8
    }

    /// The one line the user sees about data freshness.
    ///
    /// Always carries the publication date, because that is what actually tells
    /// them whether to trust the screen. A failed refresh over current data is a
    /// statement of fact, not a warning.
    var freshnessNote: String? {
        guard let snapshot else { return nil }
        if didRefreshFail && !isDataCurrent {
            return Copy.refreshFailed(publishedAt: publishedAtDisplay)
        }
        if let coverage = snapshot.index.coverage {
            let short = DateFormatter()
            short.locale = Locale(identifier: "it_IT")
            short.dateFormat = "dd/MM"
            return Copy.dataCoverage(from: short.string(from: coverage.from),
                                     to: short.string(from: coverage.to),
                                     publishedAt: publishedAtDisplay)
        }
        return Copy.dataAsOf(publishedAt: publishedAtDisplay)
    }

    /// The days the published programme covers, for bounding the date picker.
    var coverageRange: ClosedRange<Date>? {
        guard let c = snapshot?.index.coverage, c.from <= c.to else { return nil }
        return c.from...c.to
    }

    /// The snapshot's publication date, formatted dd/MM/yyyy for display.
    var publishedAtDisplay: String {
        guard let generatedAt = snapshot?.index.generatedAt,
              let date = ISO8601DateFormatter().date(from: generatedAt) else {
            return snapshot?.index.generatedAt ?? "—"
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "it_IT")
        formatter.dateFormat = "dd/MM/yyyy"
        return formatter.string(from: date)
    }

    func loadCached() {
        if FileManager.default.fileExists(atPath: cacheDirectory.path),
           let cached = try? Snapshot.load(from: cacheDirectory) {
            snapshot = cached
            return
        }
        // First run, or unreadable cache: fall back to the bundled seed.
        if let seed = Bundle.main.url(forResource: "seed", withExtension: nil),
           let bundled = try? Snapshot.load(from: seed) {
            snapshot = bundled
        }
    }

    func refresh() async {
        // Launch and the first foregrounding both ask; one download is enough.
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            do {
                try await download(retry: false)
            } catch {
                try await Task.sleep(for: .seconds(1))
                try await download(retry: true)
            }
            errorMessage = nil
            didRefreshFail = false
        } catch is CancellationError {
            return
        } catch {
            didRefreshFail = true
            errorMessage = error.localizedDescription
        }
    }

    private func download(retry: Bool) async throws {
        let manager = FileManager.default
        let parent = cacheDirectory.deletingLastPathComponent()
        let staging = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: staging) }

        // A CDN rollout can briefly mix two releases. On retry bypass stale edges.
        let token = UUID().uuidString
        func fetch(_ name: String) async throws -> Data {
            var url = remoteBase.appending(path: name)
            if retry { url.append(queryItems: [URLQueryItem(name: "retry", value: token)]) }
            let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                     timeoutInterval: 20)
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw URLError(.badServerResponse)
            }
            return data
        }

        let index = try await fetch("index.json")
        let manifest = try JSONDecoder().decode(SnapshotManifest.self, from: index)
        try index.write(to: staging.appendingPathComponent("index.json"))
        for name in ["fixed_cameras.json", "mobile_checks.json", "road_segments.json",
                     "mit_devices.json", "quarantine.json"] {
            let data = try await fetch(name)
            try manifest.verify(data, named: name)
            try data.write(to: staging.appendingPathComponent(name))
        }
        let candidate = try Snapshot.load(from: staging)
        try Task.checkCancellation()
        if manager.fileExists(atPath: cacheDirectory.path) {
            _ = try manager.replaceItemAt(cacheDirectory, withItemAt: staging)
        } else {
            try manager.moveItem(at: staging, to: cacheDirectory)
        }
        snapshot = candidate
    }
}
