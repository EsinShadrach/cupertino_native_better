import Flutter
import UIKit

/// `CNToolbar` on iOS 26+: a `UIToolbar` with Liquid Glass, drawn where the
/// Flutter widget is laid out (a page's foot, or just over the keyboard).
///
/// Ported from upstream cupertino_native_better v2.14's
/// `CNToolbarPlatformView`, buttons and spaces only: menus, segmented
/// groups and badges are left out of this fork for now.
///
/// The configuration (`toolbar.dart`, `_payload`): `items`, each a button
/// (`id`, `label`, `image`, `enabled`, `tint`, `style`), a flexible space or
/// a fixed space; `tint`; `isDark`. Buttons in a run with no space between
/// share one glass background on iOS 26; a fixed space ends that run and
/// starts the next.
///
/// `setItems` updates the toolbar in place: bar button items are kept by id
/// and get the new values, and the toolbar animates added and removed ones.
///
/// Events: `onButtonPressed {id}`.
final class CNToolbarPlatformView: NSObject, FlutterPlatformView, UIToolbarDelegate {
  private let channel: FlutterMethodChannel
  private let container: UIView
  private let toolbar = UIToolbar()

  /// Bar button items by key (kind and id), kept across updates.
  private var barItems: [String: UIBarButtonItem] = [:]
  /// The values last applied to each item, to skip unchanged ones.
  private var applied: [String: NSDictionary] = [:]

  init(frame: CGRect, viewId: Int64, args: Any?, messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "CNToolbar_\(viewId)", binaryMessenger: messenger)
    container = UIView(frame: frame)
    super.init()
    container.backgroundColor = .clear
    toolbar.frame = container.bounds
    toolbar.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    toolbar.delegate = self
    // No bar of its own behind the glass: only the items' capsules show.
    toolbar.setBackgroundImage(UIImage(), forToolbarPosition: .any, barMetrics: .default)
    toolbar.setShadowImage(UIImage(), forToolbarPosition: .any)
    container.addSubview(toolbar)

    apply(args as? [String: Any] ?? [:], animated: false)

    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(nil); return }
      let args = call.arguments as? [String: Any]
      switch call.method {
      case "setItems":
        self.apply(args ?? [:], animated: true)
        result(nil)
      case "setBrightness":
        if let isDark = (args?["isDark"] as? NSNumber)?.boolValue {
          self.container.overrideUserInterfaceStyle = isDark ? .dark : .light
        }
        result(nil)
      case "setInteractive":
        // A Flutter modal above the toolbar: no taps through it.
        let interactive = (args?["interactive"] as? NSNumber)?.boolValue ?? true
        self.container.isUserInteractionEnabled = interactive
        result(nil)
      case "setTransitioning":
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  func view() -> UIView { container }

  // MARK: UIToolbarDelegate

  func position(for bar: UIBarPositioning) -> UIBarPosition { .bottom }

  // MARK: Configuration

  private func apply(_ config: [String: Any], animated: Bool) {
    if let isDark = (config["isDark"] as? NSNumber)?.boolValue {
      container.overrideUserInterfaceStyle = isDark ? .dark : .light
    }
    toolbar.tintColor = Self.color(config["tint"])

    let entries = ((config["items"] as? [Any]) ?? []).compactMap { $0 as? [String: Any] }
    var result: [UIBarButtonItem] = []
    var used = Set<String>()
    for (index, d) in entries.enumerated() {
      let kind = d["kind"] as? String ?? ""
      let id = d["id"] as? String ?? "\(index)"
      switch kind {
      case "button":
        let key = "button:\(id)"
        used.insert(key)
        result.append(button(key: key, id: id, d))
      case "flexibleSpace":
        let key = "flexible:\(index)"
        used.insert(key)
        result.append(cached(key) { .flexibleSpace() })
      case "fixedSpace":
        let key = "fixed:\(index)"
        used.insert(key)
        result.append(cached(key) { Self.fixedSpace() })
      default:
        continue
      }
    }
    for key in barItems.keys where !used.contains(key) {
      barItems[key] = nil
      applied[key] = nil
    }
    let current = toolbar.items ?? []
    if current.count != result.count || zip(current, result).contains(where: { $0 !== $1 }) {
      toolbar.setItems(result, animated: animated)
    }
  }

  private func cached(_ key: String, _ make: () -> UIBarButtonItem) -> UIBarButtonItem {
    if let item = barItems[key] { return item }
    let item = make()
    barItems[key] = item
    return item
  }

  /// A zero-width fixed space: on iOS 26 it ends one shared glass
  /// background and starts the next.
  private static func fixedSpace() -> UIBarButtonItem {
    #if compiler(>=6.2)
    if #available(iOS 26.0, *) { return .fixedSpace() }
    #endif
    return .fixedSpace(8)
  }

  /// Whether [d] differs from what [key] last showed; records it.
  private func changed(_ key: String, _ d: [String: Any]) -> Bool {
    let values = d as NSDictionary
    if applied[key] == values { return false }
    applied[key] = values
    return true
  }

  // MARK: Buttons

  private func button(key: String, id: String, _ d: [String: Any]) -> UIBarButtonItem {
    let item = cached(key) {
      let item = CNToolbarBarButtonItem()
      item.target = self
      item.action = #selector(buttonTapped(_:))
      return item
    }
    (item as? CNToolbarBarButtonItem)?.cnId = id
    guard changed(key, d) else { return item }
    let label = d["label"] as? String ?? ""
    setContent(of: item, label: label, image: Self.image(d["image"], label: label))
    item.isEnabled = (d["enabled"] as? NSNumber)?.boolValue ?? true
    item.tintColor = Self.color(d["tint"])
    #if compiler(>=6.2)
    if #available(iOS 26.0, *) {
      item.style = (d["style"] as? String) == "prominent" ? .prominent : .plain
    }
    #endif
    return item
  }

  /// The icon, or the label as the title when there is none. VoiceOver
  /// reads the label either way.
  private func setContent(of item: UIBarButtonItem, label: String, image: UIImage?) {
    if let image {
      item.image = image
      item.title = nil
    } else {
      item.image = nil
      item.title = label
    }
    item.accessibilityLabel = label
  }

  @objc private func buttonTapped(_ sender: CNToolbarBarButtonItem) {
    channel.invokeMethod("onButtonPressed", arguments: ["id": sender.cnId])
  }

  // MARK: Values

  static func color(_ value: Any?) -> UIColor? {
    (value as? NSNumber).map { ImageUtils.colorFromARGB($0.intValue) }
  }

  /// The icon of an item, from an image description of `_encodeImage`
  /// (toolbar.dart): a custom icon Flutter rendered, else an SF Symbol,
  /// which the toolbar sizes itself. A custom icon is a template, so it
  /// takes the toolbar's tint unless it has a colour of its own.
  static func image(_ value: Any?, label: String) -> UIImage? {
    guard let d = value as? [String: Any] else { return nil }
    let color = color(d["color"])
    let scale = UIScreen.main.scale
    var image: UIImage?
    if let bytes = (d["customIconBytes"] as? FlutterStandardTypedData)?.data {
      image = UIImage(data: bytes, scale: scale)?.withRenderingMode(.alwaysTemplate)
      if let color { image = image?.withTintColor(color, renderingMode: .alwaysOriginal) }
    } else if let name = d["symbol"] as? String, !name.isEmpty {
      image = UIImage(systemName: name)
      if let color { image = image?.withTintColor(color, renderingMode: .alwaysOriginal) }
    }
    image?.accessibilityLabel = label
    return image
  }
}

/// A bar button item that knows the toolbar item it shows.
final class CNToolbarBarButtonItem: UIBarButtonItem {
  var cnId = ""
}
