#if APPSTORE
  import StoreKit
  import SwiftUI

  /// Buy or restore RoomCast Pro. Reached from the main window note and
  /// from Settings > General.
  struct PaywallSheet: View {
    @ObservedObject var pro: ProStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.roomCastTheme) private var theme

    private static let terms = URL(string: "https://roomcast.channel/terms")!
    private static let privacy = URL(string: "https://roomcast.channel/privacy")!

    var body: some View {
      VStack(alignment: .leading, spacing: 14) {
        Text("RoomCast Pro")
          .font(.system(size: 20, weight: .bold))
          .foregroundStyle(theme.heading)
        if pro.isPro {
          Text("RoomCast Pro — thank you")
            .font(.system(size: 15, weight: .semibold))
          Text("Any number of phones can listen at once.")
            .helperText()
        } else {
          Text(
            "The free version lets \(ProStore.freeListenerLimit) phones listen at once. RoomCast Pro removes that limit."
          )
          .helperText()
          if pro.products.isEmpty {
            HStack(spacing: 8) {
              if pro.isLoadingProducts { ProgressView().controlSize(.small) }
              Text(pro.isLoadingProducts ? "Loading prices…" : "Prices are not available right now.")
                .helperText()
              if !pro.isLoadingProducts {
                TintedPushButton("Try again") { Task { await pro.loadProducts() } }
              }
            }
          }
          ForEach(pro.products, id: \.id) { product in
            row(for: product)
          }
        }
        if let message = pro.message {
          Text(message)
            .font(.system(size: 13))
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
        }
        HStack {
          TintedPushButton("Restore Purchases") { Task { await pro.restore() } }
            .disabled(pro.purchasing != nil)
          Spacer(minLength: 0)
          TintedPushButton("Close") { dismiss() }
            .keyboardShortcut(.cancelAction)
        }
        Divider()
        Text(
          "Payment is charged to your Apple ID account at confirmation of purchase. Subscriptions renew automatically unless cancelled at least 24 hours before the end of the current period. Your account is charged for renewal within 24 hours before the end of the current period, at the price of the plan you chose. You can manage or cancel subscriptions in your App Store account settings after purchase. The lifetime option is a one-time purchase and does not renew."
        )
        .font(.system(size: 11))
        .foregroundStyle(theme.helper)
        .fixedSize(horizontal: false, vertical: true)
        HStack(spacing: 16) {
          Link("Terms of Use", destination: Self.terms)
          Link("Privacy Policy", destination: Self.privacy)
        }
        .font(.system(size: 12))
      }
      .padding(20)
      .frame(width: 500)
      .background(theme.window)
    }

    private func row(for product: Product) -> some View {
      HStack(alignment: .center, spacing: 12) {
        VStack(alignment: .leading, spacing: 2) {
          Text(product.displayName)
            .font(.system(size: 14, weight: .semibold))
          Text("\(product.displayPrice) · \(ProStore.periodText(for: product))")
            .font(.system(size: 12))
            .foregroundStyle(theme.helper)
        }
        Spacer(minLength: 8)
        if pro.purchasing == product.id {
          ProgressView().controlSize(.small)
        }
        GreenPushButton(LocalizedStringKey(product.subscription == nil ? "Buy" : "Subscribe")) {
          Task { await pro.purchase(product) }
        }
        .disabled(pro.purchasing != nil)
      }
      .padding(12)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(theme.card)
      .clipShape(RoundedRectangle(cornerRadius: theme.cardRadius))
      .overlay(
        RoundedRectangle(cornerRadius: theme.cardRadius).stroke(theme.cardBorder, lineWidth: 1)
      )
    }
  }

  /// Settings > General: the Pro status and a way into the paywall.
  struct ProSettingsRow: View {
    @ObservedObject var pro: ProStore
    @State private var showPaywall = false

    var body: some View {
      LabeledRow(title: "RoomCast Pro") {
        Text(
          pro.isPro
            ? "RoomCast Pro — thank you"
            : "Free: up to \(ProStore.freeListenerLimit) listeners at once"
        )
        .helperText()
        Spacer(minLength: 8)
        TintedPushButton(pro.isPro ? "Details" : "Upgrade…") { showPaywall = true }
      }
      .sheet(isPresented: $showPaywall) { PaywallSheet(pro: pro) }
    }
  }

  /// Always shown under "Listening now" while the app is free. Louder after a
  /// phone was turned away. Hidden when Pro.
  struct UpgradeNote: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.roomCastTheme) private var theme

    var body: some View {
      HStack(alignment: .center, spacing: 10) {
        Image(systemName: model.turnedAway ? "exclamationmark.triangle.fill" : "person.2.fill")
          .font(.system(size: 15))
          .foregroundStyle(model.turnedAway ? Color.orange : theme.helper)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text(
            model.turnedAway
              ? "A listener was turned away"
              : "Free version: up to \(ProStore.freeListenerLimit) listeners at once"
          )
          .font(.system(size: 13, weight: .semibold))
          if model.turnedAway {
            Text(
              "The free version allows \(ProStore.freeListenerLimit) listeners at once. Upgrade to let everyone in."
            )
            .font(.system(size: 12))
            .foregroundStyle(theme.helper)
            .fixedSize(horizontal: false, vertical: true)
          }
        }
        Spacer(minLength: 8)
        GreenPushButton("Upgrade") { model.showPaywall = true }
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(model.turnedAway ? Color.orange.opacity(0.22) : Color.primary.opacity(0.06))
      .clipShape(RoundedRectangle(cornerRadius: 8))
      .overlay(
        RoundedRectangle(cornerRadius: 8)
          .stroke(model.turnedAway ? Color.orange.opacity(0.8) : theme.cardBorder, lineWidth: 1)
      )
    }
  }
#endif
