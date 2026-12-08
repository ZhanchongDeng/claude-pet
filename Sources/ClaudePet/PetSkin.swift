import AppKit
import ImageIO

/// A pet in Codex's format: a folder with a `pet.json` and a spritesheet of 192×208 cells, 8 columns,
/// 9 rows (v1) or 11 rows (v2, which adds 16 look directions). The rows, their order and their frame
/// timings are Codex's, so a pet made for Codex or downloaded from petdex.dev plays the same here.
final class PetSkin {
    enum Row: Int, CaseIterable {
        case idle = 0, runningRight, runningLeft, waving, jumping, failed, waiting, running, review

        /// Codex's timings: every frame the same but the last, which holds a little longer.
        var durations: [Int] {
            switch self {
            case .idle: return [280, 110, 110, 140, 140, 320]
            case .runningRight, .runningLeft: return Array(repeating: 120, count: 7) + [220]
            case .waving: return [140, 140, 140, 280]
            case .jumping: return [140, 140, 140, 140, 280]
            case .failed: return Array(repeating: 140, count: 7) + [240]
            case .waiting: return Array(repeating: 150, count: 5) + [260]
            case .running: return Array(repeating: 120, count: 5) + [220]
            case .review: return Array(repeating: 150, count: 5) + [280]
            }
        }
    }

    struct Info: Equatable {
        let id: String
        let name: String
        let description: String?
        let folder: URL
    }

    static let cell = CGSize(width: 192, height: 208)
    static let columns = 8
    /// Alpha masks are kept at this fraction of a cell, enough to tell a click on the pet from one beside it.
    private static let maskScale: CGFloat = 0.25

    let info: Info
    let version: Int
    private var frames: [Row: [CGImage]] = [:]
    /// Rows 9 and 10 of a v2 sheet: 16 poses, clockwise from looking up.
    private(set) var looks: [CGImage] = []
    /// What the notch shows instead of the crab, when the pet's folder has one.
    private(set) var notchHead: NotchHead?
    private var masks: [ObjectIdentifier: (width: Int, height: Int, alpha: [UInt8])] = [:]

    /// Where pets are looked for: Codex's own folder first, then this app's.
    static var folders: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [home.appendingPathComponent(".codex/pets"),
                home.appendingPathComponent("Library/Application Support/claude-pet/pets")]
    }

    /// The pets installed, by name; reads only their `pet.json`.
    static func installed() -> [Info] {
        var seen = Set<String>()
        var result: [Info] = []
        for root in folders {
            for folder in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
                guard let info = readInfo(folder), seen.insert(info.id).inserted else { continue }
                result.append(info)
            }
        }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func readJSON(_ folder: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("pet.json")) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func readInfo(_ folder: URL) -> Info? {
        guard let json = readJSON(folder) else { return nil }
        let id = (json["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? folder.lastPathComponent
        return Info(id: id, name: (json["displayName"] as? String) ?? id,
                    description: json["description"] as? String, folder: folder)
    }

    /// The spritesheet, with its row count and cell size; nil when it is missing or not Codex-shaped.
    private static func sheet(_ info: Info) -> (image: CGImage, rows: Int, cellW: Int, cellH: Int)? {
        guard let json = readJSON(info.folder) else { return nil }
        let sheetURL = info.folder.appendingPathComponent((json["spritesheetPath"] as? String) ?? "spritesheet.webp")
        guard let source = CGImageSourceCreateWithURL(sheetURL as CFURL, nil),
              let sheet = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        // Some sheets are exported at another size: measure cells from the sheet, not from the spec.
        let rows = (json["spriteVersionNumber"] as? Int ?? 1) >= 2 ? 11 : 9
        let cellW = sheet.width / columns, cellH = sheet.height / rows
        guard cellW > 0, cellH > 0 else { return nil }
        return (sheet, rows, cellW, cellH)
    }

    /// The first idle frame alone, for a picker: reads the sheet without cutting the rest.
    static func thumbnail(_ info: Info) -> CGImage? {
        guard let s = sheet(info) else { return nil }
        return s.image.cropping(to: CGRect(x: 0, y: 0, width: s.cellW, height: s.cellH))
    }

    /// Loads the spritesheet and cuts it into frames; nil when it is missing or not Codex-shaped.
    init?(_ info: Info) {
        guard let (sheet, rows, cellW, cellH) = Self.sheet(info) else { return nil }
        self.info = info
        version = rows == 11 ? 2 : 1

        func cut(_ row: Int, _ column: Int) -> CGImage? {
            sheet.cropping(to: CGRect(x: column * cellW, y: row * cellH, width: cellW, height: cellH))
        }
        for row in Row.allCases {
            var list: [CGImage] = []
            for column in 0..<row.durations.count {
                guard let image = cut(row.rawValue, column) else { break }
                let mask = Self.mask(of: image)
                // A row drawn with fewer frames than Codex plays: stop at the first empty cell.
                if !mask.alpha.contains(where: { $0 > 24 }) { break }
                masks[ObjectIdentifier(image)] = mask
                list.append(image)
            }
            frames[row] = list
        }
        guard !(frames[.idle] ?? []).isEmpty else { return nil }
        if version == 2 {
            for row in 9...10 {
                for column in 0..<Self.columns {
                    guard let image = cut(row, column) else { continue }
                    masks[ObjectIdentifier(image)] = Self.mask(of: image)
                    looks.append(image)
                }
            }
            if looks.count != 16 { looks = [] }
        }
        notchHead = NotchHead(folder: info.folder)
    }

    /// The frames of a row, falling back to idle when the sheet left it empty.
    func frames(_ row: Row) -> [CGImage] {
        let list = frames[row] ?? []
        return list.isEmpty ? frames[.idle] ?? [] : list
    }

    func duration(_ row: Row, _ index: Int) -> TimeInterval {
        let list = (frames[row] ?? []).isEmpty ? Row.idle.durations : row.durations
        return TimeInterval(list[min(index, list.count - 1)]) / 1000
    }

    /// Opacity at a point of a frame, both in unit coordinates from the top left.
    func alpha(of image: CGImage, at unit: CGPoint) -> UInt8 {
        guard let mask = masks[ObjectIdentifier(image)] else { return 255 }
        let x = Int(unit.x * CGFloat(mask.width)), y = Int(unit.y * CGFloat(mask.height))
        guard x >= 0, y >= 0, x < mask.width, y < mask.height else { return 0 }
        return mask.alpha[y * mask.width + x]
    }

    private static func mask(of image: CGImage) -> (width: Int, height: Int, alpha: [UInt8]) {
        let w = max(1, Int(CGFloat(image.width) * maskScale)), h = max(1, Int(CGFloat(image.height) * maskScale))
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        rgba.withUnsafeMutableBytes { buffer in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            // Row 0 of the buffer is the top of the image.
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        let alpha = stride(from: 3, to: rgba.count, by: 4).map { rgba[$0] }
        return (w, h, alpha)
    }

    // MARK: Choice

    static let choiceKey = "petSkinID"

    /// The chosen pet's id; nil for the built-in pixel pet.
    static var chosenID: String? {
        get { UserDefaults.standard.string(forKey: choiceKey) }
        set { UserDefaults.standard.set(newValue, forKey: choiceKey) }
    }

    static func loadChosen() -> PetSkin? {
        guard let id = chosenID, let info = installed().first(where: { $0.id == id }) else { return nil }
        return PetSkin(info)
    }
}
