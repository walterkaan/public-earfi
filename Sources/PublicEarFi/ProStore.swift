#if APPSTORE
  import Combine
  import Foundation
  import PublicEarFiCore
  import StoreKit

  /// RoomCast Pro for the App Store build. The free app lets 3 phones listen
  /// at once. A monthly or yearly subscription, or the lifetime purchase,
  /// removes the limit. StoreKit 2 only; nothing leaves the Mac except what
  /// StoreKit itself sends to Apple.
  @MainActor
  final class ProStore: ObservableObject {
    static let monthlyID = "RoomCastMac_Monthly"
    static let yearlyID = "RoomCastMac_Yearly"
    static let lifetimeID = "RoomCast_Mac_Pro_lifetime"
    static let productIDs = [monthlyID, yearlyID, lifetimeID]
    /// Concurrent listeners allowed without RoomCast Pro.
    static let freeListenerLimit = ListenerAdmission.freeLimit

    @Published private(set) var products: [Product] = []
    @Published private(set) var isPro = false
    /// Verified entitlements and their StoreKit environment, for the log.
    @Published private(set) var entitlementSummary = "not checked yet"
    @Published private(set) var isLoadingProducts = false
    /// Product id of a purchase in progress.
    @Published private(set) var purchasing: String?
    @Published var message: String?
    /// Product ids whose introductory offer this Apple ID can still use.
    /// Checked with StoreKit; the testFreeTier switch does not change it.
    @Published private(set) var introEligible: Set<String> = []

    private var updatesTask: Task<Void, Never>?
    private var recheckTask: Task<Void, Never>?

    init() {
      // Renewals, refunds, Ask to Buy approvals and purchases made on another Mac.
      updatesTask = Task { [weak self] in
        for await result in StoreKit.Transaction.updates {
          await self?.handle(result)
        }
      }
      // A subscription can lapse with no update, so look again now and then.
      recheckTask = Task { [weak self] in
        await self?.refreshEntitlements()
        while !Task.isCancelled {
          try? await Task.sleep(nanoseconds: 3_600_000_000_000)
          await self?.refreshEntitlements()
        }
      }
      Task { await loadProducts() }
    }

    func loadProducts() async {
      isLoadingProducts = true
      defer { isLoadingProducts = false }
      do {
        let loaded = try await Product.products(for: Self.productIDs)
        products = loaded.sorted {
          (Self.productIDs.firstIndex(of: $0.id) ?? 99)
            < (Self.productIDs.firstIndex(of: $1.id) ?? 99)
        }
        await refreshIntroEligibility()
        if products.isEmpty {
          message = "The App Store did not return RoomCast Pro. Try again in a moment."
        }
      } catch {
        message = "Could not load prices: \(error.localizedDescription)"
      }
    }

    func purchase(_ product: Product) async {
      purchasing = product.id
      message = nil
      defer { purchasing = nil }
      do {
        switch try await product.purchase() {
        case .success(let result):
          if case .verified(let transaction) = result {
            await transaction.finish()
            await refreshEntitlements()
          } else {
            message = "The App Store could not verify that purchase."
          }
        case .pending:
          message = "The purchase is waiting for approval."
        case .userCancelled:
          break
        @unknown default:
          break
        }
      } catch {
        message = error.localizedDescription
      }
    }

    func restore() async {
      message = nil
      do {
        try await AppStore.sync()
        await refreshEntitlements()
        message = isPro ? nil : "No RoomCast Pro purchase was found for this Apple ID."
      } catch {
        message = "Could not restore purchases: \(error.localizedDescription)"
      }
    }

    private func handle(_ result: VerificationResult<StoreKit.Transaction>) async {
      guard case .verified(let transaction) = result else { return }
      await transaction.finish()
      await refreshEntitlements()
    }

    /// Ask StoreKit which subscriptions still have an introductory offer for
    /// this Apple ID. Eligibility is per subscription group.
    func refreshIntroEligibility() async {
      var eligible: Set<String> = []
      for product in products {
        guard let subscription = product.subscription,
          subscription.introductoryOffer != nil
        else { continue }
        if await subscription.isEligibleForIntroOffer { eligible.insert(product.id) }
      }
      if eligible != introEligible { introEligible = eligible }
    }

    /// The introductory offer to show for a product, or nil when there is none
    /// or this Apple ID has already used the group's offer.
    func introOffer(for product: Product) -> Product.SubscriptionOffer? {
      guard introEligible.contains(product.id) else { return nil }
      return product.subscription?.introductoryOffer
    }

    /// "1 month", "3 months", "7 days": the whole length of an offer.
    static func offerLengthText(_ offer: Product.SubscriptionOffer) -> String {
      let count = offer.period.value * max(offer.periodCount, 1)
      let unit: String
      switch offer.period.unit {
      case .day: unit = "day"
      case .week: unit = "week"
      case .month: unit = "month"
      case .year: unit = "year"
      @unknown default: unit = "period"
      }
      return count == 1 ? "1 \(unit)" : "\(count) \(unit)s"
    }

    /// Row subtitle when an offer applies, e.g. "1 month free trial, then $1.99 per month".
    func introOfferText(for product: Product) -> String? {
      guard let offer = introOffer(for: product) else { return nil }
      let length = Self.offerLengthText(offer)
      let then = "then \(product.displayPrice) \(Self.periodText(for: product))"
      // PaymentMode is a struct, so compare rather than switch.
      if offer.paymentMode == .freeTrial {
        return "\(length) free trial, \(then)"
      }
      if offer.paymentMode == .payUpFront {
        return "\(offer.displayPrice) for \(length), \(then)"
      }
      if offer.paymentMode == .payAsYouGo {
        return "\(offer.displayPrice) \(Self.periodText(for: product)) for \(length), \(then)"
      }
      return nil
    }

    /// Paywall button for a subscription: "Start free trial" when eligible.
    func subscribeButtonTitle(for product: Product) -> String {
      introOffer(for: product)?.paymentMode == .freeTrial ? "Start free trial" : "Subscribe"
    }

    /// True when at least one subscription shows a free trial.
    var showsFreeTrial: Bool {
      products.contains { introOffer(for: $0)?.paymentMode == .freeTrial }
    }

    /// Upgrade button text when a free trial is available, e.g. "Upgrade – 1 month free trial".
    var freeTrialUpgradeTitle: String? {
      for product in products {
        if let offer = introOffer(for: product), offer.paymentMode == .freeTrial {
          return "Upgrade – \(Self.offerLengthText(offer)) free trial"
        }
      }
      return nil
    }

    /// For testing the free limit on a Mac whose Apple ID already owns Pro:
    /// defaults write channel.roomcast.mac roomcast.testFreeTier -bool YES
    private static var testFreeTier: Bool {
      UserDefaults.standard.bool(forKey: "roomcast.testFreeTier")
    }

    /// Pro when any of the three products is owned and not revoked or expired.
    func refreshEntitlements() async {
      var owned = false
      var found: [String] = []
      for await result in StoreKit.Transaction.currentEntitlements {
        guard case .verified(let transaction) = result,
          Self.productIDs.contains(transaction.productID)
        else { continue }
        if transaction.revocationDate != nil { continue }
        if let expires = transaction.expirationDate, expires < Date() { continue }
        owned = true
        found.append("\(transaction.productID) [\(transaction.environment.rawValue)]")
      }
      var summary = found.isEmpty ? "none" : found.joined(separator: ", ")
      if Self.testFreeTier {
        if owned { summary += " (ignored: testFreeTier is on)" }
        owned = false
      }
      if summary != entitlementSummary { entitlementSummary = summary }
      if owned != isPro { isPro = owned }
      await refreshIntroEligibility()
    }

    /// "per month", "per year" or a one-time purchase.
    static func periodText(for product: Product) -> String {
      guard let period = product.subscription?.subscriptionPeriod else {
        return "One-time purchase, yours to keep"
      }
      let count = period.value
      switch period.unit {
      case .day: return count == 1 ? "per day" : "every \(count) days"
      case .week: return count == 1 ? "per week" : "every \(count) weeks"
      case .month: return count == 1 ? "per month" : "every \(count) months"
      case .year: return count == 1 ? "per year" : "every \(count) years"
      @unknown default: return ""
      }
    }
  }
#endif
