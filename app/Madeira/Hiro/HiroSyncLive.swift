// SPDX-License-Identifier: GPL-3.0-only
// Copyright 2026 kkkzbh (Hiro)
//
// Hiro save sync, the part that meets BCD: the hooks BCD's own code calls (one line each, marked "Hiro fork"), the
// timers and app-state observers, and the alerts. The work itself is HiroSyncCore.swift. Not BCD Material and not
// part of the official BCD; written for kkkzbh's fork of BCD (https://github.com/thebcd69/bcd-games).
//
// When saves go up. A game and Wine run inside BCD's own process, so a swipe in the app switcher ends both at once and
// BCD's backup on close (GameSaveAuto.sessionEnded) never runs. Three layers cover that:
//   1. BCD goes to the background (always before a swipe-away): a background task (about 30 s) pushes the saves.
//   2. While a game runs: every few minutes (HiroConfig.intervalMinutes) the saves are checked and pushed when changed.
//   3. A session that never came back: the next start of BCD pushes what it saved (HiroGameState.open).
// What all three miss (saved, swiped away at once, BCD not opened again for days) stays on the phone, still marked as
// open, and goes up at the next start. The server's base_version check means no device overwrites newer saves unseen.
//
// When saves come down: before Play (HiroSync.holdPlayForSaves, beside AutoTune's hold in ContentView).
//
// Hooks in BCD's code:
//   Library.swift  LibraryModel.init        HiroSync.appStarted()
//   Library.swift  LibraryModel.begin       HiroSync.sessionBegan(entry, started: launchStarted)
//   Library.swift  LibraryModel.finish      HiroSync.sessionEnded(activeEntry, started: launchStarted)
//   ContentView.swift launchLibraryEntry    if HiroSync.holdPlayForSaves(entry, spinner:, then:) { return }
//   SavesAndShortcuts.swift ShortcutRouter  if HiroSync.handle(url) { return }      (bcd://hiro?server=...&token=...)

import Foundation
import UIKit

enum HiroSync {
    // Main thread only.
    nonisolated(unsafe) private static var active: (context: HiroGameContext, started: Date)?
    nonisolated(unsafe) private static var timer: Timer?
    nonisolated(unsafe) private static var timerBusy = false
    nonisolated(unsafe) private static var observers: [NSObjectProtocol] = []
    nonisolated(unsafe) private static var bypass: UUID?
    nonisolated(unsafe) private static var holding = Set<UUID>()
    nonisolated(unsafe) private static var lastCatchUp: Date?

    private static func log(_ line: String) { LogStore.shared.log("[hiro] " + line) }

    /// Which Hiro game a library game is, or nil when Hiro has nothing to do with it (not set up, the Windows
    /// desktop, a Steam game).
    private static func identity(_ entry: LibraryEntry) -> HiroCatalog.Identity? {
        guard HiroConfig.load() != nil, entry.desktop != true, entry.steamAppID == nil else { return nil }
        return HiroCatalog.identity(key: GameSaveAuto.key(entry), relativePath: entry.relativePath, drive: LibraryModel.drive)
    }

    /// The Hiro side of a library game: one Hiro installed, or one the player linked to a Hiro game.
    private static func context(_ entry: LibraryEntry) -> HiroGameContext? {
        let install = { MainActor.assumeIsolated { GameSaveAuto.installFolder(entry) } }
        switch identity(entry) {
        case .installed(let id, let root)?:
            // @game/ on the server: drive_c/Games/<folder> of the install.
            return HiroGameContext(key: GameSaveAuto.key(entry), gameID: id, title: entry.title, install: install(), root: root)
        case .linked(let id)?:
            // @game/: the game's own folder.
            let folder = install()
            return HiroGameContext(key: GameSaveAuto.key(entry), gameID: id, title: entry.title, install: folder, root: folder)
        case .unknown?, nil:
            return nil
        }
    }

    /// A game Hiro did not install whose program the server's library has: the player says once which Hiro game it
    /// is, or that it is not synced. Then Play goes on (`then`, or the save pull of the game just linked).
    private static func askWhichGame(_ entry: LibraryEntry, _ candidates: [HiroGame], spinner: @escaping (Bool) -> Void,
                                     then: @escaping () -> Void) {
        let key = GameSaveAuto.key(entry)
        var actions: [(String, UIAlertAction.Style, () -> Void)] = candidates.map { game in
            (game.title == game.id ? game.id : "\(game.title)（\(game.id)）", UIAlertAction.Style.default, {
                HiroCatalog.link(key: key, to: game)
                log("\(entry.title): linked to the Hiro game \(game.id)")
                if !holdPlayForSaves(entry, spinner: spinner, then: then) { then() }
            })
        }
        actions.append(("不同步这个游戏", .destructive, {
            HiroCatalog.link(key: key, to: nil)
            log("\(entry.title): not synced with Hiro (the player's choice)")
            bypass = entry.id
            then()
        }))
        actions.append(("取消", .cancel, {}))
        alert("这个游戏是 Hiro 库里的哪一个？",
              "「\(entry.title)」不是从 Hiro 安装的，但 Hiro 库里有同名启动程序的游戏。选它对应的游戏后，开始前会先拉取存档，结束后上传；只问这一次。",
              actions)
    }

    // MARK: Hooks

    /// LibraryModel.init: the observers, the server's game list, and the catch-up of sessions that never came back.
    static func appStarted() {
        GameSaveBackups.log = { LogStore.shared.log($0) }
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            wentToBackground()
        })
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            becameActive()
        })
        guard HiroConfig.load() != nil else { return }
        log("set up for \(HiroConfig.load()?.server ?? "?")")
        catchUp()
    }

    /// LibraryModel.begin: the session is marked open (layer 3) and the periodic check starts (layer 2).
    static func sessionBegan(_ entry: LibraryEntry, started: Date) {
        guard let context = context(entry) else { return }
        active = (context, started)
        HiroStateStore.update(context.key) { state in
            state.gameID = context.gameID
            // An earlier session of this game that never came back and was not pushed yet: keep its start, so the
            // next scan still covers what it changed.
            let start = min(state.open?.started ?? started.timeIntervalSince1970, started.timeIntervalSince1970)
            state.open = HiroOpenSession(context: context, started: start)
        }
        startTimer()
        log("\(context.title): session open")
    }

    /// LibraryModel.finish: the saves go up, then the session is closed. A session that ended in a Windows error is
    /// not pushed, as BCD's own backup does not back it up: the saves it left may be half written.
    static func sessionEnded(_ entry: LibraryEntry?, started: Date) {
        stopTimer()
        guard let entry, let current = active, current.context.key == GameSaveAuto.key(entry) else { return }
        active = nil
        let context = current.context
        var status: UInt32 = 0
        if wine_crash_exit_status(&status) != 0 {
            log("\(context.title): the game ended with an error; its saves are not sent (they may be half written)")
            HiroStateStore.update(context.key) { $0.open = nil }
            return
        }
        let since = Date(timeIntervalSince1970: HiroStateStore.get(context.key).open?.started ?? started.timeIntervalSince1970)
        background("Hiro: saves after a session") { done in
            Task.detached(priority: .userInitiated) {
                let outcome = await HiroSyncWorker.shared.push(context, since: since, reason: "game closed")
                await MainActor.run {
                    if outcome.settled { HiroStateStore.update(context.key) { $0.open = nil } }
                    if case .conflict = outcome { askAboutConflict(context, then: nil) }
                    done()
                }
            }
        }
    }

    /// ContentView.launchLibraryEntry, before the game starts: the server's newer saves come down first. Returns true
    /// when the start waits (it comes back through `then`), false to go on now.
    static func holdPlayForSaves(_ entry: LibraryEntry, spinner: @escaping (Bool) -> Void, then: @escaping () -> Void) -> Bool {
        if bypass == entry.id { bypass = nil; return false }
        guard let context = context(entry) else {
            guard case .unknown(let candidates)? = identity(entry), !candidates.isEmpty else { return false }
            askWhichGame(entry, candidates, spinner: spinner, then: then)
            return true
        }
        if holding.contains(entry.id) { return true }   // a second Play while the first one waits
        holding.insert(entry.id)
        spinner(true)
        let go = {
            holding.remove(entry.id)
            spinner(false)
            bypass = entry.id
            then()
        }
        let stop = {
            holding.remove(entry.id)
            spinner(false)
        }
        Task.detached(priority: .userInitiated) {
            let outcome = await HiroSyncWorker.shared.pull(context)
            await MainActor.run {
                switch outcome {
                case .go(let why):
                    log("\(context.title): before Play, \(why)")
                    go()
                case .offline(let why):
                    log("\(context.title): before Play, the server could not be asked: \(why)")
                    alert("连不上 Hiro",
                          "\(why)\n\n现在开始的话，玩的是这台设备上的存档。如果别的设备有更新的存档，下次同步时会让你选择保留哪一份，不会悄悄覆盖。",
                          [("仍然开始", .default, go), ("取消", .cancel, stop)])
                case .conflict:
                    askAboutConflict(context, then: go, cancelled: stop)
                case .otherBuild(let server, let mine):
                    log("\(context.title): before Play, version \(server.version) comes from build \(server.build ?? "?"), this device has \(mine)")
                    alert("存档来自另一个游戏版本",
                          "服务器上的存档 v\(server.version)（\(server.device ?? "另一台设备")）是用另一个版本的游戏写的，这台设备的游戏版本不同，可能读不了它。\n\n仍然拉取的话，这台设备的存档会先备份；服务器上的每个版本也都保留着。",
                          [("仍然拉取", .default, {
                              Task.detached(priority: .userInitiated) {
                                  let again = await HiroSyncWorker.shared.pull(context, anyBuild: true)
                                  await MainActor.run {
                                      switch again {
                                      case .offline(let why):
                                          alert("拉取存档失败", why, [("仍然开始", .default, go), ("取消", .cancel, stop)])
                                      case .conflict:
                                          askAboutConflict(context, then: go, cancelled: stop)
                                      case .go, .otherBuild:
                                          go()
                                      }
                                  }
                              }
                          }),
                           ("用这台设备的存档", .default, go),
                           ("取消", .cancel, stop)])
                }
            }
        }
        return true
    }

    /// bcd://hiro?server=http://100.119.38.105:7480&token=...&device=iphone&interval=3 sets up the server.
    static func handle(_ url: URL) -> Bool {
        guard ["bcd", "madeira"].contains(url.scheme?.lowercased() ?? ""), url.host?.lowercased() == "hiro" else { return false }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard let server = value("server"), !server.isEmpty else { return true }
        var config = HiroConfig.load() ?? HiroConfig(server: server, token: "")
        config.server = server
        if let token = value("token") { config.token = token }
        if let device = value("device"), !device.isEmpty { config.device = device }
        if let interval = value("interval").flatMap(Double.init) { config.intervalMinutes = max(0, interval) }
        let saved = (try? config.save()) != nil
        DispatchQueue.main.async {
            log(saved ? "server set to \(config.server) as \(config.device)" : "the settings could not be saved")
            alert(saved ? "已连接 Hiro" : "Hiro 设置没有保存",
                  saved ? "服务器：\(config.server)\n设备名：\(config.device)\n设置文件在 Files › BCD › Hiro › config.json。" : "写入 Documents/Hiro/config.json 失败。",
                  [("好", .default, {})])
            if saved { catchUp(force: true) }
        }
        return true
    }

    // MARK: The three layers

    /// Layer 1: BCD is leaving the screen (a swipe-away always comes after this). The saves go up in the time iOS gives.
    private static func wentToBackground() {
        guard let current = active else { return }
        let since = Date(timeIntervalSince1970: HiroStateStore.get(current.context.key).open?.started ?? current.started.timeIntervalSince1970)
        background("Hiro: saves before the background") { done in
            Task.detached(priority: .userInitiated) {
                _ = await HiroSyncWorker.shared.push(current.context, since: since, reason: "went to background")
                await MainActor.run { done() }
            }
        }
    }

    /// Layer 2: while a game runs.
    private static func startTimer() {
        stopTimer()
        let minutes = HiroConfig.load()?.intervalMinutes ?? 0
        guard minutes > 0 else { return }
        timer = Timer.scheduledTimer(withTimeInterval: minutes * 60, repeats: true) { _ in
            guard let current = active, !timerBusy else { return }
            timerBusy = true
            let since = Date(timeIntervalSince1970: HiroStateStore.get(current.context.key).open?.started ?? current.started.timeIntervalSince1970)
            Task.detached(priority: .utility) {
                _ = await HiroSyncWorker.shared.push(current.context, since: since, reason: "periodic")
                await MainActor.run { timerBusy = false }
            }
        }
    }

    private static func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    /// Layer 3: sessions still marked open (never came back, or their push failed) are pushed now. Not while a game
    /// runs; at most once a minute unless forced.
    private static func catchUp(force: Bool = false) {
        guard active == nil, HiroConfig.load() != nil else { return }
        if !force, let last = lastCatchUp, Date().timeIntervalSince(last) < 60 { return }
        lastCatchUp = Date()
        let open = HiroStateStore.all().compactMap { $0.value.open }
        background("Hiro: catch-up") { done in
            Task.detached(priority: .utility) {
                await HiroSyncWorker.shared.refreshCatalog()
                var conflicts: [HiroGameContext] = []
                for session in open {
                    let outcome = await HiroSyncWorker.shared.push(session.context, since: Date(timeIntervalSince1970: session.started),
                                                                   reason: "catch-up of a session that did not end")
                    if outcome.settled { HiroStateStore.update(session.context.key) { $0.open = nil } }
                    if case .conflict = outcome { conflicts.append(session.context) }
                }
                let firstConflict = conflicts.first
                await MainActor.run {
                    if let first = firstConflict, active == nil { askAboutConflict(first, then: nil) }
                    done()
                }
            }
        }
    }

    private static func becameActive() {
        catchUp()
    }

    // MARK: Conflicts

    /// Both this device and the server changed since the last sync: the player picks. `then`: what to do after a
    /// choice (start the game); `cancelled`: after Cancel.
    private static func askAboutConflict(_ context: HiroGameContext, then: (() -> Void)?, cancelled: (() -> Void)? = nil) {
        Task.detached(priority: .userInitiated) {
            var fetched: HiroSaveInfo?
            if let config = HiroConfig.load() { fetched = (try? await HiroAPI(config: config).latest(context.gameID)) ?? nil }
            let latest = fetched
            await MainActor.run {
                let server = latest.map { "\($0.device ?? "另一台设备") 在 \(when($0.createdAt)) 上传的版本 \($0.version)" } ?? "服务器上的另一份存档"
                let message = "Hiro 上有 \(server)，而这台设备的存档在上次同步后也改过。\n\n"
                    + "选“用服务器的”：先把这台设备的存档备份到 Save Backups，再换成服务器的。\n"
                    + "选“用这台设备的”：上传为最新版本，服务器仍保留旧版本。"
                let useServer: () -> Void = {
                    resolve(context, "server", then: then) { await HiroSyncWorker.shared.takeServer(context) }
                }
                let useLocal: () -> Void = {
                    resolve(context, "this device", then: then) { await HiroSyncWorker.shared.keepLocal(context) }
                }
                alert("\(context.title) 的存档有冲突", message,
                      [("用服务器的", .default, useServer), ("用这台设备的", .default, useLocal),
                       (then == nil ? "以后再说" : "取消", .cancel, { cancelled?() })])
            }
        }
    }

    private static func resolve(_ context: HiroGameContext, _ choice: String, then: (() -> Void)?, _ work: @escaping () async -> String?) {
        Task.detached(priority: .userInitiated) {
            let failure = await work()
            await MainActor.run {
                if let failure {
                    log("\(context.title): keeping \(choice)'s saves failed: \(failure)")
                    alert("没有处理好", failure, [("好", .default, {})])
                } else {
                    log("\(context.title): the player kept \(choice)'s saves")
                    then?()
                }
            }
        }
    }

    // MARK: Helpers

    private static func when(_ iso: String?) -> String {
        guard let iso else { return "某个时间" }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = parser.date(from: iso) ?? { parser.formatOptions = [.withInternetDateTime]; return parser.date(from: iso) }()
        guard let date else { return iso }
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    /// Runs `work` inside a UIKit background task, so it can finish after BCD leaves the screen. `work` calls `done`.
    private static func background(_ name: String, _ work: (@escaping () -> Void) -> Void) {
        var id = UIBackgroundTaskIdentifier.invalid
        var finished = false
        let done = {
            guard !finished else { return }
            finished = true
            if id != .invalid { UIApplication.shared.endBackgroundTask(id); id = .invalid }
        }
        id = UIApplication.shared.beginBackgroundTask(withName: name) {
            log("\(name): iOS ended the background time first; what was not sent goes at the next start")
            done()
        }
        work(done)
    }

    private static func alert(_ title: String, _ message: String, _ actions: [(String, UIAlertAction.Style, () -> Void)]) {
        let scenes = UIApplication.shared.bcdAppScenes
        var top = (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.keyWindow?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        guard let top else {
            log("no window to ask in: \(title)")
            actions.first { $0.1 == .cancel }?.2()
            return
        }
        let controller = UIAlertController(title: title, message: message, preferredStyle: .alert)
        for (label, style, action) in actions {
            controller.addAction(UIAlertAction(title: label, style: style) { _ in action() })
        }
        top.present(controller, animated: true)
    }
}
