import CarPlay
import UIKit

/// Beam on the car's screen (the CarPlay audio entitlement, granted 2026-12). A list of the
/// listener's liked songs, playlists and recent songs; a tap plays through the app's own player
/// (NativeSolo) and opens the standard Now Playing screen, which follows MPNowPlayingInfoCenter
/// and the remote commands the phone already uses. Rides stay on the phone.
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate, CPInterfaceControllerDelegate {
    private var ui: CPInterfaceController?
    private let root = CPListTemplate(title: "Beam", sections: [])
    private var solo: NativeSolo { WebViewController.shared.soloPlayer }

    func templateApplicationScene(_ scene: CPTemplateApplicationScene, didConnect controller: CPInterfaceController) {
        ui = controller
        controller.delegate = self
        // The phone's screen may never have opened: the page and the player wire up here then.
        WebViewController.shared.loadViewIfNeeded()
        root.emptyViewTitleVariants = ["Loading your music…"]
        controller.setRootTemplate(root, animated: false, completion: nil)
        reload()
    }

    func templateApplicationScene(_ scene: CPTemplateApplicationScene, didDisconnectInterfaceController controller: CPInterfaceController) {
        ui = nil
    }

    func templateWillAppear(_ template: CPTemplate, animated: Bool) {
        if template === root { reload() } // back at the top: liked songs and playlists may have changed
    }

    private func reload() {
        Task { @MainActor in
            guard let lib = await solo.library() else {
                root.emptyViewTitleVariants = ["Open Beam on your iPhone once"]
                root.emptyViewSubtitleVariants = ["Your songs show up here after that."]
                root.updateSections([])
                return
            }
            var items: [CPListItem] = []
            let liked = Self.tracks(lib["liked"])
            if !liked.isEmpty { items.append(folder("Liked Songs", liked)) }
            for p in (lib["playlists"] as? [[String: Any]]) ?? [] {
                let t = Self.tracks(p["tracks"])
                if !t.isEmpty { items.append(folder(p["name"] as? String ?? "Playlist", t)) }
            }
            let recent = Self.tracks(lib["recent"])
            if !recent.isEmpty { items.append(folder("Recently Played", recent)) }
            root.emptyViewTitleVariants = ["No songs yet"]
            root.emptyViewSubtitleVariants = ["Like a song or make a playlist in Beam."]
            root.updateSections([CPListSection(items: Array(items.prefix(CPListTemplate.maximumItemCount)))])
        }
    }

    private func folder(_ name: String, _ tracks: [[String: Any]]) -> CPListItem {
        let item = CPListItem(text: name, detailText: "\(tracks.count) songs")
        item.accessoryType = .disclosureIndicator
        item.handler = { [weak self] _, done in
            self?.ui?.pushTemplate(self?.songs(name, tracks) ?? CPListTemplate(title: name, sections: []), animated: true, completion: nil)
            done()
        }
        return item
    }

    private func songs(_ name: String, _ tracks: [[String: Any]]) -> CPListTemplate {
        let shown = Array(tracks.prefix(CPListTemplate.maximumItemCount))
        let items = shown.enumerated().map { i, t -> CPListItem in
            let item = CPListItem(text: t["title"] as? String, detailText: t["artist"] as? String)
            item.handler = { [weak self] _, done in
                guard let self else { return done() }
                self.solo.playFromCar(tracks, at: i)
                if let ui = self.ui, !ui.templates.contains(where: { $0 === CPNowPlayingTemplate.shared }) {
                    ui.pushTemplate(CPNowPlayingTemplate.shared, animated: true, completion: nil)
                }
                done()
            }
            loadArt(t, into: item)
            return item
        }
        return CPListTemplate(title: name, sections: [CPListSection(items: items)])
    }

    /// Cover art straight from YouTube's image CDNs (public, like artUrl in public/js/dom.js).
    private func loadArt(_ t: [String: Any], into item: CPListItem) {
        let art = t["artwork"] as? [String: Any]
        guard let s = (art?["sm"] ?? art?["md"]) as? String, let url = URL(string: s), url.scheme == "https" else { return }
        Task {
            guard let r = try? await URLSession.shared.data(from: url), let img = UIImage(data: r.0) else { return }
            await MainActor.run { item.setImage(img) }
        }
    }

    private static func tracks(_ x: Any?) -> [[String: Any]] {
        ((x as? [[String: Any]]) ?? []).filter { $0["id"] is String }
    }
}
