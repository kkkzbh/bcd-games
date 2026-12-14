# Hiro save sync (fork of BCD)

Not part of the official BCD. Based on BCD by thebcd69 (https://github.com/thebcd69/bcd-games), GPL-3.0-only with the
terms in `LICENSE-BCD.md`. All Hiro code is in `app/Madeira/Hiro/`; BCD's own files change by one line per hook, each
marked `Hiro fork (2026-12-13)`.

## Setting it up on the phone

Open this link on the iPhone (Safari, Notes, a QR code):

    bcd://hiro?server=https://km6.tailc5664b.ts.net:7480&token=<token>&device=iphone&interval=3

or edit `Files › BCD › Hiro › config.json`:

```json
{ "server": "https://km6.tailc5664b.ts.net:7480", "token": "...", "device": "iphone", "intervalMinutes": 3 }
```

`/api/v1` is added to `server`. Use HTTPS with the server's Tailscale name: hirod serves the certificate
`tailscale cert` issues for it (Let's Encrypt, renewed daily by `hiro-cert.timer`). Plain HTTP does not work on iOS 27,
not even to a Tailscale `100.x` address: ATS refuses it despite `NSAllowsLocalNetworking`, which covers only
single-label and `.local` names. The phone must be on the tailnet (here: Shadowrocket's Tailscale, connected, with
rules sending `100.64.0.0/10` and `tailc5664b.ts.net` to it).

## Installing games from the Hiro library

Add Game › **从 Hiro 库安装** (shown once BCD is connected) lists the server's local games. Install puts a game in
`drive_c/Games/<id>/` and adds it to the library. Every file is checked against its SHA-256; an interrupted install
resumes (files in place are recognised by hash); an update fetches only changed files and removes only files the
previous build installed, never files the game wrote. The download keeps going in the background for as long as
`background-download` allows. The folder gets `.hiro-install.json`, the same marker the Linux client writes:

```json
{ "game_id": "yb1", "build": "13d08008ad2b11e5", "exe": "Game.exe", "files": ["..."], "installed_at": "..." }
```

`build` names the library copy's exact files. Every save version records the build that wrote it; before Play, saves
from a different build are not taken without asking (take them / keep this device's / cancel).

## Which games

- Installed by Hiro: the install marker (`drive_c/Games/<folder>/.hiro-install.json`) names the game. A folder's
  name is never taken for an id.
- Not installed by Hiro, when the library has a game with the same program file name: the first Play asks which Hiro
  game it is (or not to sync it) and remembers the answer.
- Steam games: never (Steam Cloud syncs them). The Windows desktop: never.

## When saves move

| When | What |
|---|---|
| Play | `GET saves/latest`. Same version as last sync: start. Newer, and this device unchanged since last sync: download, back up this device's saves ("Before restore" in Save Backups), restore, start. Both changed: ask. Server unreachable: ask (start anyway / cancel). |
| Every 3 minutes while a game runs | scan, push if the content hash changed |
| BCD goes to the background | push inside a UIKit background task (about 30 s); a swipe-away always comes after this |
| Game closes normally | push; the session is closed when the server has it |
| Game ends in a Windows error | not pushed (same rule as BCD's own automatic backup) |
| BCD starts / comes back | every session still marked open is pushed (swiped away, killed, or offline last time) |

A push sends `base_version` = the version last synced. If the server has a newer one, it keeps ours as a conflict copy
and answers 409; this device then stops pushing that game until the player picks a side (alert after the session, or at
the next Play).

## What is stored

- `Documents/Hiro/config.json`: the server.
- `Application Support/hiro-sync.json`: per game (BCD's key, the program's Windows path in lower case): Hiro id, version
  and content hash at the last sync, conflict, open session, roots sent.
- Save roots are BCD's own (`game-saves.json`, `GameSaveStore`): Hiro adds what a session changed and what a downloaded
  zip holds, exactly as BCD's "Find where it saves" learns them, and sends them with `PUT /games/{id}/save-paths`.

## Paths

Zip entries and roots are relative to drive_c with `users/<name>/` written as `users/@user/` (Public is left alone). On
restore `@user` becomes BCD's own Windows user (the first folder under drive_c/users that is not Public).
`@game/...` is the game's own folder: drive_c/Games/<id> for a game Hiro installed, else the folder BCD takes as the
game's (`GameSaveAuto.installFolder`). Server save paths with a glob (`* ? [`) are skipped, as is `@game/` when the game
has no folder of its own.

## Hooks

| File | Where | Line |
|---|---|---|
| Library.swift | LibraryModel.init | `HiroSync.appStarted()` |
| Library.swift | LibraryModel.begin | `HiroSync.sessionBegan(entry, started: launchStarted)` |
| Library.swift | LibraryModel.finish | `HiroSync.sessionEnded(activeEntry, started: launchStarted)` |
| ContentView.swift | launchLibraryEntry | `if HiroSync.holdPlayForSaves(...) { return }` |
| SavesAndShortcuts.swift | ShortcutRouter.handle | `if HiroSync.handle(url) { return }` |
| Info.plist | NSAppTransportSecurity | `NSAllowsLocalNetworking` |
| project.pbxproj | Madeira target | the two files |

## Not done yet

- Not compiled: written without a Mac. The first build will show whatever the compiler does not accept.
- No settings screen (link or config.json only), no Hiro store page yet.
