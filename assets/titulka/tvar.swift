import AppKit
// Obrys písmene T z písma New York jako cesta SVG: řez, optická velikost
func path(_ size: CGFloat, _ w: NSFont.Weight) -> (String, CGRect) {
  let base = NSFont.systemFont(ofSize: size, weight: w)
  let f = NSFont(descriptor: base.fontDescriptor.withDesign(.serif)!, size: size)! as CTFont
  var ch: [UniChar] = [84], g: [CGGlyph] = [0]; CTFontGetGlyphsForCharacters(f, &ch, &g, 1)
  var t = CGAffineTransform(scaleX: 100/size, y: -100/size); let p = CTFontCreatePathForGlyph(f, g[0], &t)!
  var s = ""; func n(_ q: CGPoint) -> String { String(format: "%.2f %.2f", q.x, q.y) }
  p.applyWithBlock { e in let a = e.pointee.points
    switch e.pointee.type { case .moveToPoint: s += "M" + n(a[0]); case .addLineToPoint: s += "L" + n(a[0])
    case .addQuadCurveToPoint: s += "Q" + n(a[0]) + " " + n(a[1]); case .addCurveToPoint: s += "C" + n(a[0]) + " " + n(a[1]) + " " + n(a[2])
    default: s += "Z" } }
  return (s, p.boundingBoxOfPath)
}
for (name, size, w) in [("velke", 150.0, NSFont.Weight.semibold), ("silne", 150.0, .heavy), ("male", 16.0, .heavy)] {
  let (s, b) = path(size, w); print("\(name)|\(b.minX)|\(b.minY)|\(b.width)|\(b.height)|\(s)")
}
