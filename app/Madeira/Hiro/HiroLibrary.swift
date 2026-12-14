// Hiro fork: installing games from the Hiro library on the home server.
//
// A game installs to drive_c/Games/<id>/, the folder the save sync already takes its Hiro id from, with the install
// marker (.hiro-install.json) beside it: which game, which library build, which files that build installed. So the
// game's identity comes with the install and is never guessed. Every file is checked against its SHA-256 before it
// replaces the local copy; an update fetches only what changed and removes only files the previous build installed,
// never files the game wrote itself (saves kept in the game's folder). An interrupted install resumes: files already
// in place are recognised by their hash.
//
// The entry point is one row on the Add Game screen (HiroAddGameRow), shown once BCD is connected to Hiro.

import CryptoKit
import SwiftUI
import UIKit

// MARK: - The library's file list

struct HiroFile: Decodable, Equatable, Sendable {
    var path: String
    var size: Int64
    var sha256: String?
}

struct HiroManifest: Decodable, Sendable {
    var gameID: String
    var build: String
    var files: [HiroFile]

    enum CodingKeys: String, CodingKey {
        case gameID = "game_id"
        case build, files
    }
}

extension HiroAPI {
    private func libraryRequest(_ path: String, timeout: TimeInterval) throws -> URLRequest {
        guard let base = config.baseURL, var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw HiroError.notConfigured
        }
        components.percentEncodedPath += "/" + path
        guard let url = components.url else { throw HiroError.notConfigured }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        if !config.token.isEmpty { request.setValue("Bearer " + config.token, forHTTPHeaderField: "Authorization") }
        return request
    }

    private static func escape(_ part: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/;?#%")
        return part.addingPercentEncoding(withAllowedCharacters: allowed) ?? part
    }

    func manifest(_ gameID: String, timeout: TimeInterval = 60) async throws -> HiroManifest {
        let request = try libraryRequest("games/\(Self.escape(gameID))/manifest", timeout: timeout)
        let (data, response) = try await session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw HiroError.http(code, String(decoding: data, as: UTF8.self)) }
        return try JSONDecoder().decode(HiroManifest.self, from: data)
    }

    /// One library file; `path` uses forward slashes.
    func fileRequest(_ gameID: String, path: String) throws -> URLRequest {
        let encoded = path.split(separator: "/", omittingEmptySubsequences: false).map { Self.escape(String($0)) }.joined(separator: "/")
        // The timeout is how long the connection may stay silent, not the whole download.
        return try libraryRequest("games/\(Self.escape(gameID))/files/\(encoded)", timeout: 60)
    }
}

// MARK: - Downloading one file, with progress

/// One URLSession for an install: downloads file after file and reports the bytes as they arrive.
final class HiroFileFetcher: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [Int: (CheckedContinuation<URL, Error>, URL)] = [:]
    private var moved: [Int: Result<URL, Error>] = [:]
    private var onBytes: (@Sendable (Int64) -> Void)?
    private var session: URLSession!

    override init() {
        super.init()
        let configuration = URLSessionConfiguration.default
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    func invalidate() { session.invalidateAndCancel() }

    /// Downloads to `destination` (replaced); `bytes` gets each chunk's size as it arrives.
    func fetch(_ request: URLRequest, to destination: URL, bytes: @escaping @Sendable (Int64) -> Void) async throws -> URL {
        let task = session.downloadTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                waiting[task.taskIdentifier] = (continuation, destination)
                onBytes = bytes
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        lock.lock(); let report = onBytes; lock.unlock()
        report?(bytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let id = downloadTask.taskIdentifier
        lock.lock(); let destination = waiting[id]?.1; lock.unlock()
        guard let destination else { return }
        let code = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        let result: Result<URL, Error>
        if code != 200 {
            result = .failure(HiroError.http(code, "file download"))
        } else {
            // The file must leave `location` before this method returns.
            do {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: location, to: destination)
                result = .success(destination)
            } catch {
                result = .failure(error)
            }
        }
        lock.lock(); moved[id] = result; lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let id = task.taskIdentifier
        lock.lock()
        let entry = waiting.removeValue(forKey: id)
        let result = moved.removeValue(forKey: id)
        lock.unlock()
        guard let (continuation, _) = entry else { return }
        if let error { continuation.resume(throwing: error); return }
        switch result {
        case .success(let url): continuation.resume(returning: url)
        case .failure(let error): continuation.resume(throwing: error)
        case nil: continuation.resume(throwing: HiroError.badReply("the download ended without a file"))
        }
    }
}

// MARK: - Installing

struct HiroInstallProgress: Equatable, Sendable {
    var done: Int64 = 0
    var total: Int64 = 0
    var file = ""
    var phase = "准备中"
}

enum HiroInstaller {
    static func log(_ line: String) { LogStore.shared.log("[hiro] " + line) }

    static func folder(_ gameID: String) -> URL {
        LibraryModel.drive.appendingPathComponent("Games", isDirectory: true).appendingPathComponent(gameID, isDirectory: true)
    }

    static func sha256(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        do {
            // read(upToCount:) returns nil, not empty data, at the end of the file.
            while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
        } catch {
            return nil
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func size(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    /// A library path that stays inside the game's folder.
    private static func local(_ path: String, in folder: URL) -> URL? {
        let parts = path.split(separator: "/").map(String.init)
        guard !parts.isEmpty, !parts.contains(where: { $0 == ".." || $0 == "." || $0.isEmpty }),
              path != HiroMarker.name else { return nil }
        return parts.reduce(folder) { $0.appendingPathComponent($1) }
    }

    /// Installs or updates a game; `progress` is called often. Returns the program to start, relative to drive_c.
    static func install(_ game: HiroGame, progress: @escaping @Sendable (HiroInstallProgress) -> Void) async throws -> String {
        guard let config = HiroConfig.load() else { throw HiroError.notConfigured }
        let api = HiroAPI(config: config)
        var state = HiroInstallProgress()
        progress(state)
        let manifest = try await HiroAPI.retryingUnreached(budget: 25) { try await api.manifest(game.id) }
        guard let exe = game.exe?.replacingOccurrences(of: "\\", with: "/"), !exe.isEmpty else {
            throw HiroError.badReply("这个游戏在 Hiro 上没有登记启动程序")
        }
        let folder = folder(game.id)
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let previous = HiroMarker.read(folder)
        if let previous, previous.gameID != game.id {
            throw HiroError.badReply("\(folder.lastPathComponent) 已经是游戏 \(previous.gameID) 的目录")
        }

        // Files the previous build installed and this one does not have.
        let wanted = Set(manifest.files.map(\.path))
        for path in previous?.files ?? [] where !wanted.contains(path) {
            if let url = local(path, in: folder) { try? fm.removeItem(at: url) }
        }

        // What is already in place: same size, and the same build or the same hash.
        state.phase = "检查已有文件"
        state.total = manifest.files.reduce(0) { $0 + $1.size }
        progress(state)
        let sameBuild = previous?.build == manifest.build
        var missing: [HiroFile] = []
        for file in manifest.files {
            try Task.checkCancellation()
            guard let url = local(file.path, in: folder) else { throw HiroError.badReply("不安全的文件路径 \(file.path)") }
            if size(url) == file.size, sameBuild || (file.sha256 != nil && sha256(url) == file.sha256) {
                state.done += file.size
                progress(state)
                continue
            }
            missing.append(file)
        }

        let needed = missing.reduce(Int64(0)) { $0 + $1.size }
        if let free = try? fm.attributesOfFileSystem(forPath: folder.path)[.systemFreeSize] as? NSNumber,
           free.int64Value < needed + (512 << 20) {
            let format = ByteCountFormatter()
            throw HiroError.badReply("空间不够：还要下载 \(format.string(fromByteCount: needed))，这台设备只剩 \(format.string(fromByteCount: free.int64Value))")
        }

        state.phase = "下载中"
        progress(state)
        let fetcher = HiroFileFetcher()
        defer { fetcher.invalidate() }
        let counter = HiroByteCounter(start: state.done)
        for file in missing {
            try Task.checkCancellation()
            guard let url = local(file.path, in: folder) else { continue }
            state.file = file.path
            let base = counter.value
            let part = url.appendingPathExtension("hiro-part")
            let label = state
            let request = try api.fileRequest(game.id, path: file.path)
            let fetched = try await HiroAPI.retryingUnreached(budget: 25) {
                counter.reset(to: base)
                return try await fetcher.fetch(request, to: part) { bytes in
                    var now = label
                    now.done = counter.add(bytes)
                    progress(now)
                }
            }
            if let expected = file.sha256, sha256(fetched) != expected {
                try? fm.removeItem(at: fetched)
                throw HiroError.badReply("\(file.path) 下载后校验不符（服务器上的文件可能刚更新过），再装一次即可")
            }
            try? fm.removeItem(at: url)
            try fm.moveItem(at: fetched, to: url)
            counter.reset(to: base + file.size)
            state.done = counter.value
            progress(state)
        }

        let formatter = ISO8601DateFormatter()
        try HiroMarker(gameID: game.id, build: manifest.build, exe: exe, files: manifest.files.map(\.path),
                       installedAt: formatter.string(from: Date())).write(folder)
        log("installed \(game.id) build \(manifest.build): \(missing.count) of \(manifest.files.count) files fetched")
        return "Games/\(game.id)/\(exe)"
    }
}

/// The bytes done so far, shared with the download callbacks.
final class HiroByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var total: Int64
    init(start: Int64) { total = start }
    var value: Int64 { lock.lock(); defer { lock.unlock() }; return total }
    func add(_ bytes: Int64) -> Int64 { lock.lock(); defer { lock.unlock() }; total += bytes; return total }
    func reset(to value: Int64) { lock.lock(); total = value; lock.unlock() }
}

// MARK: - The library screen's model

@MainActor final class HiroLibraryModel: ObservableObject {
    static let shared = HiroLibraryModel()

    @Published var games: [HiroGame] = []
    @Published var loading = false
    @Published var problem: String?
    @Published var jobs: [String: HiroInstallProgress] = [:]
    @Published var failures: [String: String] = [:]
    @Published var finished: Set<String> = []
    private var tasks: [String: Task<Void, Never>] = [:]

    var configured: Bool { HiroConfig.load() != nil }

    func refresh() async {
        guard let config = HiroConfig.load() else { problem = "还没有连接 Hiro 服务器。"; return }
        loading = true
        defer { loading = false }
        do {
            let all = try await HiroAPI.retryingUnreached(budget: 25) { try await HiroAPI(config: config).games(timeout: 10) }
            games = all.filter { ($0.kind ?? "local") == "local" }
            HiroCatalog.set(all)
            problem = nil
        } catch {
            problem = "读不到 Hiro 游戏库：\(error.localizedDescription)"
        }
    }

    enum Status { case notInstalled, installed, update }

    func status(_ game: HiroGame) -> Status {
        guard let marker = HiroMarker.read(HiroInstaller.folder(game.id)), marker.gameID == game.id else { return .notInstalled }
        return game.build == nil || marker.build == game.build ? .installed : .update
    }

    func install(_ game: HiroGame) {
        guard tasks[game.id] == nil else { return }
        failures[game.id] = nil
        finished.remove(game.id)
        jobs[game.id] = HiroInstallProgress()
        UIApplication.shared.isIdleTimerDisabled = true
        let id = game.id
        // Keeps going after BCD leaves the screen for as long as background-download allows; then it pauses, and the
        // next install resumes where it stopped.
        let background = BackgroundRun.shared.beginTask("Hiro install") {
            MainActor.assumeIsolated { HiroLibraryModel.shared.tasks[id]?.cancel() }
        }
        let task = Task {
            let result: Result<String, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    let program = try await HiroInstaller.install(game) { state in
                        Task { @MainActor in
                            if HiroLibraryModel.shared.tasks[id] != nil { HiroLibraryModel.shared.jobs[id] = state }
                        }
                    }
                    return .success(program)
                } catch {
                    return .failure(error)
                }
            }.value
            switch result {
            case .success(let program):
                do {
                    if let backend = BCDAddGameSource.backend { _ = try backend.add(program, title: game.title) }
                    finished.insert(id)
                } catch {
                    failures[id] = "已下载，但加入游戏库失败：\(error.localizedDescription)"
                }
            case .failure(let error):
                let cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
                failures[id] = cancelled ? "已暂停，再点一次从断点继续" : error.localizedDescription
                HiroInstaller.log("install \(id) stopped: \(error.localizedDescription)")
            }
            tasks[id] = nil
            jobs[id] = nil
            BackgroundRun.shared.endTask(background)
            if tasks.isEmpty { UIApplication.shared.isIdleTimerDisabled = false }
        }
        tasks[id] = task
    }

    func cancel(_ game: HiroGame) { tasks[game.id]?.cancel() }
}

// MARK: - Screens

/// The row on the Add Game screen.
struct HiroAddGameRow: View {
    @State private var showing = false

    var body: some View {
        if HiroConfig.load() != nil {
            Button { showing = true } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 12) {
                        Image(systemName: "server.rack").font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(BCDStyle.lavender).frame(width: 26)
                        Text("从 Hiro 库安装").font(BCDStyle.label(15)).lineLimit(2)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right").font(.system(size: 12, weight: .bold))
                            .foregroundStyle(BCDStyle.textSoft.opacity(0.7))
                    }
                    Text("下载家里服务器上的游戏，存档自动同步。")
                        .font(BCDStyle.body(13)).foregroundStyle(BCDStyle.textSoft)
                        .fixedSize(horizontal: false, vertical: true).padding(.leading, 38)
                }
                .padding(.horizontal, 14).padding(.vertical, 11)
                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                .background(BCDStyle.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .sheet(isPresented: $showing) { HiroLibraryView() }
        }
    }
}

struct HiroLibraryView: View {
    @ObservedObject private var model = HiroLibraryModel.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let problem = model.problem {
                    Section { Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                }
                if model.games.isEmpty && !model.loading && model.problem == nil {
                    Section { Text("Hiro 库里还没有游戏。在电脑上用 hiro add 上传一个。").foregroundStyle(.secondary) }
                }
                ForEach(model.games, id: \.id) { game in
                    row(game)
                }
            }
            .overlay { if model.loading && model.games.isEmpty { ProgressView() } }
            .refreshable { await model.refresh() }
            .navigationTitle("Hiro 游戏库")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
        .task { await model.refresh() }
    }

    private func size(_ bytes: Int64?) -> String {
        guard let bytes, bytes > 0 else { return "" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    @ViewBuilder private func row(_ game: HiroGame) -> some View {
        let status = model.status(game)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(game.title).font(.headline)
                    Text([size(game.sizeBytes), statusText(status, game)].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if model.jobs[game.id] != nil {
                    Button("暂停") { model.cancel(game) }.buttonStyle(.bordered)
                } else {
                    switch status {
                    case .notInstalled: Button("安装") { model.install(game) }.buttonStyle(.borderedProminent)
                    case .update: Button("更新") { model.install(game) }.buttonStyle(.borderedProminent)
                    case .installed: Button("校验") { model.install(game) }.buttonStyle(.bordered)
                    }
                }
            }
            if let job = model.jobs[game.id] {
                ProgressView(value: job.total > 0 ? Double(job.done) / Double(job.total) : 0)
                Text("\(job.phase) \(size(job.done)) / \(size(job.total))\(job.file.isEmpty ? "" : " · " + job.file)")
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            if let failure = model.failures[game.id] {
                Text(failure).font(.caption).foregroundStyle(.orange)
            } else if model.finished.contains(game.id) {
                Text("已装好并加入游戏库。").font(.caption).foregroundStyle(.green)
            }
        }
        .padding(.vertical, 4)
    }

    private func statusText(_ status: HiroLibraryModel.Status, _ game: HiroGame) -> String {
        switch status {
        case .notInstalled: return "未安装"
        case .installed: return "已安装"
        case .update: return "有新版本"
        }
    }
}
