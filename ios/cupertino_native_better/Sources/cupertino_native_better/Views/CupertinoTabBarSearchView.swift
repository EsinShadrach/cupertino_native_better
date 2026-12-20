import Flutter
import UIKit

/// A plain container view that reports every layout pass.
///
/// Needed because the search orb's frame is only knowable after UIKit has
/// laid the bar out, and there is no public notification for that.
class CNLayoutNotifyingView: UIView {
    var onLayout: (() -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}

/// A tab bar that reports every layout pass of its own.
///
/// On iOS 26 the search orb is laid out inside the bar's own pass, after
/// the container's, so a rotation or the bar sliding back can move the orb
/// without the container laying out again.
class CNLayoutNotifyingTabBar: UITabBar {
    var onLayout: (() -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}

/// iOS 26+ native tab bar with search support.
/// Uses UITabBar with UITabBarSystemItem.search for native liquid glass morphing effect.
@available(iOS 26.0, *)
class CupertinoTabBarSearchPlatformView: NSObject, FlutterPlatformView, UITabBarDelegate {
    /// Vertical room reserved above the bar for the Liquid Glass selection
    /// pill (and the floating search orb), both of which draw past the
    /// UITabBar's top edge. The bar is pinned this far below
    /// `container.topAnchor` and `getIntrinsicSize` reports
    /// `barHeight + pillTopRoom`, so Flutter's `ClipRect`/`SizedBox` wrapper
    /// leaves room for the overflow instead of cropping it.
    ///
    /// Must stay in sync with the identical constant in
    /// `CupertinoTabBarPlatformView` — otherwise adding a `searchItem`
    /// shifts the whole bar up by this amount relative to the non-search
    /// bar, since the two views would report different intrinsic heights.
    private static let pillTopRoom: CGFloat = 14.0

    /// UITabBar's nominal icon edge, used to grow the reported height when
    /// larger custom icons are supplied. Mirrors `CupertinoTabBarPlatformView`.
    private static let defaultIconSize: CGFloat = 25.0

    private let channel: FlutterMethodChannel
    private let container: CNLayoutNotifyingView
    private var tabBar: UITabBar?

    /// When true, Dart is drawing its own Flutter widget over the search orb,
    /// and the orb is a plain button rather than a search affordance. Its
    /// frame is reported back on every layout pass.
    private var searchOverlay: Bool = false

    /// Whether the overlay's orb is our own view beside the bar ([orb])
    /// rather than the `.search` system item. On iOS 27 a bare `UITabBar`
    /// (no `UITabBarController`) lays the system item out as one more tab
    /// inside its pill, which takes the selection when tapped, so the orb
    /// has to be ours. iOS 26 sets the system item apart as its own orb,
    /// and ours went wrong there (no glass, the mark drawn inside the bar's
    /// pill on 26.6.1), so iOS 26 keeps the system item.
    private var detachedOrb: Bool {
        guard searchOverlay else { return false }
        if #available(iOS 27.0, *) { return true }
        return false
    }

    /// The detached orb, in [detachedOrb] mode only.
    private var orb: UIVisualEffectView?

    /// The bar's trailing constraint. In [detachedOrb] mode it gives up
    /// the orb's width plus [orbGap], so the bar's pill ends where the orb
    /// begins and the orb takes the bar's own edge margin on its far side.
    private var barTrailing: NSLayoutConstraint?

    /// The space between the bar's pill and the detached orb.
    private static let orbGap: CGFloat = 8

    /// Last frame reported to Dart, to avoid spamming the channel on every
    /// layout pass when nothing moved.
    private var lastReportedSearchFrame: CGRect = .null

    // State
    private var currentLabels: [String] = []
    private var currentSymbols: [String] = []
    private var currentActiveSymbols: [String] = []
    private var currentBadges: [String] = []
    private var currentBadgeCounts: [Int?] = []

    // Custom icon sources, in resolution priority order:
    // imageAssetData > imageAssetPaths > customIconBytes > SF Symbol.
    // Kept identical to `CupertinoTabBarPlatformView.buildItems` so a
    // `CNTabBarItem` renders the same with or without a `searchItem`.
    private var currentCustomIconBytes: [Data?] = []
    private var currentActiveCustomIconBytes: [Data?] = []
    private var currentImageAssetPaths: [String] = []
    private var currentActiveImageAssetPaths: [String] = []
    private var currentImageAssetData: [Data?] = []
    private var currentActiveImageAssetData: [Data?] = []
    private var currentImageAssetFormats: [String] = []
    private var currentActiveImageAssetFormats: [String] = []
    private var currentIconSizes: [NSNumber?] = []
    private var iconScale: CGFloat = UIScreen.main.scale

    private var labelFontFamily: String? = nil
    private var labelFontSize: CGFloat = 0 // 0 means system default (~10pt)

    private var selectedIndex: Int = 0
    private var tintColor: UIColor?
    private var unselectedTintColor: UIColor?
    private var searchPlaceholder: String = "Search"
    private var searchLabel: String = "Search"

    // Search tab is always the last item
    private var searchItemIndex: Int = -1

    init(frame: CGRect, viewId: Int64, args: Any?, messenger: FlutterBinaryMessenger) {
        self.channel = FlutterMethodChannel(name: "CupertinoNativeTabBar_\(viewId)", binaryMessenger: messenger)
        self.container = CNLayoutNotifyingView(frame: frame)

        super.init()

        // Parse creation params
        if let dict = args as? [String: Any] {
            parseItemParams(dict)
            if let v = dict["selectedIndex"] as? NSNumber {
                selectedIndex = v.intValue
            }
            if let v = dict["isDark"] as? NSNumber {
                container.overrideUserInterfaceStyle = v.boolValue ? .dark : .light
            }
            if let style = dict["style"] as? [String: Any] {
                if let n = style["tint"] as? NSNumber {
                    tintColor = ImageUtils.colorFromARGB(n.intValue)
                }
                if let n = style["unselectedTint"] as? NSNumber {
                    unselectedTintColor = ImageUtils.colorFromARGB(n.intValue)
                }
            }
            if let ff = dict["labelFontFamily"] as? String, !ff.isEmpty { labelFontFamily = ff }
            if let fs = dict["labelFontSize"] as? NSNumber, fs.doubleValue > 0 {
                labelFontSize = CGFloat(truncating: fs)
            }
            searchPlaceholder = (dict["searchPlaceholder"] as? String) ?? "Search"
            searchLabel = (dict["searchLabel"] as? String) ?? "Search"
            searchOverlay = (dict["searchOverlay"] as? NSNumber)?.boolValue ?? false
        }

        container.backgroundColor = .clear
        container.isOpaque = false
        // This view is iOS 26+ only and uses the Liquid Glass tab bar where
        // the search button renders as a floating glass orb that extends
        // slightly above the UITabBar's bounds. Clipping the container or
        // bar (the Issue #2 containment pattern) crops the orb's top edge.
        // The shadow concerns Issue #2 addressed only apply to legacy
        // UITabBar appearance — iOS 26 Liquid Glass already has the
        // top-edge hairline disabled via `bar.shadowImage = UIImage()` and
        // `bar.layer.shadowOpacity = 0` below, so leaving clipsToBounds
        // false is safe here.
        container.clipsToBounds = false
        container.layer.shadowOpacity = 0
        container.layer.backgroundColor = UIColor.clear.cgColor

        setupUI()
        setupMethodChannel()

        container.onLayout = { [weak self] in
            self?.layoutOrb()
            self?.reportSearchItemFrameIfNeeded()
        }
    }

    // MARK: - Param parsing

    /// Reads every item-describing key out of a creation-params / `setItems`
    /// dictionary. Shared by `init` and the `setItems` channel handler so the
    /// two can't drift apart (the original only read labels/symbols in both,
    /// silently dropping custom icons and image assets).
    private func parseItemParams(_ dict: [String: Any]) {
        currentLabels = (dict["labels"] as? [String]) ?? []
        currentSymbols = (dict["sfSymbols"] as? [String]) ?? []
        currentActiveSymbols = (dict["activeSfSymbols"] as? [String]) ?? []

        // Dart sends `badges` as pre-formatted strings; `badgeCounts` is
        // accepted too for callers that send raw counts.
        currentBadges = (dict["badges"] as? [String]) ?? []
        if let badgeData = dict["badgeCounts"] as? [NSNumber?] {
            currentBadgeCounts = badgeData.map { $0?.intValue }
        }

        if let bytesArray = dict["customIconBytes"] as? [FlutterStandardTypedData?] {
            currentCustomIconBytes = bytesArray.map { $0?.data }
        }
        if let bytesArray = dict["activeCustomIconBytes"] as? [FlutterStandardTypedData?] {
            currentActiveCustomIconBytes = bytesArray.map { $0?.data }
        }
        currentImageAssetPaths = (dict["imageAssetPaths"] as? [String]) ?? []
        currentActiveImageAssetPaths = (dict["activeImageAssetPaths"] as? [String]) ?? []
        if let bytesArray = dict["imageAssetData"] as? [FlutterStandardTypedData?] {
            currentImageAssetData = bytesArray.map { $0?.data }
        }
        if let bytesArray = dict["activeImageAssetData"] as? [FlutterStandardTypedData?] {
            currentActiveImageAssetData = bytesArray.map { $0?.data }
        }
        currentImageAssetFormats = (dict["imageAssetFormats"] as? [String]) ?? []
        currentActiveImageAssetFormats = (dict["activeImageAssetFormats"] as? [String]) ?? []
        currentIconSizes = (dict["sfSymbolSizes"] as? [NSNumber?]) ?? []
        if let scale = dict["iconScale"] as? NSNumber {
            iconScale = CGFloat(truncating: scale)
        }

        // SVG assets have to be rasterized before first use or the tab bar
        // lays out with nil images.
        let allAssetPaths = Set(currentImageAssetPaths + currentActiveImageAssetPaths)
            .filter { !$0.isEmpty }
        if !allAssetPaths.isEmpty {
            SVGImageLoader.shared.preloadAssetsFromPaths(Array(allAssetPaths))
        }
    }

    private func setupUI() {
        // Create native UITabBar - gets liquid glass morphing effect on iOS 26+
        let bar = CNLayoutNotifyingTabBar(frame: .zero)
        bar.onLayout = { [weak self] in
            self?.layoutOrb()
            self?.reportSearchItemFrameIfNeeded()
        }
        tabBar = bar
        bar.delegate = self
        bar.translatesAutoresizingMaskIntoConstraints = false

        // iOS 26+ - use direct properties for liquid glass effect
        // Skip UITabBarAppearance as it interferes with iOS 26 styling
        bar.isTranslucent = true
        bar.backgroundImage = UIImage()
        bar.shadowImage = UIImage()
        bar.backgroundColor = .clear
        // Don't clip — the Liquid Glass search orb extends above the bar's
        // bounds and needs the overflow to render its top edge correctly.
        // Top-edge shadow hairline is already suppressed by shadowImage
        // above and layer.shadowOpacity below.
        bar.clipsToBounds = false
        bar.layer.shadowOpacity = 0

        // Set tint colors
        if let tint = tintColor {
            bar.tintColor = tint
        }
        if let unselTint = unselectedTintColor {
            bar.unselectedItemTintColor = unselTint
        }

        // Build tab items including search
        bar.items = buildTabItems()

        // Set selected item (not the search item)
        if let items = bar.items, selectedIndex >= 0, selectedIndex < items.count {
            if selectedIndex != searchItemIndex {
                bar.selectedItem = items[selectedIndex]
            } else if items.count > 1 {
                bar.selectedItem = items[0]
                selectedIndex = 0
            }
        }

        container.addSubview(bar)

        // Pin the bar `pillTopRoom` below the container's top edge — see the
        // constant's doc comment. `getIntrinsicSize` adds the same amount so
        // the bar lands in exactly the same place as the non-search bar.
        let trailing = bar.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        barTrailing = trailing
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            trailing,
            bar.topAnchor.constraint(equalTo: container.topAnchor, constant: Self.pillTopRoom),
            bar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        if detachedOrb { setupOrb() }
    }

    // MARK: - Detached orb (detachedOrb)

    /// A Liquid Glass circle beside the bar, sized and placed by [layoutOrb].
    /// Interactive glass gives it the system's press response; the tap goes
    /// to Dart as `searchActiveChanged`, as the search item's did.
    private func setupOrb() {
        let glass = UIGlassEffect()
        glass.isInteractive = true
        let view = UIVisualEffectView(effect: glass)
        view.cornerConfiguration = .capsule()
        view.isAccessibilityElement = true
        view.accessibilityTraits = .button
        view.accessibilityLabel = searchLabel
        view.addGestureRecognizer(
            UITapGestureRecognizer(target: self, action: #selector(orbTapped))
        )
        container.addSubview(view)
        orb = view
    }

    @objc private func orbTapped() {
        channel.invokeMethod("searchActiveChanged", arguments: ["isActive": true])
    }

    /// The bar's floating pill, in the container's space: the widest of the
    /// bar's own subviews that is inset from its edges (the full-width
    /// background views aren't). Nil before the first layout. No share of
    /// the bar's width is required: in landscape the pill is only about 40%
    /// of it, and asking for half left the orb at its portrait spot, over
    /// the second tab.
    private func barPillFrame() -> CGRect? {
        guard let bar = tabBar, bar.bounds.width > 0 else { return nil }
        let pill = bar.subviews
            .filter {
                !$0.isHidden && $0.frame.height >= 30
                    && $0.frame.minX > 0.5 && $0.frame.width < bar.bounds.width - 1
                    && $0.frame.width > $0.frame.height
            }
            .max { $0.frame.width < $1.frame.width }
        guard let pill else { return nil }
        return container.convert(pill.bounds, from: pill)
    }

    /// Sizes the orb to the pill's height, sets it [orbGap] past the pill's
    /// end, and makes the bar give up that much width. The pill's height
    /// doesn't depend on its width, so this settles on the second pass.
    private func layoutOrb() {
        guard let orb, let trailing = barTrailing, let pill = barPillFrame() else { return }
        let side = pill.height
        let reserve = -(side + Self.orbGap)
        if abs(trailing.constant - reserve) > 0.5 {
            trailing.constant = reserve
            container.setNeedsLayout()
            return
        }
        let frame = CGRect(x: pill.maxX + Self.orbGap, y: pill.minY, width: side, height: side)
        if orb.frame != frame { orb.frame = frame }
    }

    // MARK: - Item building

    /// Resolves the icon for item `i`, honouring the same source priority as
    /// the non-search bar: image asset data > image asset path > rendered
    /// custom icon bytes > SF Symbol.
    private func resolveImage(
        at i: Int,
        assetData: [Data?],
        assetPaths: [String],
        assetFormats: [String],
        customBytes: [Data?],
        symbols: [String],
        size: CGSize?
    ) -> UIImage? {
        if i < assetData.count, let data = assetData[i] {
            return ImageUtils.createImageFromData(
                data,
                format: (i < assetFormats.count) ? assetFormats[i] : nil,
                size: size,
                scale: iconScale
            )
        }
        if i < assetPaths.count, !assetPaths[i].isEmpty {
            return ImageUtils.loadFlutterAsset(assetPaths[i], size: size)
        }
        if i < customBytes.count, let data = customBytes[i] {
            // Template mode so bar.tintColor / unselectedItemTintColor drive
            // the colour, matching the non-search bar.
            return UIImage(data: data, scale: iconScale)?.withRenderingMode(.alwaysTemplate)
        }
        if i < symbols.count, !symbols[i].isEmpty {
            // Template mode so tintColor applies, as before.
            if let sizeNum = (i < currentIconSizes.count) ? currentIconSizes[i] : nil,
               sizeNum.doubleValue > 0 {
                let config = UIImage.SymbolConfiguration(pointSize: CGFloat(sizeNum.doubleValue))
                return UIImage(systemName: symbols[i], withConfiguration: config)?
                    .withRenderingMode(.alwaysTemplate)
            }
            return UIImage(systemName: symbols[i])?.withRenderingMode(.alwaysTemplate)
        }
        return nil
    }

    private func buildTabItems() -> [UITabBarItem] {
        // Items are about to be replaced, so the orb's frame has to be
        // re-reported even if it lands in the same place.
        lastReportedSearchFrame = .null

        var items: [UITabBarItem] = []
        let count = max(currentLabels.count, currentSymbols.count)

        for i in 0..<count {
            let title = i < currentLabels.count && !currentLabels[i].isEmpty ? currentLabels[i] : nil

            let imgSize: CGSize? = (i < currentIconSizes.count)
                ? currentIconSizes[i].flatMap {
                    $0.doubleValue > 0
                        ? CGSize(width: $0.doubleValue, height: $0.doubleValue)
                        : nil
                }
                : nil

            var image = resolveImage(
                at: i,
                assetData: currentImageAssetData,
                assetPaths: currentImageAssetPaths,
                assetFormats: currentImageAssetFormats,
                customBytes: currentCustomIconBytes,
                symbols: currentSymbols,
                size: imgSize
            )

            let selectedImage = resolveImage(
                at: i,
                assetData: currentActiveImageAssetData,
                assetPaths: currentActiveImageAssetPaths,
                assetFormats: currentActiveImageAssetFormats,
                customBytes: currentActiveCustomIconBytes,
                symbols: currentActiveSymbols,
                size: imgSize
            ) ?? image

            // iOS 26+: an explicit unselected tint has to be baked into the
            // unselected image, since `unselectedItemTintColor` alone doesn't
            // reliably apply under Liquid Glass. Restricted to template
            // images (SF Symbols and rendered custom icons) — a colored
            // image asset keeps its own colors, same as the non-search bar.
            if let unselTint = unselectedTintColor,
               let base = image,
               base.renderingMode == .alwaysTemplate {
                image = base.withTintColor(unselTint, renderingMode: .alwaysOriginal)
            }

            let item = UITabBarItem(title: title, image: image, selectedImage: selectedImage)
            item.tag = i

            // Badge: prefer the pre-formatted string Dart sends, fall back to
            // a raw count.
            if i < currentBadges.count, !currentBadges[i].isEmpty {
                item.badgeValue = currentBadges[i]
            } else if i < currentBadgeCounts.count, let count = currentBadgeCounts[i], count > 0 {
                item.badgeValue = count > 99 ? "99+" : String(count)
            } else {
                item.badgeValue = nil
            }

            applyLabelFont(to: item)

            // Push the title down when the icon is taller than stock, so the
            // two don't overlap. Mirrors the non-search bar.
            if let sizeNum = (i < currentIconSizes.count) ? currentIconSizes[i] : nil,
               sizeNum.doubleValue > Double(Self.defaultIconSize) {
                let offset = CGFloat(sizeNum.doubleValue) - Self.defaultIconSize
                item.titlePositionAdjustment = UIOffset(horizontal: 0, vertical: offset)
            }

            items.append(item)
        }

        // On iOS 27 the overlay's orb is our own view beside the bar, not
        // an item in it (see `detachedOrb`).
        if detachedOrb {
            searchItemIndex = -1
            return items
        }

        // Add search tab using UITabBarSystemItem.search for native iOS 26 liquid glass styling
        let searchItem = UITabBarItem(tabBarSystemItem: .search, tag: 9999)
        if searchOverlay {
            // Dart paints a Flutter widget over this orb, so blank the
            // magnifying glass and the label. Using a transparent image of the
            // usual icon size (rather than nil) keeps UIKit sizing the orb
            // exactly as it would with a real icon — nil collapses it.
            searchItem.image = Self.transparentImage(side: Self.defaultIconSize)
            searchItem.selectedImage = searchItem.image
            searchItem.title = nil
        } else if !searchLabel.isEmpty {
            searchItem.title = searchLabel
            applyLabelFont(to: searchItem)
        }
        items.append(searchItem)
        searchItemIndex = items.count - 1

        return items
    }

    /// A fully transparent square image, used to reserve the orb's icon slot
    /// without drawing anything into it.
    private static func transparentImage(side: CGFloat) -> UIImage {
        let size = CGSize(width: side, height: side)
        return UIGraphicsImageRenderer(size: size).image { _ in }
            .withRenderingMode(.alwaysOriginal)
    }

    /// Locates the search orb and reports its frame (in the container's
    /// coordinate space) to Dart, so a Flutter widget can be positioned
    /// exactly over it.
    ///
    /// The detached orb is ours, so its frame is simply read. Otherwise the
    /// orb is found by scanning the bar's subviews rather than through any
    /// API — UIKit exposes no public handle on a tab bar item's view. We
    /// take the trailing-most subview that looks like an item button:
    /// non-empty, and clearly narrower than the bar itself (which filters out
    /// full-width background and separator views).
    private func currentSearchItemFrame() -> CGRect? {
        if let orb {
            return orb.frame.isEmpty ? nil : orb.frame
        }
        guard let bar = tabBar, bar.bounds.width > 0 else { return nil }

        // On iOS 26 the orb is its own glass circle (62pt on a 16 Pro Max,
        // seen 2026-12-20), and the bar lays it out in its own pass, where it
        // passes through small and empty frames on the way. Reporting one of
        // those drew the overlay squeezed into the orb's corner. So take only
        // the trailing-most roughly square view at least 44pt on a side: the
        // pill's items are wider than they are tall, and icons are smaller.
        if let orbFrame = trailingSquareFrame(in: bar) {
            return orbFrame
        }

        let candidates = bar.subviews.filter { view in
            view.frame.width > 0
                && view.frame.height > 0
                && view.frame.width < bar.bounds.width * 0.9
                && !view.isHidden
        }
        guard let orb = candidates.max(by: { $0.frame.minX < $1.frame.minX }) else { return nil }

        let frameInContainer = container.convert(orb.bounds, from: orb)
        return frameInContainer.isEmpty ? nil : frameInContainer
    }

    /// The trailing-most visible, roughly square view under [root] that is
    /// at least 44pt on a side, in the container's space; of those ending
    /// at the same edge, the largest (the orb, not something inside it).
    private func trailingSquareFrame(in root: UIView) -> CGRect? {
        var best: CGRect?
        func visit(_ view: UIView) {
            for sub in view.subviews where !sub.isHidden && sub.alpha > 0.01 {
                let f = container.convert(sub.bounds, from: sub)
                if f.height >= 44, f.width >= 44,
                   abs(f.width - f.height) <= f.height * 0.25 {
                    if let b = best {
                        if f.maxX > b.maxX + 0.5
                            || (abs(f.maxX - b.maxX) <= 0.5 && f.height > b.height) {
                            best = f
                        }
                    } else {
                        best = f
                    }
                }
                visit(sub)
            }
        }
        visit(root)
        return best
    }


    private static func framePayload(_ rect: CGRect) -> [String: Double] {
        return [
            "x": Double(rect.minX),
            "y": Double(rect.minY),
            "width": Double(rect.width),
            "height": Double(rect.height),
        ]
    }

    private func reportSearchItemFrameIfNeeded() {
        guard searchOverlay, let frameInContainer = currentSearchItemFrame() else { return }

        // Only chatter when it actually moved — layoutSubviews fires often.
        if !lastReportedSearchFrame.isNull,
           abs(frameInContainer.minX - lastReportedSearchFrame.minX) < 0.5,
           abs(frameInContainer.minY - lastReportedSearchFrame.minY) < 0.5,
           abs(frameInContainer.width - lastReportedSearchFrame.width) < 0.5,
           abs(frameInContainer.height - lastReportedSearchFrame.height) < 0.5 {
            return
        }
        lastReportedSearchFrame = frameInContainer

        channel.invokeMethod("searchItemFrameChanged", arguments: Self.framePayload(frameInContainer))
    }

    /// Applies `labelFontFamily`/`labelFontSize` to a single item.
    ///
    /// Deliberately per-item rather than via `UITabBarAppearance`: this view
    /// avoids setting an appearance at all because that overrides the iOS 26
    /// Liquid Glass background, and item-level title attributes only take
    /// effect precisely because no appearance is installed here.
    private func applyLabelFont(to item: UITabBarItem) {
        guard let fontFamily = labelFontFamily, !fontFamily.isEmpty else { return }
        let size = labelFontSize > 0 ? labelFontSize : 10.0
        let font = UIFont(name: fontFamily, size: size) ?? UIFont.systemFont(ofSize: size)
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        item.setTitleTextAttributes(attrs, for: .normal)
        item.setTitleTextAttributes(attrs, for: .selected)
    }

    private func setupMethodChannel() {
        channel.setMethodCallHandler { [weak self] call, result in
            guard let self = self else { result(nil); return }

            switch call.method {
            case "getIntrinsicSize":
                if let bar = self.tabBar {
                    let size = bar.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
                    // Grow for oversized icons, then add the pill/orb headroom
                    // the layout constraints reserve above the bar. Without
                    // this the reported height is `pillTopRoom` short and the
                    // bar renders that much higher than the non-search bar.
                    let maxIconSize = self.currentIconSizes
                        .compactMap { $0.map { CGFloat(truncating: $0) } }
                        .max() ?? Self.defaultIconSize
                    let extraHeight = max(0, maxIconSize - Self.defaultIconSize)
                    let dynamicHeight = size.height + extraHeight + Self.pillTopRoom
                    result(["width": Double(self.container.bounds.width), "height": Double(dynamicHeight)])
                } else {
                    result(["width": Double(self.container.bounds.width), "height": 50.0])
                }

            case "getSearchItemFrame":
                // Pull counterpart to the `searchItemFrameChanged` push. The
                // push can fire during the first layout pass, which may land
                // before Dart has attached its method-call handler — that
                // message is simply dropped, and the dedupe below would then
                // suppress every resend because the frame never changes. Dart
                // calls this on creation so it always gets an initial value.
                if let rect = self.currentSearchItemFrame() {
                    self.lastReportedSearchFrame = rect
                    result(Self.framePayload(rect))
                } else {
                    result(nil)
                }

            case "setSelectedIndex":
                if let args = call.arguments as? [String: Any],
                   let idx = (args["index"] as? NSNumber)?.intValue,
                   let bar = self.tabBar,
                   let items = bar.items,
                   idx >= 0, idx < items.count {
                    if idx != self.searchItemIndex {
                        bar.selectedItem = items[idx]
                        self.selectedIndex = idx
                    }
                    result(nil)
                } else {
                    result(FlutterError(code: "bad_args", message: "Missing or invalid index", details: nil))
                }

            case "activateSearch":
                // Notify Flutter to show search UI
                self.channel.invokeMethod("searchActiveChanged", arguments: ["isActive": true])
                result(nil)

            case "deactivateSearch":
                // Restore previous selection
                if let bar = self.tabBar,
                   let items = bar.items,
                   self.selectedIndex >= 0,
                   self.selectedIndex < items.count,
                   self.selectedIndex != self.searchItemIndex {
                    bar.selectedItem = items[self.selectedIndex]
                }
                self.channel.invokeMethod("searchActiveChanged", arguments: ["isActive": false])
                result(nil)

            case "setSearchText":
                // Search text is handled by Flutter
                result(nil)

            case "setBrightness":
                if let args = call.arguments as? [String: Any],
                   let isDark = (args["isDark"] as? NSNumber)?.boolValue {
                    self.container.overrideUserInterfaceStyle = isDark ? .dark : .light
                    result(nil)
                } else {
                    result(FlutterError(code: "bad_args", message: "Missing isDark", details: nil))
                }

            case "setStyle":
                if let args = call.arguments as? [String: Any] {
                    if let n = args["tint"] as? NSNumber {
                        let color = ImageUtils.colorFromARGB(n.intValue)
                        self.tabBar?.tintColor = color
                        self.tintColor = color
                    }
                    if let n = args["unselectedTint"] as? NSNumber {
                        let color = ImageUtils.colorFromARGB(n.intValue)
                        self.tabBar?.unselectedItemTintColor = color
                        self.unselectedTintColor = color
                        // Rebuild items with new unselected color
                        self.rebuildItemsWithCurrentColors()
                    }
                    result(nil)
                } else {
                    result(FlutterError(code: "bad_args", message: "Missing style", details: nil))
                }

            case "setItems":
                if let args = call.arguments as? [String: Any] {
                    self.parseItemParams(args)

                    self.tabBar?.items = self.buildTabItems()

                    if let idx = (args["selectedIndex"] as? NSNumber)?.intValue,
                       let bar = self.tabBar,
                       let items = bar.items,
                       idx >= 0, idx < items.count, idx != self.searchItemIndex {
                        bar.selectedItem = items[idx]
                        self.selectedIndex = idx
                    }
                    result(nil)
                } else {
                    result(FlutterError(code: "bad_args", message: "Missing items", details: nil))
                }

            case "setLayout":
                if let args = call.arguments as? [String: Any] {
                    var needsRebuild = false
                    if let ff = args["labelFontFamily"] as? String {
                        self.labelFontFamily = ff.isEmpty ? nil : ff
                        needsRebuild = true
                    }
                    if let fs = args["labelFontSize"] as? NSNumber, fs.doubleValue > 0 {
                        self.labelFontSize = CGFloat(truncating: fs)
                        needsRebuild = true
                    }
                    if needsRebuild { self.rebuildItemsWithCurrentColors() }
                }
                result(nil)

            case "setBadgeCounts":
                if let args = call.arguments as? [String: Any],
                   let badgeData = args["badgeCounts"] as? [NSNumber?] {
                    let badgeCounts = badgeData.map { $0?.intValue }
                    self.currentBadgeCounts = badgeCounts

                    // Update existing tab bar items
                    if let bar = self.tabBar, let items = bar.items {
                        for (index, item) in items.enumerated() {
                            if index < badgeCounts.count {
                                let count = badgeCounts[index]
                                if let count = count, count > 0 {
                                    item.badgeValue = count > 99 ? "99+" : String(count)
                                } else {
                                    item.badgeValue = nil
                                }
                            }
                        }
                    }
                    result(nil)
                } else {
                    result(FlutterError(code: "bad_args", message: "Missing badge counts", details: nil))
                }

            case "setBadges":
                if let args = call.arguments as? [String: Any],
                   let badges = args["badges"] as? [String] {
                    self.currentBadges = badges
                    if let bar = self.tabBar, let items = bar.items {
                        for (index, item) in items.enumerated() where index < badges.count {
                            item.badgeValue = badges[index].isEmpty ? nil : badges[index]
                        }
                    }
                    result(nil)
                } else {
                    result(FlutterError(code: "bad_args", message: "Missing badges", details: nil))
                }

            case "refresh", "setLabels", "setSfSymbols":
                result(nil)

            default:
                result(FlutterMethodNotImplemented)
            }
        }
    }

    // Rebuild tab items with current colors (called when style changes)
    private func rebuildItemsWithCurrentColors() {
        guard let bar = self.tabBar else { return }

        let currentSelectedIndex = bar.items?.firstIndex { $0 == bar.selectedItem } ?? 0

        // Rebuild items with new colors
        bar.items = buildTabItems()

        // Restore selection
        if let items = bar.items, currentSelectedIndex < items.count, currentSelectedIndex != searchItemIndex {
            bar.selectedItem = items[currentSelectedIndex]
        }
    }

    deinit {
        channel.setMethodCallHandler(nil)
        tabBar?.delegate = nil
        tabBar?.removeFromSuperview()
    }

    func view() -> UIView {
        return container
    }

    // MARK: - UITabBarDelegate

    func tabBar(_ tabBar: UITabBar, didSelect item: UITabBarItem) {
        // Check if search item was tapped
        if item.tag == 9999 {
            // With an overlay the orb is a plain button: hand the selection
            // back to the tab it came from.
            if searchOverlay {
                if let items = tabBar.items, selectedIndex >= 0,
                   selectedIndex < items.count, selectedIndex != searchItemIndex {
                    tabBar.selectedItem = items[selectedIndex]
                }
                channel.invokeMethod("searchActiveChanged", arguments: ["isActive": true])
                return
            }
            // Don't restore previous selection - let search tab stay selected
            // This matches adaptive_platform_ui behavior
            // Notify Flutter search was activated
            channel.invokeMethod("searchActiveChanged", arguments: ["isActive": true])
            return
        }

        // Regular tab item
        if let items = tabBar.items, let index = items.firstIndex(of: item) {
            selectedIndex = index
            channel.invokeMethod("valueChanged", arguments: ["index": index])
        }
    }
}
