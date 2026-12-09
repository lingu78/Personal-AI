import AppKit
import LocalAgentUI
import SwiftUI

@main
struct PersonalAIApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        PersonalAIScenes()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// With active scheduled tasks Personal AI keeps running in the menu bar after the last
    /// window closes, so the tasks run on time.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !PersonalAIRuntime.keepsRunningWithoutWindows
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        PersonalAIRuntime.willFinishLaunching()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        PersonalAIRuntime.didFinishLaunching()
        #if DEBUG
        writeSnapshotsIfAsked()
        #endif
    }

    #if DEBUG
    /// Debug builds only: `PERSONAL_AI_SNAPSHOT=/some/dir` writes a PNG of each window after a
    /// few seconds (the app draws its own windows, so no screen recording permission is needed).
    /// Used to check the design from the command line. With `PERSONAL_AI_SNAPSHOT_COUNT=<n>` and
    /// `PERSONAL_AI_SNAPSHOT_EVERY=<seconds>` it takes n captures, each in its own `shot-<i>` folder.
    private func writeSnapshotsIfAsked() {
        let environment = ProcessInfo.processInfo.environment
        guard let directory = environment["PERSONAL_AI_SNAPSHOT"], directory.hasPrefix("/") else {
            return
        }
        let delay = Double(environment["PERSONAL_AI_SNAPSHOT_DELAY"] ?? "") ?? 4
        let count = max(Int(environment["PERSONAL_AI_SNAPSHOT_COUNT"] ?? "") ?? 1, 1)
        let every = Double(environment["PERSONAL_AI_SNAPSHOT_EVERY"] ?? "") ?? 1
        for shot in 0..<count {
            let folder = count == 1 ? directory : (directory as NSString).appendingPathComponent(String(format: "shot-%02d", shot))
            try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + Double(shot) * every) {
                Self.writeSnapshot(to: folder)
            }
        }
    }

    private static func writeSnapshot(to directory: String) {
        do {
            let summary = NSApplication.shared.windows.map { "\(type(of: $0)) visible=\($0.isVisible) \($0.frame)" }
            try? summary.joined(separator: "\n").write(
                to: URL(fileURLWithPath: directory).appendingPathComponent("windows.txt"), atomically: true, encoding: .utf8)
            for (index, window) in NSApplication.shared.windows.enumerated() where window.isVisible {
                // The frame view includes the toolbar; sheets draw their content only in the content view.
                let views = [("window-\(index)", window.contentView?.superview), ("window-\(index)-content", window.contentView)]
                for (name, view) in views {
                    guard let view, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                    view.cacheDisplay(in: view.bounds, to: rep)
                    let url = URL(fileURLWithPath: directory).appendingPathComponent("\(name).png")
                    try? rep.representation(using: .png, properties: [:])?.write(to: url)
                }
                // View hierarchy, to tell capture gaps from empty views.
                if let root = window.contentView?.superview {
                    var lines: [String] = []
                    func walk(_ view: NSView, _ depth: Int) {
                        // A bounds origin other than zero is a scroll position (clip views).
                        let bounds = view.bounds.origin == .zero ? "" : " bounds=\(view.bounds)"
                        lines.append(String(repeating: "  ", count: depth) + "\(type(of: view)) \(view.frame)\(bounds) hidden=\(view.isHidden) alpha=\(view.alphaValue)")
                        for subview in view.subviews { walk(subview, depth + 1) }
                    }
                    walk(root, 0)
                    let url = URL(fileURLWithPath: directory).appendingPathComponent("window-\(index)-views.txt")
                    try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
                }
                // Layer tree rendering catches content that cacheDisplay skips (sheets).
                if let view = window.contentView?.superview, let layer = view.layer {
                    let scale = window.backingScaleFactor
                    let size = CGSize(width: view.bounds.width * scale, height: view.bounds.height * scale)
                    if let context = CGContext(
                        data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                    {
                        context.setFillColor(NSColor.windowBackgroundColor.cgColor)
                        context.fill(CGRect(origin: .zero, size: size))
                        context.scaleBy(x: scale, y: scale)
                        if !layer.isGeometryFlipped && view.isFlipped {
                            context.translateBy(x: 0, y: view.bounds.height)
                            context.scaleBy(x: 1, y: -1)
                        }
                        layer.render(in: context)
                        if let image = context.makeImage() {
                            let rep = NSBitmapImageRep(cgImage: image)
                            let url = URL(fileURLWithPath: directory).appendingPathComponent("window-\(index)-layer.png")
                            try? rep.representation(using: .png, properties: [:])?.write(to: url)
                        }
                    }
                }
            }
        }
    }
    #endif
}
