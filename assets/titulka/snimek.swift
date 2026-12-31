import WebKit
// Usage: swift snimek.swift vstup.html vystup.png sirka vyska
let a = CommandLine.arguments, w = Double(a[3])!, h = Double(a[4])!
final class D: NSObject, WKNavigationDelegate {
  func webView(_ v: WKWebView, didFinish n: WKNavigation!) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
      let c = WKSnapshotConfiguration(); c.snapshotWidth = NSNumber(value: w)
      v.takeSnapshot(with: c) { i, e in
        guard let i = i else { print(e as Any); exit(1) }
        let r = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(w*2), pixelsHigh: Int(h*2), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        r.size = NSSize(width: w, height: h)
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: r)
        i.draw(in: NSRect(x: 0, y: 0, width: w, height: h)); NSGraphicsContext.restoreGraphicsState()
        try! r.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: a[2])); exit(0)
      }
    }
  }
}
let app = NSApplication.shared; app.setActivationPolicy(.prohibited)
let v = WKWebView(frame: NSRect(x: 0, y: 0, width: w, height: h)); let d = D(); v.navigationDelegate = d
let win = NSWindow(contentRect: v.frame, styleMask: .borderless, backing: .buffered, defer: false); win.contentView = v
let u = URL(fileURLWithPath: a[1]); v.loadFileURL(u, allowingReadAccessTo: u.deletingLastPathComponent()); app.run()
