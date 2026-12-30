import AppIntents
import Flutter

/// Reaches the app's own check-in (lib/src/features/place/siri_check_in.dart),
/// so one by Siri keeps the offline queue and the reminder.
@MainActor
final class CheckInBridge {
  static let shared = CheckInBridge()
  private var channel: FlutterMethodChannel?
  private var ready = false
  /// The shops of the last question, for Siri to look the answer up.
  private(set) var shops: [[String: String]] = []

  func attach(_ messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "com.robinchoice.doener/check_in", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      guard call.method == "ready" else { result(FlutterMethodNotImplemented); return }
      self.ready = true
      result(nil)
    }
    self.channel = channel
  }

  func nearby() async throws -> [[String: String]] {
    shops = try await call("nearby", nil) as? [[String: String]] ?? []
    return shops
  }

  func checkIn(_ placeId: String) async throws {
    _ = try await call("checkIn", placeId)
  }

  private func call(_ method: String, _ arguments: Any?) async throws -> Any? {
    // Siri may have just started the app: give it up to ten seconds.
    for _ in 0..<100 where !ready { try await Task.sleep(nanoseconds: 100_000_000) }
    guard ready, let channel else { throw CheckInError.failed }
    return try await withCheckedThrowingContinuation { continuation in
      channel.invokeMethod(method, arguments: arguments) { reply in
        if let error = reply as? FlutterError {
          continuation.resume(throwing: CheckInError(rawValue: error.code) ?? .failed)
        } else {
          continuation.resume(returning: reply)
        }
      }
    }
  }
}

/// What Siri says when it doesn't work out.
enum CheckInError: String, Error {
  case signedOut, noLocation, noShop, offline, failed
}

@available(iOS 16.0, *)
extension CheckInError: CustomLocalizedStringResourceConvertible {
  var localizedStringResource: LocalizedStringResource {
    switch self {
    case .signedOut: return "Please log in to the app first."
    case .noLocation: return "I can't find your location. Allow it for the app in the settings."
    case .noShop: return "You can only check in on site, and there is no kebab shop within 150 meters."
    case .offline: return "I can't reach the server right now."
    case .failed: return "That didn't work. Please check in using the app."
    }
  }
}

@available(iOS 16.0, *)
struct CheckInShop: AppEntity {
  static let typeDisplayRepresentation: TypeDisplayRepresentation = "Kebab shop"
  static let defaultQuery = CheckInShopQuery()

  let id: String
  let name: String
  let address: String

  init(_ shop: [String: String]) {
    id = shop["id"] ?? ""
    name = shop["name"] ?? ""
    address = shop["address"] ?? ""
  }

  var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)", subtitle: "\(address)") }
}

@available(iOS 16.0, *)
struct CheckInShopQuery: EntityQuery {
  func entities(for identifiers: [String]) async throws -> [CheckInShop] {
    await CheckInBridge.shared.shops.map(CheckInShop.init).filter { identifiers.contains($0.id) }
  }
}

@available(iOS 16.0, *)
struct CheckInIntent: AppIntent {
  static let title: LocalizedStringResource = "Check in"
  static let description = IntentDescription("Checks you in at the kebab shop you are at.")
  /// With "while using" iOS gives the location only to an app in the foreground.
  static let openAppWhenRun = true

  /// Only for Siri's question; the shops around decide what there is to choose from.
  @Parameter(title: "Kebab shop")
  var shop: CheckInShop?

  func perform() async throws -> some IntentResult & ProvidesDialog {
    let nearby = try await CheckInBridge.shared.nearby().map(CheckInShop.init)
    guard var chosen = nearby.first else { throw CheckInError.noShop }
    if nearby.count > 1 {
      chosen = try await $shop.requestDisambiguation(among: nearby, dialog: "Which shop are you at?")
    }
    try await CheckInBridge.shared.checkIn(chosen.id)
    return .result(dialog: "You're checked in at \(chosen.name). Enjoy!")
  }
}

/// Every phrase has to name the app. Translations: de.lproj/AppShortcuts.strings.
@available(iOS 16.0, *)
struct DoenerShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: CheckInIntent(),
      phrases: [
        "Check in at \(.applicationName)",
        "Check me in at \(.applicationName)",
        "Check in with \(.applicationName)",
        "Check in at the \(.applicationName)",
        "\(.applicationName) check in",
      ],
      shortTitle: "Check in",
      systemImageName: "mappin.and.ellipse"
    )
  }
}
