import AppKit
import Foundation

/// Photo editing by a spoken instruction, done by the top-ranked editing AI
/// (Microsoft MAI-Image-2.7, #1 on the Artificial Analysis image-editing board in Nov 2026,
/// about $0.035 per 1K image), run on fal.ai with the user's own fal key.
///
/// The photo is the one selected in Finder (or a copied image / copied file). The result is
/// saved next to the original as a NEW file and opened; the original is never changed.
@MainActor
enum PhotoEditor {
    static let endpoint = "https://fal.run/microsoft/mai-image-2.7/edit"

    struct Source {
        let image: NSImage
        let url: URL?          // nil when it came from a copied picture
    }

    static func edit(instruction: String, transparent: Bool) async -> MacTools.Result {
        guard let key = KeyStore.load(.fal), !key.isEmpty else {
            return .fail("사진 편집 키(fal)가 아직 없어. 메뉴의 사진 편집 칸에 fal 키를 넣어 줘.")
        }
        guard let source = pickPhoto() else {
            return .fail("편집할 사진을 못 찾았어. Finder에서 사진을 하나 선택하거나 사진을 복사한 다음 다시 말해 줘.")
        }
        guard let dataURI = jpegDataURI(source.image) else {
            return .fail("사진을 읽지 못했어.")
        }

        var request = URLRequest(url: URL(string: endpoint)!)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("Key \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "prompt": instruction,
            "image_urls": [dataURI],
            "resolution": "1K",
            "background": transparent ? "transparent" : "opaque",
            "output_format": transparent ? "png" : "jpeg",
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        let started = Date()
        print("[photo] editing with MAI-Image-2.7 (\(source.url?.lastPathComponent ?? "copied picture"))")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                let detail = String(decoding: data.prefix(300), as: UTF8.self)
                print("[photo] fal error \(status): \(detail)")
                if status == 401 || status == 403 { return .fail("fal 키가 맞지 않아(\(status)). 키를 다시 확인해 줘.") }
                if detail.lowercased().contains("balance") || detail.lowercased().contains("credit") || status == 402 {
                    return .fail("fal 크레딧이 부족해. fal 사이트에서 충전해 줘.")
                }
                return .fail("사진 편집 서버 오류(\(status)).")
            }
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            guard let images = json?["images"] as? [[String: Any]],
                  let link = images.first?["url"] as? String,
                  let picture = await download(link)
            else { return .fail("편집된 사진을 받지 못했어.") }

            let ext = transparent ? "png" : "jpg"
            let dest = destination(for: source, ext: ext)
            try picture.write(to: dest)
            NSWorkspace.shared.open(dest)
            print(String(format: "[photo] saved %@ in %.1f s (about $0.035)", dest.lastPathComponent,
                         Date().timeIntervalSince(started)))
            return .ok("사진을 편집해서 '\(dest.lastPathComponent)'로 저장하고 열었어. 원본은 그대로야.")
        } catch {
            print("[photo] failed: \(error.localizedDescription)")
            return .fail("사진 편집 서버에 연결하지 못했어.")
        }
    }

    // MARK: Which photo

    private static let photoTypes: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "webp", "tif", "tiff", "bmp", "gif"]

    /// The photo selected in Finder; else a copied photo file; else a copied picture.
    static func pickPhoto() -> Source? {
        if let url = finderSelection(), let image = NSImage(contentsOf: url) {
            return Source(image: image, url: url)
        }
        let board = NSPasteboard.general
        if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let url = urls.first(where: { photoTypes.contains($0.pathExtension.lowercased()) }),
           let image = NSImage(contentsOf: url) {
            return Source(image: image, url: url)
        }
        if let image = (board.readObjects(forClasses: [NSImage.self]) as? [NSImage])?.first {
            return Source(image: image, url: nil)
        }
        return nil
    }

    private static func finderSelection() -> URL? {
        let script = """
            tell application "Finder"
                set sel to selection
                if (count of sel) is 0 then return ""
                return POSIX path of (item 1 of sel as alias)
            end tell
            """
        var error: NSDictionary?
        guard let path = NSAppleScript(source: script)?.executeAndReturnError(&error).stringValue,
              !path.isEmpty else {
            if let error { print("[photo] Finder selection not readable: \(error[NSAppleScript.errorMessage] ?? "")") }
            return nil
        }
        let url = URL(fileURLWithPath: path)
        return photoTypes.contains(url.pathExtension.lowercased()) ? url : nil
    }

    // MARK: Files

    /// JPEG (longest side at most 2048) as a data URI: small enough to send, big enough to edit.
    private static func jpegDataURI(_ image: NSImage) -> String? {
        guard var cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let longest = max(cg.width, cg.height)
        if longest > 2048 {
            let scale = 2048.0 / Double(longest)
            let w = Int(Double(cg.width) * scale), h = Int(Double(cg.height) * scale)
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let scaled = ctx.makeImage() else { return nil }
            cg = scaled
        }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9]) else { return nil }
        return "data:image/jpeg;base64," + jpeg.base64EncodedString()
    }

    private static func download(_ link: String) async -> Data? {
        if link.hasPrefix("data:"), let comma = link.firstIndex(of: ",") {
            return Data(base64Encoded: String(link[link.index(after: comma)...]))
        }
        guard let url = URL(string: link), let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }

    /// "<original name> 편집.jpg" next to the original (or in Pictures/DeskDog for a copied
    /// picture), numbered so nothing is ever overwritten.
    private static func destination(for source: Source, ext: String) -> URL {
        let folder: URL
        let base: String
        if let url = source.url {
            folder = url.deletingLastPathComponent()
            base = url.deletingPathExtension().lastPathComponent + " 편집"
        } else {
            folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/DeskDog")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            base = "클짱이 편집"
        }
        var candidate = folder.appendingPathComponent("\(base).\(ext)")
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(base) \(n).\(ext)")
            n += 1
        }
        return candidate
    }
}
