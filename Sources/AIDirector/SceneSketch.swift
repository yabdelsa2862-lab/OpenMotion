import UIKit

/// Draws what the app knows onto the small camera picture, so Apple Intelligence can match the letters and
/// numbers in the text to what it sees: people as yellow boxes with their letter, objects as blue boxes with
/// their number, and a red arrow from a pointing fingertip.
enum SceneSketch {
    struct Mark { let box: CGRect; let tag: String; let person: Bool }   // box in 0...1, origin top-left

    static func draw(_ image: CGImage, marks: [Mark], arrow: (from: CGPoint, dir: CGVector)? = nil) -> CGImage {
        let size = CGSize(width: image.width, height: image.height)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        let out = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            let c = ctx.cgContext
            UIImage(cgImage: image).draw(in: CGRect(origin: .zero, size: size))
            for m in marks {
                let r = CGRect(x: m.box.minX * size.width, y: m.box.minY * size.height,
                               width: m.box.width * size.width, height: m.box.height * size.height)
                let color: UIColor = m.person ? .systemYellow : .systemBlue
                c.setStrokeColor(color.cgColor); c.setLineWidth(3); c.stroke(r)
                let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.boldSystemFont(ofSize: 22), .foregroundColor: UIColor.black]
                let text = m.tag as NSString
                let ts = text.size(withAttributes: attrs)
                let tag = CGRect(x: r.minX, y: max(0, r.minY - ts.height), width: ts.width + 8, height: ts.height)
                color.setFill(); c.fill(tag)
                text.draw(at: CGPoint(x: tag.minX + 4, y: tag.minY), withAttributes: attrs)
            }
            if let a = arrow {
                let p0 = CGPoint(x: a.from.x * size.width, y: a.from.y * size.height)
                let len = max(size.width, size.height) * 0.6
                let p1 = CGPoint(x: p0.x + a.dir.dx * len, y: p0.y + a.dir.dy * len)
                c.setStrokeColor(UIColor.systemRed.cgColor); c.setLineWidth(5)
                c.move(to: p0); c.addLine(to: p1); c.strokePath()
                c.setFillColor(UIColor.systemRed.cgColor); c.fillEllipse(in: CGRect(x: p0.x - 7, y: p0.y - 7, width: 14, height: 14))
            }
        }
        return out.cgImage ?? image
    }
}
