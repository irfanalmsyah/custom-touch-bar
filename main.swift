import AppKit

// MARK: Lyrics

struct Line: Equatable { let time: Double; let text: String }

func parseLRC(_ lrc: String) -> [Line] {
    let tag = #/\[(\d+):(\d+(?:\.\d+)?)\]/#
    return lrc.split(whereSeparator: \.isNewline).flatMap { row -> [Line] in
        // Some songs also have a time for each word: <00:28.93>Ooh,
        let text = row.replacing(tag, with: "").replacing(#/<\d+:\d+(?:\.\d+)?>/#, with: "")
            .split(separator: " ").joined(separator: " ")
        return row.matches(of: tag).map { Line(time: Double($0.1)! * 60 + Double($0.2)!, text: text) }
    }.sorted { $0.time < $1.time }
}

func currentText(_ lines: [Line], at position: Double) -> String {
    let text = lines.last { $0.time <= position }?.text ?? ""
    return text.isEmpty ? "♪" : text
}

struct Track { let id, name, artist, album: String; let duration: Double; var cover = "" }

struct LRCLIBSong: Decodable { let duration: Double?; let syncedLyrics: String? }

/// Returns [] when LRCLIB has no synced lyrics. Throws when the request fails, so the caller can retry.
func fetchLyrics(_ track: Track) async throws -> [Line] {
    func get(_ path: String, _ query: [String: String]) async throws -> Data? {
        var url = URLComponents(string: "https://lrclib.net/api/\(path)")!
        url.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        // URLComponents leaves "+" as is, and servers read it as a space.
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        var request = URLRequest(url: url.url!)
        request.setValue("CustomTouchBar/1.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: return data
        case 404: return nil
        default: throw URLError(.badServerResponse)
        }
    }
    let names = ["track_name": track.name, "artist_name": track.artist]
    let exact = names.merging(["album_name": track.album, "duration": String(Int(track.duration.rounded()))]) { $1 }
    if let data = try await get("get", exact),
       let lrc = try JSONDecoder().decode(LRCLIBSong.self, from: data).syncedLyrics {
        return parseLRC(lrc)
    }
    guard let data = try await get("search", names) else { return [] }
    func gap(_ song: LRCLIBSong) -> Double { abs((song.duration ?? .infinity) - track.duration) }
    let best = try JSONDecoder().decode([LRCLIBSong].self, from: data)
        .filter { $0.syncedLyrics != nil && gap($0) <= 3 }
        .min { gap($0) < gap($1) }
    return parseLRC(best?.syncedLyrics ?? "")
}

/// Spotify's scripting has no release date, so read it from the song's public embed page.
func fetchYear(_ trackID: String) async -> String? {
    let prefix = "spotify:track:"
    guard trackID.hasPrefix(prefix),
          let url = URL(string: "https://open.spotify.com/embed/track/\(trackID.dropFirst(prefix.count))"),
          let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
    return String(decoding: data, as: UTF8.self)
        .firstMatch(of: #/"releaseDate":\{"isoString":"(\d{4})/#).map { String($0.1) }
}

// MARK: Spotify

enum Player { case stopped, denied, playing(Track, position: Double) }

let spotifyScript = NSAppleScript(source: """
    tell application id "com.spotify.client"
        if player state is not playing then return {}
        set t to current track
        set cover to ""
        try
            set cover to artwork url of t
        end try
        return {id of t, name of t, artist of t, album of t, duration of t, player position, cover}
    end tell
    """)!

func readSpotify() -> Player {
    // Without this check, the script would open Spotify.
    guard !NSRunningApplication.runningApplications(withBundleIdentifier: "com.spotify.client").isEmpty else { return .stopped }
    var error: NSDictionary?
    let r = spotifyScript.executeAndReturnError(&error)
    if let error {
        NSLog("Spotify: %@", error)
        return error[NSAppleScript.errorNumber] as? Int == -1743 ? .denied : .stopped
    }
    guard r.numberOfItems == 7 else { return .stopped }
    func text(_ i: Int) -> String { r.atIndex(i)?.stringValue ?? "" }
    let track = Track(id: text(1), name: text(2), artist: text(3), album: text(4),
                      duration: (r.atIndex(5)?.doubleValue ?? 0) / 1000, cover: text(7))
    return .playing(track, position: r.atIndex(6)?.doubleValue ?? 0)
}

// MARK: Touch Bar

/// One line of text. If it is too long, it slides to its end and back.
final class SlidingLabel: NSView {
    let label = NSTextField(labelWithString: "")
    var text: String {
        get { label.stringValue }
        set { label.stringValue = newValue; restart() }
    }

    init(frame: NSRect, font: NSFont, color: NSColor) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        label.font = font
        label.textColor = color
        label.wantsLayer = true
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() { restart() }

    func restart() {
        label.sizeToFit()
        label.setFrameOrigin(NSPoint(x: 0, y: bounds.height - label.frame.height))
        label.layer?.removeAnimation(forKey: "slide")
        let overflow = label.frame.width - bounds.width
        guard overflow > 0 else { return }
        let hold = 2.0, slide = overflow / 25 // seconds, at 25 pt per second
        let total = 2 * (hold + slide)
        let animation = CAKeyframeAnimation(keyPath: "transform.translation.x")
        animation.values = [0, 0, -overflow, -overflow, 0]
        animation.keyTimes = [0, hold, hold + slide, 2 * hold + slide, total].map { NSNumber(value: $0 / total) }
        animation.duration = total
        animation.repeatCount = .infinity
        animation.isRemovedOnCompletion = false
        label.layer?.add(animation, forKey: "slide")
    }
}

/// Cover | title over "artist – album" | lyric over progress bar. The Touch Bar is 30 pt high.
final class BarView: NSView {
    static let width: CGFloat = 1000
    let lyricX: CGFloat = 310
    var lyricWidth: CGFloat { Self.width - lyricX }
    let cover = NSImageView(frame: NSRect(x: 0, y: 0, width: 30, height: 30))
    let title = SlidingLabel(frame: NSRect(x: 38, y: 14, width: 256, height: 16),
                             font: .systemFont(ofSize: 12, weight: .semibold), color: .white)
    let detail = SlidingLabel(frame: NSRect(x: 38, y: 0, width: 256, height: 14),
                              font: .systemFont(ofSize: 10), color: .lightGray)
    let lyric = NSTextField(labelWithString: "")
    let progressTrack = NSView()
    let progressFill = NSView()

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 30))
        widthAnchor.constraint(equalToConstant: Self.width).isActive = true
        heightAnchor.constraint(equalToConstant: 30).isActive = true
        cover.imageScaling = .scaleProportionallyUpOrDown
        lyric.alignment = .center
        lyric.textColor = .white
        progressTrack.frame = NSRect(x: lyricX, y: 0, width: lyricWidth, height: 3)
        progressFill.frame = NSRect(x: lyricX, y: 0, width: 0, height: 3)
        for (view, color) in [(progressTrack, NSColor.darkGray), (progressFill, .systemGreen)] {
            view.wantsLayer = true
            view.layer?.backgroundColor = color.cgColor
            view.layer?.cornerRadius = 1.5
        }
        lyric.lineBreakMode = .byTruncatingTail
        for view in [cover, title, detail, lyric, progressTrack, progressFill] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError() }

    func setTrack(_ track: Track?) {
        cover.image = nil
        title.text = track?.name ?? ""
        detail.text = [track?.artist, track?.album].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " – ")
        setProgress(0)
    }

    func setProgress(_ fraction: Double) {
        progressFill.frame.size.width = lyricWidth * min(max(fraction, 0), 1)
    }

    func setLyric(_ text: String) {
        guard text != lyric.stringValue else { return }
        let size = stride(from: 18.0, to: 11.0, by: -1.0).first {
            (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: $0)]).width < lyricWidth - 8
        } ?? 11
        lyric.font = .systemFont(ofSize: size)
        lyric.stringValue = text
        let height = lyric.intrinsicContentSize.height
        lyric.frame = NSRect(x: lyricX, y: 4 + (26 - height) / 2, width: lyricWidth, height: height)
    }
}

final class App: NSObject, NSApplicationDelegate, NSTouchBarDelegate {
    let itemID = NSTouchBarItem.Identifier("local.customtouchbar.line")
    let view = BarView()
    let bar = NSTouchBar()
    var shown = false
    var track: Track?
    var lines: [Line]?
    var cache: [String: [Line]] = [:]
    var position = 0.0
    var readAt = Date()

    func applicationDidFinishLaunching(_: Notification) {
        bar.delegate = self
        bar.defaultItemIdentifiers = [itemID]
        // Private call: hide the close button beside the lyrics.
        if let lib = dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation", RTLD_NOW),
           let f = dlsym(lib, "DFRSystemModalShowsCloseBoxWhenFrontMost") {
            unsafeBitCast(f, to: (@convention(c) (Bool) -> Void).self)(false)
        }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in self.poll() }
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in self.draw() }
        poll()
    }

    func touchBar(_: NSTouchBar, makeItemForIdentifier id: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        let item = NSCustomTouchBarItem(identifier: id)
        item.view = view
        return item
    }

    func poll() {
        switch readSpotify() {
        case .stopped:
            track = nil
            show(false)
        case .denied:
            track = nil
            view.setTrack(nil)
            view.setLyric("Allow Custom Touch Bar in System Settings > Privacy & Security > Automation")
            show(true)
        case .playing(let new, let pos):
            position = pos
            readAt = Date()
            if new.id != track?.id {
                track = new
                view.setTrack(new)
                loadCover(new)
                loadYear(new)
                lines = cache[new.id]
                if lines == nil { load(new) }
            }
            draw()
            show(true)
        }
    }

    func load(_ wanted: Track) {
        Task { @MainActor in
            while track?.id == wanted.id {
                do {
                    let found = try await fetchLyrics(wanted)
                    NSLog("%@ - %@: %d lines", wanted.artist, wanted.name, found.count)
                    cache[wanted.id] = found
                    if track?.id == wanted.id { lines = found }
                    return
                } catch {
                    NSLog("LRCLIB: %@", error.localizedDescription)
                    try? await Task.sleep(for: .seconds(10))
                }
            }
        }
    }

    func loadCover(_ wanted: Track) {
        guard let url = URL(string: wanted.cover), url.scheme == "https" else { return }
        Task { @MainActor in
            guard let (data, _) = try? await URLSession.shared.data(from: url), track?.id == wanted.id else { return }
            view.cover.image = NSImage(data: data)
        }
    }

    func loadYear(_ wanted: Track) {
        Task { @MainActor in
            guard let year = await fetchYear(wanted.id), track?.id == wanted.id else { return }
            view.detail.text += " (\(year))"
        }
    }

    func draw() {
        guard let track else { return }
        let now = position + Date().timeIntervalSince(readAt)
        view.setProgress(track.duration > 0 ? now / track.duration : 0)
        guard let lines else { return view.setLyric("♪") }
        guard !lines.isEmpty else { return view.setLyric("No timed lyrics") }
        // Timing knob: defaults write local.customtouchbar offset -float 0.3 (positive = earlier)
        view.setLyric(currentText(lines, at: now + UserDefaults.standard.double(forKey: "offset")))
    }

    func show(_ on: Bool) {
        if on {
            if shown && bar.isVisible { return }
            NSLog("present (visible: %d)", bar.isVisible ? 1 : 0)
            // Private call: keep the bar up while other apps are in front. Placement 1 = full width.
            let sel = NSSelectorFromString("presentSystemModalTouchBar:placement:systemTrayItemIdentifier:")
            guard let m = class_getClassMethod(NSTouchBar.self, sel) else { return NSLog("no system modal Touch Bar call") }
            typealias Present = @convention(c) (AnyClass, Selector, NSTouchBar, Int64, NSString?) -> Void
            unsafeBitCast(method_getImplementation(m), to: Present.self)(NSTouchBar.self, sel, bar, 1, nil)
        } else if shown {
            let sel = NSSelectorFromString("dismissSystemModalTouchBar:")
            if NSTouchBar.responds(to: sel) { _ = (NSTouchBar.self as AnyObject).perform(sel, with: bar) }
        }
        shown = on
    }
}

// MARK: Start

if CommandLine.arguments.contains("--test") {
    let l = parseLRC("[ar:X]\n[00:10.50]one\n[01:02.00]\n[00:20.00][01:30.00] twice\r\n")
    precondition(l == [Line(time: 10.5, text: "one"), Line(time: 20, text: "twice"), Line(time: 62, text: ""), Line(time: 90, text: "twice")])
    precondition(parseLRC("[00:01.00] <00:01.00>Ooh, <00:01.50><00:01.60>right <00:02.00> now<00:02.50>") == [Line(time: 1, text: "Ooh, right now")])
    precondition(currentText(l, at: 0) == "♪")
    precondition(currentText(l, at: 19.9) == "one")
    precondition(currentText(l, at: 70) == "♪")
    precondition(currentText(l, at: 999) == "twice")
    let live = try await fetchLyrics(Track(id: "", name: "Yellow", artist: "Coldplay", album: "Parachutes", duration: 267))
    precondition(live.count > 10, "LRCLIB returned no lyrics")
    let none = try await fetchLyrics(Track(id: "", name: "zzqx no such song", artist: "zzqx", album: "zzqx", duration: 100))
    precondition(none.isEmpty)
    let year = await fetchYear("spotify:track:3AJwUDP919kvQ9QcozQPxg")
    precondition(year == "2000", "wrong year: \(year ?? "none")")
    let localYear = await fetchYear("spotify:local:a:b:c:1")
    precondition(localYear == nil)
    print("ok, live lines: \(live.count)")
    exit(0)
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
