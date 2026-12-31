import Foundation
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Runs slow work (opening RAW files, saving) off the main thread so the app stays responsive.
func runInBackground<T>(_ work: @escaping () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                continuation.resume(returning: try work())
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

enum ViewMode: String, CaseIterable, Identifiable {
    case corners, result
    var id: Self { self }
    var label: String { self == .corners ? "Before" : "After" }
}

/// The app's working state: the list of photos, the one being edited, and saving.
@MainActor
final class Workspace: ObservableObject {
    @Published var items: [PhotoItem] = [] { didSet { scheduleLibrarySave() } }
    @Published var selectedID: PhotoItem.ID? { didSet { scheduleLibrarySave() } }
    @Published var edit = PhotoEdit() {
        didSet {
            if edit != oldValue { scheduleLibrarySave() }
            // Once you pick a size yourself, the note about the guessed size no longer applies.
            if let guess = sizeGuess, edit.presetID != guess.presetID || edit.useCustomSize {
                clearSizeGuessNote()
            }
            if edit.colorFix != oldValue.colorFix || edit.kind != oldValue.kind {
                refreshColorFix()
            }
            if edit.isChecker, edit.quad != oldValue.quad || edit.chartID != oldValue.chartID {
                scheduleChartRead()
            }
            // Keep the "After" view up to date when the corners, size or orientation change.
            guard viewMode == .result else { return }
            if edit.quad != oldValue.quad
                || edit.kind != oldValue.kind
                || edit.crop != oldValue.crop
                || edit.orientation != oldValue.orientation
                || edit.presetID != oldValue.presetID
                || edit.useCustomSize != oldValue.useCustomSize
                || edit.customShort != oldValue.customShort
                || edit.customLong != oldValue.customLong {
                renderResult()
            }
        }
    }

    @Published var photo: LoadedPhoto?
    @Published var isLoading = false
    @Published var isSaving = false
    @Published var viewMode: ViewMode = .corners {
        didSet { if viewMode == .result && oldValue != .result { renderResult() } }
    }
    @Published var resultImage: CGImage?
    /// Set when the After view couldn't be made.
    @Published var resultError: String?
    /// Turns on after pressing Save with the title or size missing, so those fields are marked.
    @Published var showMissingFields = false
    /// The size Easel guessed for the open photo, and the note it showed about it.
    var sizeGuess: (presetID: UUID, note: String)?
    @Published var status: String?
    @Published var errorMessage: String?
    /// A camera memory card that was just plugged in. Setting this shows the "Import?" question.
    @Published var detectedCard: DetectedCard?
    /// The card whose photos you're picking from. Setting this opens the picker.
    @Published var cardToChooseFrom: DetectedCard?
    /// "No memory card found" and similar notes from File > Import from Memory Card.
    @Published var cardMessage: String?
    /// 0 to 1 while photos are being copied off a card, otherwise nil.
    @Published var cardImportProgress: Double?
    /// True while Easel is reading a color checker.
    @Published var isReadingChart = false
    /// A note shown when the chart couldn't be found or read.
    @Published var chartStatus: String?
    /// True while the Straighten slider is being dragged, so the canvas shows a grid.
    @Published var isStraightening = false
    /// The crop box from before the Straighten slider started moving. Each step fits this
    /// to the new angle, so moving the slider back gives back the same box.
    var straightenBase: CGRect?

    /// The open photo before any color fix. `photo` is this with the fix applied.
    var originalPhoto: LoadedPhoto?
    var chartReadTask: Task<Void, Never>?
    var colorFixToken = UUID()

    let settings = AppSettings.shared
    private var loadToken = UUID()
    private var resultToken = UUID()
    var cardObservers: [NSObjectProtocol] = []
    var librarySaveTask: Task<Void, Never>?

    /// The open workspace, so Easel can save your photo list when it quits.
    static weak var current: Workspace?

    init() {
        Workspace.current = self
        restoreLibrary()
        startWatchingForMemoryCards()
    }

    var selectedIndex: Int? { items.firstIndex { $0.id == selectedID } }
    var selectedItem: PhotoItem? { selectedIndex.map { items[$0] } }

    // MARK: Opening photos

    func showOpenPanel() {
        let panel = NSOpenPanel()
        panel.title = "Choose photos of your paintings"
        panel.prompt = "Open"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.image, .rawImage]
        if panel.runModal() == .OK {
            add(panel.urls)
        }
    }

    /// Adds photos (or every photo inside folders). If the camera saved both RAW and JPG
    /// of the same shot, only the RAW is kept, since it has more detail.
    func add(_ urls: [URL]) {
        var found: [URL] = []
        for url in urls {
            var isFolder: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue {
                let contents = (try? FileManager.default.contentsOfDirectory(
                    at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
                found += contents.filter(ImageProcessor.isSupported)
            } else if ImageProcessor.isSupported(url) {
                found.append(url)
            }
        }

        // Prefer RAW when a RAW + JPG pair exists.
        var byBaseName: [String: URL] = [:]
        for url in found {
            let key = url.deletingPathExtension().path
            if let existing = byBaseName[key], ImageProcessor.isRaw(existing) { continue }
            byBaseName[key] = url
        }

        let alreadyOpen = Set(items.map { $0.url.standardizedFileURL })
        let newItems = byBaseName.values
            .filter { !alreadyOpen.contains($0.standardizedFileURL) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .map { PhotoItem(url: $0, captureDate: ImageProcessor.captureDate(of: $0)) }

        guard !newItems.isEmpty else {
            if found.isEmpty { status = "No photos found there." }
            return
        }
        items += newItems
        if selectedID == nil, let first = newItems.first {
            select(first.id)
        }
    }

    func remove(_ id: PhotoItem.ID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let wasSelected = id == selectedID
        items.remove(at: index)
        if wasSelected {
            selectedID = nil
            photo = nil
            resultImage = nil
            if !items.isEmpty { select(items[min(index, items.count - 1)].id) }
        }
    }

    // MARK: Switching photos

    func select(_ id: PhotoItem.ID?) {
        guard id != selectedID else { return }
        storeCurrentEdit()

        let previousEdit = edit
        selectedID = id
        photo = nil
        originalPhoto = nil
        chartStatus = nil
        chartReadTask?.cancel()
        resultImage = nil
        viewMode = .corners
        errorMessage = nil
        showMissingFields = false
        clearSizeGuessNote()
        straightenBase = nil
        isStraightening = false

        guard let index = selectedIndex else { return }
        edit = items[index].edit ?? previousEdit.carriedOver()
        // With no size yet, one is guessed from the painting's shape once its edges are found.
        loadPhoto(items[index].url)
    }

    func selectNext() {
        guard let index = selectedIndex, index + 1 < items.count else { return }
        select(items[index + 1].id)
    }

    /// The next photo that isn't a checker photo.
    func selectNextPainting() {
        guard let index = selectedIndex else { return }
        if let next = items[(index + 1)...].first(where: { !isChecker($0) }) {
            select(next.id)
        }
    }

    func selectPrevious() {
        guard let index = selectedIndex, index > 0 else { return }
        select(items[index - 1].id)
    }

    private func storeCurrentEdit() {
        if let index = selectedIndex { items[index].edit = edit }
    }

    private func loadPhoto(_ url: URL) {
        let token = UUID()
        loadToken = token
        isLoading = true
        Task {
            do {
                let loaded = try await runInBackground { try ImageProcessor.load(url) }
                guard token == loadToken else { return }
                originalPhoto = loaded
                var shown = loaded
                if let matrix = activeColorFix?.fix.matrix {
                    shown = try await runInBackground { try loaded.applyingColorFix(matrix) }
                }
                guard token == loadToken else { return }
                photo = shown
                if edit.isChecker {
                    if edit.quad == nil { findChart() }
                } else if edit.isPlain {
                    if edit.crop == nil { edit.crop = PlainCrop() }
                } else if edit.quad == nil {
                    let cg = loaded.previewCG
                    let detected = try? await runInBackground { ImageProcessor.detectPainting(in: cg) }
                    guard token == loadToken else { return }
                    applyDetected(detected, photo: loaded)
                } else {
                    guessSizeIfNeeded()
                }
            } catch {
                guard token == loadToken else { return }
                errorMessage = error.localizedDescription
            }
            if token == loadToken { isLoading = false }
        }
    }

    private func applyDetected(_ quad: Quad?, photo: LoadedPhoto) {
        let q = quad ?? .inset
        var updated = edit
        updated.quad = q
        updated.orientation = q.looksLandscape(imageSize: photo.pixelSize) ? .landscape : .portrait
        edit = updated
        status = quad == nil ? "Couldn't find the edges. Drag the corners onto the painting." : nil
        if quad != nil {
            guessSizeIfNeeded()
        } else if edit.sides(presets: settings.presets) == nil, !edit.useCustomSize {
            // The edges weren't found, so the shape can't be trusted. Start from 11x14.
            edit.presetID = settings.presets.first(where: { $0.label == "11x14" })?.id ?? settings.presets.first?.id
        }
    }

    // MARK: Canvas size

    /// When no size is picked (or the picked one was removed in Settings), picks the size
    /// closest to the painting's shape.
    func guessSizeIfNeeded() {
        guard edit.kind == .painting, !edit.useCustomSize, edit.sides(presets: settings.presets) == nil,
              let quad = edit.quad, let pixelSize = photo?.pixelSize,
              let preset = closestPreset(to: quad, imageSize: pixelSize) else { return }
        edit.presetID = preset.id
        let note = "No size was picked, so Easel chose \(preset.label), the closest to the painting's shape. Change it if that's not right."
        status = note
        sizeGuess = (preset.id, note)
    }

    /// Removes the guessed-size note, unless another message has replaced it.
    func clearSizeGuessNote() {
        if let guess = sizeGuess, status == guess.note { status = nil }
        sizeGuess = nil
    }

    private func closestPreset(to quad: Quad, imageSize: CGSize) -> SizePreset? {
        let sides = quad.sideLengths(imageSize: imageSize)
        guard sides.width > 1, sides.height > 1 else { return nil }
        let shape = max(sides.width, sides.height) / min(sides.width, sides.height)
        func mismatch(_ preset: SizePreset) -> Double { abs(log(preset.long / preset.short / shape)) }
        guard let best = settings.presets.min(by: { mismatch($0) < mismatch($1) }) else { return nil }

        // Several sizes can share a shape (8x10 and 16x20). Pick the one used most in the list.
        let sameShape = settings.presets.filter { abs(mismatch($0) - mismatch(best)) < 0.005 }
        var uses: [UUID: Int] = [:]
        for item in items {
            if let id = item.edit?.presetID { uses[id, default: 0] += 1 }
        }
        var pick = sameShape.first ?? best
        for preset in sameShape where uses[preset.id, default: 0] > uses[pick.id, default: 0] {
            pick = preset
        }
        return pick
    }

    /// Why the After view can't show the painting, if something's missing.
    var resultProblem: String? {
        if edit.isPlain { return resultError }
        guard photo != nil, edit.quad != nil, !edit.isChecker else { return nil }
        if edit.sides(presets: settings.presets) == nil {
            return edit.useCustomSize
                ? "Type the custom size in the panel on the right to see the straightened painting."
                : "Pick a canvas size in the panel on the right to see the straightened painting."
        }
        return resultError
    }

    // MARK: Corner tools

    func findEdges() {
        // On a checker photo, the edges that matter are the chart's.
        if edit.isChecker {
            findChart()
            return
        }
        // Plain photos aren't straightened, so there are no edges to find.
        guard !edit.isPlain, let loaded = photo else { return }
        let cg = loaded.previewCG
        let photoID = selectedID
        Task {
            let detected = try? await runInBackground { ImageProcessor.detectPainting(in: cg) }
            guard photoID == selectedID else { return }
            applyDetected(detected, photo: loaded)
        }
    }

    func resetCorners() {
        if edit.isPlain {
            resetCrop()
        } else {
            edit.quad = .inset
        }
    }

    // MARK: Before / After

    func toggleBeforeAfter() {
        viewMode = viewMode == .corners ? .result : .corners
    }

    func renderResult() {
        resultError = nil
        if edit.isPlain {
            renderPlainResult()
            return
        }
        guard let loaded = photo, let quad = edit.quad,
              let aspect = resultAspect(photo: loaded, quad: quad) else {
            resultImage = nil
            return
        }
        let token = UUID()
        resultToken = token
        Task {
            let image = try? await runInBackground {
                try ImageProcessor.previewResult(photo: loaded, quad: quad,
                                                 aspectWidth: aspect.width, aspectHeight: aspect.height)
            }
            if token == resultToken {
                resultImage = image
                if image == nil { resultError = "Couldn't straighten this photo. Try moving the corners." }
            }
        }
    }

    private func renderPlainResult() {
        guard let loaded = photo, let crop = edit.crop else {
            resultImage = nil
            return
        }
        let token = UUID()
        resultToken = token
        Task {
            let image = try? await runInBackground { try ImageProcessor.previewPlain(photo: loaded, crop: crop) }
            if token == resultToken {
                resultImage = image
                if image == nil { resultError = "Couldn't crop this photo. Try making the box bigger." }
            }
        }
    }

    /// The painting's proportions, or the chart's for a checker photo.
    private func resultAspect(photo: LoadedPhoto, quad: Quad) -> (width: Double, height: Double)? {
        guard edit.isChecker else { return edit.aspect(presets: settings.presets) }
        let chart = ColorChart.chart(id: edit.chartID)
        let long = Double(max(chart.columns, chart.rows)), short = Double(min(chart.columns, chart.rows))
        return quad.looksLandscape(imageSize: photo.pixelSize) ? (long, short) : (short, long)
    }

    // MARK: Saving

    /// Title and size must be filled in before saving. Missing ones are pointed out when you press Save.
    var canSave: Bool {
        guard photo != nil, !isSaving else { return false }
        switch edit.kind {
        case .painting: return edit.quad != nil
        case .plain: return edit.crop != nil
        case .checker: return false
        }
    }

    var isTitleMissing: Bool { edit.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    /// Plain photos have no canvas size.
    var isSizeMissing: Bool { edit.kind == .painting && edit.sides(presets: settings.presets) == nil }

    /// "Add a title and pick a canvas size before saving.", or nil when nothing is missing.
    var missingBeforeSave: String? {
        let size = edit.useCustomSize ? "type the custom size" : "pick a canvas size"
        switch (isTitleMissing, isSizeMissing) {
        case (true, true): return "Add a title and \(size) before saving."
        case (true, false): return "Add a title before saving."
        case (false, true): return "Please \(size) before saving."
        case (false, false): return nil
        }
    }

    /// The name the naming style would give this photo (ignoring any typed name).
    var styleFileName: String {
        var untyped = edit
        untyped.customFileName = ""
        return baseName(for: untyped, item: selectedItem)
    }

    var fileNamePreview: (full: String, web: String) {
        let base = baseName(for: edit, item: selectedItem)
        return (base + ".jpg", settings.webBaseName(for: base) + ".jpg")
    }

    /// The file name (no extension) for a photo. Plain photos end in "_photo", numbered if needed.
    func baseName(for edit: PhotoEdit, item: PhotoItem?) -> String {
        edit.isPlain
            ? plainBaseName(for: edit, item: item)
            : settings.fileBaseName(for: edit, originalURL: item?.url)
    }

    var expectedPixelSize: CGSize? {
        if edit.isPlain {
            guard let loaded = photo, let crop = edit.crop else { return nil }
            return crop.outputSize(photoSize: loaded.pixelSize)
        }
        guard let loaded = photo, let quad = edit.quad,
              let aspect = edit.aspect(presets: settings.presets) else { return nil }
        return ImageProcessor.expectedSize(photo: loaded, quad: quad,
                                           aspectWidth: aspect.width, aspectHeight: aspect.height)
    }

    func save() {
        guard canSave else { return }
        if missingBeforeSave != nil {
            // Shows the note above the Save button and marks the missing fields in red.
            showMissingFields = true
            NSSound.beep()
            return
        }
        guard let loaded = photo, let index = selectedIndex else { return }
        enum Job {
            case painting(Quad, (width: Double, height: Double))
            case plain(PlainCrop)
        }
        let job: Job
        if edit.isPlain {
            guard let crop = edit.crop else { return }
            job = .plain(crop)
        } else {
            guard let quad = edit.quad, let aspect = edit.aspect(presets: settings.presets) else { return }
            job = .painting(quad, aspect)
        }

        let fm = FileManager.default
        do {
            try fm.createDirectory(at: settings.fullFolder, withIntermediateDirectories: true)
            try fm.createDirectory(at: settings.webFolder, withIntermediateDirectories: true)
        } catch {
            errorMessage = "Couldn't create the save folder: \(error.localizedDescription)"
            return
        }

        let base = baseName(for: edit, item: items[index])
        let fullURL = settings.fullFolder.appendingPathComponent(base + ".jpg")
        let webURL = settings.webFolder.appendingPathComponent(settings.webBaseName(for: base) + ".jpg")

        let options = ExportOptions(fullQuality: settings.fullQuality,
                                    webLongEdge: settings.webLongEdge,
                                    webQuality: settings.webQuality,
                                    webSharpen: settings.webSharpen)
        // Plain photos only carry the title, date and artist.
        let isPlain = edit.isPlain
        let info = PhotoInfo(title: edit.title, artist: settings.artist(for: edit),
                             month: edit.month, year: edit.year,
                             medium: isPlain ? "" : settings.medium(for: edit),
                             size: isPlain ? "" : edit.sizeLabel(presets: settings.presets),
                             recordID: isPlain ? "" : edit.recordID.trimmingCharacters(in: .whitespacesAndNewlines),
                             dateFields: ImageProcessor.dateFields(for: Date()))
        let itemID = items[index].id
        let savedEdit = edit

        isSaving = true
        errorMessage = nil
        status = "Saving…"
        Task {
            do {
                let size = try await runInBackground {
                    switch job {
                    case .painting(let quad, let aspect):
                        return try ImageProcessor.export(photo: loaded, quad: quad,
                                                         aspectWidth: aspect.width, aspectHeight: aspect.height,
                                                         options: options, info: info,
                                                         fullURL: fullURL, webURL: webURL)
                    case .plain(let crop):
                        return try ImageProcessor.exportPlain(photo: loaded, crop: crop,
                                                              options: options, info: info,
                                                              fullURL: fullURL, webURL: webURL)
                    }
                }
                if let i = items.firstIndex(where: { $0.id == itemID }) {
                    items[i].savedFullURL = fullURL
                    items[i].savedWebURL = webURL
                    items[i].savedEdit = savedEdit
                }
                status = "Saved \(fullURL.lastPathComponent) (\(Int(size.width)) × \(Int(size.height)) px) and the web version."
                isSaving = false
                // Show the After view
                if selectedID == itemID {
                    viewMode = .result
                }
            } catch {
                errorMessage = error.localizedDescription
                status = nil
                isSaving = false
            }
        }
    }

    /// True when this photo's JPGs are saved in the current folder and nothing has been changed since.
    var isCurrentPhotoSaved: Bool {
        guard let item = selectedItem, let savedEdit = item.savedEdit,
              let fullURL = item.savedFullURL else { return false }
        return savedEdit == edit
            && !savedInAnotherFolder
            && FileManager.default.fileExists(atPath: fullURL.path)
    }

    /// True when this photo was saved, but to a different folder than the one picked now.
    var savedInAnotherFolder: Bool {
        guard let fullURL = selectedItem?.savedFullURL else { return false }
        return fullURL.deletingLastPathComponent().standardizedFileURL.path
            != settings.fullFolder.standardizedFileURL.path
    }

    /// True when this photo was saved before but has been changed since.
    var hasChangesSinceSave: Bool {
        selectedItem?.savedEdit != nil && !isCurrentPhotoSaved
    }

    /// Shows this photo's saved JPGs in Finder, or the save folder if it hasn't been saved.
    func revealSavedFiles() {
        let files = [selectedItem?.savedFullURL, selectedItem?.savedWebURL]
            .compactMap { $0 }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        if files.isEmpty {
            revealOutputFolder()
        } else {
            NSWorkspace.shared.activateFileViewerSelecting(files)
        }
    }

    func revealOutputFolder() {
        let folder = settings.outputFolder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }
}
