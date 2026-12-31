import Foundation
import CoreGraphics

/// Plain photos: photos that are only cropped and turned, not straightened to a canvas.
extension Workspace {
    // MARK: Kind of photo

    func kind(of item: PhotoItem) -> PhotoKind {
        item.id == selectedID ? edit.kind : (item.edit?.kind ?? .painting)
    }

    /// Makes the open photo a painting, a plain photo or a checker photo.
    func setKind(_ kind: PhotoKind) {
        guard edit.kind != kind, let index = selectedIndex else { return }
        let wasChecker = edit.isChecker
        if wasChecker || kind == .checker {
            items[index].colorFix = nil
            chartReadTask?.cancel()
            chartStatus = nil
        }
        clearSizeGuessNote()
        status = nil
        edit.kind = kind
        switch kind {
        case .checker:
            findChart()
        case .painting:
            // A checker photo's corners are on the chart, not a painting.
            if wasChecker || edit.quad == nil { findEdges() } else { guessSizeIfNeeded() }
        case .plain:
            if edit.crop == nil { edit.crop = PlainCrop() }
        }
    }

    // MARK: Crop

    /// The open photo's size once turned.
    private func turnedSize(_ crop: PlainCrop) -> CGSize? {
        guard let size = photo?.pixelSize ?? originalPhoto?.pixelSize else { return nil }
        return crop.turnedSize(size)
    }

    /// Sets the box to the biggest one of the chosen shape, near where it was.
    private func applyShape(to crop: inout PlainCrop, size: CGSize) {
        guard let ratio = crop.ratio(turnedSize: size) else { return }
        let geometry = CropGeometry(size: size, angle: crop.angle)
        let current = crop.pixelRect(in: size)
        let nearBox = geometry.largest(ratio: ratio, around: CGPoint(x: current.midX, y: current.midY))
        let middle = geometry.largest(ratio: ratio, around: geometry.center)
        // If the box was near an edge, the shape would come out tiny there. Use the middle instead.
        let pick = nearBox.width * nearBox.height >= middle.width * middle.height * 0.5 ? nearBox : middle
        crop.setPixelRect(pick, in: size)
    }

    func setCropShape(_ shape: CropShape) {
        guard var crop = edit.crop, let size = turnedSize(crop), crop.shape != shape else { return }
        crop.shape = shape
        if shape.hasOrientation {
            let r = crop.pixelRect(in: size)
            crop.orientation = r.width >= r.height ? .landscape : .portrait
        }
        applyShape(to: &crop, size: size)
        edit.crop = crop
    }

    func setCropOrientation(_ orientation: Orientation) {
        guard var crop = edit.crop, let size = turnedSize(crop), crop.orientation != orientation else { return }
        crop.orientation = orientation
        applyShape(to: &crop, size: size)
        edit.crop = crop
    }

    /// Turns the photo a quarter turn. The crop box turns with it.
    func turn(clockwise: Bool) {
        guard var crop = edit.crop else { return }
        let r = crop.rect
        crop.rect = clockwise
            ? CGRect(x: 1 - r.maxY, y: r.minX, width: r.height, height: r.width)
            : CGRect(x: r.minY, y: 1 - r.maxX, width: r.height, height: r.width)
        crop.quarterTurns = (crop.quarterTurns + (clockwise ? 1 : 3)) % 4
        if crop.shape.hasOrientation {
            crop.orientation = crop.orientation == .landscape ? .portrait : .landscape
        }
        straightenBase = nil
        edit.crop = crop
    }

    /// Called when the Straighten slider starts or stops moving.
    func straightening(_ active: Bool) {
        isStraightening = active
        straightenBase = active ? edit.crop?.rect : nil
    }

    /// Straightens by `angle` degrees, shrinking the box if needed so no empty corners show.
    func setStraighten(_ angle: Double) {
        guard var crop = edit.crop, let size = turnedSize(crop) else { return }
        let rounded = (angle * 10).rounded() / 10
        guard rounded != crop.angle else { return }
        crop.angle = rounded
        crop.rect = straightenBase ?? crop.rect
        let geometry = CropGeometry(size: size, angle: rounded)
        crop.setPixelRect(geometry.fitted(crop.pixelRect(in: size)), in: size)
        edit.crop = crop
    }

    /// Back to the whole photo, level. Keeps the turn and the shape.
    func resetCrop() {
        var crop = edit.crop ?? PlainCrop()
        crop.rect = PlainCrop.wholePhoto
        crop.angle = 0
        if let size = turnedSize(crop) { applyShape(to: &crop, size: size) }
        straightenBase = nil
        edit.crop = crop
    }

    // MARK: Goes with

    /// Paintings a plain photo can go with.
    var linkablePaintings: [PhotoItem] {
        items.filter { $0.id != selectedID && kind(of: $0) == .painting }
    }

    /// The painting's title, or its file name if it has no title yet.
    func paintingLabel(_ item: PhotoItem) -> String {
        let title = item.edit?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? item.name : title
    }

    /// Links the open plain photo to a painting and copies its title, date and artist.
    func link(toPainting id: PhotoItem.ID?) {
        edit.goesWith = id
        guard let id, let painting = items.first(where: { $0.id == id })?.edit else { return }
        edit.title = painting.title
        edit.month = painting.month
        edit.year = painting.year
        edit.artist = painting.artist
    }

    // MARK: File names

    /// The naming style plus "_photo", numbered ("_photo-2") when that name is already taken by a file
    /// in the save folder or by another photo in the list. A photo that was saved keeps its own name.
    func plainBaseName(for edit: PhotoEdit, item: PhotoItem?) -> String {
        let typed = NameBuilder.cleanFileName(edit.customFileName)
        if !typed.isEmpty { return typed }

        let stem = settings.fileBaseName(for: edit, originalURL: item?.url) + "_photo"
        let folder = settings.fullFolder.standardizedFileURL.path
        func savedName(_ url: URL?) -> String? {
            guard let url, url.deletingLastPathComponent().standardizedFileURL.path == folder else { return nil }
            return url.deletingPathExtension().lastPathComponent
        }
        func isStemName(_ name: String) -> Bool {
            name == stem || (name.hasPrefix(stem + "-") && Int(name.dropFirst(stem.count + 1)) != nil)
        }

        if let own = savedName(item?.savedFullURL), isStemName(own) { return own }

        let takenInList = Set(items.filter { $0.id != item?.id }.compactMap { savedName($0.savedFullURL) })
        let fm = FileManager.default
        var number = 1
        while true {
            let candidate = number == 1 ? stem : "\(stem)-\(number)"
            let full = settings.fullFolder.appendingPathComponent(candidate + ".jpg")
            let web = settings.webFolder.appendingPathComponent(settings.webBaseName(for: candidate) + ".jpg")
            if !takenInList.contains(candidate), !fm.fileExists(atPath: full.path), !fm.fileExists(atPath: web.path) {
                return candidate
            }
            number += 1
        }
    }
}
