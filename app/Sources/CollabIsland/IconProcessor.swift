// IconProcessor.swift —— 把用户提供的图标（上传的图片，或本机已安装 App 的图标）统一处理成协同岛的样式：
// 去掉方形底板 → 只留图形 → 裁到图形大小 → 单色发光（白色）或保留原色。
// 只在用户自己的电脑上处理和保存，安装包里不带任何厂商图标。
import AppKit

enum IconMode: String, CaseIterable, Identifiable { case mono = "单色发光", original = "保留原色"; var id: String { rawValue } }

enum IconProcessor {
    struct Result { let image: NSImage; let suggestedColor: String; let looksDark: Bool }

    /// 本机 App 的图标（取最大尺寸）
    static func appIcon(at url: URL) -> NSImage {
        let img = NSWorkspace.shared.icon(forFile: url.path)
        img.size = NSSize(width: 1024, height: 1024)
        return img
    }

    static func process(_ src: NSImage, mode: IconMode, tint: String = "#FFFFFF") -> Result? {
        let W = 512, H = 512, cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let cg = src.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        ctx.interpolationQuality = .high
        // 保持原图宽高比，居中画进 512×512（不拉伸变形）
        let iw = Double(cg.width), ih = Double(cg.height), sc = min(Double(W) / iw, Double(H) / ih)
        ctx.draw(cg, in: CGRect(x: (Double(W) - iw * sc) / 2, y: (Double(H) - ih * sc) / 2, width: iw * sc, height: ih * sc))
        let px = ctx.data!.bindMemory(to: UInt8.self, capacity: W * H * 4)

        func rgb(_ k: Int) -> (Double, Double, Double, Double) {     // 还原预乘，返回 0~255
            let i = k * 4, a = Double(px[i + 3])
            guard a > 0 else { return (0, 0, 0, 0) }
            return (Double(px[i]) * 255 / a, Double(px[i + 1]) * 255 / a, Double(px[i + 2]) * 255 / a, a)
        }

        // 1. 找到不透明内容的范围
        var minX = W, minY = H, maxX = -1, maxY = -1
        for k in 0..<(W * H) where px[k * 4 + 3] > 10 { let x = k % W, y = k / W; minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y) }
        guard maxX > minX, maxY > minY else { return nil }

        // 2. 判断有没有"底板"：在内容范围内侧采样一圈，颜色都很接近就当作底板色
        let bw = maxX - minX, bh = maxY - minY
        let samples = [(0.08, 0.5), (0.92, 0.5), (0.5, 0.06), (0.5, 0.94), (0.15, 0.15), (0.85, 0.15), (0.15, 0.85), (0.85, 0.85)].map { fx, fy -> (Double, Double, Double, Double) in
            rgb((minY + Int(Double(bh) * fy)) * W + minX + Int(Double(bw) * fx))
        }
        let opaque = samples.filter { $0.3 > 200 }
        var tile: (Double, Double, Double)?
        if opaque.count >= 6 {
            let m = opaque.reduce((0.0, 0.0, 0.0)) { ($0.0 + $1.0, $0.1 + $1.1, $0.2 + $1.2) }
            let mean = (m.0 / Double(opaque.count), m.1 / Double(opaque.count), m.2 / Double(opaque.count))
            let spread = opaque.map { abs($0.0 - mean.0) + abs($0.1 - mean.1) + abs($0.2 - mean.2) }.max() ?? 999
            if spread < 60 { tile = mean }
        }

        // 3a. 从四周往里"漫水"：去掉透明区和底板外圈的投影（半透明）
        var seen = [Bool](repeating: false, count: W * H), stack: [Int] = []
        for x in 0..<W { stack.append(x); stack.append((H - 1) * W + x) }
        for y in 0..<H { stack.append(y * W); stack.append(y * W + W - 1) }
        while let k = stack.popLast() {
            if seen[k] { continue }; seen[k] = true
            guard px[k * 4 + 3] < 150 else { continue }
            let i = k * 4; px[i] = 0; px[i + 1] = 0; px[i + 2] = 0; px[i + 3] = 0
            let x = k % W, y = k / W
            if x > 0 { stack.append(k - 1) }; if x < W - 1 { stack.append(k + 1) }
            if y > 0 { stack.append(k - W) }; if y < H - 1 { stack.append(k + W) }
        }
        // 3b. 有底板时做"抠图"：越接近底板色越透明（底板、底板描边、图形里的镂空都会去掉，图形边缘保持柔和）
        if let t = tile {
            for k in 0..<(W * H) where px[k * 4 + 3] > 0 {
                let (r, g, b, _) = rgb(k)
                let d = abs(r - t.0) + abs(g - t.1) + abs(b - t.2)
                let f = max(0, min(1, (d - 70) / 90))
                let i = k * 4
                for c in 0..<4 { px[i + c] = UInt8(Double(px[i + c]) * f) }
            }
        }
        // 3c. 有底板时，把底板边缘一圈（内容范围往里 8%）清掉：底板的高光描边、渐变边常常抠不干净
        if tile != nil {
            let mx = Int(Double(bw) * 0.08), my = Int(Double(bh) * 0.08)
            for k in 0..<(W * H) {
                let x = k % W, y = k / W
                if x < minX + mx || x > maxX - mx || y < minY + my || y > maxY - my { let i = k * 4; px[i] = 0; px[i + 1] = 0; px[i + 2] = 0; px[i + 3] = 0 }
            }
        }

        // 4. 剩下的就是图形：统计颜色、亮度，重新裁剪
        minX = W; minY = H; maxX = -1; maxY = -1
        var sr = 0.0, sg = 0.0, sb = 0.0, sw = 0.0, lum = 0.0, n = 0.0
        for k in 0..<(W * H) where px[k * 4 + 3] > 40 {
            let (r, g, b, _) = rgb(k), x = k % W, y = k / W
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            let sat = (max(r, g, b) - min(r, g, b)) / 255 + 0.05          // 越鲜艳的像素在"主色"里权重越大
            sr += r * sat; sg += g * sat; sb += b * sat; sw += sat
            lum += (0.3 * r + 0.59 * g + 0.11 * b) / 255; n += 1
        }
        guard n > 20 else { return nil }
        let looksDark = lum / n < 0.35
        let color = String(format: "#%02X%02X%02X", Int(sr / sw), Int(sg / sw), Int(sb / sw))

        // 5. 单色发光：把图形变成白色（保留边缘透明度）；保留原色：不动
        if mode == .mono {      // 单色：只取形状，统一涂成选定的颜色（默认白色）
            var v: UInt64 = 0
            Scanner(string: tint.trimmingCharacters(in: CharacterSet(charactersIn: "#"))).scanHexInt64(&v)
            let tr = Int((v >> 16) & 0xFF), tg = Int((v >> 8) & 0xFF), tb = Int(v & 0xFF)
            for k in 0..<(W * H) {
                let i = k * 4, a = Int(px[i + 3])
                guard a > 0 else { continue }
                px[i] = UInt8(tr * a / 255); px[i + 1] = UInt8(tg * a / 255); px[i + 2] = UInt8(tb * a / 255)   // 预乘
            }
        }

        // 6. 裁成正方形、四周留 6% 边，缩到 128
        guard let full = ctx.makeImage() else { return nil }
        let side = max(maxX - minX, maxY - minY), pad = Int(Double(side) * 0.06)
        let s = side + pad * 2
        // 位图内存的行序和 CGImage 裁剪坐标一致（都从上往下），不需要翻转
        let crop = CGRect(x: minX - (s - (maxX - minX)) / 2, y: minY - (s - (maxY - minY)) / 2, width: s, height: s)
        let out = CGContext(data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        out.interpolationQuality = .high
        if let c = full.cropping(to: crop.intersection(CGRect(x: 0, y: 0, width: W, height: H))) {
            let r = crop.intersection(CGRect(x: 0, y: 0, width: W, height: H))
            let scale = 128.0 / Double(s)
            out.draw(c, in: CGRect(x: (r.minX - crop.minX) * scale, y: (r.minY - crop.minY) * scale, width: r.width * scale, height: r.height * scale))
        }
        guard let final = out.makeImage() else { return nil }
        // 拒绝全透明的结果
        if let d = out.data?.bindMemory(to: UInt8.self, capacity: 128 * out.bytesPerRow) {
            var visible = 0
            for y in 0..<128 { for x in 0..<128 where d[y * out.bytesPerRow + x * 4 + 3] > 40 { visible += 1 } }
            if visible < 30 { return nil }
        }
        return Result(image: NSImage(cgImage: final, size: NSSize(width: 128, height: 128)), suggestedColor: mode == .mono ? "#E5E7EB" : color, looksDark: looksDark)
    }

    /// 保存到 ~/Library/Application Support/CollabIsland/icons/，返回 "file:路径"
    @MainActor static var iconsDir: URL { ConfigStore.url.deletingLastPathComponent().appendingPathComponent("icons") }

    /// 文件名只用 App 生成的 UUID（不用 agent 名字，避免名字里的 / 或 .. 把文件写到别处）
    @MainActor static func save(_ img: NSImage, for id: String) -> String? {
        let dir = iconsDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(UUID().uuidString + ".png")
        guard let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return nil }
        do { try png.write(to: url) } catch { return nil }
        return "file:" + url.path
    }

    /// 清理图标目录里已经没有被任何 agent 用到的文件（只动这个目录里的文件）
    @MainActor static func cleanup(keeping used: Set<String>) {
        let dir = iconsDir.standardizedFileURL
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for f in files where f.pathExtension == "png" && !used.contains(f.standardizedFileURL.path) {
            try? FileManager.default.removeItem(at: f)
        }
    }

    /// 从原始图标（含底板）里提取几个主题色，供单色模式选择。按出现多少、鲜艳程度排序，彼此差别明显
    static func palette(_ src: NSImage, count: Int = 5) -> [String] {
        let W = 96, H = 96, cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let cg = src.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return [] }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: W, height: H))
        let px = ctx.data!.bindMemory(to: UInt8.self, capacity: W * H * 4)
        var buckets: [Int: (n: Double, r: Double, g: Double, b: Double)] = [:]
        for k in 0..<(W * H) {
            let i = k * 4, a = Double(px[i + 3])
            guard a > 200 else { continue }
            let r = Double(px[i]) * 255 / a, g = Double(px[i + 1]) * 255 / a, b = Double(px[i + 2]) * 255 / a
            let sat = (max(r, g, b) - min(r, g, b)) / 255
            let key = (Int(r) / 32) << 6 | (Int(g) / 32) << 3 | (Int(b) / 32)
            let w = 1 + sat * 3                               // 鲜艳的颜色更靠前
            var e = buckets[key] ?? (0, 0, 0, 0)
            e.n += w; e.r += r * w; e.g += g * w; e.b += b * w
            buckets[key] = e
        }
        var out: [(Double, Double, Double)] = []
        for (_, e) in buckets.sorted(by: { $0.value.n > $1.value.n }) {
            let c = (e.r / e.n, e.g / e.n, e.b / e.n)
            // 太暗的（在黑色刘海上看不见）不要；和已选的太像的不要
            if max(c.0, c.1, c.2) < 60 { continue }
            if out.contains(where: { abs($0.0 - c.0) + abs($0.1 - c.1) + abs($0.2 - c.2) < 90 }) { continue }
            out.append(c)
            if out.count == count { break }
        }
        return out.map { String(format: "#%02X%02X%02X", Int($0.0), Int($0.1), Int($0.2)) }
    }
}
