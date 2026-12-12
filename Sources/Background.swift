import AppKit
import AVFoundation
import Vision
import CoreImage

struct BackgroundPreset {
    let name: String
    let file: String
}
let backgroundPresets = [
    BackgroundPreset(name: "Bright study", file: "background-study"),
    BackgroundPreset(name: "Soft nature", file: "background-nature"),
    BackgroundPreset(name: "Soft watercolor", file: "background-watercolor")
]
struct BackgroundSettings: Sendable {
    var mode: Int = 0 // original, blur, image
    var preset: Int = 0
    var strength: Double = 18
    var beauty: Double = 0 // 0 off ... 1 strongest
    static func load() -> BackgroundSettings {
        let d = UserDefaults.standard
        let savedStrength = d.object(forKey: "camera.background.strength") as? Double ?? 18
        let savedBeauty = d.object(forKey: "camera.beauty") as? Double ?? 0.5
        return BackgroundSettings(mode: min(2, max(0, d.integer(forKey: "camera.background.mode"))), preset: min(backgroundPresets.count-1, max(0, d.integer(forKey: "camera.background.preset"))), strength: min(40, max(4, savedStrength)), beauty: min(1, max(0, savedBeauty)))
    }
    func save() {
        let d = UserDefaults.standard
        d.set(mode, forKey: "camera.background.mode"); d.set(preset, forKey: "camera.background.preset"); d.set(strength, forKey: "camera.background.strength"); d.set(beauty, forKey: "camera.beauty")
    }
    var image: CIImage? {
        guard backgroundPresets.indices.contains(preset), let url = Bundle.main.url(forResource: backgroundPresets[preset].file, withExtension: "png") else { return nil }
        return CIImage(contentsOf: url, options: [.applyOrientationProperty: true])
    }
}

// Samples farther from the face's center line inside an ellipse, so the face looks narrower.
private let slimKernel: CIWarpKernel? = CIWarpKernel(source: """
kernel vec2 slim(vec2 center, vec2 radius, float amount) {
    vec2 d = destCoord() - center;
    vec2 n = d / radius;
    float r2 = dot(n, n);
    float w = r2 < 1.0 ? (1.0 - r2) * (1.0 - r2) : 0.0;
    return vec2(center.x + d.x * (1.0 + amount * w), destCoord().y);
}
""")

// Accessed exclusively by Recorder.effectsQueue. Vision never blocks audio or encoding.
final class BackgroundProcessor {
    let context = CIContext(options: [.cacheIntermediates: false])
    let request: VNGeneratePersonSegmentationRequest = {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .balanced
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return request
    }()
    var settings = BackgroundSettings()
    var replacement: CIImage?
    var lastProcessed: Double = 0
    var lastWarning: String?
    let faceRequest = VNDetectFaceRectanglesRequest()
    var faces: [CGRect] = []
    var frameCount = 0

    func update(_ value: BackgroundSettings) {
        settings = value; replacement = value.mode == 2 ? value.image : nil
        lastProcessed = 0; lastWarning = nil; faces = []; frameCount = 0
    }
    /// Face rectangles in image coordinates; refreshed every third frame to keep the camera responsive.
    func detectFaces(in image: CIImage) -> [CGRect] {
        frameCount += 1
        guard frameCount % 3 == 1 else { return faces }
        if (try? VNImageRequestHandler(ciImage: image, orientation: .up, options: [:]).perform([faceRequest])) != nil {
            let b = image.extent
            faces = (faceRequest.results ?? []).map { VNImageRectForNormalizedRect($0.boundingBox, Int(b.width), Int(b.height)).offsetBy(dx: b.minX, dy: b.minY) }
        }
        return faces
    }
    /// Portrait touch-up: slimmer lower face, smoothed skin, brighter, cooler and slightly rosy tone.
    static func beautify(_ image: CIImage, amount: Double, faces: [CGRect]) -> CIImage {
        guard amount > 0.01 else { return image }
        let bounds = image.extent, b = CGFloat(amount)
        var out = image
        for face in faces {
            // Narrow the cheeks and jaw horizontally; the warp fades to zero at the ellipse edge.
            let center = CGPoint(x: face.midX, y: face.minY + face.height * 0.32)
            let rx = face.width * 0.8, ry = face.height * 0.62
            if let kernel = slimKernel {
                out = kernel.apply(extent: bounds, roiCallback: { _, rect in rect.insetBy(dx: -rx, dy: -4) }, image: out,
                                   arguments: [CIVector(x: center.x, y: center.y), CIVector(x: rx, y: ry), 0.11 * b])?.cropped(to: bounds) ?? out
            }
        }
        if !faces.isEmpty {
            // Smooth skin inside soft ellipses around each face; keep the rest of the frame sharp.
            let radius = max(1.5, bounds.width / 960 * 5)
            let blurred = out.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius]).cropped(to: bounds)
            let smooth = blurred.applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: out, kCIInputTimeKey: 1 - 0.55 * b])
            var mask = CIImage(color: .black).cropped(to: bounds)
            for face in faces {
                let side = max(face.width, face.height)
                let spot = CIFilter(name: "CIRadialGradient", parameters: [
                    kCIInputCenterKey: CIVector(x: face.midX, y: face.midY - face.height * 0.05),
                    "inputRadius0": side * 0.42, "inputRadius1": side * 0.72,
                    "inputColor0": CIColor.white, "inputColor1": CIColor.black
                ])!.outputImage!.cropped(to: bounds)
                mask = spot.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: mask])
            }
            out = smooth.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: out, kCIInputMaskImageKey: mask]).cropped(to: bounds)
        }
        // Brighter, lifted shadows, less yellow, a touch of pink.
        out = out.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 0.28 * b])
        out = out.applyingFilter("CIToneCurve", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0.03 * b), "inputPoint1": CIVector(x: 0.25, y: 0.25 + 0.05 * b),
            "inputPoint2": CIVector(x: 0.5, y: 0.5 + 0.04 * b), "inputPoint3": CIVector(x: 0.75, y: 0.75 + 0.02 * b),
            "inputPoint4": CIVector(x: 1, y: 1)
        ])
        out = out.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1 - 0.12 * b, kCIInputContrastKey: 1 - 0.04 * b, kCIInputBrightnessKey: 0])
        out = out.applyingFilter("CITemperatureAndTint", parameters: [
            "inputNeutral": CIVector(x: 6500, y: 0), "inputTargetNeutral": CIVector(x: 6500 + 700 * b, y: -14 * b)
        ])
        return out.cropped(to: bounds)
    }
    static func fit(_ image: CIImage, to bounds: CGRect) -> CIImage {
        var image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        let scale = max(bounds.width / image.extent.width, bounds.height / image.extent.height)
        image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return image.transformed(by: CGAffineTransform(translationX: bounds.midX - image.extent.midX, y: bounds.midY - image.extent.midY)).cropped(to: bounds)
    }
    static func blend(_ image: CIImage, mask: CIImage, settings: BackgroundSettings, replacement: CIImage?) -> CIImage {
        let bounds = image.extent
        let background: CIImage
        if settings.mode == 1 {
            background = image.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: settings.strength]).cropped(to: bounds)
        } else {
            background = replacement.map { fit($0, to: bounds) } ?? CIImage(color: CIColor(red: 0.87, green: 0.9, blue: 0.94)).cropped(to: bounds)
        }
        let scaledMask = mask.transformed(by: CGAffineTransform(scaleX: bounds.width / mask.extent.width, y: bounds.height / mask.extent.height))
            .clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 0.7]).cropped(to: bounds)
        return image.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: background, kCIInputMaskImageKey: scaledMask]).cropped(to: bounds)
    }
    func process(_ pixel: CVPixelBuffer) -> (CIImage, String?)? {
        let now = ProcessInfo.processInfo.systemUptime
        // Keep segmentation responsive without queuing old camera frames.
        guard now - lastProcessed >= 1.0 / (settings.mode == 0 ? 30 : 15) else { return nil }
        lastProcessed = now
        var image = CIImage(cvPixelBuffer: pixel)
        let scale = min(1, 960 / image.extent.width)
        image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        if settings.beauty > 0.01 { image = Self.beautify(image, amount: settings.beauty, faces: detectFaces(in: image)) }
        guard settings.mode != 0 else { return (image, nil) }
        do {
            // The request and rendering use the same upright image coordinates.
            try VNImageRequestHandler(ciImage: image, orientation: .up, options: [:]).perform([request])
            guard let observation = request.results?.first else { throw StudioError(message: "Person detection is unavailable. The original background is hidden.") }
            if settings.mode == 2 && replacement == nil { throw StudioError(message: "Background image unavailable. The original background is hidden.") }
            let mask = CIImage(cvPixelBuffer: observation.pixelBuffer)
            return (Self.blend(image, mask: mask, settings: settings, replacement: replacement), nil)
        } catch {
            // Never expose the untreated room when an effect is selected but fails.
            let safe = replacement.map { Self.fit($0, to: image.extent) } ?? CIImage(color: CIColor(red: 0.87, green: 0.9, blue: 0.94)).cropped(to: image.extent)
            return (safe, "Background processing unavailable. The original picture is hidden. Choose Original background or try again.")
        }
    }
}

final class BackgroundPanel: NSObject {
    let panel: NSPanel
    let mode = NSPopUpButton()
    let strength = NSSlider(value: 18, minValue: 4, maxValue: 40, target: nil, action: nil)
    let heading = NSTextField(labelWithString: "")
    let strengthLabel = NSTextField(labelWithString: "")
    let beauty = NSSlider(value: 0.5, minValue: 0, maxValue: 1, target: nil, action: nil)
    let beautyLabel = NSTextField(labelWithString: "")
    let note = NSTextField(wrappingLabelWithString: "")
    let warning = NSTextField(wrappingLabelWithString: "")
    var buttons: [NSButton] = []
    var settings: BackgroundSettings
    var onChange: ((BackgroundSettings) -> Void)?
    init(settings: BackgroundSettings) {
        self.settings = settings
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 400), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        panel.isReleasedWhenClosed = false; panel.level = .floating
        let root = NSStackView(); root.orientation = .vertical; root.alignment = .leading; root.spacing = 16
        root.edgeInsets = NSEdgeInsets(top: 24, left: 24, bottom: 24, right: 24)
        panel.contentView = root
        root.addArrangedSubview(heading)
        mode.target = self; mode.action = #selector(modeChanged)
        mode.widthAnchor.constraint(equalToConstant: 500).isActive = true; root.addArrangedSubview(mode)
        let sliderRow = NSStackView(views: [strengthLabel, strength]); sliderRow.spacing = 16
        strength.widthAnchor.constraint(equalToConstant: 320).isActive = true
        strength.target = self; strength.action = #selector(strengthChanged); strength.doubleValue = settings.strength
        root.addArrangedSubview(sliderRow)
        let beautyRow = NSStackView(views: [beautyLabel, beauty]); beautyRow.spacing = 16
        beauty.widthAnchor.constraint(equalToConstant: 320).isActive = true
        beauty.target = self; beauty.action = #selector(beautyChanged); beauty.doubleValue = settings.beauty
        root.addArrangedSubview(beautyRow)
        let presets = NSStackView(); presets.spacing = 12
        for (i, preset) in backgroundPresets.enumerated() {
            let button = NSButton(title: L(preset.name), target: self, action: #selector(presetSelected(_:)))
            button.tag = i; button.imagePosition = .imageAbove; button.imageScaling = .scaleProportionallyDown
            button.setButtonType(.toggle); button.bezelStyle = .regularSquare
            if let url = Bundle.main.url(forResource: preset.file, withExtension: "png") {
                let image = NSImage(contentsOf: url); image?.size = NSSize(width: 144, height: 81); button.image = image
            }
            button.widthAnchor.constraint(equalToConstant: 156).isActive = true
            button.heightAnchor.constraint(equalToConstant: 118).isActive = true
            buttons.append(button); presets.addArrangedSubview(button)
        }
        root.addArrangedSubview(presets)
        note.preferredMaxLayoutWidth = 500; note.font = .systemFont(ofSize: 12); note.textColor = .secondaryLabelColor
        warning.preferredMaxLayoutWidth = 500; warning.font = .systemFont(ofSize: 12); warning.textColor = .systemOrange
        root.addArrangedSubview(note); root.addArrangedSubview(warning)
        applyLanguage()
    }
    func applyLanguage() {
        panel.title = L("Camera background")
        heading.stringValue = L("Choose your camera background")
        mode.removeAllItems(); mode.addItems(withTitles: [L("Original background"), L("Blur background"), L("Image background")]); mode.selectItem(at: settings.mode)
        strengthLabel.stringValue = L("Blur strength")
        beautyLabel.stringValue = L("Portrait touch-up")
        for (i, b) in buttons.enumerated() { b.title = L(backgroundPresets[i].name) }
        note.stringValue = L("Effects appear in the preview and recording. Processed on your Mac; hair, fingers and fast movement may have imperfect edges.")
        refresh()
    }
    func refresh() {
        mode.selectItem(at: settings.mode); strength.isEnabled = settings.mode == 1
        for (i, button) in buttons.enumerated() { button.state = settings.mode == 2 && settings.preset == i ? .on : .off }
    }
    func notify() { settings.save(); refresh(); onChange?(settings) }
    @objc func modeChanged() { settings.mode = mode.indexOfSelectedItem; notify() }
    @objc func strengthChanged() { settings.strength = strength.doubleValue; notify() }
    @objc func beautyChanged() { settings.beauty = beauty.doubleValue; notify() }
    @objc func presetSelected(_ sender: NSButton) { settings.mode = 2; settings.preset = sender.tag; notify() }
    func show() { panel.center(); panel.makeKeyAndOrderFront(nil) }
}
func runBackgroundTests(photoPath: String, outputPath: String) throws {
    let fm = FileManager.default
    let folder = URL(fileURLWithPath: outputPath)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let context = CIContext(options: [.cacheIntermediates: false])
    let bounds = CGRect(x: 0, y: 0, width: 320, height: 240)
    let stripes = CIFilter(name: "CIStripesGenerator", parameters: ["inputCenter": CIVector(x: 0, y: 0), "inputColor0": CIColor.white, "inputColor1": CIColor.black, "inputWidth": 10, "inputSharpness": 1])!.outputImage!.cropped(to: bounds)
    let subjectRect = CGRect(x: 110, y: 50, width: 100, height: 140)
    let subject = CIImage(color: CIColor(red: 1, green: 0, blue: 0)).cropped(to: subjectRect).composited(over: stripes)
    let mask = CIImage(color: CIColor.white).cropped(to: subjectRect).composited(over: CIImage(color: CIColor.black).cropped(to: bounds))
    func pixel(_ image: CIImage, _ x: Int, _ y: Int) throws -> NSColor {
        guard let cg = context.createCGImage(image, from: bounds), let c = NSBitmapImageRep(cgImage: cg).colorAt(x: x, y: y) else { throw StudioError(message: "Test pixel read failed") }
        return c
    }
    let blur = BackgroundProcessor.blend(subject, mask: mask, settings: BackgroundSettings(mode: 1, preset: 0, strength: 20), replacement: nil)
    let face = try pixel(blur, 160, 120), blurredStripe = try pixel(blur, 35, 120)
    guard face.redComponent > 0.9, face.greenComponent < 0.05, blurredStripe.redComponent > 0.2, blurredStripe.redComponent < 0.8 else { throw StudioError(message: "Blur must preserve subject and soften background") }
    let replaced = BackgroundProcessor.blend(subject, mask: mask, settings: BackgroundSettings(mode: 2), replacement: CIImage(color: CIColor(red: 0, green: 0, blue: 1)).cropped(to: bounds))
    let outside = try pixel(replaced, 35, 120), inside = try pixel(replaced, 160, 120)
    guard outside.blueComponent > 0.9, outside.redComponent < 0.05, inside.redComponent > 0.9 else { throw StudioError(message: "Image replacement must preserve subject") }
    guard let photo = CIImage(contentsOf: URL(fileURLWithPath: photoPath)) else { throw StudioError(message: "Test portrait missing") }
    var buffer: CVPixelBuffer?
    guard CVPixelBufferCreate(nil, Int(photo.extent.width), Int(photo.extent.height), kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer) == kCVReturnSuccess, let buffer else { throw StudioError(message: "Test buffer failed") }
    context.render(photo, to: buffer)
    let processor = BackgroundProcessor()
    for (name, settings) in [
        ("original", BackgroundSettings()),
        ("blur", BackgroundSettings(mode: 1, strength: 28)),
        ("study", BackgroundSettings(mode: 2, preset: 0)),
        ("nature", BackgroundSettings(mode: 2, preset: 1)),
        ("watercolor", BackgroundSettings(mode: 2, preset: 2))
    ] {
        processor.update(settings)
        guard let (image, warning) = processor.process(buffer), warning == nil,
              let cg = context.createCGImage(image, from: image.extent),
              let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { throw StudioError(message: "Vision effect failed: \(name)") }
        try png.write(to: folder.appendingPathComponent(name + ".png"))
        if settings.mode != 0 {
            guard let observation = processor.request.results?.first else { throw StudioError(message: "No segmentation mask") }
            let maskImage = CIImage(cvPixelBuffer: observation.pixelBuffer)
            let average = maskImage.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: maskImage.extent)])
            var bytes: [UInt8] = [0,0,0,0]
            context.render(average, toBitmap: &bytes, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            guard bytes[0] > 15, bytes[0] < 240 else { throw StudioError(message: "Mask should contain both a person and a background") }
        }
    }
    print("PASS: blur/replacement foreground preservation; Vision person mask; all 3 bundled backgrounds; preview image rendering")
}
