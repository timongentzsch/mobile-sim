// media: turn a simulator recording into something to study, with AVFoundation + ImageIO only.
//   media sheet IN.mp4 OUT.png [frames=12] [start] [end]   grid of evenly spaced frames, each labelled with its time
//   media gif   IN.mp4 OUT.gif [fps=12] [width=360] [start] [end]
//   media mark  IN.png OUT.png WxH "x,y;x2,y2"              draw touch indicators on a screenshot (points)
//   media frame IN.png OUT.png CHROME_DIR ORIENTATION [SCALE]   put a screenshot into its DeviceHub device frame
//   media bezel IN.png OUT.png ORIENTATION DISPLAY_W RADIUS [CUTOUT DENSITY]   a plain phone body around an Android screenshot
//   media black IN.png                                     exit 0 if the image is (nearly) all black: a dark display
//   media text  IN.png                                     visible text (Vision OCR): "text<TAB>cx cy w h" in pixels, top-left origin
// With MOBILE_SHOW_TOUCHES=1, sheet and gif draw where fingers were, from IN.touches (logged by simhid while
// recording) aligned by IN.start (epoch of the first video frame).
import AVFoundation
import AppKit
import ImageIO
import Vision
import UniformTypeIdentifiers

guard args.count >= 2 else { die("usage: media sheet|gif|mark|frame|bezel|black|text IN ...") }
let mode = args[0], input = URL(fileURLWithPath: args[1]), output = URL(fileURLWithPath: args.count > 2 ? args[2] : "/dev/null")

// A mostly transparent dot per finger, readable on light and dark content.
func drawTouches(_ ctx: CGContext, _ points: [CGPoint], frame: CGRect, screen: CGSize, releasing: Bool = false) {
  let k = frame.width / screen.width, r = max(6, 20 * k)
  for p in points {
    let c = CGPoint(x: frame.minX + p.x * k, y: frame.maxY - p.y * k)  // CG origin is bottom-left
    let dot = CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: releasing ? 0.15 : 0.35)); ctx.fillEllipse(in: dot)
    ctx.setStrokeColor(CGColor(gray: 0, alpha: releasing ? 0.25 : 0.55)); ctx.setLineWidth(max(1, 2 * k)); ctx.strokeEllipse(in: dot)
  }
}
func parsePoints(_ s: String) -> [CGPoint] {
  s.split(separator: ";").compactMap { pair in
    let v = pair.split(separator: ",").compactMap { Double($0) }; return v.count == 2 ? CGPoint(x: v[0], y: v[1]) : nil }
}
func rgbContext(_ w: Int, _ h: Int) -> CGContext {
  CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}
func rotated(_ img: CGImage, quarterTurns q: Int) -> CGImage {   // q > 0: clockwise
  let turns = ((q % 4) + 4) % 4; if turns == 0 { return img }
  let (w, h) = turns % 2 == 1 ? (img.height, img.width) : (img.width, img.height)
  let ctx = rgbContext(w, h)
  ctx.translateBy(x: CGFloat(w) / 2, y: CGFloat(h) / 2); ctx.rotate(by: -CGFloat(turns) * .pi / 2)
  ctx.draw(img, in: CGRect(x: -CGFloat(img.width) / 2, y: -CGFloat(img.height) / 2, width: CGFloat(img.width), height: CGFloat(img.height)))
  return ctx.makeImage()!
}
func write(_ img: CGImage, _ type: UTType) {
  let dest = CGImageDestinationCreateWithURL(output as CFURL, type.identifier as CFString, 1, nil)!
  CGImageDestinationAddImage(dest, img, nil)
  guard CGImageDestinationFinalize(dest) else { die("could not write \(output.path)") }
}

if mode == "text" {
  guard let src = CGImageSourceCreateWithURL(input as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { die("cannot read \(input.path)") }
  let request = VNRecognizeTextRequest()
  request.recognitionLevel = .accurate
  request.usesLanguageCorrection = false
  try? VNImageRequestHandler(cgImage: img).perform([request])
  let W = Double(img.width), H = Double(img.height)
  for o in request.results ?? [] {
    guard let t = o.topCandidates(1).first else { continue }
    let b = o.boundingBox   // normalised, bottom-left origin
    print(String(format: "%@\t%.0f %.0f %.0f %.0f", t.string, b.midX * W, (1 - b.midY) * H, b.width * W, b.height * H))
  }
  exit(0)
}
if mode == "black" {
  guard let src = CGImageSourceCreateWithURL(input as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { exit(2) }
  let ctx = CGContext(data: nil, width: 48, height: 48, bitsPerComponent: 8, bytesPerRow: 48, space: CGColorSpaceCreateDeviceGray(),
                      bitmapInfo: CGImageAlphaInfo.none.rawValue)!
  ctx.draw(img, in: CGRect(x: 0, y: 0, width: 48, height: 48))
  let px = UnsafeBufferPointer(start: ctx.data!.assumingMemoryBound(to: UInt8.self), count: 48 * 48)
  exit(px.contains { $0 > 8 } ? 1 : 0)
}
if mode == "mark" {
  guard args.count >= 5, let src = CGImageSourceCreateWithURL(input as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil)
  else { die("mark IN.png OUT.png WxH \"x,y;...\"") }
  let wh = args[3].split(separator: "x").compactMap { Double($0) }
  let ctx = rgbContext(img.width, img.height), frame = CGRect(x: 0, y: 0, width: img.width, height: img.height)
  ctx.draw(img, in: frame)
  drawTouches(ctx, parsePoints(args[4]), frame: frame, screen: CGSize(width: wh[0], height: wh[1]))
  write(ctx.makeImage()!, .png); print(output.path); exit(0)
}

if mode == "bezel" {
  // Android has no frame artwork (emulator skins are bare screens, Android Studio's device art covers a few
  // Pixels): a plain phone body drawn around the screenshot. Device values are in the display's pixels
  // (DISPLAY_W wide in portrait; the screenshot may be smaller): the screen's corner RADIUS (0 = none
  // reported, as on emulators: a typical phone's then) and the display cutout as Android describes it
  // (CUTOUT: `dumpsys window` cutoutSpec, an SVG path with @dp/@left/@right/@bottom markers; DENSITY = dpi
  // / 160), drawn black over the screen. Power and volume on the device's right edge. Drawn in portrait,
  // then turned like the screenshot (ORIENTATION).
  guard args.count >= 6, let src = CGImageSourceCreateWithURL(input as CFURL, nil), var shot = CGImageSourceCreateImageAtIndex(src, 0, nil),
        let displayW = Double(args[4]), let reported = Double(args[5])
  else { die("bezel IN.png OUT.png ORIENTATION DISPLAY_W RADIUS [CUTOUT DENSITY]") }
  let orient = args[3], toPortrait = orient == "landscape-left" ? 1 : orient == "landscape-right" ? -1 : orient == "pud" ? 2 : 0
  shot = rotated(shot, quarterTurns: toPortrait)
  let w = Double(shot.width), h = Double(shot.height), k = w / displayW, u = w / 100   // k: shot px per display px
  let radius = (reported > 0 ? reported : 0.09 * displayW) * k
  let bezel = (2.2 * u).rounded(), button = (0.9 * u).rounded()
  let W = w + 2 * (bezel + button), H = h + 2 * bezel
  let ctx = rgbContext(Int(W), Int(H))
  let body = CGRect(x: button, y: 0, width: w + 2 * bezel, height: H), screen = body.insetBy(dx: bezel, dy: bezel)
  // Power above volume on the right edge (as on Pixels and most Android phones).
  ctx.setFillColor(CGColor(gray: 0.16, alpha: 1))
  for (from, length) in [(0.22, 0.07), (0.33, 0.13)] {
    ctx.addPath(CGPath(roundedRect: CGRect(x: body.maxX - button, y: H * (1 - from - length), width: 2 * button, height: H * length),
                       cornerWidth: button * 0.9, cornerHeight: button * 0.9, transform: nil))
  }
  ctx.fillPath()
  // The body follows the screen's corner at the bezel's distance, so the bezel is even all round.
  ctx.addPath(CGPath(roundedRect: body, cornerWidth: radius + bezel, cornerHeight: radius + bezel, transform: nil))
  ctx.setFillColor(CGColor(gray: 0.08, alpha: 1)); ctx.fillPath()
  let rim = body.insetBy(dx: 0.5 * u, dy: 0.5 * u), rr = radius + bezel - 0.5 * u
  ctx.addPath(CGPath(roundedRect: rim, cornerWidth: rr, cornerHeight: rr, transform: nil))
  ctx.setStrokeColor(CGColor(gray: 0.24, alpha: 1)); ctx.setLineWidth(max(1, 0.25 * u)); ctx.strokePath()
  ctx.saveGState()
  ctx.addPath(CGPath(roundedRect: screen, cornerWidth: radius, cornerHeight: radius, transform: nil)); ctx.clip()
  ctx.draw(shot, in: screen)
  if args.count > 7, !args[6].isEmpty, let density = Double(args[7]) {
    let path = CGMutablePath(), displayH = displayW * h / w
    // Android's CutoutSpecification: x from the centre unless @left/@right, y from the top (@bottom: a second
    // shape from the bottom edge), @dp = density-independent units.
    let unit = args[6].contains("@dp") ? density : 1
    for (n, section) in args[6].components(separatedBy: "@bottom").enumerated() {
      let ox = section.contains("@left") ? 0 : section.contains("@right") ? displayW : displayW / 2, oy = n == 0 ? 0 : displayH
      let re = try! NSRegularExpression(pattern: "[MmLlHhVvCcQqAaZz]|-?(?:\\d+\\.?\\d*|\\.\\d+)(?:[eE]-?\\d+)?")
      let src = section.replacingOccurrences(of: "@[a-z_]+", with: " ", options: .regularExpression)
      var toks = re.matches(in: src, range: NSRange(src.startIndex..., in: src)).map { String(src[Range($0.range, in: src)!]) }[...]
      func pt(_ x: Double, _ y: Double) -> CGPoint {   // spec units → screenshot pixels (CG origin bottom-left)
        CGPoint(x: screen.minX + (ox + x * unit) * k, y: screen.maxY - (oy + y * unit) * k)
      }
      var cmd = "M", cur = (0.0, 0.0), start = (0.0, 0.0)
      func num() -> Double { Double(toks.popFirst() ?? "0") ?? 0 }
      while let t = toks.first {
        if t.first!.isLetter { cmd = t; toks.removeFirst(); if cmd == "Z" || cmd == "z" { path.closeSubpath(); cur = start; continue } }
        let rel = cmd == cmd.lowercased(), bx = rel ? cur.0 : 0, by = rel ? cur.1 : 0
        switch cmd.uppercased() {
        case "M": cur = (bx + num(), by + num()); start = cur; path.move(to: pt(cur.0, cur.1)); cmd = rel ? "l" : "L"
        case "L": cur = (bx + num(), by + num()); path.addLine(to: pt(cur.0, cur.1))
        case "H": cur.0 = bx + num(); path.addLine(to: pt(cur.0, cur.1))
        case "V": cur.1 = by + num(); path.addLine(to: pt(cur.0, cur.1))
        case "C":
          let c1 = (bx + num(), by + num()), c2 = (bx + num(), by + num()); cur = (bx + num(), by + num())
          path.addCurve(to: pt(cur.0, cur.1), control1: pt(c1.0, c1.1), control2: pt(c2.0, c2.1))
        case "Q":
          let c = (bx + num(), by + num()); cur = (bx + num(), by + num())
          path.addQuadCurve(to: pt(cur.0, cur.1), control: pt(c.0, c.1))
        case "A":   // SVG arc: endpoint → centre form, then drawn as short segments
          var rx = abs(num()), ry = abs(num()); let phi = num() * .pi / 180, large = num() != 0, sweep = num() != 0
          let end = (bx + num(), by + num()), (x1, y1) = cur
          let cs = cos(phi), sn = sin(phi), dx = (x1 - end.0) / 2, dy = (y1 - end.1) / 2
          let xp = cs * dx + sn * dy, yp = -sn * dx + cs * dy
          let lam = xp * xp / (rx * rx) + yp * yp / (ry * ry); if lam > 1 { rx *= lam.squareRoot(); ry *= lam.squareRoot() }
          let num2 = rx * rx * ry * ry - rx * rx * yp * yp - ry * ry * xp * xp, den = rx * rx * yp * yp + ry * ry * xp * xp
          let co = (large == sweep ? -1.0 : 1.0) * (max(0, num2) / den).squareRoot()
          let cxp = co * rx * yp / ry, cyp = -co * ry * xp / rx
          let cx = cs * cxp - sn * cyp + (x1 + end.0) / 2, cy = sn * cxp + cs * cyp + (y1 + end.1) / 2
          let a1 = atan2((yp - cyp) / ry, (xp - cxp) / rx)
          var da = atan2((-yp - cyp) / ry, (-xp - cxp) / rx) - a1
          if sweep && da < 0 { da += 2 * .pi } else if !sweep && da > 0 { da -= 2 * .pi }
          for i in 1...24 {
            let a = a1 + da * Double(i) / 24, ex = rx * cos(a), ey = ry * sin(a)
            path.addLine(to: pt(cs * ex - sn * ey + cx, sn * ex + cs * ey + cy))
          }
          cur = end
        default: toks.removeFirst()
        }
      }
    }
    ctx.addPath(path); ctx.setFillColor(CGColor(gray: 0, alpha: 1)); ctx.fillPath()
  }
  ctx.restoreGState()
  write(rotated(ctx.makeImage()!, quarterTurns: -toPortrait), .png); print(output.path); exit(0)
}

if mode == "frame" {
  // DeviceHub chrome: a nine-slice bezel (corner PDFs, 1-pt edge PDFs stretched) around the screen, plus
  // button PDFs anchored to the sides (chrome.json "images" and "inputs"). Composed in portrait, in points
  // scaled to the screenshot's pixels, then turned to match the screenshot's orientation.
  guard args.count >= 5, let src = CGImageSourceCreateWithURL(input as CFURL, nil), var shot = CGImageSourceCreateImageAtIndex(src, 0, nil)
  else { die("frame IN.png OUT.png CHROME_DIR ORIENTATION [SCALE]") }
  let dir = URL(fileURLWithPath: args[3]).appendingPathComponent("Contents/Resources")
  guard let data = try? Data(contentsOf: dir.appendingPathComponent("chrome.json")),
        let chrome = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let images = chrome["images"] as? [String: Any]
  else { die("no chrome at \(dir.path)") }
  func pdf(_ name: String) -> CGPDFPage? { CGPDFDocument(dir.appendingPathComponent(name + ".pdf") as CFURL)?.page(at: 1) }
  func size(_ p: CGPDFPage) -> CGSize { p.getBoxRect(.mediaBox).size }
  func draw(_ ctx: CGContext, _ name: String, _ rect: CGRect) {
    guard let p = pdf(name) else { return }
    let box = p.getBoxRect(.mediaBox)
    // Whole pixels, so neighbouring slices meet without a seam; clipped, because drawPDFPage paints
    // artwork outside the media box too, and a 1-pt edge slice stretched ~2000x smeared it across.
    let x0 = rect.minX.rounded(), y0 = rect.minY.rounded()
    let r = CGRect(x: x0, y: y0, width: rect.maxX.rounded() - x0, height: rect.maxY.rounded() - y0)
    ctx.saveGState(); ctx.clip(to: r); ctx.translateBy(x: r.minX, y: r.minY); ctx.scaleBy(x: r.width / box.width, y: r.height / box.height)
    ctx.translateBy(x: -box.minX, y: -box.minY); ctx.drawPDFPage(p); ctx.restoreGState()
  }
  // Turn the screenshot back to portrait (the chrome's own orientation).
  let orient = args[4]
  let toPortrait = orient == "landscape-left" ? 1 : orient == "landscape-right" ? -1 : 0   // sign checked against a framed landscape shot
  if shot.width > shot.height { shot = rotated(shot, quarterTurns: toPortrait == 0 ? 1 : toPortrait) }
  let sizing = images["sizing"] as? [String: Double] ?? [:], pad = images["devicePadding"] as? [String: Double] ?? [:]
  let bl = sizing["leftWidth"] ?? 18, br = sizing["rightWidth"] ?? 18, bt = sizing["topHeight"] ?? 18, bb = sizing["bottomHeight"] ?? 18
  let pl = pad["left"] ?? 0, pr = pad["right"] ?? 0, pt = pad["top"] ?? 0, pb = pad["bottom"] ?? 0
  // The screen in points is the composite minus the bezel, else the screenshot at the device's scale
  // (SCALE: 2 on home-button iPhones, the iPhone 11/XR and iPads, whose chromes have no composite).
  let scale = args.count > 5 ? Double(args[5]) ?? 3 : 3
  let cornerTL = (images["topLeft"] as? String).flatMap(pdf).map(size) ?? CGSize(width: 110, height: 110)
  let cornerBR = (images["bottomRight"] as? String).flatMap(pdf).map(size) ?? cornerTL
  let composite = (images["composite"] as? String).flatMap(pdf).map(size)
  let screenPt = composite.map { CGSize(width: $0.width - bl - br, height: $0.height - bt - bb) } ?? CGSize(width: Double(shot.width) / scale, height: Double(shot.height) / scale)
  let s = Double(shot.width) / screenPt.width                      // pixels per point
  let W = (screenPt.width + bl + br + pl + pr) * s, H = (screenPt.height + bt + bb + pt + pb) * s
  let ctx = rgbContext(Int(W.rounded()), Int(H.rounded()))
  let body = CGRect(x: pl * s, y: pb * s, width: (screenPt.width + bl + br) * s, height: (screenPt.height + bt + bb) * s)
  // Buttons behind the body ("onTop" false); y offsets are from the top of the body.
  func buttons(onTop: Bool) {
    for input in chrome["inputs"] as? [[String: Any]] ?? [] where (input["onTop"] as? Bool ?? false) == onTop {
      guard let name = input["image"] as? String, let p = pdf(name), let off = (input["offsets"] as? [String: Any])?["normal"] as? [String: Double] else { continue }
      let sz = size(p), x = off["x"] ?? 0, y = off["y"] ?? 0
      let anchor = input["anchor"] as? String ?? "left", align = input["align"] as? String ?? "leading"
      let bw = screenPt.width + bl + br, bh = screenPt.height + bt + bb
      // Along its edge a button sits from the leading end (offset to its near side), centred, or from
      // the trailing end (a negative offset to its far side): the home button is centred, an iPad's top
      // button trailing.
      func along(_ length: Double, _ extent: Double, _ o: Double) -> Double {
        align == "center" ? (length - extent) / 2 + o : align == "trailing" ? length + o - extent : o
      }
      let left: Double, top: Double
      switch anchor {
      case "top", "bottom":
        left = pl + along(bw, sz.width, x)
        top = anchor == "bottom" ? pt + bh + y : pt - sz.height + y
      default:
        left = anchor == "right" ? pl + bw - abs(x) : pl + x - sz.width
        top = pt + along(bh, sz.height, y)
      }
      draw(ctx, name, CGRect(x: left * s, y: H - (top + sz.height) * s, width: sz.width * s, height: sz.height * s))
    }
  }
  buttons(onTop: false)
  // Nine-slice bezel; frames whose slices are placeholders (a real top edge is 1 pt wide) are drawn
  // from the whole composite, as DeviceHub does for them.
  let sliced = ((images["top"] as? String).flatMap(pdf).map(size)?.width ?? 0) <= 2
  if !sliced, let comp = images["composite"] as? String { draw(ctx, comp, body) }
  let cw = cornerTL.width * s, ch = cornerTL.height * s, cw2 = cornerBR.width * s, ch2 = cornerBR.height * s
  func img(_ key: String) -> String { images[key] as? String ?? "" }
  if sliced {
  draw(ctx, img("topLeft"), CGRect(x: body.minX, y: body.maxY - ch, width: cw, height: ch))
  draw(ctx, img("topRight"), CGRect(x: body.maxX - cw2, y: body.maxY - ch, width: cw2, height: ch))
  draw(ctx, img("bottomLeft"), CGRect(x: body.minX, y: body.minY, width: cw, height: ch2))
  draw(ctx, img("bottomRight"), CGRect(x: body.maxX - cw2, y: body.minY, width: cw2, height: ch2))
  draw(ctx, img("top"), CGRect(x: body.minX + cw, y: body.maxY - ch, width: body.width - cw - cw2, height: ch))
  draw(ctx, img("bottom"), CGRect(x: body.minX + cw, y: body.minY, width: body.width - cw - cw2, height: ch2))
  draw(ctx, img("left"), CGRect(x: body.minX, y: body.minY + ch2, width: cw, height: body.height - ch - ch2))
  draw(ctx, img("right"), CGRect(x: body.maxX - cw2, y: body.minY + ch2, width: cw2, height: body.height - ch - ch2))
  }
  // The screen (its rounded corners come transparent from simctl --mask=alpha).
  ctx.draw(shot, in: CGRect(x: body.minX + bl * s, y: body.minY + bb * s, width: Double(shot.width), height: Double(shot.height)))
  buttons(onTop: true)
  var framed = ctx.makeImage()!
  if toPortrait != 0 { framed = rotated(framed, quarterTurns: -toPortrait) }
  write(framed, .png); print(output.path); exit(0)
}

// Touch log for this recording: (epoch, phase, points, screen size in points).
struct Touch { let t: Double; let phase: Int; let points: [CGPoint]; let screen: CGSize }
var touches: [Touch] = [], videoStart = 0.0
if ProcessInfo.processInfo.environment["MOBILE_SHOW_TOUCHES"] == "1" {
  let base = input.deletingPathExtension().path
  videoStart = Double((try? String(contentsOfFile: base + ".start", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
  for line in ((try? String(contentsOfFile: base + ".touches", encoding: .utf8)) ?? "").split(separator: "\n") {
    let f = line.split(separator: " ").map(String.init)
    guard f.count >= 6, let t = Double(f[0]), let ph = Int(f[1]), let x = Double(f[2]), let y = Double(f[3]) else { continue }
    var pts = [CGPoint(x: x, y: y)]
    if f.count >= 7, let x2 = Double(f[4]), let y2 = Double(f[5]) { pts.append(CGPoint(x: x2, y: y2)) }
    let wh = f.last!.split(separator: "x").compactMap { Double($0) }
    touches.append(Touch(t: t, phase: ph, points: pts, screen: CGSize(width: wh.first ?? 1, height: wh.last ?? 1)))
  }
  if videoStart == 0 { touches = [] }
  // Dots show where the finger really was at each frame's time; content that trails them is the app's
  // input-to-pixel latency. MOBILE_TOUCH_OFFSET (seconds) shifts the dots if a setup needs re-aligning.
  videoStart += Double(ProcessInfo.processInfo.environment["MOBILE_TOUCH_OFFSET"] ?? "") ?? 0
}
// Fingers down at video time t (a just-released contact stays visible, faded, for 0.12 s).
func fingersAt(_ t: Double) -> (Touch, Bool)? {
  guard let last = touches.last(where: { $0.t <= videoStart + t }) else { return nil }
  if last.phase != 2 { return (last, false) }
  return videoStart + t - last.t < 0.12 ? (last, true) : nil
}
func overlay(_ img: CGImage, at t: Double) -> CGImage {
  guard let (touch, releasing) = fingersAt(t) else { return img }
  let ctx = rgbContext(img.width, img.height), frame = CGRect(x: 0, y: 0, width: img.width, height: img.height)
  ctx.draw(img, in: frame)
  drawTouches(ctx, touch.points, frame: frame, screen: touch.screen, releasing: releasing)
  return ctx.makeImage()!
}

let asset = AVURLAsset(url: input)
let duration = CMTimeGetSeconds(asset.duration)
guard duration > 0 else { die("\(input.path) has no video") }
let gen = AVAssetImageGenerator(asset: asset)
gen.appliesPreferredTrackTransform = true
gen.requestedTimeToleranceBefore = .zero; gen.requestedTimeToleranceAfter = .zero

func frames(at times: [Double], maxWidth: Double) -> [(Double, CGImage)] {
  gen.maximumSize = CGSize(width: maxWidth, height: maxWidth * 4)
  return times.compactMap { t in (try? gen.copyCGImage(at: CMTime(seconds: t, preferredTimescale: 600), actualTime: nil)).map { (t, overlay($0, at: t)) } }
}

switch mode {
case "sheet":
  let n = max(1, Int(num(3, 12))), start = num(4, 0), end = min(num(5, duration), duration)
  let times = (0..<n).map { start + (end - start) * Double($0) / Double(max(1, n - 1)) }
  let shots = frames(at: times, maxWidth: 300)
  guard let first = shots.first?.1 else { die("could not read frames") }
  let cols = min(n, 6), rows = (shots.count + cols - 1) / cols, w = first.width, h = first.height, label = 22
  let ctx = rgbContext(cols * w, rows * (h + label))
  ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
  NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
  for (i, (t, img)) in shots.enumerated() {
    let x = (i % cols) * w, y = ctx.height - (i / cols + 1) * (h + label)
    ctx.draw(img, in: CGRect(x: x, y: y, width: w, height: h))
    (String(format: "%d  %.2fs", i + 1, t) as NSString).draw(at: CGPoint(x: x + 6, y: y + h + 4),
      withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium), .foregroundColor: NSColor.black])
  }
  write(ctx.makeImage()!, .png)
case "gif":
  let fps = max(1, num(3, 12)), width = num(4, 360), start = num(5, 0), end = min(num(6, duration), duration)
  let times = stride(from: start, to: end, by: 1 / fps).map { $0 }
  let shots = frames(at: times, maxWidth: width)
  let dest = CGImageDestinationCreateWithURL(output as CFURL, UTType.gif.identifier as CFString, shots.count, nil)!
  CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
  for (_, img) in shots {
    CGImageDestinationAddImage(dest, img, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1 / fps]] as CFDictionary)
  }
  guard CGImageDestinationFinalize(dest) else { die("could not write \(output.path)") }
default:
  die("sheet|gif")
}
print(output.path)
