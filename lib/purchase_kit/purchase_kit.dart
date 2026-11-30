// Source: Appgea/common PurchaseKit/dart/lib/purchase_kit.dart
enum ProductKind {
  consumable, nonConsumable, subscription;
  bool get lasting => this != consumable;
}

enum StoreSignal { purchased, pending, cancelled, alreadyOwned, storeUnreachable, notAllowed, failed }

class PurchaseFacts {
  const PurchaseFacts(this.kind, {this.available = true, this.checkoutOpen = false,
    this.pendingApproval = false, this.storeOwned = false, this.granted = true,
    this.receiptWaiting = false, this.grantOwed = false});
  final ProductKind kind;
  final bool available, checkoutOpen, pendingApproval, storeOwned, granted, receiptWaiting, grantOwed;
}

enum PurchaseView {
  retry, canBuy, busy, awaitingApproval, delivering, owned;
  static PurchaseView of(PurchaseFacts f) {
    if (f.kind == ProductKind.subscription && f.storeOwned) return owned;
    if (f.pendingApproval) return awaitingApproval;
    if (f.grantOwed || f.receiptWaiting || (f.kind.lasting && f.storeOwned && !f.granted)) return delivering;
    if (f.kind.lasting && f.storeOwned) return owned;
    if (f.checkoutOpen) return busy;
    if (f.available) return canBuy;
    return retry;
  }
}

enum CheckoutOutcome {
  bought, pending, cancelled, paidNotDelivered, failed;
  static CheckoutOutcome of(StoreSignal signal, bool delivered) => switch (signal) {
    StoreSignal.purchased || StoreSignal.alreadyOwned => delivered ? bought : paidNotDelivered,
    StoreSignal.pending => pending,
    StoreSignal.cancelled => cancelled,
    _ => failed,
  };
}

CheckoutOutcome settlePending(CheckoutOutcome outcome, bool delivered) =>
    outcome == CheckoutOutcome.pending && delivered ? CheckoutOutcome.bought : outcome;

CheckoutOutcome? checkoutAnswer(PurchaseView view) => switch (view) {
  PurchaseView.awaitingApproval => CheckoutOutcome.pending,
  PurchaseView.delivering => CheckoutOutcome.paidNotDelivered,
  _ => null,
};

enum RestoreOutcome { restored, empty, pending, failed }
enum RestoreFailure { storeUnreachable, purchasesUnreadable, grantsPending }

class RestoreFacts {
  const RestoreFacts(this.lookup, {this.newGrants = 0, this.productsFound = false,
    this.failure, this.grantsOwed = false, this.receiptWaiting = false,
    this.entitlementAwaiting = false, this.paymentTracked = false});
  final RestoreOutcome lookup;
  final int newGrants;
  final bool productsFound, grantsOwed, receiptWaiting, entitlementAwaiting, paymentTracked;
  final RestoreFailure? failure;
}

class RestoreVerdict {
  const RestoreVerdict(this.outcome, [this.failure]);
  final RestoreOutcome outcome;
  final RestoreFailure? failure;
  static RestoreVerdict of(RestoreFacts f) {
    if (f.grantsOwed || (f.lookup != RestoreOutcome.failed && f.receiptWaiting)) {
      return const RestoreVerdict(RestoreOutcome.failed, RestoreFailure.grantsPending);
    }
    if (f.newGrants > 0) return const RestoreVerdict(RestoreOutcome.restored);
    if (f.failure != null) return RestoreVerdict(RestoreOutcome.failed, f.failure);
    if (f.productsFound) return const RestoreVerdict(RestoreOutcome.restored);
    if (f.lookup == RestoreOutcome.empty && f.entitlementAwaiting) {
      return const RestoreVerdict(RestoreOutcome.failed, RestoreFailure.grantsPending);
    }
    if (f.lookup == RestoreOutcome.empty && f.paymentTracked) return const RestoreVerdict(RestoreOutcome.pending);
    return RestoreVerdict(f.lookup);
  }
}
