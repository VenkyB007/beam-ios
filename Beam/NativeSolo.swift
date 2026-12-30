import AVFoundation
import MediaPlayer
import UIKit
import WebKit

/// Solo listening played by the app itself (1.11+), not by the web page.
///
/// Why: a page's audio lives in WebKit's process. After a pause iOS freezes that process, and a
/// frozen page can't answer the EarPods or the lock screen — "play" did nothing until Beam was
/// opened. An app playing with AVPlayer is the phone's Now Playing app, like Spotify: iOS wakes it
/// for every button press, however long ago the pause was.
///
/// The page stays the screen and owns the queue: it sends the queue in play order with every change
/// (public/js/solo.js, NativeSoloPlayer) and its commands. The app plays it, prepares each song on
/// the server, cues the next one gaplessly, tops the queue up from autoplay, runs the sleep timer
/// and counts what was heard — all of it also while the page sleeps — and tells the page what
/// happened (window.__rwSolo). What the page hasn't acknowledged yet (songs added, songs heard) is
/// repeated in every report until it has.
@MainActor
final class NativeSolo {

    struct Track {
        let id: String
        let raw: [String: Any] // as the page or the server gave it
        var title: String { raw["title"] as? String ?? "" }
        var artist: String { raw["artist"] as? String ?? "" }
        var duration: Double { num(raw["duration"]) }
        var art: String? { (raw["artwork"] as? [String: Any])?["md"] as? String }
    }

    private struct Playing {
        let track: Track
        let item: AVPlayerItem
        let base: Double // where the item's stream starts in the song (a live play opened mid-way)
        let live: Bool
        var direct = false // straight from YouTube (YtDirect), not the server
        var gain: Float = 1 // YouTube's loudness: a loud song turned down to -14 LUFS
    }

    /// A report for the page (JSON). The controller hands it to window.__rwSolo.
    var send: ((String) -> Void)?
    /// Music on / off, for AudioFocus (calls) — it needs to know whether Beam was playing.
    var onPlaying: ((Bool) -> Void)?
    /// The web view's cookies: preparing a song and autoplay sit behind sign-in.
    var cookies: WKHTTPCookieStore?

    private let player = AVQueuePlayer()
    private var list: [Track] = []
    private var index = -1
    private var v = 0
    private var base = UserDefaults.standard.url(forKey: "solo.base") ?? Config.radioURL
    private var key = ""
    private var keyAt = Date.distantPast
    private var userKey = UserDefaults.standard.string(forKey: "solo.userKey") ?? "" // kept for CarPlay, which may start before the page
    private var quality = "hi"
    private var vibes: [String] = []
    private var repeatMode = "off"
    private var stopAfterCurrent = false
    private var sleepAt: Date?

    private(set) var wantPlay = false
    private var status = "idle"
    private var interrupted = false
    private var current: Playing?
    private var queued: (index: Int, playing: Playing)?
    private var pendingSeek: Double?
    private var resumeAt = 0.0
    private var prepared: [String: (live: Bool, duration: Double)] = [:]
    private var retries: [String: Int] = [:]
    private var noDirect: Set<String> = [] // YouTube's own stream failed for it: the server's copy from now on
    private var skips: [String: [[Double]]] = [:] // track id → a sponsor's bumper or promo in the upload (SponsorBlock, via the server)
    private var skipsAsked: Set<String> = []
    private var userVolume: Float = 1
    private var seq = 0      // every new song bumps it: async work for an older one bails out
    private var cueSeq = 0
    private var topping = false

    private var heardSeconds = 0.0
    private var heard: [[String: Any]] = []
    private var appended: [[String: Any]] = []
    private var sleepFired = false
    private var errorNote: String?

    private var artURL: String?
    private var artwork: MPMediaItemArtwork?
    private var task: UIBackgroundTaskIdentifier = .invalid
    private var observers: [NSObjectProtocol] = []
    private var kvo: [NSKeyValueObservation] = []
    private var itemKVO: [ObjectIdentifier: NSKeyValueObservation] = [:]
    private var timeObserver: Any?

    /// The app has a solo queue: lock-screen buttons, calls and headphones are ours, not the page's.
    var active: Bool { list.indices.contains(index) }

    init() {
        player.automaticallyWaitsToMinimizeStalling = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] n in
            let item = n.object as? AVPlayerItem
            MainActor.assumeIsolated { self?.ended(item) }
        })
        observers.append(center.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: nil, queue: .main) { [weak self] n in
            let item = n.object as? AVPlayerItem
            MainActor.assumeIsolated { self?.failed(item) }
        })
        kvo.append(player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.statusChanged() }
        })
        Task { await YtDirect.shared.warm() } // visitor data ready before the first tap
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 10), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    // ───────── from the page ─────────

    func handle(json: String) {
        guard let o = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              let cmd = o["cmd"] as? String else { return }
        switch cmd {
        case "queue": queue(o)
        case "play": play()
        case "pause": pause()
        case "seek": seek(to: num(o["to"]))
        case "next": next()
        case "prev": prev()
        case "stop": stop()
        case "volume": userVolume = Float(max(0, min(1, num(o["volume"])))); applyVolume()
        case "ack": ack(o)
        case "sync": remember(o); report(full: true)
        default: break
        }
    }

    /// The queue in play order (`tracks`, `index` = the song that's on) and the settings that go
    /// with it. `restart`: start tracks[index] now (a tap); otherwise the song that's on carries on.
    /// The page's radio and identity (in `queue` and `sync`), kept so CarPlay can show the library on its own.
    private func remember(_ o: [String: Any]) {
        if let s = o["base"] as? String, let u = URL(string: s), u.scheme == "https", WebViewController.isInApp(u) {
            base = u
            UserDefaults.standard.set(u, forKey: "solo.base")
        }
        if let u = o["userKey"] as? String, !u.isEmpty {
            userKey = u
            UserDefaults.standard.set(u, forKey: "solo.userKey")
        }
    }

    private func queue(_ o: [String: Any]) {
        remember(o)
        if let k = o["key"] as? String, !k.isEmpty, k != key {
            key = k
            keyAt = Date(timeIntervalSince1970: num(o["keyAt"]) / 1000)
        }
        if let q = o["quality"] as? String { quality = q == "lo" ? "lo" : "hi" }
        vibes = (o["vibes"] as? [String]) ?? []
        repeatMode = (o["repeat"] as? String) ?? "off"
        stopAfterCurrent = o["stopAfterCurrent"] as? Bool ?? false
        let sleep = num(o["sleepAt"])
        sleepAt = sleep > 0 ? Date(timeIntervalSince1970: sleep / 1000) : nil
        v = Int(num(o["v"]))

        list = ((o["tracks"] as? [[String: Any]]) ?? []).compactMap { d in (d["id"] as? String).map { Track(id: $0, raw: d) } }
        let want = Int(num(o["index"]))
        if o["restart"] as? Bool == true {
            finishHeard()
            index = want
            start(at: num(o["position"]), play: o["play"] as? Bool ?? true)
            return
        }
        if let cur = current {
            // Keep the song that's on: find it where the page says it is, else nearest to there.
            if list.indices.contains(want) && list[want].id == cur.track.id {
                index = want
            } else if let i = list.indices.filter({ list[$0].id == cur.track.id }).min(by: { abs($0 - want) < abs($1 - want) }) {
                index = i
            } else {
                index = want
            }
            cueNext()
            topUp()
        } else {
            index = want
            resumeAt = num(o["position"])
        }
        report()
    }

    // ───────── CarPlay ─────────

    /// The listener's liked songs, playlists and recent songs from the radio, or nil before the page
    /// has ever told the app who they are.
    func library() async -> [String: Any]? {
        guard !userKey.isEmpty, let r = try? await request("/api/library"), r.1 == 200 else { return nil }
        return (try? JSONSerialization.jsonObject(with: r.0)) as? [String: Any]
    }

    /// A song tapped on the car's screen: play `tracks` from `at`. The page takes this queue over
    /// (its `v` is ahead of the page's own, see NativeSoloPlayer._fromApp in public/js/solo.js).
    func playFromCar(_ tracks: [[String: Any]], at i: Int) {
        let fresh = tracks.compactMap { d in (d["id"] as? String).map { Track(id: $0, raw: d) } }
        guard fresh.indices.contains(i) else { return }
        finishHeard()
        list = fresh
        index = i
        v += 1000
        start(at: 0, play: true)
        report(full: true)
    }

    // ───────── commands (page, lock screen, headset) ─────────

    func play() {
        interrupted = false
        guard active else { return }
        guard current != nil else { start(at: resumeAt, play: true); return }
        wantPlay = true
        activateSession()
        player.play()
        changed()
    }

    func pause() {
        wantPlay = false
        player.pause()
        changed()
    }

    func next() {
        guard let n = nextIndex(manual: true) else { return }
        finishHeard()
        index = n
        start(at: 0, play: true)
    }

    func prev() {
        guard active else { return }
        // A few seconds in, "previous" rewinds; right at the start it goes back a song.
        if position() > 3 || index <= 0 {
            seek(to: 0)
            if !wantPlay { play() }
            return
        }
        finishHeard()
        index -= 1
        start(at: 0, play: true)
    }

    func seek(to seconds: Double) {
        guard let cur = current else { resumeAt = seconds; report(); return }
        let dur = duration()
        let to = max(0, dur > 0 ? min(seconds, dur - 0.2) : seconds)
        // A first, live play opened mid-way, or one that can't be scrubbed: open it again from there.
        if cur.base > 0 || !cur.item.duration.isNumeric {
            start(at: to, play: wantPlay)
            return
        }
        cur.item.seek(to: CMTime(seconds: to, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in self?.changed() }
        }
        changed()
    }

    func stop() {
        seq += 1
        finishHeard()
        player.removeAllItems()
        current = nil
        queued = nil
        list = []
        index = -1
        wantPlay = false
        interrupted = false
        status = "idle"
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        onPlaying?(false)
        endTask()
        report()
    }

    /// A lock-screen / headset button.
    func remote(_ action: String) {
        switch action {
        case "play": if !wantPlay { play() }
        // Pause only ever pauses: iOS sends one by itself when the headphones go away.
        case "pause", "stop": if wantPlay { pause() }
        case "toggle": if wantPlay { pause() } else { play() }
        case "next": next()
        case "prev": prev()
        default: break
        }
    }

    /// From AudioFocus: a call took the sound, gave it back, or the headphones went away.
    func focus(_ action: String) {
        switch action {
        case "interrupted":
            guard wantPlay else { return }
            wantPlay = false
            interrupted = true
            player.pause()
            changed()
        case "resume-interrupted":
            if interrupted { play() }
        case "interruption-ended":
            interrupted = false
        case "unplugged":
            if wantPlay { pause() }
        default:
            break
        }
    }

    // ───────── playing ─────────

    /// Put list[index] on: prepare it on the server, then load (and play) it.
    private func start(at position: Double, play: Bool) {
        seq += 1
        let s = seq
        cueSeq += 1
        player.removeAllItems()
        current = nil
        queued = nil
        pendingSeek = nil
        heardSeconds = 0
        resumeAt = position
        guard active else { wantPlay = false; status = "idle"; changed(); return }
        let track = list[index]
        loadSkips(track)
        wantPlay = play
        status = play ? "preparing" : "paused"
        if play {
            activateSession()
            beginTask() // between songs nothing plays: keep the app awake until the next one does
        }
        changed()
        Task { @MainActor in
            // Instant play: YouTube's own stream, asked for by this phone (~0.2 s), unless the server
            // already has its levelled copy. The server still prepares the song behind it (exact
            // length, lyrics) and is the fallback when YouTube says no.
            if let d = await direct(track) {
                guard s == seq else { return }
                let item = AVPlayerItem(url: d.url)
                item.preferredForwardBufferDuration = 30
                current = Playing(track: track, item: item, base: 0, live: false, direct: true, gain: d.gain)
                if position > 0.5 { pendingSeek = position }
                watch(item)
                player.insert(item, after: nil)
                applyVolume()
                if wantPlay && pendingSeek == nil { player.play() }
                changed()
                cueNext()
                topUp()
                Task { @MainActor in _ = try? await self.prepare(track) }
                return
            }
            guard s == seq else { return }
            do {
                let p = try await prepare(track)
                guard s == seq else { return }
                // A live (first) play opened mid-way starts the stream there; a prepared copy seeks.
                let startsAt = p.live ? position : 0
                let item = makeItem(track, live: p.live, at: startsAt)
                current = Playing(track: track, item: item, base: startsAt, live: p.live)
                if !p.live && position > 0.5 { pendingSeek = position }
                watch(item)
                player.insert(item, after: nil)
                applyVolume()
                if wantPlay && pendingSeek == nil { player.play() }
                changed()
                cueNext()
                topUp()
            } catch {
                guard s == seq else { return }
                skipAfterError(track, message: (error as? SoloError)?.message)
            }
        }
    }

    /// YouTube's own stream for a YouTube song, unless the server already has the levelled copy or
    /// YouTube's stream failed for it before. nil: use the server.
    private func direct(_ t: Track) async -> YtDirect.Stream? {
        guard t.id.hasPrefix("yt:"), !noDirect.contains(t.id), prepared[t.id].map({ !$0.live }) != true else { return nil }
        return await YtDirect.shared.stream(t.id, lo: quality == "lo")
    }

    /// The parts of a YouTube upload that aren't the song (a label's video opening with an ad), asked once.
    private func loadSkips(_ t: Track) {
        guard t.id.hasPrefix("yt:"), !skipsAsked.contains(t.id) else { return }
        skipsAsked.insert(t.id)
        let path = "/api/skips/" + (t.id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? t.id)
        Task { @MainActor in
            guard let r = try? await request(path), r.1 == 200,
                  let list = (try? JSONSerialization.jsonObject(with: r.0)) as? [[Double]] else { skipsAsked.remove(t.id); return }
            skips[t.id] = list
            skipAds()
        }
    }

    /// Jump past an ad in the song that's on. Not on a live stream opened mid-way: its clock doesn't start at 0.
    private func skipAds() {
        guard let cur = current, cur.base == 0, pendingSeek == nil, let list = skips[cur.track.id], !list.isEmpty else { return }
        let t = cur.item.currentTime().seconds
        guard t.isFinite, let seg = list.first(where: { $0.count == 2 && t >= $0[0] - 0.05 && t < $0[1] - 0.3 }) else { return }
        let d = duration()
        if d > 0 && seg[1] >= d - 1 { return }
        cur.item.seek(to: CMTime(seconds: seg[1], preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in self?.changed() }
        }
    }

    private func applyVolume() {
        player.volume = userVolume * (current?.gain ?? 1)
    }

    private func makeItem(_ t: Track, live: Bool, at: Double) -> AVPlayerItem {
        var q = [URLQueryItem(name: "q", value: quality), URLQueryItem(name: "k", value: key)]
        if live {
            q.append(URLQueryItem(name: "src", value: "live"))
            if at > 0 { q.append(URLQueryItem(name: "t", value: String(format: "%.2f", at))) }
        }
        var c = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        c.percentEncodedPath = "/api/audio/" + (t.id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? t.id)
        c.queryItems = q
        let item = AVPlayerItem(url: c.url!)
        item.preferredForwardBufferDuration = 30
        return item
    }

    private func watch(_ item: AVPlayerItem) {
        itemKVO[ObjectIdentifier(item)] = item.observe(\.status, options: [.new]) { [weak self] it, _ in
            Task { @MainActor in self?.itemStatus(it) }
        }
    }

    private func itemStatus(_ item: AVPlayerItem) {
        if item.status == .failed { failed(item); return }
        guard item.status == .readyToPlay, let cur = current, cur.item === item else { return }
        if let at = pendingSeek {
            pendingSeek = nil
            item.seek(to: CMTime(seconds: at, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.current?.item === item else { return }
                    if self.wantPlay { self.player.play() }
                    self.changed()
                }
            }
        }
        changed()
    }

    /// The following song, cued behind the one that's on so the hand-over is gapless (and happens
    /// with the page asleep).
    private func cueNext() {
        // Sleep timer "end of this song": nothing may follow, or AVQueuePlayer would roll on into it.
        guard !stopAfterCurrent, let cur = current, let n = nextIndex(manual: false), n != index, list.indices.contains(n) else {
            if let q = queued { player.remove(q.playing.item); queued = nil }
            return
        }
        if let q = queued, q.index == n, q.playing.track.id == list[n].id { return }
        if let q = queued { player.remove(q.playing.item); queued = nil }
        cueSeq += 1
        let s = cueSeq
        let track = list[n]
        loadSkips(track)
        Task { @MainActor in
            let next: Playing
            if let d = await direct(track) {
                Task { @MainActor in _ = try? await self.prepare(track) } // lyrics; the server's copy stays the fallback
                let item = AVPlayerItem(url: d.url)
                item.preferredForwardBufferDuration = 30
                next = Playing(track: track, item: item, base: 0, live: false, direct: true, gain: d.gain)
            } else {
                guard let p = try? await prepare(track) else { return }
                next = Playing(track: track, item: makeItem(track, live: p.live, at: 0), base: 0, live: p.live)
            }
            guard s == cueSeq, current?.item === cur.item,
                  nextIndex(manual: false) == n, list.indices.contains(n), list[n].id == track.id else { return }
            watch(next.item)
            if player.canInsert(next.item, after: cur.item) {
                player.insert(next.item, after: cur.item)
                queued = (n, next)
            }
        }
    }

    private func ended(_ item: AVPlayerItem?) {
        guard let item, let cur = current, cur.item === item else { return }
        finishHeard()
        itemKVO[ObjectIdentifier(item)] = nil
        if stopAfterCurrent {
            // Sleep timer, "end of this song": stop here, the next song ready for later.
            stopAfterCurrent = false
            sleepFired = true
            player.pause()
            player.removeAllItems()
            current = nil
            queued = nil
            if let n = nextIndex(manual: false) { index = n }
            resumeAt = 0
            wantPlay = false
            changed()
            return
        }
        if repeatMode == "one" { start(at: 0, play: true); return }
        if let q = queued {
            // AVQueuePlayer has already moved on to it.
            index = q.index
            current = q.playing
            queued = nil
            applyVolume()
            skipAds()
            heardSeconds = 0
            retries[q.playing.track.id] = 0
            changed()
            cueNext()
            topUp()
            return
        }
        guard let n = nextIndex(manual: false) else {
            current = nil
            resumeAt = 0
            wantPlay = false
            changed()
            return
        }
        index = n
        start(at: 0, play: true)
    }

    private func failed(_ item: AVPlayerItem?) {
        guard let item else { return }
        if let q = queued, q.playing.item === item {
            // The cued song broke: cue it again later, from scratch.
            player.remove(item)
            queued = nil
            prepared[q.playing.track.id] = nil
            if q.playing.direct { noDirect.insert(q.playing.track.id) }
            return
        }
        guard let cur = current, cur.item === item else { return }
        let id = cur.track.id
        if cur.direct { noDirect.insert(id) } // the retry below takes the server's copy
        let n = (retries[id] ?? 0) + 1
        retries[id] = n
        prepared[id] = nil
        if n <= 2 {
            // A dropped connection; the song itself is fine. Carry on from where it was.
            let at = position()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5 * Double(n)) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.current?.item === item else { return }
                    self.start(at: at, play: self.wantPlay)
                }
            }
            return
        }
        skipAfterError(cur.track, message: nil)
    }

    private func skipAfterError(_ track: Track, message: String?) {
        errorNote = message ?? "Couldn't play \"\(track.title)\"."
        current = nil
        if wantPlay, let n = nextIndex(manual: false), n != index {
            index = n
            start(at: 0, play: true)
        } else {
            wantPlay = false
            changed()
        }
    }

    private func nextIndex(manual: Bool) -> Int? {
        guard !list.isEmpty else { return nil }
        if repeatMode == "one" && !manual { return index }
        if index + 1 < list.count { return index + 1 }
        return repeatMode == "all" || manual ? 0 : nil
    }

    private func position() -> Double {
        guard let cur = current else { return resumeAt }
        if let at = pendingSeek { return at }
        let t = cur.item.currentTime().seconds
        return (t.isFinite ? t : 0) + cur.base
    }

    private func duration() -> Double {
        guard active else { return 0 }
        let t = list[index]
        if let p = prepared[t.id], p.duration > 0 { return p.duration }
        if let cur = current, cur.track.id == t.id, cur.base == 0, cur.item.duration.isNumeric {
            let d = cur.item.duration.seconds
            if d.isFinite && d > 0 { return d }
        }
        return t.duration
    }

    private func statusChanged() {
        if player.timeControlStatus == .playing { skipAds() }
        if wantPlay && player.timeControlStatus == .playing { endTask() }
        changed()
    }

    private func tick() {
        if current != nil && player.timeControlStatus == .playing { heardSeconds += 1 }
        skipAds()
        if let s = sleepAt, Date() >= s {
            sleepAt = nil
            if wantPlay { pause() }
        }
    }

    /// What was heard of the song that's ending, for "Made for you" (the page reports it).
    private func finishHeard() {
        guard active, heardSeconds >= 1 else { heardSeconds = 0; return }
        let t = current?.track ?? list[index]
        heard.append(["id": t.id, "ms": Int(heardSeconds * 1000), "duration": duration(), "track": t.raw])
        if heard.count > 200 { heard.removeFirst(heard.count - 200) }
        heardSeconds = 0
    }

    /// Never-ending play, like the page did it: when a song or two remain, ask for more.
    private func topUp() {
        guard !topping, repeatMode == "off", let cur = current, list.count - 1 - index < 2 else { return }
        topping = true
        let exclude = list.suffix(150).map(\.id)
        var c = URLComponents(string: "/api/autoplay")!
        c.queryItems = [
            URLQueryItem(name: "seed", value: cur.track.id), URLQueryItem(name: "vibes", value: vibes.joined(separator: ",")),
            URLQueryItem(name: "exclude", value: exclude.joined(separator: ",")), URLQueryItem(name: "count", value: "10"),
        ]
        let path = c.string!
        Task { @MainActor in
            defer { topping = false }
            guard let r = try? await request(path), r.1 == 200,
                  let o = (try? JSONSerialization.jsonObject(with: r.0)) as? [String: Any],
                  let tracks = o["tracks"] as? [[String: Any]], active else { return }
            let skip = Set(exclude)
            let fresh = tracks.filter { ($0["id"] as? String).map { !skip.contains($0) } ?? false }.map { t -> [String: Any] in
                var t = t
                t["_auto"] = true
                return t
            }
            guard !fresh.isEmpty else { return }
            list.append(contentsOf: fresh.map { Track(id: $0["id"] as! String, raw: $0) })
            appended.append(contentsOf: fresh)
            cueNext()
            report()
        }
    }

    // ───────── the server ─────────

    private struct SoloError: Error { let message: String? }

    /// Ask the server for the song (as the page did): wait while it's being prepared. A prepared
    /// copy stays prepared; a live (first) play is asked about again next time.
    private func prepare(_ t: Track) async throws -> (live: Bool, duration: Double) {
        if let p = prepared[t.id], !p.live { return p }
        try await ensureKey()
        let body = try JSONSerialization.data(withJSONObject: ["ids": [t.id]])
        let deadline = Date().addingTimeInterval(4 * 60)
        while Date() < deadline {
            let (data, code) = try await request("/api/listen/prepare", method: "POST", body: body)
            let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            guard code == 200 else { throw SoloError(message: o["error"] as? String) }
            if o["pending"] as? Bool != true {
                let p = (live: o["live"] as? Bool ?? false, duration: num(o["durationMs"]) / 1000)
                prepared[t.id] = p
                return p
            }
            try await Task.sleep(nanoseconds: 2_500_000_000)
        }
        throw SoloError(message: "\"\(t.title)\" took too long to prepare.")
    }

    /// The device's listening key (in every audio URL): good for a day or two, renewed after six hours.
    private func ensureKey() async throws {
        if !key.isEmpty && Date().timeIntervalSince(keyAt) < 6 * 3600 { return }
        let (data, code) = try await request("/api/listen/key")
        guard code == 200, let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let k = o["key"] as? String else {
            if !key.isEmpty { return } // the old one may still do
            throw SoloError(message: "Couldn't get a listening key.")
        }
        key = k
        keyAt = Date()
    }

    /// A request to the radio as the page would make it: the device's identity and the sign-in cookie.
    private func request(_ path: String, method: String = "GET", body: Data? = nil) async throws -> (Data, Int) {
        guard let url = URL(string: path, relativeTo: base)?.absoluteURL, let host = url.host else { throw SoloError(message: nil) }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.httpBody = body
        req.timeoutInterval = 30
        req.httpShouldHandleCookies = false
        if body != nil { req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        req.setValue(userKey, forHTTPHeaderField: "x-user-key")
        let jar = await allCookies().filter { host == $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) || host.hasSuffix("." + $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))) }
        for (k, v) in HTTPCookie.requestHeaderFields(with: jar) { req.setValue(v, forHTTPHeaderField: k) }
        let (data, response) = try await URLSession.shared.data(for: req)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private func allCookies() async -> [HTTPCookie] {
        guard let cookies else { return [] }
        return await withCheckedContinuation { c in cookies.getAllCookies { c.resume(returning: $0) } }
    }

    // ───────── the phone ─────────

    private func activateSession() {
        // A music player of our own: not mixed with others (the ride's anchor in AudioFocus mixes),
        // so iOS makes Beam the Now Playing app and sends it the buttons.
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [])
        try? session.setActive(true)
    }

    private func beginTask() {
        guard task == .invalid else { return }
        task = UIApplication.shared.beginBackgroundTask(withName: "Beam starts the next song") { [weak self] in
            MainActor.assumeIsolated { self?.endTask() }
        }
    }

    private func endTask() {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }

    /// Something about what's on changed: the lock screen, AudioFocus and the page hear of it.
    private func changed() {
        if current == nil && status == "preparing" && wantPlay {
            // still preparing
        } else if !wantPlay {
            status = active ? "paused" : "idle"
        } else {
            switch player.timeControlStatus {
            case .playing: status = "playing"
            default: status = "buffering"
            }
        }
        onPlaying?(wantPlay)
        nowPlaying()
        report()
    }

    private func nowPlaying() {
        let c = MPRemoteCommandCenter.shared()
        guard active else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        let t = list[index]
        c.playCommand.isEnabled = true
        c.pauseCommand.isEnabled = true
        c.togglePlayPauseCommand.isEnabled = true
        c.nextTrackCommand.isEnabled = true
        c.previousTrackCommand.isEnabled = true
        c.changePlaybackPositionCommand.isEnabled = true
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: t.title,
            MPMediaItemPropertyArtist: t.artist,
            MPMediaItemPropertyAlbumTitle: "Beam",
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position(),
            MPNowPlayingInfoPropertyPlaybackRate: status == "playing" ? 1.0 : 0.0,
        ]
        let d = duration()
        if d > 0 { info[MPMediaItemPropertyPlaybackDuration] = d }
        let art = t.art.flatMap { URL(string: $0, relativeTo: base)?.absoluteString }
        if art != artURL {
            artURL = art
            artwork = nil
            NowPlaying.fetchArt(art, cookies: cookies) { [weak self] a in
                guard let self, self.artURL == art else { return }
                self.artwork = a
                self.nowPlaying()
            }
        }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// Tell the page where things are. `full` adds the whole queue (a fresh page adopts it).
    func report(full: Bool = false) {
        var s: [String: Any] = [
            "v": v, "index": index, "wantPlay": wantPlay, "status": status, "loaded": current != nil,
            "position": position(), "duration": duration(), "at": Date().timeIntervalSince1970 * 1000,
            "interrupted": interrupted,
        ]
        if active { s["id"] = list[index].id }
        if !heard.isEmpty { s["heard"] = heard }
        if !appended.isEmpty { s["appended"] = appended }
        if sleepFired { s["sleepFired"] = true }
        if let e = errorNote { s["error"] = e; errorNote = nil }
        if full && active { s["tracks"] = list.map(\.raw) }
        guard let data = try? JSONSerialization.data(withJSONObject: s), let json = String(data: data, encoding: .utf8) else { return }
        send?(json)
    }

    private func ack(_ o: [String: Any]) {
        heard.removeFirst(min(heard.count, Int(num(o["heard"]))))
        appended.removeFirst(min(appended.count, Int(num(o["appended"]))))
        if o["sleep"] as? Bool == true { sleepFired = false }
    }
}

private func num(_ x: Any?) -> Double {
    if let n = x as? NSNumber { return n.doubleValue }
    if let s = x as? String { return Double(s) ?? 0 }
    return 0
}
