/// Gemini only takes PNG and charges the same for any file size, so a small file is simply a faster upload.
import AppKit
import Compression
// Screenshot -> palette PNG: colours in 5-5-5, the 256 most used kept, the rest mapped to the nearest.
func smallPNG(_ image: CGImage) -> Data? {
    let w = image.width, h = image.height
    var px = [UInt8](repeating: 0, count: w * h * 4)
    guard let c = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
    c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    var count = [Int](repeating: 0, count: 32768), sum = [Int](repeating: 0, count: 32768 * 3)
    @inline(__always) func key(_ i: Int) -> Int { Int(px[i] >> 3) << 10 | Int(px[i + 1] >> 3) << 5 | Int(px[i + 2] >> 3) }
    for i in stride(from: 0, to: px.count, by: 4) { let k = key(i); count[k] += 1; for j in 0..<3 { sum[k * 3 + j] += Int(px[i + j]) } }
    let used = count.indices.filter { count[$0] > 0 }.sorted { count[$0] > count[$1] }
    let pal = used.prefix(256).map { k in (0..<3).map { sum[k * 3 + $0] / count[k] } }
    var map = [UInt8](repeating: 0, count: 32768)
    for (n, k) in used.enumerated() {
        if n < 256 { map[k] = UInt8(n); continue }
        let r = sum[k * 3] / count[k], g = sum[k * 3 + 1] / count[k], b = sum[k * 3 + 2] / count[k]
        var best = Int.max
        for (i, p) in pal.enumerated() { let d = (p[0]-r)*(p[0]-r)*2 + (p[1]-g)*(p[1]-g)*4 + (p[2]-b)*(p[2]-b)*3; if d < best { best = d; map[k] = UInt8(i) } }
    }
    var raw = [UInt8](); raw.reserveCapacity((w + 1) * h)
    for y in 0..<h { raw.append(0); for x in 0..<w { raw.append(map[key((y * w + x) * 4)]) } }
    var out = [UInt8](repeating: 0, count: raw.count + 1024)
    let n = compression_encode_buffer(&out, out.count, raw, raw.count, nil, COMPRESSION_ZLIB)
    guard n > 0 else { return nil }
    func be(_ v: Int) -> [UInt8] { [UInt8(v >> 24 & 255), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)] }
    var a = 1, b2 = 0; for v in raw { a = (a + Int(v)) % 65521; b2 = (b2 + a) % 65521 }
    let table = (0..<256).map { i -> UInt32 in var c = UInt32(i); for _ in 0..<8 { c = c & 1 == 1 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }; return c }
    var png = Data([137, 80, 78, 71, 13, 10, 26, 10])
    func chunk(_ type: String, _ d: [UInt8]) {
        let body = Array(type.utf8) + d; var crc: UInt32 = 0xFFFFFFFF
        for v in body { crc = table[Int((crc ^ UInt32(v)) & 255)] ^ (crc >> 8) }
        png.append(contentsOf: be(d.count) + body + be(Int(crc ^ 0xFFFFFFFF)))
    }
    chunk("IHDR", be(w) + be(h) + [8, 3, 0, 0, 0]); chunk("PLTE", pal.flatMap { $0.map(UInt8.init) })
    chunk("IDAT", [0x78, 0x9C] + out.prefix(n) + be(b2 << 16 | a)); chunk("IEND", [])
    return png
}
