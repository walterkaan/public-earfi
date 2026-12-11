import AppKit
import SwiftUI

/// The two looks of RoomCast. Standard is the default and follows the Mac's
/// light or dark appearance with system colours. Disco is the original
/// navy, violet and teal look and is always dark.
enum AppStyle: String, CaseIterable, Identifiable {
  case standard
  case disco

  /// UserDefaults key used by @AppStorage.
  static let storageKey = "appStyle"

  var id: String { rawValue }

  var title: String {
    switch self {
    case .standard: return "Standard"
    case .disco: return "Disco"
    }
  }
}

/// Semantic colour and style tokens. Views read these from the environment
/// instead of hard-coding colours. Windows that do not inject a theme get
/// Disco, so their look is unchanged.
struct RoomCastTheme {
  var style: AppStyle

  // Surfaces
  var window: Color
  var windowNS: NSColor
  var card: Color
  var cardBorder: Color
  var cardRadius: CGFloat
  /// Border of the "Not live yet" hint over the dimmed link area.
  var hintBorder: Color

  // Text
  var heading: Color
  var helper: Color
  var bannerText: Color

  // Accents
  var accent: Color
  var live: Color
  var onLive: Color
  var stop: Color
  var sliderTint: Color

  // Level meter
  var meterFill: Color
  var meterTrack: Color
  var meterTrackDimmed: Color
  var meterDimmedFill: Color
  var meterPeak: Color

  // Structure
  var showsBackdrop: Bool
  var uppercaseHeadings: Bool
  var headingTracking: CGFloat

  var isDisco: Bool { style == .disco }

  static func theme(for style: AppStyle) -> RoomCastTheme {
    switch style {
    case .standard: return .standard
    case .disco: return .disco
    }
  }

  /// System colours, no gradients, no glow. Follows light and dark.
  static let standard = RoomCastTheme(
    style: .standard,
    window: Color(nsColor: .windowBackgroundColor),
    windowNS: .windowBackgroundColor,
    card: Color(nsColor: .controlBackgroundColor),
    cardBorder: Color(nsColor: .separatorColor),
    cardRadius: 10,
    hintBorder: Color(nsColor: .separatorColor),
    heading: Color(nsColor: .labelColor),
    helper: Color(nsColor: .secondaryLabelColor),
    bannerText: Color(nsColor: .labelColor),
    accent: Color.accentColor,
    live: Color(nsColor: .systemRed),
    onLive: .white,
    stop: Color(nsColor: .systemRed),
    sliderTint: Color.accentColor,
    meterFill: Color(nsColor: .systemGreen),
    meterTrack: Color.primary.opacity(0.12),
    meterTrackDimmed: Color.primary.opacity(0.06),
    meterDimmedFill: Color.primary.opacity(0.18),
    meterPeak: Color.primary,
    showsBackdrop: false,
    uppercaseHeadings: false,
    headingTracking: 0
  )

  /// The original look: navy, violet and teal, always dark.
  static let disco = RoomCastTheme(
    style: .disco,
    window: AppChrome.window,
    windowNS: AppChrome.windowNSColor,
    card: AppChrome.card,
    cardBorder: AppChrome.cardBorder,
    cardRadius: 8,
    hintBorder: AppChrome.heading.opacity(0.45),
    heading: AppChrome.heading,
    helper: AppChrome.helper,
    bannerText: .white,
    accent: AppChrome.primary,
    live: AppChrome.heading,
    onLive: AppChrome.window,
    stop: AppChrome.stopButton,
    sliderTint: AppChrome.heading,
    meterFill: AppChrome.heading,
    meterTrack: Color.white.opacity(0.12),
    meterTrackDimmed: Color.white.opacity(0.06),
    meterDimmedFill: Color.white.opacity(0.18),
    meterPeak: .white,
    showsBackdrop: true,
    uppercaseHeadings: true,
    headingTracking: 0.6
  )
}

private struct RoomCastThemeKey: EnvironmentKey {
  static let defaultValue = RoomCastTheme.disco
}

extension EnvironmentValues {
  var roomCastTheme: RoomCastTheme {
    get { self[RoomCastThemeKey.self] }
    set { self[RoomCastThemeKey.self] = newValue }
  }
}

/// Reads the saved style and injects the matching theme. With
/// `forcesColorScheme`, Disco pins the window to dark and Standard follows the
/// system.
private struct RoomCastThemed: ViewModifier {
  @AppStorage(AppStyle.storageKey) private var styleRaw = AppStyle.standard.rawValue
  var forcesColorScheme: Bool

  @ViewBuilder
  func body(content: Content) -> some View {
    let style = AppStyle(rawValue: styleRaw) ?? .standard
    let themed = content.environment(\.roomCastTheme, RoomCastTheme.theme(for: style))
    if forcesColorScheme {
      themed.preferredColorScheme(style == .disco ? .dark : nil)
    } else {
      themed
    }
  }
}

extension View {
  /// Injects the saved Standard or Disco theme into this view tree.
  func roomCastThemed(forcesColorScheme: Bool = true) -> some View {
    modifier(RoomCastThemed(forcesColorScheme: forcesColorScheme))
  }
}
