import UIKit

enum Artwork {
    private static let cache = NSCache<NSString, UIImage>()

    static func image(for id: String) -> UIImage? {
        if let img = cache.object(forKey: id as NSString) { return img }
        guard let img = UIImage(contentsOfFile: Paths.art(for: id).path) else { return nil }
        cache.setObject(img, forKey: id as NSString)
        return img
    }

    /// Downloads the video thumbnail, crops it to a square and stores it. Returns true on success.
    static func fetch(videoID: String) async -> Bool {
        for name in ["maxresdefault", "sddefault", "hqdefault"] {
            guard let url = URL(string: "https://i.ytimg.com/vi/\(videoID)/\(name).jpg"),
                  let result = try? await URLSession.shared.data(from: url),
                  (result.1 as? HTTPURLResponse)?.statusCode == 200,
                  let img = UIImage(data: result.0),
                  img.size.width > 130 else { continue }
            guard let square = squareCrop(img), let jpg = square.jpegData(compressionQuality: 0.85) else { continue }
            try? jpg.write(to: Paths.art(for: videoID), options: .atomic)
            cache.removeObject(forKey: videoID as NSString)
            return true
        }
        return false
    }

    /// Stores a cover that came with an imported file. Returns true on success.
    static func save(_ img: UIImage, for id: String) -> Bool {
        guard let square = squareCrop(img, letterboxed: false),
              let jpg = square.jpegData(compressionQuality: 0.85),
              (try? jpg.write(to: Paths.art(for: id), options: .atomic)) != nil else { return false }
        cache.removeObject(forKey: id as NSString)
        return true
    }

    private static func squareCrop(_ img: UIImage, letterboxed: Bool = true) -> UIImage? {
        guard let cg = img.cgImage else { return nil }
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        // 4:3 thumbnails are letterboxed 16:9 frames: drop the black bars first.
        var content = CGRect(x: 0, y: 0, width: w, height: h)
        if letterboxed, abs(w / h - 4.0 / 3.0) < 0.05 {
            let innerH = w * 9 / 16
            content = CGRect(x: 0, y: (h - innerH) / 2, width: w, height: innerH)
        }
        let side = min(content.width, content.height)
        let rect = CGRect(x: content.midX - side / 2, y: content.midY - side / 2, width: side, height: side).integral
        guard let cropped = cg.cropping(to: rect) else { return nil }
        let out = UIImage(cgImage: cropped)
        let target = CGSize(width: 600, height: 600)
        if side <= target.width { return out }
        return UIGraphicsImageRenderer(size: target).image { _ in out.draw(in: CGRect(origin: .zero, size: target)) }
    }
}
