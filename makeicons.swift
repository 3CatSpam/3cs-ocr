// Makes guy.png from art/guy.png and AppIcon.iconset from art/app-icon.png.
import AppKit
let src = NSImage(contentsOfFile: CommandLine.arguments[1])!.cgImage(forProposedRect: nil, context: nil, hints: nil)!
let out = CommandLine.arguments[2], N = 1064
func ctx(_ n: Int) -> CGContext { let c = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n*4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!; c.interpolationQuality = .high; return c }
func save(_ i: CGImage, _ p: String) { try! NSBitmapImageRep(cgImage: i).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: p)) }
func thick(_ r: Int) -> CGImage {
    let a = ctx(N), b = ctx(N), box = CGRect(x: 20, y: 20, width: 1024, height: 1024)
    a.draw(src, in: box); b.draw(src, in: box)
    let p = a.data!.assumingMemoryBound(to: UInt8.self), q = b.data!.assumingMemoryBound(to: UInt8.self)
    for y in 0..<N { for x in 0..<N { let s = p + 4*(y*N+x); if s[3] < 200 || s[0] > 70 { continue }
        for j in -r...r { for i in -r...r where i*i+j*j <= r*r { let X = x+i, Y = y+j; if X < 0 || Y < 0 || X >= N || Y >= N { continue }
            let t = q + 4*(Y*N+X); t[0] = 0; t[1] = 0; t[2] = 0; t[3] = 255 } } } }
    return b.makeImage()!
}
func resized(_ i: CGImage, _ n: Int) -> CGImage { let c = ctx(n); c.draw(i, in: CGRect(x: 0, y: 0, width: n, height: n)); return c.makeImage()! }
let guy = thick(5)
save(resized(guy, 264), out + "/guy.png")
// Your own artwork wins: put a square PNG at art/app-icon.png. Until then, the plain drawing is used.
let big = ctx(1024), full = CGRect(x: 0, y: 0, width: 1024, height: 1024)
if let own = NSImage(contentsOfFile: "art/app-icon.png")?.cgImage(forProposedRect: nil, context: nil, hints: nil) { big.draw(own, in: full) }
else { big.draw(guy, in: full.insetBy(dx: 60, dy: 60)) }
let icon = big.makeImage()!, set = out + "/AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: set, withIntermediateDirectories: true)
for s in [16, 32, 128, 256, 512] { save(resized(icon, s), "\(set)/icon_\(s)x\(s).png"); save(resized(icon, s*2), "\(set)/icon_\(s)x\(s)@2x.png") }
