// From the project root: swiftc -O Brand/Render.swift -o /tmp/render-farside && /tmp/render-farside
import AppKit

typealias RGB = SIMD3<Double>
func glow(_ t: Double) -> Double { exp(-t * t) }
func mix(_ a: RGB, _ b: RGB, _ t: Double) -> RGB { a + (b - a) * min(1,max(0,t)) }
let night = RGB(6,7,13), blue = RGB(29,66,248), ice = RGB(184,218,255)
let fire = RGB(255,62,32), pink = RGB(255,158,132)

func spectrum(_ x: Double, _ y: Double, icon: Bool) -> RGB {
    let u = x - 0.5
    let v = y - 0.5
    var col = night
    // Each crest has a sharp lip on one side and scattered light on the other.
    let tilt = icon ? 0.46 : 0.68
    let warp = 0.075 * sin(7 * u + 4 * v) + 0.034 * cos(9 * v - 3 * u)
    let sky = v + tilt * u + warp + (icon ? 0.39 : 0.26) - 0.79 * u*u
    let skyWidth = 0.06 + 0.13 * glow((u+0.18)*4)
    let shine = glow((u+0.22)*5) + 0.83*glow((u-0.43)*8)
    col = mix(col,blue,0.97 * glow(sky/(sky < 0 ? skyWidth * 1.4 : skyWidth * 0.82)))
    col = mix(col,ice,shine * glow((sky+0.012)/(sky > -0.012 ? 0.018 : 0.068)))
    let curl = v + u*0.8 + 0.16*sin(5.3*u-1.5*v) - (icon ? 0.51 : 0.3) + 0.64*u*u
    let edge = 0.036 + 0.055 * glow((u-0.16)*6)
    col = mix(col,RGB(49,71,246),0.94 * glow(curl/(edge * 1.65)))
    col = mix(col,ice,glow((curl+0.004)/(curl < -0.004 ? edge * 0.19 : edge)) * (0.96 - 0.6*glow(u*8)))
    let lower = v - (icon ? 0.32 : 0.18) - 0.13*sin(5.1*u+2.35*v+0.36) + 0.66*u*u
    let heat = glow((u+0.31)*2.22) + 0.88*glow((u-0.48)*6.1)
    let spread = 0.07 + 0.13 * glow((u+0.29)*6)
    col = mix(col,fire, heat * glow(lower/(lower > 0 ? spread*1.44 : spread*0.48)))
    col = mix(col,pink,heat * glow((lower-0.009) / (0.014 + 0.042*glow(7*u))) * (0.3+0.62*glow((u+0.47)*14)))
    let reflected = v - 0.47 + 0.62*u*u - 0.028*cos(9*u)
    col = mix(col,blue,glow(reflected / (reflected > 0 ? 0.14 : 0.05)))
    col = mix(col,ice,glow((reflected-0.003)/0.026)*glow((u+0.14)*3))
    return col
}

func smooth(_ d: Double) -> Double { 0.5 + 0.5 * tanh(d*70) }

// Project the two bands through a curl, preserving a shadow for the lettering.
func horizon(_ x: Double, _ y: Double) -> RGB {
    let u = x - 0.50
    let v = y - 0.53
    let r = hypot(u, v)
    let angle = 0.46 * sin(x*8 + v*3) + 0.18 * cos(v*8)
    let p = u*cos(angle) - v*sin(angle)
    let q = v*cos(angle) + u*sin(angle)
    let a = (p+0.09) * (p+0.09) + (q+0.43) * (q+0.43)
    let b = hypot(p-0.46, (q + 0.08)*0.89)
    let t = q + p*0.56 + 0.052*sin(9*u-6*v)
    let inner = sqrt(a) - 0.25
    let outer = b - 0.23
    let d = min(inner,outer) - log(1+exp(-abs(inner-outer)*17))/17
    let power = glow((p+0.23)*4) + glow((p-0.4)*4)
    var col = mix(night,RGB(19,96,234),glow(d/0.132)*power)
    col = mix(col,RGB(76,121,252),glow(d/0.064))
    col = mix(col,ice, glow((d+0.006)/(d < -0.006 ? 0.012 : 0.057))*min(1,0.05+power))
    let red = t - 0.14 * cos(p*5.2 - 0.65) - 0.13*sin(8*u+v*6+0.4)
    let spark = 1.36*glow((u+0.24)*4.5)+glow((u-0.45)*6)
    col = mix(col, fire,glow(red/(red > 0 ? 0.224 : 0.059))*(0.25+spark))
    col = mix(col, RGB(255,141,160), glow((red+0.018)/0.028)*spark*0.81)
    let fall = v - 0.395 + 0.34*u*u + 0.12*sin(7*u+v)
    let veil = smooth(v + 0.17*sin(10*u + 0.54) - 0.28 + 0.12*u)
    col = mix(col,blue,glow(fall/0.15)*veil)
    col = mix(col,ice,glow((fall+0.006)/0.049)*0.83*veil)
    let lip = tanh((u+0.175)*9 + 0.75*cos(v*9)) * 0.16 - 0.39
    let rf = smooth(lip-v)
    col = mix(col,night,rf*0.92)
    return mix(night,col,1 - 0.72 * glow(r * 5.0))
}

// A fluted glass study for tall editorial artwork. It is not included in the app.
func flutes(_ x: Double, _ y: Double) -> RGB {
    let z = (x * 29).truncatingRemainder(dividingBy: 1)
    let u = x + (z*z*z*0.045 - 0.026) * (0.35 + 0.65 * y)
    let v = y - 0.72 + (z - 0.5)*0.04
    let stripe = 0.52 + 0.26 * cos(z*3.1 - 1.6) + z*z*0.29
    let norm = u-0.2
    let r = hypot(norm, v*1.17)
    var color = mix(night, blue, (1-glow(y*2.7)) * glow((r-0.34)*3))
    color = mix(color, ice, glow((r-0.39)*10) * glow(v*3.5))
    let d = v + (u-0.3)*0.76 - 0.32 * cos(4.8*u+2.65*v)
    color = mix(color,fire,glow(d*2.9)*min(1,2.0*y))
    color = mix(color,pink,glow((d-0.18)*7)*max(0, u*1.45-0.22))
    let reflection = glow((z-0.06)*34) * (0.13+0.14*y) * (1-glow(y*4))
    return mix(color * stripe,RGB(252,242,242),reflection)
}

let assets = "iOS/Assets.xcassets/"
let files = FileManager.default
func write(_ data: Data, _ path: String) throws {
    try data.write(to: URL(fileURLWithPath: path), options: .atomic)
}
func addAsset(_ name: String, _ type: String, _ data: Data) throws {
    let folder = assets + name + ".imageset/"
    try files.createDirectory(atPath: folder, withIntermediateDirectories: true)
    try write(data,folder+name+"."+type)
    let scale = type == "svg" ? "" : ", \"scale\": \"1x\""
    let options = type == "svg" ? ",\n  \"properties\": { \"preserves-vector-representation\": true, \"template-rendering-intent\": \"template\" }" : ""
    let manifest = """
    {
      "images": [{ "idiom": "universal", "filename": "\(name).\(type)"\(scale) }],
      "info": { "author": "xcode", "version": 1 }\(options)
    }

    """
    try write(Data(manifest.utf8), folder+"Contents.json")
}

func render(width w: Int, height h: Int, field: (Double, Double) -> RGB) -> NSBitmapImageRep {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8,
        samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: w*3, bitsPerPixel: 24)!
    var seed: UInt64 = 6342
    func noise() -> Double {
        seed = seed &* 6364136223846793005 &+ 1
        return Double(seed >> 32)/4294967296.0
    }
    for j in 0..<h {
        for i in 0..<w {
            let c = field(Double(i)/Double(w),Double(j)/Double(h))
            let grain = (noise()+noise()-1.0) * min(28,8+c.max()*0.10)
            let pos = j*bitmap.bytesPerRow + i*3
            for k in 0..<3 { bitmap.bitmapData![pos+k] = UInt8(clamping: Int(c[k] + grain + 0.5)) }
        }
    }
    return bitmap
}

let mark = try Data(contentsOf: URL(fileURLWithPath: "Brand/Mark.svg"))
let signature = try Data(contentsOf: URL(fileURLWithPath: "Brand/Lockup.svg"))
try addAsset("Signature","svg",signature)
let sky = render(width: 1728, height: 1080, field: horizon)
try addAsset("Afterglow","jpg",sky.representation(using: .jpeg,properties:[.compressionFactor:0.94])!)
let icon = render(width: 1024,height: 1024) { spectrum($0, $1, icon: true) }
let surface = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 4096,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
surface.draw(icon.cgImage!, in: CGRect(x:0,y:0,width:1024,height:1024))
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(cgContext:surface, flipped:false)
NSImage(data:mark)!.draw(in: NSRect(x:243,y:184,width:608,height:608))
NSGraphicsContext.restoreGraphicsState()
let result = NSBitmapImageRep(cgImage: surface.makeImage()!)
try write(result.representation(using:.png,properties:[:])!,assets+"AppIcon.appiconset/Farside.png")

let poster = render(width: 1440, height: 1800, field: flutes)
try write(poster.representation(using:.jpeg,properties:[.compressionFactor:0.92])!, "Brand/Refraction.jpg")
let arc = render(width: 1728, height: 1080) { spectrum($0, $1, icon: false) }
try write(arc.representation(using:.jpeg,properties:[.compressionFactor:0.94])!, "Brand/Arc.jpg")
