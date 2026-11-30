import CoreImage
import CoreVideo
import Foundation
import UIKit

/// The match score. Saved between launches.
struct ScoreState: Codable, Equatable {
    var home = "Home"
    var away = "Away"
    var homeScore = 0
    var awayScore = 0
    var period = 1               // 1 = first half, 2 = second half
    var showInVideo = false      // draw the scoreboard into the recording and the stream

    private static let storageKey = "score.v1"

    static func load() -> ScoreState {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let saved = try? JSONDecoder().decode(ScoreState.self, from: data) else {
            return ScoreState()
        }
        return saved
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: ScoreState.storageKey)
        }
    }

    var periodText: String {
        return period == 2 ? "2nd half" : "1st half"
    }

    static func cleanName(_ text: String, fallback: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return fallback
        }
        return String(trimmed.prefix(16))
    }
}

/// Draws the scoreboard into the top-left corner of every video frame, before
/// the frame goes to the recording and the live stream.
///
/// The picture of the scoreboard is made on the main thread only when something
/// changes (a score, a name, the clock every second). Each frame then only
/// copies that small picture into the frame, which is cheap.
final class ScoreOverlay {
    private let lock = NSLock()
    private var image: CIImage?
    private var rect = CGRect.zero
    private var frameWidth = 0
    private var frameHeight = 0
    private var failed = false
    private let context = CIContext(options: [.cacheIntermediates: false])

    /// Main thread. `width` and `height` are the camera frame size.
    func update(score: ScoreState, clock: String, width: Int, height: Int) {
        guard score.showInVideo, width > 0, height > 0 else {
            lock.lock()
            image = nil
            lock.unlock()
            return
        }
        let unit = CGFloat(width) / 1920.0
        let picture = ScoreOverlay.render(score: score, clock: clock, unit: unit)
        guard let cgImage = picture.cgImage else { return }
        let margin = (36.0 * unit).rounded()
        // Even positions keep the colour (chroma) samples of the video lined up.
        let x = (margin / 2.0).rounded() * 2.0
        let y = ((CGFloat(height) - CGFloat(cgImage.height) - margin) / 2.0).rounded() * 2.0
        let placed = CIImage(cgImage: cgImage).transformed(by: CGAffineTransform(translationX: x, y: y))
        lock.lock()
        image = placed
        rect = placed.extent
        frameWidth = width
        frameHeight = height
        lock.unlock()
    }

    /// Capture queue. Copies the scoreboard into the frame.
    func draw(on pixelBuffer: CVPixelBuffer) {
        lock.lock()
        let current = image
        let area = rect
        let width = frameWidth
        let height = frameHeight
        let broken = failed
        lock.unlock()
        guard let overlay = current, !broken,
              CVPixelBufferGetWidth(pixelBuffer) == width,
              CVPixelBufferGetHeight(pixelBuffer) == height else { return }
        let destination = CIRenderDestination(pixelBuffer: pixelBuffer)
        do {
            let task = try context.startTask(toRender: overlay, from: area, to: destination, at: area.origin)
            _ = try task.waitUntilCompleted()
        } catch {
            // Never risk the recording for the scoreboard: stop drawing it.
            lock.lock()
            failed = true
            lock.unlock()
        }
    }

    /// The scoreboard picture. `unit` is 1 for a 1920 wide video, 2 for 4K.
    private static func render(score: ScoreState, clock: String, unit u: CGFloat) -> UIImage {
        let nameWidth = 250.0 * u
        let scoreWidth = 76.0 * u
        let clockWidth = 170.0 * u
        let stripe = 8.0 * u
        let height = (68.0 * u / 2.0).rounded() * 2.0
        let width = ((stripe + nameWidth * 2.0 + scoreWidth * 2.0 + clockWidth) / 2.0).rounded() * 2.0
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        let dark = UIColor(red: 0.05, green: 0.09, blue: 0.07, alpha: 1.0)
        let darker = UIColor(red: 0.02, green: 0.05, blue: 0.04, alpha: 1.0)
        let gold = UIColor(red: 0.96, green: 0.71, blue: 0.13, alpha: 1.0)
        let green = UIColor(red: 0.18, green: 0.70, blue: 0.42, alpha: 1.0)

        return renderer.image { context in
            dark.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            gold.setFill()
            context.fill(CGRect(x: 0, y: 0, width: stripe, height: height))

            var x = stripe
            draw(score.home, in: CGRect(x: x, y: 0, width: nameWidth, height: height),
                 size: 27 * u, weight: .bold, color: .white, align: .right, inset: 14 * u)
            x += nameWidth
            gold.setFill()
            context.fill(CGRect(x: x, y: 0, width: scoreWidth, height: height))
            draw("\(score.homeScore)", in: CGRect(x: x, y: 0, width: scoreWidth, height: height),
                 size: 36 * u, weight: .heavy, color: .black, align: .center, inset: 0)
            x += scoreWidth
            green.setFill()
            context.fill(CGRect(x: x, y: 0, width: scoreWidth, height: height))
            draw("\(score.awayScore)", in: CGRect(x: x, y: 0, width: scoreWidth, height: height),
                 size: 36 * u, weight: .heavy, color: .black, align: .center, inset: 0)
            x += scoreWidth
            draw(score.away, in: CGRect(x: x, y: 0, width: nameWidth, height: height),
                 size: 27 * u, weight: .bold, color: .white, align: .left, inset: 14 * u)
            x += nameWidth
            darker.setFill()
            context.fill(CGRect(x: x, y: 0, width: clockWidth, height: height))
            draw(clock, in: CGRect(x: x, y: 4 * u, width: clockWidth, height: height * 0.62),
                 size: 30 * u, weight: .bold, color: .white, align: .center, inset: 0, monospaced: true)
            draw(score.periodText.uppercased(), in: CGRect(x: x, y: height * 0.62, width: clockWidth, height: height * 0.38),
                 size: 14 * u, weight: .semibold, color: gold, align: .center, inset: 0)
        }
    }

    private static func draw(_ text: String, in box: CGRect, size: CGFloat, weight: UIFont.Weight,
                             color: UIColor, align: NSTextAlignment, inset: CGFloat, monospaced: Bool = false) {
        let font = monospaced
            ? UIFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
            : UIFont.systemFont(ofSize: size, weight: weight)
        let style = NSMutableParagraphStyle()
        style.alignment = align
        style.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: style]
        let lineHeight = font.lineHeight
        let area = CGRect(x: box.minX + inset, y: box.midY - lineHeight / 2.0,
                          width: box.width - inset * 2.0, height: lineHeight)
        (text as NSString).draw(in: area, withAttributes: attributes)
    }
}

/// Draws the club name as a see-through badge into the bottom-right corner of
/// every video frame, before the frame goes to the recording and the live stream.
///
/// The badge is drawn once (when the text or the frame size changes) and turned
/// into ready-to-mix brightness (Y) and colour (CbCr) values. Each frame then only
/// mixes those values into the corner on the CPU, which is a small amount of work.
final class WatermarkOverlay {
    /// How visible the whole badge is: 1 = solid, 0 = invisible.
    static let opacity = 0.72

    private final class Plan {
        let frameWidth: Int
        let frameHeight: Int
        let x: Int                 // top-left corner of the badge in the frame (even)
        let y: Int
        let width: Int             // badge size (even)
        let height: Int
        let lumaKeep: [UInt32]     // 256 - alpha, per pixel
        let lumaAdd: [UInt32]      // Y * alpha, per pixel
        let chromaKeep: [UInt32]   // the same for each 2x2 block of colour
        let cbAdd: [UInt32]
        let crAdd: [UInt32]

        init(frameWidth: Int, frameHeight: Int, x: Int, y: Int, width: Int, height: Int,
             lumaKeep: [UInt32], lumaAdd: [UInt32], chromaKeep: [UInt32], cbAdd: [UInt32], crAdd: [UInt32]) {
            self.frameWidth = frameWidth
            self.frameHeight = frameHeight
            self.x = x
            self.y = y
            self.width = width
            self.height = height
            self.lumaKeep = lumaKeep
            self.lumaAdd = lumaAdd
            self.chromaKeep = chromaKeep
            self.cbAdd = cbAdd
            self.crAdd = crAdd
        }
    }

    private let lock = NSLock()
    private var plan: Plan?
    private var lastText = ""
    private var lastWidth = 0
    private var lastHeight = 0

    /// Main thread. `width` and `height` are the camera frame size.
    func update(text: String, enabled: Bool, width: Int, height: Int) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard enabled, !clean.isEmpty, width > 0, height > 0 else {
            lock.lock()
            plan = nil
            lock.unlock()
            lastText = ""
            return
        }
        if clean == lastText && width == lastWidth && height == lastHeight {
            return
        }
        let newPlan = WatermarkOverlay.makePlan(text: clean, width: width, height: height)
        lock.lock()
        plan = newPlan
        lock.unlock()
        lastText = newPlan == nil ? "" : clean
        lastWidth = width
        lastHeight = height
    }

    /// Capture queue. Mixes the badge into the frame.
    func draw(on pixelBuffer: CVPixelBuffer) {
        lock.lock()
        let current = plan
        lock.unlock()
        guard let p = current,
              CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferGetPlaneCount(pixelBuffer) == 2,
              CVPixelBufferGetWidth(pixelBuffer) == p.frameWidth,
              CVPixelBufferGetHeight(pixelBuffer) == p.frameHeight else { return }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let lumaBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let chromaBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else { return }
        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        let lumaPlane = lumaBase.assumingMemoryBound(to: UInt8.self)
        let chromaPlane = chromaBase.assumingMemoryBound(to: UInt8.self)

        p.lumaKeep.withUnsafeBufferPointer { keep in
            p.lumaAdd.withUnsafeBufferPointer { add in
                for row in 0..<p.height {
                    let line = lumaPlane + (p.y + row) * lumaStride + p.x
                    let start = row * p.width
                    for column in 0..<p.width {
                        let k = keep[start + column]
                        if k >= 256 { continue }
                        let mixed = (UInt32(line[column]) * k + add[start + column]) >> 8
                        line[column] = UInt8(truncatingIfNeeded: min(mixed, 255))
                    }
                }
            }
        }
        let blocksWide = p.width / 2
        p.chromaKeep.withUnsafeBufferPointer { keep in
            p.cbAdd.withUnsafeBufferPointer { cbAdd in
                p.crAdd.withUnsafeBufferPointer { crAdd in
                    for row in 0..<(p.height / 2) {
                        // Cb and Cr sit next to each other, one pair per 2x2 block.
                        let line = chromaPlane + (p.y / 2 + row) * chromaStride + p.x
                        let start = row * blocksWide
                        for block in 0..<blocksWide {
                            let k = keep[start + block]
                            if k >= 256 { continue }
                            let cb = (UInt32(line[block * 2]) * k + cbAdd[start + block]) >> 8
                            let cr = (UInt32(line[block * 2 + 1]) * k + crAdd[start + block]) >> 8
                            line[block * 2] = UInt8(truncatingIfNeeded: min(cb, 255))
                            line[block * 2 + 1] = UInt8(truncatingIfNeeded: min(cr, 255))
                        }
                    }
                }
            }
        }
    }

    // MARK: - Preparing the badge

    private static func makePlan(text: String, width: Int, height: Int) -> Plan? {
        let unit = CGFloat(width) / 1920.0
        guard let badge = render(text: text, unit: unit) else { return nil }
        let w = badge.width
        let h = badge.height
        let margin = Int((36.0 * unit).rounded())
        let x = (width - w - margin) / 2 * 2
        let y = (height - h - margin) / 2 * 2
        guard w >= 2, h >= 2, w % 2 == 0, h % 2 == 0, x >= 0, y >= 0 else { return nil }

        // The badge as RGBA bytes, top row first, colours multiplied by alpha.
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let drawn: Bool = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return false
            }
            context.draw(badge, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }

        // Turn each pixel into video-range BT.709 Y, Cb, Cr and a 0...256 alpha.
        let count = w * h
        var alpha = [UInt32](repeating: 0, count: count)
        var cbValue = [Double](repeating: 128.0, count: count)
        var crValue = [Double](repeating: 128.0, count: count)
        var lumaKeep = [UInt32](repeating: 256, count: count)
        var lumaAdd = [UInt32](repeating: 0, count: count)
        for i in 0..<count {
            let a = Double(rgba[i * 4 + 3])
            if a <= 0 { continue }
            let r = min(Double(rgba[i * 4]) / a, 1.0)
            let g = min(Double(rgba[i * 4 + 1]) / a, 1.0)
            let b = min(Double(rgba[i * 4 + 2]) / a, 1.0)
            let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
            let a256 = UInt32((a / 255.0 * opacity * 256.0).rounded())
            alpha[i] = a256
            lumaKeep[i] = 256 - a256
            lumaAdd[i] = UInt32(((16.0 + 219.0 * luma) * Double(a256)).rounded())
            cbValue[i] = 128.0 + 224.0 * (b - luma) / 1.8556
            crValue[i] = 128.0 + 224.0 * (r - luma) / 1.5748
        }
        let blocksWide = w / 2
        let blocks = blocksWide * (h / 2)
        var chromaKeep = [UInt32](repeating: 256, count: blocks)
        var cbAdd = [UInt32](repeating: 0, count: blocks)
        var crAdd = [UInt32](repeating: 0, count: blocks)
        for row in 0..<(h / 2) {
            for block in 0..<blocksWide {
                var alphaSum: UInt32 = 0
                var cbSum = 0.0
                var crSum = 0.0
                for (dx, dy) in [(0, 0), (1, 0), (0, 1), (1, 1)] {
                    let i = (row * 2 + dy) * w + block * 2 + dx
                    alphaSum += alpha[i]
                    cbSum += cbValue[i] * Double(alpha[i])
                    crSum += crValue[i] * Double(alpha[i])
                }
                if alphaSum == 0 { continue }
                let j = row * blocksWide + block
                chromaKeep[j] = 256 - (alphaSum + 2) / 4
                cbAdd[j] = UInt32((cbSum / 4.0).rounded())
                crAdd[j] = UInt32((crSum / 4.0).rounded())
            }
        }
        return Plan(frameWidth: width, frameHeight: height, x: x, y: y, width: w, height: h,
                    lumaKeep: lumaKeep, lumaAdd: lumaAdd, chromaKeep: chromaKeep, cbAdd: cbAdd, crAdd: crAdd)
    }

    /// The badge: a slanted dark plate with a gold edge and a thin gold top line, the
    /// first word in heavy gold italics, two slanted bars, then the rest in spaced
    /// white italics. `unit` is 1 for a 1920 wide video, 2 for 4K.
    private static func render(text: String, unit u: CGFloat) -> CGImage? {
        let parts = text.split(separator: " ", maxSplits: 1).map(String.init)
        let first = parts.first ?? text
        let rest = parts.count > 1 ? parts[1] : ""

        let gold = UIColor(red: 0.96, green: 0.71, blue: 0.13, alpha: 1.0)
        let dark = UIColor(red: 0.04, green: 0.086, blue: 0.063, alpha: 1.0)
        let firstFont = italic(size: 36 * u, weight: .black)
        let restFont = italic(size: 26 * u, weight: .bold)
        let kern = 3 * u
        let firstAttributes: [NSAttributedString.Key: Any] = [.font: firstFont, .foregroundColor: gold]
        let restAttributes: [NSAttributedString.Key: Any] = [.font: restFont, .foregroundColor: UIColor.white, .kern: kern]
        let firstWidth = (first as NSString).size(withAttributes: firstAttributes).width
        let restWidth = rest.isEmpty ? 0 : (rest as NSString).size(withAttributes: restAttributes).width - kern

        let height = (64 * u / 2).rounded() * 2
        let slant = 16 * u
        let edge = 7 * u
        let barWidth = 4 * u
        let barGap = 5 * u
        let firstX = slant + edge + 14 * u
        let barsX = firstX + firstWidth + 10 * u
        let restX = rest.isEmpty ? barsX : barsX + barWidth * 2 + barGap + 10 * u
        let width = ((restX + restWidth + 18 * u + slant) / 2).rounded() * 2

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        let image = renderer.image { context in
            func fill(_ points: [CGPoint], _ color: UIColor) {
                let path = UIBezierPath()
                path.move(to: points[0])
                for point in points.dropFirst() {
                    path.addLine(to: point)
                }
                path.close()
                color.setFill()
                path.fill()
            }
            // Plate, gold edge, thin gold line along the top.
            fill([CGPoint(x: slant, y: 0), CGPoint(x: width, y: 0),
                  CGPoint(x: width - slant, y: height), CGPoint(x: 0, y: height)], dark.withAlphaComponent(0.55))
            fill([CGPoint(x: slant, y: 0), CGPoint(x: slant + edge, y: 0),
                  CGPoint(x: edge, y: height), CGPoint(x: 0, y: height)], gold.withAlphaComponent(0.94))
            let line = 2 * u
            fill([CGPoint(x: slant, y: 0), CGPoint(x: width, y: 0),
                  CGPoint(x: width - slant * line / height, y: line), CGPoint(x: slant - slant * line / height, y: line)],
                 gold.withAlphaComponent(0.67))

            // Text on a shared baseline.
            let baseline = height / 2 + 12 * u
            (first as NSString).draw(at: CGPoint(x: firstX, y: baseline - firstFont.ascender), withAttributes: firstAttributes)
            if !rest.isEmpty {
                let top = 18 * u
                let bottom = height - 18 * u
                let lean = (bottom - top) * 0.25
                for index in 0..<2 {
                    let x = barsX + CGFloat(index) * (barWidth + barGap)
                    fill([CGPoint(x: x + lean, y: top), CGPoint(x: x + lean + barWidth, y: top),
                          CGPoint(x: x + barWidth, y: bottom), CGPoint(x: x, y: bottom)],
                         index == 0 ? gold : UIColor.white.withAlphaComponent(0.78))
                }
                (rest as NSString).draw(at: CGPoint(x: restX, y: baseline - restFont.ascender), withAttributes: restAttributes)
            }
            _ = context
        }
        return image.cgImage
    }

    private static func italic(size: CGFloat, weight: UIFont.Weight) -> UIFont {
        let upright = UIFont.systemFont(ofSize: size, weight: weight)
        guard let descriptor = upright.fontDescriptor.withSymbolicTraits(.traitItalic) else {
            return upright
        }
        return UIFont(descriptor: descriptor, size: size)
    }
}
