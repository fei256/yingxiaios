#if os(iOS)
struct PlaybackSelections: Sendable {
    var video: String?
    var audio: String?
    var subtitle: String?
    var secondarySubtitle: String?
}
#endif
