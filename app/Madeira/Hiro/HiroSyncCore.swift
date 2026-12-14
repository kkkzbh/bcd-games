// SPDX-License-Identifier: GPL-3.0-only
// Copyright 2026 kkkzbh (Hiro)
//
// Hiro save sync, the part that needs no UIKit: settings, what is remembered per game, the paths the server uses, the
// content hash, the server's API, and the two jobs (push the saves up, pull them down). The hooks into BCD and the alerts
// are HiroSyncLive.swift.
//
// This file is not BCD Material and is not part of the official BCD: it was written for kkkzbh's fork of BCD
// (https://github.com/thebcd69/bcd-games), which this fork is based on. It uses BCD's own save backup code
// (BCDSaveBackups/): the roots BCD learns, its scan, its zip writer and reader, and its "Before restore" backup.
//
// How a game is tied to Hiro: a game Hiro installed lives in drive_c/Games/<id>/, so the id is in its path. A game
// elsewhere is matched against the server's list by its program's file name and title. Steam games are left to
// Steam Cloud.
//
// Paths on the server are relative to drive_c, with the Windows user's folder written as users/@user/, so a save made
// under Proton (steamuser) and one made in BCD (whatever BCD's prefix calls its user) are the same file.

import Foundation
import CryptoKit

// MARK: - Settings

/// Where the Hiro server is. Kept in Documents/Hiro/config.json, so it can also be edited in the Files app, and set
/// by opening bcd://hiro?server=...&token=...&device=... on the phone.
struct HiroConfig: Codable, Equatable {
    var server: String          // "http://100.119.38.105:7480" (the /api/v1 part is added)
    var token: String
    var device: String = "iphone"
    /// Minutes between checks of the saves while a game runs; 0 turns the periodic check off.
    var intervalMinutes: Double = 3

    static var folder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Hiro", isDirectory: true)
    }
    static var fileURL: URL { folder.appendingPathComponent("config.json") }

    static func load() -> HiroConfig? {
        guard let data = try? Data(contentsOf: fileURL),
              let config = try? JSONDecoder().decode(HiroConfig.self, from: data),
              !config.server.isEmpty else { return nil }
        return config
    }

    func save() throws {
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: Self.fileURL, options: .atomic)
    }

    var baseURL: URL? {
        var text = server.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        if !text.lowercased().hasPrefix("http://") && !text.lowercased().hasPrefix("https://") { text = "http://" + text }
        if !text.hasSuffix("/api/v1") { text += "/api/v1" }
        return URL(string: text)
    }
}

// MARK: - What is remembered per game

/// A game as Hiro sees it, enough to sync it without the library (the next start's catch-up uses it).
struct HiroGameContext: Codable, Equatable {
    var key: String         // BCD's key: the program's Windows path, lower case (GameSaveAuto.key)
    var gameID: String
    var title: String
    var install: String?    // the game's own folder from drive_c (GameSaveAuto.installFolder)
    /// What the server's @game/ stands for here: drive_c/Games/<id> for a game Hiro installed, else `install`.
    var root: String?
}

/// A session that was open: its start, so the next push can look for what it changed.
struct HiroOpenSession: Codable, Equatable {
    var context: HiroGameContext
    var started: Double
}

struct HiroGameState: Codable, Equatable {
    var gameID: String?
    /// A game Hiro did not install: the Hiro game the player said it is (HiroSync asks once, at its first Play).
    var linkedID: String?
    /// A game Hiro did not install that the player chose not to sync.
    var linkDeclined: Bool?
    /// The server's version these saves were last synced to (0: never).
    var version = 0
    /// The content hash of the local saves at that sync.
    var hash: String?
    /// The server had a newer version than `version` when a push was made: the push went up as a conflict copy, and
    /// nothing more is pushed for this game until the player chooses (HiroSyncLive).
    var conflictVersion: Int?
    /// Set when a game starts, cleared once what it saved is on the server. Still set at the next start of BCD: the
    /// session never came back (BCD swiped away, or killed), and its saves are pushed then.
    var open: HiroOpenSession?
    /// The save roots last sent to the server (server spelling), so they are sent only when they change.
    var reportedRoots: [String]?
    /// The roots the server knows for this game (server spelling), from its game list.
    var serverRoots: [String]?
}

enum HiroStateStore {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: HiroGameState]?
    nonisolated(unsafe) static var fileURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("hiro-sync.json")
    }()

    private static func load() -> [String: HiroGameState] {
        if let cache { return cache }
        let loaded = (try? JSONDecoder().decode([String: HiroGameState].self, from: Data(contentsOf: fileURL))) ?? [:]
        cache = loaded
        return loaded
    }

    static func get(_ key: String) -> HiroGameState {
        lock.lock(); defer { lock.unlock() }
        return load()[key] ?? HiroGameState()
    }

    static func all() -> [String: HiroGameState] {
        lock.lock(); defer { lock.unlock() }
        return load()
    }

    static func update(_ key: String, _ edit: (inout HiroGameState) -> Void) {
        lock.lock(); defer { lock.unlock() }
        var all = load()
        var state = all[key] ?? HiroGameState()
        edit(&state)
        all[key] = state
        cache = all
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(all) { try? data.write(to: fileURL, options: .atomic) }
    }
}

// MARK: - Paths and hash

enum HiroPaths {
    static let userToken = "@user"

    static let gameToken = "@game"

    private static func under(_ parts: [String], _ prefix: [String]) -> Bool {
        parts.count > prefix.count && zip(prefix, parts).allSatisfy { $0.caseInsensitiveCompare($1) == .orderedSame }
    }

    /// drive_c path as the server writes it: users/<anyone but Public>/... becomes users/@user/..., and a path in the
    /// game's own folder (`root`) becomes @game/...
    static func toServer(_ path: String, root: String?) -> String {
        guard var parts = GameSaveRules.parts(path) else { return path }
        if let root, let rootParts = GameSaveRules.parts(root), under(parts, rootParts) {
            return ([gameToken] + parts[rootParts.count...]).joined(separator: "/")
        }
        if parts.count >= 2, parts[0].caseInsensitiveCompare("users") == .orderedSame,
           parts[1].caseInsensitiveCompare("Public") != .orderedSame {
            parts[0] = "users"
            parts[1] = userToken
        }
        return parts.joined(separator: "/")
    }

    /// A server path as this prefix spells it: users/@user/... becomes users/<BCD's Windows user>/..., @game/... the
    /// game's own folder. Nil when it cannot be placed here (@game without a folder, a glob, not a plain relative path).
    static func toLocal(_ path: String, user: String, root: String?) -> String? {
        guard !path.contains(where: { "*?[".contains($0) }), var parts = GameSaveRules.parts(path) else { return nil }
        if parts[0] == gameToken {
            guard let root, let rootParts = GameSaveRules.parts(root) else { return nil }
            parts = rootParts + parts.dropFirst()
        } else if parts.count >= 2, parts[0].caseInsensitiveCompare("users") == .orderedSame, parts[1] == userToken {
            parts[1] = user
        }
        let joined = parts.joined(separator: "/")
        return GameSaveRules.safeParts(joined) == nil ? nil : joined
    }

    /// The Windows user BCD's prefix uses (the first under drive_c/users that is not Public).
    static func localUser(drive: URL) -> String {
        GameSaveBackups.users(drive: drive).first ?? "user"
    }

    /// The folder under drive_c/Games a program sits in ("Games/<folder>"), where Hiro installs games. Only the
    /// install marker inside it says which game it is: a folder's name is never taken for an id.
    static func gamesFolder(relativePath: String) -> String? {
        guard let parts = GameSaveRules.parts(relativePath), parts.count >= 3,
              parts[0].caseInsensitiveCompare("Games") == .orderedSame else { return nil }
        return "Games/" + parts[1]
    }
}

/// The server's content hash: files sorted by path (bytewise), each `path\0size\0sha256hex\n`, the whole sha256.
enum HiroHash {
    struct Item { var path: String; var size: Int64; var sha256: String }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func content(_ items: [Item]) -> String {
        var hasher = SHA256()
        for item in items.sorted(by: { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }) {
            hasher.update(data: Data((item.path + "\0" + String(item.size) + "\0" + item.sha256 + "\n").utf8))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - The server

struct HiroSaveInfo: Decodable, Equatable {
    var version: Int
    var contentHash: String?
    var size: Int64?
    var device: String?
    var createdAt: String?
    /// The library build the uploading device had installed (nil: a copy Hiro did not install).
    var build: String?

    enum CodingKeys: String, CodingKey {
        case version, size, device, build
        case contentHash = "content_hash"
        case createdAt = "created_at"
    }
}

struct HiroGame: Decodable, Equatable {
    var id: String
    var title: String
    var kind: String?
    var exe: String?
    var savePaths: [String]?
    /// The library copy's exact files (nil for Steam games and empty folders).
    var build: String?
    var sizeBytes: Int64?

    enum CodingKeys: String, CodingKey {
        case id, title, kind, exe, build
        case savePaths = "save_paths"
        case sizeBytes = "size_bytes"
    }
}

/// The install marker Hiro writes at the top of a game folder it installed (`.hiro-install.json`, the same file the
/// Linux client writes). The game's identity comes from here, never from names or hashes.
struct HiroMarker: Codable, Equatable {
    static let name = ".hiro-install.json"

    var gameID: String
    var build: String
    var exe: String?
    /// The library files this build installed, so an update removes only files the new build no longer has, never
    /// files the game wrote itself.
    var files: [String]?
    var installedAt: String?

    enum CodingKeys: String, CodingKey {
        case gameID = "game_id"
        case build, exe, files
        case installedAt = "installed_at"
    }

    static func read(_ folder: URL) -> HiroMarker? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
              let marker = try? JSONDecoder().decode(HiroMarker.self, from: data), !marker.gameID.isEmpty else { return nil }
        return marker
    }

    func write(_ folder: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: folder.appendingPathComponent(Self.name), options: .atomic)
    }

    /// The build of the copy a game runs from, when Hiro installed it.
    static func build(of context: HiroGameContext, drive: URL) -> String? {
        guard let root = context.root, let marker = read(drive.appendingPathComponent(root)),
              marker.gameID == context.gameID, !marker.build.isEmpty else { return nil }
        return marker.build
    }
}

enum HiroError: LocalizedError {
    case notConfigured
    case http(Int, String)
    case badReply(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "Hiro 服务器还没有设置。"
        case .http(let code, let body): return "Hiro 服务器返回 \(code)：\(body.prefix(200))"
        case .badReply(let what): return "Hiro 服务器的回复看不懂：\(what)"
        }
    }
}

enum HiroUploadResult {
    case created(HiroSaveInfo)
    case unchanged(HiroSaveInfo?)
    case conflict(latest: HiroSaveInfo)
}

struct HiroAPI {
    var config: HiroConfig
    var session: URLSession = .shared

    private func url(_ path: String, _ query: [String: String] = [:]) throws -> URL {
        guard let base = config.baseURL else { throw HiroError.notConfigured }
        var components = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        if !query.isEmpty { components?.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
        guard let out = components?.url else { throw HiroError.notConfigured }
        return out
    }

    private func makeRequest(_ method: String, _ path: String, query: [String: String] = [:], timeout: TimeInterval) throws -> URLRequest {
        var request = URLRequest(url: try url(path, query), timeoutInterval: timeout)
        request.httpMethod = method
        if !config.token.isEmpty { request.setValue("Bearer " + config.token, forHTTPHeaderField: "Authorization") }
        return request
    }

    private static func status(_ response: URLResponse) -> Int { (response as? HTTPURLResponse)?.statusCode ?? 0 }

    /// Errors that mean "the server was not reached (yet)", not "the server said no": a VPN that brings the
    /// tailnet up on demand (Shadowrocket's Tailscale) can drop or stall the first requests while it connects.
    static func isUnreached(_ error: Error) -> Bool {
        guard let url = error as? URLError else { return false }
        return [.timedOut, .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet,
                .dnsLookupFailed, .secureConnectionFailed].contains(url.code)
    }

    /// Runs `attempt` again while the server is unreached, until `budget` seconds have passed.
    static func retryingUnreached<T>(budget: TimeInterval, _ attempt: () async throws -> T) async throws -> T {
        let deadline = Date().addingTimeInterval(budget)
        while true {
            do { return try await attempt() } catch {
                guard isUnreached(error), Date() < deadline else { throw error }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    func games(timeout: TimeInterval = 10) async throws -> [HiroGame] {
        let (data, response) = try await session.data(for: try makeRequest("GET", "games", timeout: timeout))
        guard Self.status(response) == 200 else { throw HiroError.http(Self.status(response), String(decoding: data, as: UTF8.self)) }
        return try JSONDecoder().decode([HiroGame].self, from: data)
    }

    /// The newest save on the server, or nil when it has none.
    func latest(_ gameID: String, timeout: TimeInterval = 6) async throws -> HiroSaveInfo? {
        let (data, response) = try await session.data(for: try makeRequest("GET", "games/\(gameID)/saves/latest", timeout: timeout))
        switch Self.status(response) {
        case 200: return try JSONDecoder().decode(HiroSaveInfo.self, from: data)
        case 404: return nil
        case let code: throw HiroError.http(code, String(decoding: data, as: UTF8.self))
        }
    }

    /// Downloads a save zip to a temporary file the caller removes.
    func download(_ gameID: String, version: Int, timeout: TimeInterval = 60) async throws -> URL {
        let (temp, response) = try await session.download(for: try makeRequest("GET", "games/\(gameID)/saves/\(version)/download", timeout: timeout))
        guard Self.status(response) == 200 else {
            try? FileManager.default.removeItem(at: temp)
            throw HiroError.http(Self.status(response), "download")
        }
        let kept = FileManager.default.temporaryDirectory.appendingPathComponent("hiro-down-\(UUID().uuidString).zip")
        try FileManager.default.moveItem(at: temp, to: kept)
        return kept
    }

    func upload(_ gameID: String, zip: URL, baseVersion: Int, force: Bool, build: String? = nil, timeout: TimeInterval = 60) async throws -> HiroUploadResult {
        var query = ["base_version": String(baseVersion), "device": config.device]
        if force { query["force"] = "1" }
        if let build, !build.isEmpty { query["build"] = build }
        var request = try makeRequest("POST", "games/\(gameID)/saves", query: query, timeout: timeout)
        request.setValue("application/zip", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await session.upload(for: request, fromFile: zip)
        let code = Self.status(response)
        switch code {
        case 201:
            return .created(try JSONDecoder().decode(HiroSaveInfo.self, from: data))
        case 200:
            return .unchanged(try? JSONDecoder().decode(HiroSaveInfo.self, from: data))
        case 409:
            struct Conflict: Decodable { var latest: HiroSaveInfo }
            guard let conflict = try? JSONDecoder().decode(Conflict.self, from: data) else { throw HiroError.badReply("409 without latest") }
            return .conflict(latest: conflict.latest)
        default:
            throw HiroError.http(code, String(decoding: data, as: UTF8.self))
        }
    }

    func putSavePaths(_ gameID: String, _ paths: [String], timeout: TimeInterval = 10) async throws {
        var request = try makeRequest("PUT", "games/\(gameID)/save-paths", timeout: timeout)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["save_paths": paths])
        let (data, response) = try await session.data(for: request)
        guard (200..<300).contains(Self.status(response)) else { throw HiroError.http(Self.status(response), String(decoding: data, as: UTF8.self)) }
    }
}

/// The server's game list, as last read, and the match of a library game to a Hiro game.
enum HiroCatalog {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var games: [HiroGame] = []

    static func set(_ list: [HiroGame]) { lock.lock(); games = list; lock.unlock() }

    /// Which Hiro game a library game is. The identity comes with the install, never from names or hashes:
    ///   - installed: Hiro installed it, and the marker in its Games/<folder>/ names the game;
    ///   - linked: the player said which Hiro game it is (asked once, at the first Play; HiroSync);
    ///   - unknown: neither; `candidates` are the server's games with the same program file name, to ask about
    ///     (none once the player chose not to sync it).
    enum Identity: Equatable {
        case installed(id: String, root: String)
        case linked(id: String)
        case unknown(candidates: [HiroGame])
    }

    static func identity(key: String, relativePath: String, drive: URL) -> Identity {
        if let folder = HiroPaths.gamesFolder(relativePath: relativePath),
           let marker = HiroMarker.read(drive.appendingPathComponent(folder)) {
            return .installed(id: marker.gameID, root: folder)
        }
        let state = HiroStateStore.get(key)
        if let id = state.linkedID { return .linked(id: id) }
        if state.linkDeclined == true { return .unknown(candidates: []) }
        let program = (relativePath.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent.lowercased()
        lock.lock(); defer { lock.unlock() }
        return .unknown(candidates: games.filter { game in
            let exe = ((game.exe ?? "").replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent.lowercased()
            return !exe.isEmpty && exe == program
        })
    }

    /// The player's answer for a game Hiro did not install: `game`, or nil for "do not sync it".
    static func link(key: String, to game: HiroGame?) {
        HiroStateStore.update(key) { state in
            state.linkedID = game?.id
            state.linkDeclined = game == nil ? true : nil
            if let game { state.gameID = game.id; state.serverRoots = game.savePaths }
        }
    }
}

// MARK: - The jobs

/// What a push did.
enum HiroPushOutcome: Equatable {
    case notConfigured
    case nothingToSync          // no save roots known and none found
    case alreadySynced          // the saves match the last sync; nothing sent
    case uploaded(Int)          // the server's new version
    case serverHadSame(Int?)
    case conflict(latest: Int)  // the server has newer saves; ours went up as a conflict copy
    case heldForConflict(Int)   // an earlier conflict waits for the player; nothing sent
    case failed(String)

    /// The saves are on the server (or nothing needed to go there): an open session may be closed.
    var settled: Bool {
        switch self {
        case .nothingToSync, .alreadySynced, .uploaded, .serverHadSame: return true
        default: return false
        }
    }
}

/// What to do before a game starts.
enum HiroPullOutcome {
    case go(String)                                 // start; the words are for the log
    case offline(String)                            // the server could not be asked
    case conflict(local: String, server: HiroSaveInfo)  // both sides changed since the last sync
    case otherBuild(server: HiroSaveInfo, mine: String) // the newer saves come from another game build
}

/// One at a time: every push and pull goes through here, so two never write the same game's state at once.
actor HiroSyncWorker {
    static let shared = HiroSyncWorker()

    static func log(_ line: String) { GameSaveBackups.log("[hiro] " + line) }

    private var drive: URL { LibraryModel.drive }

    // MARK: Catalog

    func refreshCatalog() async {
        guard let config = HiroConfig.load() else { return }
        do {
            let games = try await HiroAPI(config: config).games()
            HiroCatalog.set(games)
            for game in games {
                guard let roots = game.savePaths, !roots.isEmpty else { continue }
                for (key, state) in HiroStateStore.all() where state.gameID == game.id && state.serverRoots != roots {
                    HiroStateStore.update(key) { $0.serverRoots = roots }
                }
            }
            Self.log("the server lists \(games.count) games")
        } catch {
            Self.log("could not read the server's game list: \(error.localizedDescription)")
        }
    }

    // MARK: Roots and snapshot

    /// The game's save roots: what BCD learned, what the server knows, and, with `since`, what changed after it
    /// (learned into BCD's record, as BCD's own backup does).
    private func roots(_ context: HiroGameContext, since: Date?) -> [GameSaveRoot] {
        let users = GameSaveBackups.users(drive: drive)
        var record = GameSaveStore.record(context.key).roots
        if let since {
            let scan = GameSaveBackups.changedFiles(since: since.addingTimeInterval(-2), drive: drive, users: users, install: context.install)
            let learned = GameSaveRules.roots(changed: scan.files, users: users, install: context.install, source: .played)
            let merged = GameSaveRules.merge(record, learned)
            if merged != record {
                GameSaveStore.update(context.key) { $0.roots = merged }
                record = merged
            }
        }
        let user = HiroPaths.localUser(drive: drive)
        let server = (HiroStateStore.get(context.key).serverRoots ?? []).compactMap { path -> GameSaveRoot? in
            guard let local = HiroPaths.toLocal(path, user: user, root: context.root),
                  let parts = GameSaveRules.safeParts(local) else { return nil }   // a glob or an unplaceable @game is skipped
            // A folder unless the disk has a file there (a root that does not exist yet is a folder: nothing to collect).
            var isFolder: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: GameSaveBackups.resolve(base: drive, parts: parts).path, isDirectory: &isFolder)
            return GameSaveRoot(path: local, isFile: exists && !isFolder.boolValue, source: .played)
        }
        return GameSaveRules.merge(record, server)
    }

    /// The saves under `roots` as the server would hash them; with `zip`, also written there (server paths).
    private func snapshot(_ roots: [GameSaveRoot], root: String?, zip: URL?) throws -> (hash: String, count: Int) {
        let files = GameSaveBackups.collect(roots: roots, drive: drive).files
        var items: [HiroHash.Item] = []
        let writer = try zip.map { try SaveZipWriter(url: $0) }
        for file in files {
            guard let parts = GameSaveRules.parts(file.path) else { continue }
            guard let data = try? Data(contentsOf: GameSaveBackups.resolve(base: drive, parts: parts)) else { continue }
            let path = HiroPaths.toServer(file.path, root: root)
            items.append(.init(path: path, size: Int64(data.count), sha256: HiroHash.sha256Hex(data)))
            try writer?.add(name: path, data: data)
        }
        try writer?.finish()
        return (HiroHash.content(items), items.count)
    }

    // MARK: Push

    /// Sends the game's saves up when they changed since the last sync. `since`: the session's start, to learn new roots.
    func push(_ context: HiroGameContext, since: Date?, reason: String, force: Bool = false) async -> HiroPushOutcome {
        guard let config = HiroConfig.load() else { return .notConfigured }
        let state = HiroStateStore.get(context.key)
        if let held = state.conflictVersion, !force {
            Self.log("\(context.title) (\(reason)): waiting for a choice between this device's saves and version \(held); nothing sent")
            return .heldForConflict(held)
        }
        let roots = roots(context, since: since)
        guard !roots.isEmpty else { return .nothingToSync }
        let zip = FileManager.default.temporaryDirectory.appendingPathComponent("hiro-up-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: zip) }
        let snap: (hash: String, count: Int)
        do { snap = try snapshot(roots, root: context.root, zip: zip) } catch { return .failed("zip: \(error.localizedDescription)") }
        guard snap.count > 0 else { return .nothingToSync }
        if snap.hash == state.hash && !force {
            await reportRoots(context, roots, config: config)
            return .alreadySynced
        }
        let api = HiroAPI(config: config)
        do {
            let result = try await HiroAPI.retryingUnreached(budget: 20) {
                try await api.upload(context.gameID, zip: zip, baseVersion: state.version, force: force,
                                     build: HiroMarker.build(of: context, drive: drive))
            }
            let outcome: HiroPushOutcome
            switch result {
            case .created(let info):
                HiroStateStore.update(context.key) { $0.gameID = context.gameID; $0.version = info.version; $0.hash = snap.hash; $0.conflictVersion = nil }
                outcome = .uploaded(info.version)
            case .unchanged(let info):
                HiroStateStore.update(context.key) {
                    $0.gameID = context.gameID; $0.hash = snap.hash; $0.conflictVersion = nil
                    if let info { $0.version = info.version }
                }
                outcome = .serverHadSame(info?.version)
            case .conflict(let latest):
                HiroStateStore.update(context.key) { $0.gameID = context.gameID; $0.conflictVersion = latest.version }
                outcome = .conflict(latest: latest.version)
            }
            Self.log("\(context.title) (\(reason)): \(snap.count) files, \(outcome)")
            await reportRoots(context, roots, config: config)
            return outcome
        } catch {
            Self.log("\(context.title) (\(reason)): upload failed, kept for later: \(error.localizedDescription)")
            return .failed(error.localizedDescription)
        }
    }

    /// Tells the server where this game saves, when that changed since the last time.
    private func reportRoots(_ context: HiroGameContext, _ roots: [GameSaveRoot], config: HiroConfig) async {
        let paths = Array(Set(roots.map { HiroPaths.toServer($0.path, root: context.root) })).sorted()
        guard !paths.isEmpty, HiroStateStore.get(context.key).reportedRoots != paths else { return }
        do {
            try await HiroAPI(config: config).putSavePaths(context.gameID, paths)
            HiroStateStore.update(context.key) { $0.reportedRoots = paths }
        } catch {
            Self.log("\(context.title): could not send the save folders: \(error.localizedDescription)")
        }
    }

    // MARK: Pull

    /// Before a game starts: brings the server's saves down when they are newer and this device's did not change since
    /// the last sync; says when both changed.
    /// `anyBuild`: the player already agreed to take saves another game build wrote.
    func pull(_ context: HiroGameContext, anyBuild: Bool = false) async -> HiroPullOutcome {
        guard let config = HiroConfig.load() else { return .go("not configured") }
        let api = HiroAPI(config: config)
        let latest: HiroSaveInfo?
        // Up to 25 s while the tailnet comes up on demand; the Play button shows its spinner meanwhile.
        do { latest = try await HiroAPI.retryingUnreached(budget: 25) { try await api.latest(context.gameID, timeout: 8) } }
        catch { return .offline(error.localizedDescription) }
        guard let latest else { return .go("the server has no saves yet") }
        let state = HiroStateStore.get(context.key)
        if latest.version == state.version && state.conflictVersion == nil { return .go("already at version \(latest.version)") }
        let local = (try? snapshot(roots(context, since: nil), root: context.root, zip: nil)) ?? (hash: "", count: 0)
        if local.count > 0, let server = latest.contentHash, server == local.hash {
            HiroStateStore.update(context.key) { $0.gameID = context.gameID; $0.version = latest.version; $0.hash = local.hash; $0.conflictVersion = nil }
            return .go("this device already has version \(latest.version)")
        }
        let localUnchanged = local.count == 0 || (state.hash != nil && local.hash == state.hash)
        if localUnchanged && state.conflictVersion == nil {
            if !anyBuild, let theirs = latest.build, let mine = HiroMarker.build(of: context, drive: drive), theirs != mine {
                return .otherBuild(server: latest, mine: mine)
            }
            do {
                try await restore(context, latest, api: api)
                return .go("version \(latest.version) brought down")
            } catch {
                return .offline("下载存档失败：\(error.localizedDescription)")
            }
        }
        return .conflict(local: describeLocal(context), server: latest)
    }

    /// The player chose the server's saves: this device's are kept as a "Before restore" backup first.
    func takeServer(_ context: HiroGameContext) async -> String? {
        guard let config = HiroConfig.load() else { return HiroError.notConfigured.localizedDescription }
        let api = HiroAPI(config: config)
        do {
            guard let latest = try await api.latest(context.gameID) else { return "服务器上没有这个游戏的存档。" }
            try await restore(context, latest, api: api)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// The player chose this device's saves: they replace the server's newest (the server keeps its history).
    func keepLocal(_ context: HiroGameContext) async -> String? {
        let outcome = await push(context, since: nil, reason: "kept this device's saves", force: true)
        switch outcome {
        case .uploaded, .serverHadSame, .alreadySynced, .nothingToSync:
            HiroStateStore.update(context.key) { $0.conflictVersion = nil }
            return nil
        case .failed(let why): return why
        default: return "\(outcome)"
        }
    }

    private func describeLocal(_ context: HiroGameContext) -> String {
        let files = GameSaveBackups.collect(roots: roots(context, since: nil), drive: drive).files
        guard let newest = files.map(\.modified).max() else { return "这台设备没有存档" }
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return "这台设备的存档（\(files.count) 个文件，最后修改 \(formatter.string(from: Date(timeIntervalSince1970: newest)))）"
    }

    private func restore(_ context: HiroGameContext, _ latest: HiroSaveInfo, api: HiroAPI) async throws {
        let zipURL = try await api.download(context.gameID, version: latest.version)
        defer { try? FileManager.default.removeItem(at: zipURL) }
        let zip = try SaveZipReader(url: zipURL)
        let user = HiroPaths.localUser(drive: drive)
        var entries: [(local: [String], entry: SaveZipReader.Entry)] = []
        var refused = 0
        for entry in zip.entries where !entry.name.hasSuffix("/") && entry.name != GameSaveBackups.manifestName {
            guard let local = HiroPaths.toLocal(entry.name, user: user, root: context.root),
                  let parts = GameSaveRules.safeParts(local) else { refused += 1; continue }
            entries.append((parts, entry))
        }
        // What the zip holds becomes roots of the game, so the next push sends the same files.
        let users = GameSaveBackups.users(drive: drive)
        let changed = entries.map { GameSaveFile(path: $0.local.joined(separator: "/"), size: Int64($0.entry.size), modified: 0) }
        let learned = GameSaveRules.roots(changed: changed, users: users, install: context.install, source: .played)
        let before = roots(context, since: nil)
        // This device's saves first, as BCD's own restore does ("Before restore" in Save Backups).
        if !before.isEmpty {
            do {
                _ = try GameSaveBackups.backUp(title: context.title, roots: before, drive: drive, kind: .beforeRestore)
            } catch {
                Self.log("\(context.title): no Before restore backup (\(error.localizedDescription))")
            }
        }
        let fm = FileManager.default
        for item in entries {
            let destination = GameSaveBackups.resolve(base: drive, parts: item.local)
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try zip.extract(item.entry).write(to: destination, options: .atomic)
        }
        let merged = GameSaveRules.merge(GameSaveStore.record(context.key).roots, learned)
        GameSaveStore.update(context.key) { $0.roots = merged }
        let now = (try? snapshot(roots(context, since: nil), root: context.root, zip: nil))?.hash
        HiroStateStore.update(context.key) {
            $0.gameID = context.gameID; $0.version = latest.version; $0.hash = now; $0.conflictVersion = nil
        }
        Self.log("\(context.title): version \(latest.version) from \(latest.device ?? "?") restored, \(entries.count) files\(refused > 0 ? ", \(refused) refused" : "")")
    }
}
