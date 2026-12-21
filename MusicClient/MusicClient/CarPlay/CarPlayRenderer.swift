import CarPlay
import UIKit

/// Turns `CarPlayListModel`s into CarPlay templates and keeps them in sync with
/// the fewest changes.
///
/// CarPlay quirk: a row's playing indicator only draws when the row is
/// installed, so changing `isPlaying` (or the text) on an existing item has no
/// visible effect. Such rows get a fresh `CPListItem` and the template's
/// sections are replaced, reusing the existing items for every unchanged row.
/// Accessory and artwork changes are applied to the existing item in place.
@MainActor
final class CarPlayRenderer {
    typealias SelectionHandler = @MainActor (CarPlayRow, @escaping () -> Void) -> Void

    private struct Rendered {
        var model: CarPlayListModel
        var items: [String: CPListItem]
    }

    private let artworkLoader: ArtworkLoader
    private var rendered: [ObjectIdentifier: Rendered] = [:]
    private var placeholders: [String: UIImage] = [:]

    init(artworkLoader: ArtworkLoader) {
        self.artworkLoader = artworkLoader
    }

    func makeTemplate(_ model: CarPlayListModel, onSelect: @escaping SelectionHandler) -> CPListTemplate {
        var items: [String: CPListItem] = [:]
        let sections = makeSections(model, reusing: [:], newItems: &items, onSelect: onSelect)
        let template = CPListTemplate(title: model.title, sections: sections)
        rendered[ObjectIdentifier(template)] = Rendered(model: model, items: items)
        return template
    }

    /// Updates `template` to show `model`. When `allowReplacingSections` is
    /// false, only in-place changes are applied, and the method returns false
    /// if sections still need replacing (call again later).
    @discardableResult
    func update(_ template: CPListTemplate, to model: CarPlayListModel, allowReplacingSections: Bool = true,
                onSelect: @escaping SelectionHandler) -> Bool {
        guard var state = rendered[ObjectIdentifier(template)] else { return false }
        guard state.model != model else { return true }

        let oldRows = Dictionary(state.model.sections.flatMap(\.rows).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var needsReplacing = state.model.structure != model.structure || state.model.title != model.title
        var reusable: [String: CPListItem] = [:]

        for row in model.sections.flatMap(\.rows) {
            guard let old = oldRows[row.id], let item = state.items[row.id] else {
                needsReplacing = true
                continue
            }
            if old == row {
                reusable[row.id] = item
            } else if row.differsOnlyInPlace(from: old) {
                applyInPlace(row, from: old, to: item)
                reusable[row.id] = item
            } else {
                needsReplacing = true
            }
        }

        if !needsReplacing {
            state.model = model
            rendered[ObjectIdentifier(template)] = state
            return true
        }
        guard allowReplacingSections else {
            // Keep what was applied in place, and record it, so the remaining
            // changes are applied when replacing sections is allowed again.
            let newRows = Dictionary(model.sections.flatMap(\.rows).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for sectionIndex in state.model.sections.indices {
                for rowIndex in state.model.sections[sectionIndex].rows.indices {
                    let current = state.model.sections[sectionIndex].rows[rowIndex]
                    if let new = newRows[current.id], new != current, new.differsOnlyInPlace(from: current) {
                        state.model.sections[sectionIndex].rows[rowIndex] = new
                    }
                }
            }
            rendered[ObjectIdentifier(template)] = state
            return false
        }

        var items: [String: CPListItem] = [:]
        let sections = makeSections(model, reusing: reusable, newItems: &items, onSelect: onSelect)
        template.updateSections(sections)
        rendered[ObjectIdentifier(template)] = Rendered(model: model, items: items)
        return true
    }

    func model(of template: CPListTemplate) -> CarPlayListModel? {
        rendered[ObjectIdentifier(template)]?.model
    }

    func forget(_ template: CPTemplate) {
        rendered[ObjectIdentifier(template)] = nil
    }

    func forgetAll() {
        rendered.removeAll()
    }

    // MARK: - Building

    private func makeSections(_ model: CarPlayListModel, reusing reusable: [String: CPListItem],
                              newItems: inout [String: CPListItem], onSelect: @escaping SelectionHandler) -> [CPListSection] {
        model.sections.map { section in
            let items = section.rows.map { row -> CPListItem in
                let item = reusable[row.id] ?? makeItem(row, onSelect: onSelect)
                newItems[row.id] = item
                return item
            }
            return CPListSection(items: items, header: section.header, sectionIndexTitle: section.indexTitle)
        }
    }

    private func makeItem(_ row: CarPlayRow, onSelect: @escaping SelectionHandler) -> CPListItem {
        let item = CPListItem(text: row.title, detailText: row.detail)
        setAccessory(row.accessory, on: item)
        setImage(for: row, on: item)
        if row.kind != .message {
            item.handler = { _, completion in
                MainActor.assumeIsolated {
                    onSelect(row, completion)
                }
            }
        }
        // Set the indicator last: accessory and artwork updates reload the
        // item, and the system reads the indicator placement when it's turned
        // on.
        switch row.indicator {
        case .none: break
        case .leading: item.playingIndicatorLocation = .leading
        case .trailing: item.playingIndicatorLocation = .trailing
        }
        setPlaying(row.isPlaying, on: item)
        return item
    }

    private func setPlaying(_ isPlaying: Bool, on item: CPListItem) {
        if #available(iOS 26.4, *) {
            // CarPlay derives a row's playing indicator from its playback
            // configuration; the legacy `isPlaying` flag no longer suffices.
            // The playing state is exposed only through a pause action, which
            // also draws CarPlay's subtitle pause glyph. Public API cannot
            // separate them, so the glyph stays to keep the native indicator.
            item.playbackConfiguration = isPlaying
                ? CPPlaybackConfiguration(preferredPresentation: .none, playbackAction: .pause,
                                          elapsedTime: .zero, duration: .zero)
                : nil
        }
        item.isPlaying = isPlaying
    }

    private func applyInPlace(_ row: CarPlayRow, from old: CarPlayRow, to item: CPListItem) {
        if row.accessory != old.accessory {
            setAccessory(row.accessory, on: item)
        }
        if row.artworkAlbumID != old.artworkAlbumID || row.placeholderSymbol != old.placeholderSymbol {
            setImage(for: row, on: item)
        }
    }

    private func setAccessory(_ accessory: CarPlayRow.Accessory, on item: CPListItem) {
        item.setAccessoryImage(nil)
        switch accessory {
        case .none: item.accessoryType = .none
        case .cloud: item.accessoryType = .cloud
        case .disclosure: item.accessoryType = .disclosureIndicator
        }
    }

    /// Artwork from memory immediately, otherwise a placeholder until it loads
    /// (decoding happens off the main thread).
    private func setImage(for row: CarPlayRow, on item: CPListItem) {
        if let symbol = row.placeholderSymbol {
            item.setImage(placeholder(symbol))
            return
        }
        guard let albumID = row.artworkAlbumID else { return }
        if let image = artworkLoader.cachedImage(for: albumID) {
            item.setImage(image)
            return
        }
        item.setImage(placeholder("music.note"))
        Task { [artworkLoader] in
            if let image = await artworkLoader.image(for: albumID) {
                item.setImage(image)
            }
        }
    }

    private func placeholder(_ symbol: String) -> UIImage {
        if let image = placeholders[symbol] { return image }
        let size = CGSize(width: 60, height: 60)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            let colors = [UIColor.systemGray.cgColor, UIColor.systemGray2.cgColor]
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1]) {
                context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            }
            let iconSize: CGFloat = 30
            let iconRect = CGRect(x: (size.width - iconSize) / 2, y: (size.height - iconSize) / 2, width: iconSize, height: iconSize)
            UIImage(systemName: symbol)?.withTintColor(.white, renderingMode: .alwaysOriginal).draw(in: iconRect)
        }
        placeholders[symbol] = image
        return image
    }
}
