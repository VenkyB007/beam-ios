import Foundation

/// Instant solo play: a YouTube song's audio address, asked of YouTube by this phone.
///
/// The way ViMusic-style players start a song at once: one POST to YouTube's own player API
/// (/youtubei/v1/player, ~0.2 s) as the visionOS client, which answers plain stream URLs with no
/// JavaScript to run and no PO token. The URL only answers the address that asked, and that is this
/// phone, so AVPlayer plays it straight from YouTube (in byte ranges, which YouTube serves at full
/// speed). The Beam server is not on the way; NativeSolo falls back to it when this answers nothing.
///
/// YouTube asks a client without "visitor data" to sign in, so one is fetched once (sw.js_data) and
/// reused; a sign-in answer fetches a new one and asks again, once.
///
/// Client values come from yt-dlp's INNERTUBE_CLIENTS['visionos'] (the same as the Android app's
/// YtDirect.java): update them together when YouTube changes.
actor YtDirect {
    static let shared = YtDirect()

    struct Stream {
        let url: URL
        let expiresAt: Date
        let gain: Float // turns a loud song down to -14 LUFS, as the server's prepared copies are levelled
    }

    private static let ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
    private static let clientVersion = "1.02"

    private var visitor: String?
    private var visitorAt = Date.distantPast
    private var cache: [String: Task<Stream?, Never>] = [:]

    /// `id` is a Beam track id ("yt:<11 chars>"); nil for anything else or when YouTube says no.
    func stream(_ id: String, lo: Bool) async -> Stream? {
        guard id.hasPrefix("yt:"), id.count == 14 else { return nil }
        let key = id + (lo ? ":lo" : ":hi")
        if let t = cache[key] {
            if let s = await t.value, s.expiresAt > Date().addingTimeInterval(10 * 60) { return s }
            if cache[key] == t { cache[key] = nil }
        }
        let videoId = String(id.dropFirst(3))
        let t = Task { await self.lookup(videoId, lo: lo) }
        cache[key] = t
        if cache.count > 300, let k = cache.keys.first { cache[k] = nil }
        let s = await t.value
        if s == nil, cache[key] == t { cache[key] = nil }
        return s
    }

    /// Fetch the visitor data ahead, so the first tap doesn't wait for it.
    func warm() async { _ = await visitorData(fresh: false) }

    private func lookup(_ videoId: String, lo: Bool) async -> Stream? {
        let t0 = Date()
        guard var p = await player(videoId, visitor: await visitorData(fresh: false)) else { return nil }
        if (p["playabilityStatus"] as? [String: Any])?["status"] as? String == "LOGIN_REQUIRED" {
            guard let again = await player(videoId, visitor: await visitorData(fresh: true)) else { return nil }
            p = again
        }
        guard (p["playabilityStatus"] as? [String: Any])?["status"] as? String == "OK",
              let formats = (p["streamingData"] as? [String: Any])?["adaptiveFormats"] as? [[String: Any]] else {
            NSLog("YtDirect %@: %@", videoId, String(describing: (p["playabilityStatus"] as? [String: Any])?["reason"] ?? "no stream"))
            return nil
        }
        // AAC in .m4a: 140 (128k), or 139 (48k) on "data saver". AVPlayer can't play YouTube's Opus.
        var pick: [String: Any]?
        for want in lo ? [139, 140] : [140, 139] {
            pick = formats.first { ($0["itag"] as? Int) == want && $0["url"] is String }
            if pick != nil { break }
        }
        guard let s = pick?["url"] as? String, let url = URL(string: s) else { return nil }
        let expire = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "expire" }?.value.flatMap(Double.init)
        var gain: Float = 1
        if let ac = (p["playerConfig"] as? [String: Any])?["audioConfig"] as? [String: Any] {
            var over: Double?
            if let abs = ac["trackAbsoluteLoudnessLkfs"] as? Double { over = abs - ((ac["loudnessTargetLkfs"] as? Double) ?? -14) }
            else if let db = ac["loudnessDb"] as? Double { over = db }
            if let over, over > 0 { gain = Float(pow(10, -over / 20)) }
        }
        NSLog("YtDirect %@: %.0f ms", videoId, Date().timeIntervalSince(t0) * 1000)
        return Stream(url: url, expiresAt: expire.map { Date(timeIntervalSince1970: $0) } ?? Date().addingTimeInterval(3 * 3600), gain: gain)
    }

    private func player(_ videoId: String, visitor: String?) async -> [String: Any]? {
        var client: [String: Any] = [
            "clientName": "VISIONOS", "clientVersion": Self.clientVersion, "deviceMake": "Apple", "deviceModel": "RealityDevice17,1",
            "userAgent": Self.ua, "osName": "visionOS", "osVersion": "26.5.23O471", "hl": "en",
        ]
        if let visitor { client["visitorData"] = visitor }
        let body: [String: Any] = ["videoId": videoId, "contentCheckOk": true, "racyCheckOk": true, "context": ["client": client]]
        var req = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.httpShouldHandleCookies = false
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
        req.setValue("101", forHTTPHeaderField: "X-YouTube-Client-Name")
        req.setValue(Self.clientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")
        req.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
        if let visitor { req.setValue(visitor, forHTTPHeaderField: "X-Goog-Visitor-Id") }
        guard let r = try? await URLSession.shared.data(for: req), (r.1 as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return (try? JSONSerialization.jsonObject(with: r.0)) as? [String: Any]
    }

    private func visitorData(fresh: Bool) async -> String? {
        if !fresh, let v = visitor, Date().timeIntervalSince(visitorAt) < 24 * 3600 { return v }
        var req = URLRequest(url: URL(string: "https://www.youtube.com/sw.js_data")!)
        req.timeoutInterval = 10
        req.httpShouldHandleCookies = false
        req.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
        guard let r = try? await URLSession.shared.data(for: req), var s = String(data: r.0, encoding: .utf8) else { return visitor }
        if s.hasPrefix(")]}'") { s = String(s.dropFirst(4)) }
        // [[_, _, [[[…, visitorData at 13]]]]]
        if let a = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [Any],
           let a0 = a.first as? [Any], a0.count > 2, let a2 = a0[2] as? [Any], let b = a2.first as? [Any],
           let c = b.first as? [Any], c.count > 13, let vd = c[13] as? String, !vd.isEmpty {
            visitor = vd
            visitorAt = Date()
        }
        return visitor
    }
}
