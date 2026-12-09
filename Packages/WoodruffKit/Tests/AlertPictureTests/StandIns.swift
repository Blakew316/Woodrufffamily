import CoreGraphics

/// The Mac's object detector lives in the app (`VehicleWatch.swift`) with its model, and `SubjectCrop` asks it for
/// people first. These tests give the boxes themselves, so here it has no model: nil, as on a Mac without one.
enum VehicleDetector {
    static func people(in image: CGImage, depth: Int = 2) -> [(box: CGRect, confidence: Float)]? { nil }
}
