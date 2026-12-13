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

  /// The saved style, for code outside SwiftUI views such as PDF export.
  static var saved: AppStyle {
    let raw = UserDefaults.standard.string(forKey: storageKey)
    return raw.flatMap(AppStyle.init(rawValue:)) ?? .standard
  }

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
  /// Label on the filled accent button (Standard only).
  var onAccent: Color
  /// Main text in Standard; Disco keeps the default.
  var primaryText: Color
  /// Ring around the live dot; nil draws none.
  var liveRing: Color?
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
  /// Faint tint behind the loud zone (top 10%) of the meter.
  var meterLoudZone: Color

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

  /// "Midnight & Brass": navy and ivory in light mode, brass in dark mode.
  /// Follows light and dark.
  static let standard = RoomCastTheme(
    style: .standard,
    window: Color(nsColor: MidnightBrass.window),
    windowNS: MidnightBrass.window,
    card: Color(nsColor: MidnightBrass.card),
    cardBorder: Color(nsColor: .separatorColor),
    cardRadius: 10,
    hintBorder: Color(nsColor: .separatorColor),
    heading: Color(nsColor: MidnightBrass.heading),
    helper: Color(nsColor: MidnightBrass.secondaryText),
    bannerText: Color(nsColor: MidnightBrass.primaryText),
    accent: Color(nsColor: MidnightBrass.accent),
    onAccent: Color(nsColor: MidnightBrass.onAccent),
    primaryText: Color(nsColor: MidnightBrass.primaryText),
    liveRing: Color(nsColor: MidnightBrass.brassHighlight),
    live: Color(nsColor: .systemRed),
    onLive: .white,
    stop: Color(nsColor: .systemRed),
    sliderTint: Color(nsColor: MidnightBrass.accent),
    meterFill: Color(nsColor: MidnightBrass.accent),
    meterTrack: Color.primary.opacity(0.12),
    meterTrackDimmed: Color.primary.opacity(0.06),
    meterDimmedFill: Color.primary.opacity(0.18),
    meterPeak: Color(nsColor: MidnightBrass.brassHighlight),
    meterLoudZone: Color(nsColor: .systemOrange).opacity(0.18),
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
    onAccent: .white,
    primaryText: .primary,
    liveRing: nil,
    live: AppChrome.heading,
    onLive: AppChrome.window,
    stop: AppChrome.stopButton,
    sliderTint: AppChrome.heading,
    meterFill: AppChrome.heading,
    meterTrack: Color.white.opacity(0.12),
    meterTrackDimmed: Color.white.opacity(0.06),
    meterDimmedFill: Color.white.opacity(0.18),
    meterPeak: .white,
    meterLoudZone: Color.orange.opacity(0.18),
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
  private func applyTint(_ content: some View, style: AppStyle) -> some View {
    content.tint(RoomCastTheme.theme(for: style).accent)
  }

  @ViewBuilder
  func body(content: Content) -> some View {
    let style = AppStyle(rawValue: styleRaw) ?? .standard
    let themed = content.environment(\.roomCastTheme, RoomCastTheme.theme(for: style))
    // Accent for menus, checkboxes, switches and focus rings: navy (light)
    // or brass (dark) in Standard, the violet accent in Disco.
    let tinted = applyTint(themed, style: style)
    if forcesColorScheme {
      tinted.preferredColorScheme(style == .disco ? .dark : nil)
    } else {
      tinted
    }
  }
}

extension View {
  /// Injects the saved Standard or Disco theme into this view tree.
  func roomCastThemed(forcesColorScheme: Bool = true) -> some View {
    modifier(RoomCastThemed(forcesColorScheme: forcesColorScheme))
  }
}

/// Dynamic colours for the Standard "Midnight & Brass" look. Each colour
/// picks its light or dark value from the current appearance.
enum MidnightBrass {
  static let navy = hex(0x1B2A41)
  static let brass = hex(0xC6A868)
  static let brassText = hex(0x7A5F2A)
  static let brassHighlightLight = hex(0xB8975A)

  static let window = dynamic(light: hex(0xF7F4EE), dark: .windowBackgroundColor)
  static let card = dynamic(light: hex(0xFFFFFF), dark: .controlBackgroundColor)
  static let primaryText = dynamic(light: hex(0x14202F), dark: .labelColor)
  static let secondaryText = dynamic(light: hex(0x56524B), dark: .secondaryLabelColor)
  /// Section headings: brass text on ivory, brass on dark.
  static let heading = dynamic(light: brassText, dark: brass)
  static let accent = dynamic(light: navy, dark: brass)
  static let onAccent = dynamic(light: .white, dark: navy)
  static let brassHighlight = dynamic(light: brassHighlightLight, dark: brass)

  static func hex(_ value: UInt32) -> NSColor {
    NSColor(
      srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
      green: CGFloat((value >> 8) & 0xFF) / 255,
      blue: CGFloat(value & 0xFF) / 255,
      alpha: 1)
  }

  static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
    NSColor(name: nil) { appearance in
      appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
    }
  }
}

/// Filled Standard button in the accent colour (navy in light, brass in
/// dark) with the matching label colour, instead of the system accent.
struct StandardProminentButtonStyle: ButtonStyle {
  var fill: Color
  var label: Color
  /// Draw an outline in the label colour instead of a filled button (Stop).
  var outlined: Bool = false
  @Environment(\.isEnabled) private var isEnabled

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .foregroundStyle(label)
      .padding(.horizontal, 14)
      .padding(.vertical, 8)
      .background(fill)
      .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
      .overlay {
        if outlined {
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(label.opacity(0.7), lineWidth: 1)
        }
      }
      .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.45)
      .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
  }
}

/// Standard main text colour on the main window. Disco is left as it is.
struct StandardTextColor: ViewModifier {
  var theme: RoomCastTheme

  @ViewBuilder
  func body(content: Content) -> some View {
    if theme.isDisco {
      content
    } else {
      content.foregroundStyle(theme.primaryText)
    }
  }
}
