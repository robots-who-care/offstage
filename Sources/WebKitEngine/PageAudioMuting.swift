import OffstageEngine
import SPIGuard
import WebKit

/// Mutes a page's audio: WebKit's page mute where it exists, otherwise the public fallback of
/// blocking autoplay and suspending all media playback.
@MainActor
enum PageAudioMuting {
    /// The mechanism in use on this Mac.
    static var method: AudioMuteMethod { method(in: .processWide) }

    /// The mechanism for web views that read `features` (`SPIFeatures`).
    static func method(in features: SPIFeatures) -> AudioMuteMethod {
        features.isUsable(.pageAudioMute) ? .pageMute : .playbackSuspension
    }

    /// Prepares a configuration for a page that starts muted. Only the fallback needs it: a
    /// page must not autoplay before the first suspension call reaches it.
    static func prepare(_ configuration: WKWebViewConfiguration, startsMuted: Bool, features: SPIFeatures = .processWide) {
        guard startsMuted, method(in: features) == .playbackSuspension else { return }
        configuration.mediaTypesRequiringUserActionForPlayback = .all
    }

    /// Applies the muted state to a live web view. WebKit keeps the state with the page, so it
    /// holds across navigations.
    static func apply(_ isMuted: Bool, to webView: WKWebView) throws(EngineError) {
        switch method(in: SPIFeatures.of(webView)) {
        case .pageMute:
            do {
                try SPIWebView(webView).setPageAudioMuted(isMuted)
            } catch {
                throw EngineError(error)
            }
        case .playbackSuspension:
            // Pausing stops what is playing; suspending refuses anything that tries to start.
            if isMuted { webView.pauseAllMediaPlayback {} }
            webView.setAllMediaPlaybackSuspended(isMuted)
        }
    }
}
