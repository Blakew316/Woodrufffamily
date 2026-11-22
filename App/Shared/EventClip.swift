#if os(macOS)
import Foundation

/// How long an event's clip is: the camera's own video of it (`CameraRecorder`), from a few seconds before the event to
/// a few after. (A slideshow of the stream's pictures was made when there was no video: two or three pictures a
/// second, which played as anything but video. There is none now: such an event shows its picture.)
enum EventClip {
    /// How far before the event its clip starts, and how far after it ends: 16 s, within the 24 s of video
    /// `CameraRecorder` keeps, so its frames from before the wait and after it meet.
    static let before: TimeInterval = 4
    static let after: TimeInterval = 12
}
#endif
