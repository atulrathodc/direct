import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import CoreImage
import CryptoKit
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import Vision

struct VisibleWindowInfo {
    let ownerName: String
    let bundleID: String
    let title: String
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    let pid: pid_t

    var compactDescription: String {
        let t = title.isEmpty ? "(untitled)" : "\"\(title)\""
        return "\(ownerName) \(t) @(\(Int(x)),\(Int(y)) \(Int(width))x\(Int(height)))"
    }
}

struct ScreenTextLine {
    let text: String
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    var compactDescription: String {
        "\"\(text)\" @(\(Int(x)),\(Int(y)))"
    }
}

struct ScreenSnapshot {
    let frontmostAppName: String
    let frontmostBundleID: String
    let frontmostPID: pid_t
    let screenSize: CGSize
    let visibleWindows: [VisibleWindowInfo]
    let ocrLines: [ScreenTextLine]
    let elements: [UIElementNode]
    let elementRefs: [Int: AXUIElement]
    let jpegBase64: String?
    let frameChanged: Bool
    let frameHash: String
    let secondsSinceLastChange: Double
    let captureNote: String?
}

final class ScreenAndAXCapture {
    private var lastFrameHash: String = ""
    private var lastChangeDate: Date = Date()
    private var latestLiveJPEG: Data? = nil
    private var latestLiveCGImage: CGImage? = nil
    private var liveFeedTask: Task<Void, Never>?

    // MARK: - Continuous Live Screen Feed (Skydive-style Real-Time Watcher)

    func startLiveFeed(
        targetBundleIDProvider: @escaping () -> String?,
        excludedBundleIDsProvider: @escaping () -> [String] = { [] },
        frameIntervalNs: UInt64 = 450_000_000,
        onFrameUpdate: @escaping (Bool, Int) -> Void
    ) {
        stopLiveFeed()
        let interval = max(150_000_000, frameIntervalNs)
        liveFeedTask = Task.detached(priority: .utility) { [weak self] in
            var frameCount = 0
            while !Task.isCancelled {
                guard let self = self else { return }
                if CGPreflightScreenCaptureAccess() {
                    let bid = targetBundleIDProvider()
                    let excluded = excludedBundleIDsProvider()
                    if let cgImg = await self.captureWithScreenCaptureKit(targetBundleID: bid, excludedBundleIDs: excluded),
                       let jpeg = self.encodeJPEG(cgImage: cgImg, maxWidth: 1440, quality: 0.65) {
                        let digest = SHA256.hash(data: jpeg)
                        let h = digest.compactMap { String(format: "%02x", $0) }.joined()
                        let changed = (h != self.lastFrameHash)
                        self.latestLiveCGImage = cgImg
                        self.latestLiveJPEG = jpeg
                        if changed {
                            self.lastChangeDate = Date()
                        }
                        frameCount += 1
                        onFrameUpdate(changed, frameCount)
                    }
                }
                try? await Task.sleep(nanoseconds: interval)
            }
        }
    }

    func stopLiveFeed() {
        liveFeedTask?.cancel()
        liveFeedTask = nil
    }

    /// Captures the current screen (via ScreenCaptureKit) + visible window list + Apple Vision OCR + redacted Accessibility tree.
    func capture(
        targetBundleID: String?,
        excludedBundleIDs: [String] = [],
        includeScreenshot: Bool,
        maxOCRLines: Int = 85
    ) async -> ScreenSnapshot {
        let myBundleID = Bundle.main.bundleIdentifier ?? "com.direct.macos"
        let excludedSet = Set(excludedBundleIDs + [myBundleID])
        let screenSize = await MainActor.run {
            NSScreen.main?.frame.size ?? CGSize(width: 1512, height: 982)
        }

        // 1. Enumerate all visible on-screen windows (works even without Accessibility!)
        let visibleWindows = listVisibleWindows(excludingBundleIDs: excludedSet)

        // 2. Pick the real frontmost user app (never Direct itself when popover/HUD is focused)
        let targetApp: NSRunningApplication? = await MainActor.run {
            if let bundleID = targetBundleID, !bundleID.isEmpty {
                return NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == bundleID }
            }
            if let front = NSWorkspace.shared.frontmostApplication,
               front.bundleIdentifier != myBundleID {
                return front
            }
            if let topWin = visibleWindows.first {
                return NSWorkspace.shared.runningApplications.first { $0.processIdentifier == topWin.pid }
            }
            return NSWorkspace.shared.frontmostApplication
        }

        let appName = targetApp?.localizedName ?? visibleWindows.first?.ownerName ?? "Desktop"
        let bundleID = targetApp?.bundleIdentifier ?? visibleWindows.first?.bundleID ?? ""
        let pid = targetApp?.processIdentifier ?? visibleWindows.first?.pid ?? 0

        // 3. Extract redacted Accessibility tree from target app
        var nodes: [UIElementNode] = []
        var refs: [Int: AXUIElement] = [:]
        var redactedFrames: [CGRect] = []
        let hasAX = AXIsProcessTrusted()
        if pid > 0, hasAX {
            let appElement = AXUIElementCreateApplication(pid)
            var nextId = 1
            collectElements(
                from: appElement,
                depth: 0,
                maxDepth: 7,
                maxNodes: 75,
                nextId: &nextId,
                nodes: &nodes,
                refs: &refs,
                redactedFrames: &redactedFrames
            )
        }

        // 4. Fresh ScreenCaptureKit frame (excluding Direct's own windows) + Vision OCR
        var jpegBase64: String? = nil
        var ocrLines: [ScreenTextLine] = []
        var hashInput = Data()
        var captureNote: String? = nil

        let hasScreenPerm = CGPreflightScreenCaptureAccess()
        if hasScreenPerm {
            let freshCG = await captureWithScreenCaptureKit(targetBundleID: targetBundleID, excludedBundleIDs: excludedBundleIDs)
            let cgToUse = freshCG ?? latestLiveCGImage

            if let cgImg = cgToUse {
                let frontWindowRect: CGRect? = visibleWindows.first.map {
                    CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height)
                }
                // Multi-pass Retina + Canvas/3D-enhanced Vision OCR (reads WebGL / Three.js / glowing canvas labels)
                ocrLines = await runVisionOCR(
                    cgImage: cgImg,
                    screenSize: screenSize,
                    frontWindowRect: frontWindowRect,
                    redactedFrames: redactedFrames,
                    maxLines: maxOCRLines
                )

                if includeScreenshot, let jpeg = encodeJPEG(cgImage: cgImg, maxWidth: 1600, quality: 0.78) {
                    jpegBase64 = jpeg.base64EncodedString()
                    hashInput.append(jpeg)
                }
            } else if includeScreenshot, let liveData = latestLiveJPEG {
                jpegBase64 = liveData.base64EncodedString()
                hashInput.append(liveData)
            } else {
                captureNote = "ScreenCaptureKit returned no frame. Re-toggle Screen Recording permission for Direct in System Settings."
            }
        } else {
            captureNote = "Screen Recording permission not granted — cannot read screen pixels/OCR. Grant it in Settings → Permissions."
        }

        let winFingerprint = visibleWindows.map { $0.compactDescription }.joined(separator: "\n")
        let ocrFingerprint = ocrLines.prefix(40).map { $0.compactDescription }.joined(separator: "\n")
        let axFingerprint = nodes.map { $0.compactDescription }.joined(separator: "\n")
        hashInput.append(Data((winFingerprint + "\n" + ocrFingerprint + "\n" + axFingerprint).utf8))

        let digest = SHA256.hash(data: hashInput)
        let hashString = digest.compactMap { String(format: "%02x", $0) }.joined()
        let changed = (hashString != lastFrameHash)
        if changed {
            lastFrameHash = hashString
            lastChangeDate = Date()
        }

        return ScreenSnapshot(
            frontmostAppName: appName,
            frontmostBundleID: bundleID,
            frontmostPID: pid,
            screenSize: screenSize,
            visibleWindows: visibleWindows,
            ocrLines: ocrLines,
            elements: nodes,
            elementRefs: refs,
            // Always send the screenshot when enabled so vision models are never blinded on static screens
            jpegBase64: includeScreenshot ? jpegBase64 : nil,
            frameChanged: changed,
            frameHash: hashString,
            secondsSinceLastChange: Date().timeIntervalSince(lastChangeDate),
            captureNote: captureNote
        )
    }

    func resetDiffCache() {
        lastFrameHash = ""
        latestLiveJPEG = nil
        latestLiveCGImage = nil
        lastChangeDate = Date()
    }

    static func listVisibleApps() -> [RunningAppOption] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != Bundle.main.bundleIdentifier }
            .compactMap { app -> RunningAppOption? in
                guard let bid = app.bundleIdentifier, let name = app.localizedName else { return nil }
                return RunningAppOption(id: bid, name: name, pid: app.processIdentifier)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: - Visible On-Screen Window Inventory (Works Even Without Accessibility)

    private func listVisibleWindows(excludingBundleIDs: Set<String>) -> [VisibleWindowInfo] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        var pidToBundle: [pid_t: String] = [:]
        for app in NSWorkspace.shared.runningApplications {
            if let bid = app.bundleIdentifier {
                pidToBundle[app.processIdentifier] = bid
            }
        }

        let ignoredOwners: Set<String> = [
            "Window Server", "Dock", "Control Center", "Notification Center",
            "SystemUIServer", "Spotlight", "Direct", "Wallpaper"
        ]

        var results: [VisibleWindowInfo] = []
        for info in rawList {
            let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
            guard layer == 0 else { continue }

            let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard alpha > 0.05 else { continue }

            guard let owner = info[kCGWindowOwnerName as String] as? String,
                  !owner.isEmpty,
                  !ignoredOwners.contains(owner) else { continue }

            let pid = pid_t((info[kCGWindowOwnerPID as String] as? Int) ?? 0)
            let bid = pidToBundle[pid] ?? ""
            if !bid.isEmpty && excludingBundleIDs.contains(bid) { continue }

            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any] else { continue }
            let x = (boundsDict["X"] as? Double) ?? 0
            let y = (boundsDict["Y"] as? Double) ?? 0
            let w = (boundsDict["Width"] as? Double) ?? 0
            let h = (boundsDict["Height"] as? Double) ?? 0
            guard w >= 60, h >= 40 else { continue }

            let title = cleanText((info[kCGWindowName as String] as? String) ?? "")
            results.append(VisibleWindowInfo(
                ownerName: owner,
                bundleID: bid,
                title: String(title.prefix(90)),
                x: x,
                y: y,
                width: w,
                height: h,
                pid: pid
            ))

            if results.count >= 25 { break }
        }
        return results
    }

    // MARK: - Multi-Pass Retina + Canvas/3D-Aware Apple Vision OCR

    private static let sharedCIContext = CIContext(options: [.useSoftwareRenderer: false])

    func runVisionOCR(
        cgImage: CGImage,
        screenSize: CGSize,
        frontWindowRect: CGRect? = nil,
        redactedFrames: [CGRect] = [],
        maxLines: Int = 140
    ) async -> [ScreenTextLine] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let fullRect = CGRect(origin: .zero, size: screenSize)
                var merged: [ScreenTextLine] = []

                // Pass 1: Full Retina screen (small 3D labels enabled, no autocorrect mangling technical text)
                let pass1 = Self.performVisionOCRPass(
                    on: cgImage,
                    regionInScreen: fullRect,
                    redactedFrames: redactedFrames,
                    minTextHeight: 0.003
                )
                Self.mergeOCRLines(pass1, into: &merged)

                // Pass 2 & 3: Frontmost window viewport (WebGL / Three.js <canvas> contrast + inverted glow passes)
                if let winRect = frontWindowRect, winRect.width >= 200, winRect.height >= 160,
                   let cropped = Self.cropImage(cgImage, regionInScreen: winRect, screenSize: screenSize) {
                    if let enhanced = Self.enhanceForCanvasOCR(cropped, invert: false) {
                        let pass2 = Self.performVisionOCRPass(
                            on: enhanced,
                            regionInScreen: winRect,
                            redactedFrames: redactedFrames,
                            minTextHeight: 0.004
                        )
                        Self.mergeOCRLines(pass2, into: &merged)
                    }
                    // Inverted-luminance pass makes glowing neon/cyan/white 3D canvas labels pop as dark-on-white
                    if let inverted = Self.enhanceForCanvasOCR(cropped, invert: true) {
                        let pass3 = Self.performVisionOCRPass(
                            on: inverted,
                            regionInScreen: winRect,
                            redactedFrames: redactedFrames,
                            minTextHeight: 0.004
                        )
                        Self.mergeOCRLines(pass3, into: &merged)
                    }
                }

                // Prioritize text inside the frontmost window first, then sort top-to-bottom, left-to-right
                merged.sort { a, b in
                    if let wr = frontWindowRect {
                        let aIn = wr.contains(CGPoint(x: a.x, y: a.y))
                        let bIn = wr.contains(CGPoint(x: b.x, y: b.y))
                        if aIn != bIn { return aIn }
                    }
                    let rowA = Int(a.y / 14.0)
                    let rowB = Int(b.y / 14.0)
                    if rowA != rowB { return rowA < rowB }
                    return a.x < b.x
                }

                continuation.resume(returning: Array(merged.prefix(max(10, maxLines))))
            }
        }
    }

    private static func performVisionOCRPass(
        on cgImage: CGImage,
        regionInScreen: CGRect,
        redactedFrames: [CGRect],
        minTextHeight: Float
    ) -> [ScreenTextLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.minimumTextHeight = minTextHeight
        if #available(macOS 13.0, *) {
            request.automaticallyDetectsLanguage = true
        }

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }

        guard let observations = request.results else { return [] }
        var lines: [ScreenTextLine] = []
        for obs in observations {
            guard let top = obs.topCandidates(1).first else { continue }
            let cleaned = top.string
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }

            let box = obs.boundingBox
            let centerX = Double(regionInScreen.origin.x) + Double(box.midX) * Double(regionInScreen.width)
            let centerY = Double(regionInScreen.origin.y) + Double(1.0 - box.midY) * Double(regionInScreen.height)
            let width = Double(box.width) * Double(regionInScreen.width)
            let height = Double(box.height) * Double(regionInScreen.height)

            let pt = CGPoint(x: centerX, y: centerY)
            if redactedFrames.contains(where: { $0.insetBy(dx: -8, dy: -8).contains(pt) }) {
                continue
            }

            lines.append(ScreenTextLine(
                text: String(cleaned.prefix(110)),
                x: centerX,
                y: centerY,
                width: width,
                height: height
            ))
        }
        return lines
    }

    private static func mergeOCRLines(_ incoming: [ScreenTextLine], into existing: inout [ScreenTextLine]) {
        for item in incoming {
            let low = item.text.lowercased()
            let isDup = existing.contains { ex in
                let dist = hypot(ex.x - item.x, ex.y - item.y)
                if dist > 26 { return false }
                let exLow = ex.text.lowercased()
                return exLow == low || exLow.contains(low) || low.contains(exLow)
            }
            if !isDup {
                existing.append(item)
            }
        }
    }

    private static func cropImage(_ cgImage: CGImage, regionInScreen: CGRect, screenSize: CGSize) -> CGImage? {
        guard screenSize.width > 0, screenSize.height > 0 else { return nil }
        let scaleX = CGFloat(cgImage.width) / screenSize.width
        let scaleY = CGFloat(cgImage.height) / screenSize.height
        let pxRect = CGRect(
            x: max(0, regionInScreen.origin.x * scaleX),
            y: max(0, regionInScreen.origin.y * scaleY),
            width: min(CGFloat(cgImage.width), regionInScreen.width * scaleX),
            height: min(CGFloat(cgImage.height), regionInScreen.height * scaleY)
        ).integral
        guard pxRect.width >= 64, pxRect.height >= 64 else { return nil }
        return cgImage.cropping(to: pxRect)
    }

    /// Boosts contrast, sharpness, and optionally inverts luminance so low-contrast / neon Three.js 3D canvas text is readable.
    private static func enhanceForCanvasOCR(_ cgImage: CGImage, invert: Bool) -> CGImage? {
        var ci = CIImage(cgImage: cgImage)
        if invert, let inv = CIFilter(name: "CIColorInvert") {
            inv.setValue(ci, forKey: kCIInputImageKey)
            if let out = inv.outputImage { ci = out }
        }
        if let cc = CIFilter(name: "CIColorControls") {
            cc.setValue(ci, forKey: kCIInputImageKey)
            cc.setValue(1.55, forKey: kCIInputContrastKey)
            cc.setValue(0.0, forKey: kCIInputSaturationKey)
            if let out = cc.outputImage { ci = out }
        }
        if let sharp = CIFilter(name: "CIUnsharpMask") {
            sharp.setValue(ci, forKey: kCIInputImageKey)
            sharp.setValue(1.8, forKey: kCIInputRadiusKey)
            sharp.setValue(0.9, forKey: kCIInputIntensityKey)
            if let out = sharp.outputImage { ci = out }
        }
        return sharedCIContext.createCGImage(ci, from: ci.extent)
    }

    // MARK: - Modern ScreenCaptureKit Capture (macOS 14+, Retina 2x for Crisp 3D/Canvas OCR)

    private func captureWithScreenCaptureKit(targetBundleID: String?, excludedBundleIDs: [String] = []) async -> CGImage? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let myBundleID = Bundle.main.bundleIdentifier ?? "com.direct.macos"
            let excludedSet = Set(excludedBundleIDs + [myBundleID])
            let hiddenWindows = content.windows.filter {
                guard let bid = $0.owningApplication?.bundleIdentifier else { return false }
                return excludedSet.contains(bid)
            }

            let filter: SCContentFilter
            let width: Int
            let height: Int

            if let bid = targetBundleID, !bid.isEmpty, !excludedSet.contains(bid),
               let window = content.windows.first(where: { $0.owningApplication?.bundleIdentifier == bid && $0.isOnScreen && $0.frame.width > 80 }) {
                filter = SCContentFilter(desktopIndependentWindow: window)
                width = min(3200, max(640, Int(window.frame.width * 2)))
                height = Int(Double(window.frame.height) * (Double(width) / Double(max(1.0, Double(window.frame.width)))))
            } else if let display = content.displays.first {
                filter = SCContentFilter(display: display, excludingWindows: hiddenWindows)
                width = min(3200, max(1600, display.width * 2))
                height = Int(Double(display.height) * (Double(width) / Double(max(1, display.width))))
            } else {
                return nil
            }

            let config = SCStreamConfiguration()
            config.width = max(640, width)
            config.height = max(480, height)
            config.showsCursor = true
            config.capturesAudio = false

            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            return nil
        }
    }

    private func encodeJPEG(cgImage: CGImage, maxWidth: CGFloat, quality: CGFloat) -> Data? {
        let origW = CGFloat(cgImage.width)
        let origH = CGFloat(cgImage.height)
        guard origW > 0, origH > 0 else { return nil }

        let targetImage: CGImage
        if origW > maxWidth {
            let scale = maxWidth / origW
            let targetW = max(1, Int(origW * scale))
            let targetH = max(1, Int(origH * scale))
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(
                data: nil,
                width: targetW,
                height: targetH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
            guard let scaled = ctx.makeImage() else { return nil }
            targetImage = scaled
        } else {
            targetImage = cgImage
        }

        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, targetImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutableData as Data
    }

    // MARK: - Private Redacted AX Tree Traversal

    private let interactiveRoles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXComboBox", "AXPopUpButton",
        "AXMenuButton", "AXCheckBox", "AXRadioButton", "AXLink", "AXTab",
        "AXMenuItem", "AXSlider", "AXSearchField", "AXStaticText", "AXRow"
    ]

    private func collectElements(
        from element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        maxNodes: Int,
        nextId: inout Int,
        nodes: inout [UIElementNode],
        refs: inout [Int: AXUIElement],
        redactedFrames: inout [CGRect]
    ) {
        if depth > maxDepth || nodes.count >= maxNodes { return }

        let role = copyStringAttr(element, kAXRoleAttribute) ?? ""
        let subrole = copyStringAttr(element, kAXSubroleAttribute) ?? ""

        // Privacy guarantee: NEVER read or transmit password / secure text fields
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" {
            if let frame = copyFrame(element), frame.width > 2, frame.height > 2 {
                redactedFrames.append(frame)
                let id = nextId
                nextId += 1
                nodes.append(UIElementNode(
                    id: id,
                    role: "AXSecureTextField",
                    title: "[Password Field Redacted]",
                    value: "",
                    x: frame.origin.x,
                    y: frame.origin.y,
                    width: frame.size.width,
                    height: frame.size.height,
                    isEnabled: true
                ))
                refs[id] = element
            }
            return
        }

        if interactiveRoles.contains(role), let frame = copyFrame(element),
           frame.width >= 6, frame.height >= 6, frame.origin.x >= -10, frame.origin.y >= -10 {
            let title = cleanText(copyStringAttr(element, kAXTitleAttribute)
                                  ?? copyStringAttr(element, kAXDescriptionAttribute)
                                  ?? copyStringAttr(element, kAXHelpAttribute) ?? "")
            let value = cleanText(copyStringAttr(element, kAXValueAttribute) ?? "")
            let enabled = copyBoolAttr(element, kAXEnabledAttribute) ?? true

            if !title.isEmpty || !value.isEmpty || role == "AXTextField" || role == "AXTextArea" || role == "AXSearchField" {
                let id = nextId
                nextId += 1
                nodes.append(UIElementNode(
                    id: id,
                    role: role,
                    title: String(title.prefix(80)),
                    value: String(value.prefix(80)),
                    x: frame.origin.x,
                    y: frame.origin.y,
                    width: frame.size.width,
                    height: frame.size.height,
                    isEnabled: enabled
                ))
                refs[id] = element
            }
        }

        var childrenRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef)
        if err == .success, let children = childrenRef as? [AXUIElement] {
            for child in children.prefix(40) {
                if nodes.count >= maxNodes { break }
                collectElements(
                    from: child,
                    depth: depth + 1,
                    maxDepth: maxDepth,
                    maxNodes: maxNodes,
                    nextId: &nextId,
                    nodes: &nodes,
                    refs: &refs,
                    redactedFrames: &redactedFrames
                )
            }
        }
    }

    private func copyStringAttr(_ element: AXUIElement, _ attr: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private func copyBoolAttr(_ element: AXUIElement, _ attr: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &value) == .success else { return nil }
        return value as? Bool
    }

    private func copyFrame(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, let sizeVal = sizeRef else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(posVal as! AXValue, .cgPoint, &point)
        AXValueGetValue(sizeVal as! AXValue, .cgSize, &size)
        return CGRect(origin: point, size: size)
    }

    private func cleanText(_ text: String) -> String {
        text.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
