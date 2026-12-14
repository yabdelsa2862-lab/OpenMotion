import Foundation
import Vision
import CoreML

struct ObjectHit {
    let label: String
    let confidence: Float
    let box: CGRect          // vision coordinates (origin bottom-left), in the oriented image
}

/// YOLOv3-Tiny (Apple's Core ML build, COCO classes) — finds cars, trucks, buses and bikes in each frame.
final class ObjectDetector: @unchecked Sendable {
    static let shared = ObjectDetector()

    private let model: VNCoreMLModel?
    var isAvailable: Bool { model != nil }

    /// COCO labels we treat as "vehicles". (This model spells motorcycle "motorbike".)
    static let vehicleLabels: Set<String> = ["car", "truck", "bus", "motorbike", "motorcycle", "bicycle"]

    private init() {
        let config = MLModelConfiguration()
        config.computeUnits = .all                       // Neural Engine when possible
        if let ml = try? YOLOv3Tiny(configuration: config).model {
            model = try? VNCoreMLModel(for: ml)
        } else {
            model = nil
        }
    }

    func detectVehicles(_ pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation, minConfidence: Float = 0.35) -> [ObjectHit] {
        guard let model = model else { return [] }
        let request = VNCoreMLRequest(model: model)
        request.imageCropAndScaleOption = .scaleFill     // whole frame, so boxes map 1:1 to the picture
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: orientation, options: [:])
        guard (try? handler.perform([request])) != nil else { return [] }
        return (request.results as? [VNRecognizedObjectObservation] ?? []).compactMap { o in
            guard let top = o.labels.first, top.confidence >= minConfidence,
                  Self.vehicleLabels.contains(top.identifier.lowercased()) else { return nil }
            return ObjectHit(label: top.identifier, confidence: top.confidence, box: o.boundingBox)
        }
    }
}
