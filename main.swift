import AppKit

// MARK: Lyrics

struct Line: Equatable { let time: Double; let text: String }

func parseLRC(_ lrc: String) -> [Line] {
    let tag = #/\[(\d+):(\d+(?:\.\d+)?)\]/#
    let lines = lrc.split(whereSeparator: \.isNewline).flatMap { row -> [Line] in
        // Some songs also have a time for each word: <00:28.93>Ooh,
        let text = row.replacing(tag, with: "").replacing(#/<\d+:\d+(?:\.\d+)?>/#, with: "")
            .split(separator: " ").joined(separator: " ")
        return row.matches(of: tag).map { Line(time: Double($0.1)! * 60 + Double($0.2)!, text: text) }
    }.sorted { $0.time < $1.time }
    // Skip pauses under 5 s, so the neighbors of a line are lyrics and not "♪".
    return lines.enumerated().filter { i, line in
        !line.text.isEmpty || i + 1 == lines.count || lines[i + 1].time - line.time >= 5
    }.map(\.element)
}

/// The texts to show in order. The first "♪" is for the time before the first line.
func stripTexts(_ lines: [Line]) -> [String] {
    ["♪"] + lines.map { $0.text.isEmpty ? "♪" : $0.text }
}

/// Index into stripTexts.
func currentIndex(_ lines: [Line], at position: Double) -> Int {
    (lines.lastIndex { $0.time <= position } ?? -1) + 1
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

// MARK: Album color

let progressTrackColor = NSColor(srgbRed: 0.25, green: 0.25, blue: 0.25, alpha: 1)
let neutralColor = NSColor(srgbRed: 0.85, green: 0.85, blue: 0.85, alpha: 1)

/// WCAG contrast ratio, from 1 to 21. Both colors must be sRGB.
func contrast(_ a: NSColor, _ b: NSColor) -> Double {
    func luminance(_ c: NSColor) -> Double {
        let v = [c.redComponent, c.greenComponent, c.blueComponent].map { x in
            x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * v[0] + 0.7152 * v[1] + 0.0722 * v[2]
    }
    let l = [luminance(a), luminance(b)].sorted()
    return (l[1] + 0.05) / (l[0] + 0.05)
}

/// Keeps the hue. Makes the color brighter, then paler, until it has 3:1 contrast with the unfilled bar.
func readable(_ color: NSColor) -> NSColor {
    var brightness = color.brightnessComponent, saturation = color.saturationComponent
    while true {
        // NSColor(hue:...) uses another color space, so convert it.
        let c = NSColor(colorSpace: .sRGB, hue: color.hueComponent, saturation: saturation, brightness: brightness, alpha: 1)
        if contrast(c, progressTrackColor) >= 3 { return c }
        if brightness < 1 { brightness = min(brightness + 0.05, 1) } else { saturation = max(saturation - 0.05, 0) }
    }
}

/// The strongest hue in the cover, or a neutral color for a gray cover.
func albumColor(_ cover: NSImage) -> NSColor {
    let n = 32
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8, samplesPerPixel: 4,
                                        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: n * 4, bitsPerPixel: 32),
          let data = bitmap.bitmapData else { return neutralColor }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    cover.draw(in: NSRect(x: 0, y: 0, width: n, height: n))
    NSGraphicsContext.restoreGraphicsState()

    // Add up the pixels in 12 hue groups. Vivid pixels count more.
    var groups = Array(repeating: (weight: 0.0, r: 0.0, g: 0.0, b: 0.0), count: 12)
    for i in 0..<n * n {
        let (r, g, b) = (Double(data[i * 4]) / 255, Double(data[i * 4 + 1]) / 255, Double(data[i * 4 + 2]) / 255)
        let weight = max(r, g, b) - min(r, g, b)
        guard weight > 0.15 else { continue }
        let group = Int(NSColor(srgbRed: r, green: g, blue: b, alpha: 1).hueComponent * 12) % 12
        groups[group].weight += weight
        groups[group].r += r * weight
        groups[group].g += g * weight
        groups[group].b += b * weight
    }
    let best = groups.max { $0.weight < $1.weight }!
    guard best.weight > 0.01 * Double(n * n) else { return neutralColor }
    return readable(NSColor(srgbRed: best.r / best.weight, green: best.g / best.weight, blue: best.b / best.weight, alpha: 1))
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

/// Previous, current and next line in a row. The row slides when the current line changes.
final class LyricStrip: NSView {
    let gap: CGFloat = 28
    let sideScale: CGFloat = 0.65
    let sideOpacity: Float = 0.45
    let slideTime = 0.4
    var texts: [String] = []
    var index = 0
    var shown: [Int: CATextLayer] = [:]

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        // Fade the outer lines at both edges. This also clips them.
        let fade = CAGradientLayer()
        fade.frame = bounds
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        fade.colors = [NSColor.clear, .black, .black, .clear].map(\.cgColor)
        fade.locations = [0, 0.04, 0.96, 1]
        layer?.mask = fade
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ newTexts: [String], _ newIndex: Int) {
        let sameSong = newTexts == texts
        if sameSong && newIndex == index && !shown.isEmpty { return }
        // Slide only to a neighbor. A new song or a seek changes at once.
        let slides = sameSong && abs(newIndex - index) == 1
        let forward = newIndex > index
        if !slides {
            shown.values.forEach { $0.removeFromSuperlayer() }
            shown = [:]
        }
        texts = newTexts
        index = newIndex
        let wanted = (index - 1...index + 1).filter(texts.indices.contains)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for i in wanted where shown[i] == nil {
            let line = makeLine(texts[i])
            let outside = line.bounds.width * sideScale / 2
            place(line, x: forward ? bounds.width + outside : -outside, scale: sideScale, opacity: 0)
            layer?.addSublayer(line)
            shown[i] = line
        }
        CATransaction.commit()
        CATransaction.flush() // The new lines need a start position on screen before they can slide.

        let leaving = shown.filter { !wanted.contains($0.key) }
        leaving.keys.forEach { shown[$0] = nil }
        CATransaction.begin()
        CATransaction.setDisableActions(!slides)
        CATransaction.setAnimationDuration(slideTime)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        CATransaction.setCompletionBlock { leaving.values.forEach { $0.removeFromSuperlayer() } }
        let half = (shown[index]?.bounds.width ?? 0) / 2
        for (i, line) in shown {
            let distance = half + gap + line.bounds.width * sideScale / 2
            place(line, x: bounds.midX + distance * CGFloat(i - index),
                  scale: i == index ? 1 : sideScale, opacity: i == index ? 1 : sideOpacity)
        }
        for line in leaving.values {
            let outside = line.bounds.width * sideScale / 2
            place(line, x: forward ? -outside : bounds.width + outside, scale: sideScale, opacity: 0)
        }
        CATransaction.commit()
    }

    func place(_ line: CATextLayer, x: CGFloat, scale: CGFloat, opacity: Float) {
        line.position = CGPoint(x: x, y: bounds.midY)
        line.transform = CATransform3DMakeScale(scale, scale, 1)
        line.opacity = opacity
    }

    func makeLine(_ text: String) -> CATextLayer {
        func styled(_ size: CGFloat) -> NSAttributedString {
            NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.white])
        }
        // Shrink long lines to leave room for the neighbors. Very long lines may use the full width.
        let fitting = stride(from: 18.0, through: 11.0, by: -1.0).map(styled)
            .enumerated().first { $1.size().width <= ($0 <= 5 ? 500 : 640) }?.element
        let string = fitting ?? styled(11)
        let line = CATextLayer()
        line.string = string
        line.contentsScale = 2
        line.truncationMode = .end
        line.bounds.size = CGSize(width: min(ceil(string.size().width) + 1, 640), height: ceil(string.size().height))
        return line
    }
}

/// Progress line from the album color to a bright, glowing tip.
final class ProgressBar: NSView {
    let lineHeight: CGFloat = 3
    let track = CALayer()
    let fill = CAGradientLayer()
    let tip = CALayer()

    init(frame: NSRect, color: NSColor) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true

        track.frame = CGRect(x: 0, y: 0, width: bounds.width, height: lineHeight)
        track.backgroundColor = progressTrackColor.cgColor
        fill.startPoint = CGPoint(x: 0, y: 0.5)
        fill.endPoint = CGPoint(x: 1, y: 0.5)
        for line in [track, fill] { line.cornerRadius = lineHeight / 2 }

        let dot = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { _ in
            let center = NSPoint(x: 16, y: 16)
            NSGradient(colors: [.white, NSColor(white: 1, alpha: 0.35), NSColor(white: 1, alpha: 0)])!
                .draw(fromCenter: center, radius: 0, toCenter: center, radius: 16, options: [])
            return true
        }.cgImage(forProposedRect: nil, context: nil, hints: nil)
        tip.contents = dot
        tip.bounds.size = CGSize(width: 14, height: 14)

        for part in [track, fill, tip] { layer?.addSublayer(part) }
        setColor(color)
        setProgress(0)
    }

    required init?(coder: NSCoder) { fatalError() }

    func setColor(_ color: NSColor) {
        let hot = color.blended(withFraction: 0.75, of: .white) ?? .white
        withoutAnimation {
            fill.colors = [color.cgColor, color.cgColor, hot.cgColor]
            fill.locations = [0, 0.4, 1]
        }
    }

    func setProgress(_ fraction: Double) {
        let x = bounds.width * min(max(fraction, 0), 1)
        withoutAnimation {
            fill.frame = CGRect(x: 0, y: 0, width: x, height: lineHeight)
            tip.position = CGPoint(x: x, y: lineHeight / 2)
            tip.isHidden = x == 0
        }
    }

    func withoutAnimation(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }
}

/// Cover | title over "artist – album" | lyrics over progress bar. The Touch Bar is 30 pt high.
final class BarView: NSView {
    static let width: CGFloat = 1000
    let lyricX: CGFloat = 310
    let cover = NSImageView(frame: NSRect(x: 0, y: 0, width: 30, height: 30))
    let title = SlidingLabel(frame: NSRect(x: 38, y: 14, width: 256, height: 16),
                             font: .systemFont(ofSize: 12, weight: .semibold), color: .white)
    let detail = SlidingLabel(frame: NSRect(x: 38, y: 0, width: 256, height: 14),
                              font: .systemFont(ofSize: 10), color: .lightGray)
    let lyrics: LyricStrip
    let progress: ProgressBar

    init() {
        lyrics = LyricStrip(frame: NSRect(x: lyricX, y: 4, width: Self.width - lyricX, height: 26))
        progress = ProgressBar(frame: NSRect(x: lyricX, y: 0, width: Self.width - lyricX, height: 30), color: neutralColor)
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 30))
        widthAnchor.constraint(equalToConstant: Self.width).isActive = true
        heightAnchor.constraint(equalToConstant: 30).isActive = true
        cover.imageScaling = .scaleProportionallyUpOrDown
        for view in [cover, title, detail, progress, lyrics] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError() }

    func setTrack(_ track: Track?) {
        setCover(nil)
        title.text = track?.name ?? ""
        detail.text = [track?.artist, track?.album].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " – ")
        progress.setProgress(0)
    }

    func setCover(_ image: NSImage?) {
        cover.image = image
        progress.setColor(image.map(albumColor) ?? neutralColor)
    }
}

final class App: NSObject, NSApplicationDelegate, NSTouchBarDelegate {
    let itemID = NSTouchBarItem.Identifier("local.customtouchbar.line")
    let view = BarView()
    let bar = NSTouchBar()
    var shown = false
    var hiddenUntil = Date.distantPast
    var track: Track?
    var lines: [Line]? { didSet { texts = stripTexts(lines ?? []) } }
    var texts: [String] = []
    var cache: [String: [Line]] = [:]
    var position = 0.0
    var readAt = Date()

    func applicationDidFinishLaunching(_: Notification) {
        let tap = NSClickGestureRecognizer(target: self, action: #selector(hideForAMoment))
        tap.allowedTouchTypes = .direct // Touch Bar touches
        view.addGestureRecognizer(tap)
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
            view.lyrics.show(["Allow Custom Touch Bar in System Settings > Privacy & Security > Automation"], 0)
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
            view.setCover(NSImage(data: data))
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
        view.progress.setProgress(track.duration > 0 ? now / track.duration : 0)
        guard let lines else { return view.lyrics.show(["♪"], 0) }
        guard !lines.isEmpty else { return view.lyrics.show(["No timed lyrics"], 0) }
        // Timing knob: defaults write local.customtouchbar offset -float 0.3 (positive = earlier)
        view.lyrics.show(texts, currentIndex(lines, at: now + UserDefaults.standard.double(forKey: "offset")))
    }

    /// A tap shows the normal Touch Bar for 5 seconds.
    @objc func hideForAMoment() {
        hiddenUntil = Date() + 5
        show(false)
        Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { _ in self.poll() }
    }

    func show(_ on: Bool) {
        if on {
            if Date() < hiddenUntil { return }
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
    precondition(parseLRC("[00:01.00]a\n[00:03.00]\n[00:04.00]b\n[00:06.00]\n[00:20.00]c").map(\.text) == ["a", "b", "", "c"])
    precondition(stripTexts(l) == ["♪", "one", "twice", "♪", "twice"])
    precondition(currentIndex(l, at: 0) == 0)
    precondition(currentIndex(l, at: 19.9) == 1)
    precondition(currentIndex(l, at: 70) == 3)
    precondition(currentIndex(l, at: 999) == 4)
    func solid(_ c: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 64, height: 64), flipped: false) { c.setFill(); $0.fill(); return true }
    }
    for c in [NSColor(srgbRed: 0, green: 0, blue: 0.3, alpha: 1), NSColor(srgbRed: 0.3, green: 0, blue: 0, alpha: 1), NSColor(srgbRed: 0.9, green: 0.8, blue: 0.1, alpha: 1)] {
        let picked = albumColor(solid(c))
        precondition(contrast(picked, progressTrackColor) >= 3)
        precondition(abs(picked.hueComponent - c.hueComponent) < 0.04, "hue changed")
    }
    precondition(albumColor(solid(NSColor(srgbRed: 0.4, green: 0.4, blue: 0.4, alpha: 1))) == neutralColor)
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
