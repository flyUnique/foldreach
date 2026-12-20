import SwiftUI
@preconcurrency import WebRTC

/// Metal renderer scoped to a single received track. The parent preserves display aspect ratio.
@MainActor
public struct DesktopVideo {
    let media: Media
    public init(media: Media) { self.media = media }

    public final class Coordinator {
        let track: RTCVideoTrack?
        init(_ track: RTCVideoTrack?) { self.track = track }
    }
    public func makeCoordinator() -> Coordinator { Coordinator(media.track) }
}

#if os(macOS)
extension DesktopVideo: NSViewRepresentable {
    public func makeNSView(context: Context) -> RTCMTLNSVideoView {
        let view = RTCMTLNSVideoView(frame: .zero)
        context.coordinator.track?.add(view)
        return view
    }
    public func updateNSView(_ view: RTCMTLNSVideoView, context: Context) {}
    public static func dismantleNSView(_ view: RTCMTLNSVideoView, coordinator: Coordinator) {
        coordinator.track?.remove(view)
    }
}
#else
extension DesktopVideo: UIViewRepresentable {
    public func makeUIView(context: Context) -> RTCMTLVideoView {
        let view = RTCMTLVideoView(frame: .zero)
        view.videoContentMode = .scaleAspectFit
        context.coordinator.track?.add(view)
        return view
    }
    public func updateUIView(_ view: RTCMTLVideoView, context: Context) {}
    public static func dismantleUIView(_ view: RTCMTLVideoView, coordinator: Coordinator) {
        coordinator.track?.remove(view)
    }
}
#endif
