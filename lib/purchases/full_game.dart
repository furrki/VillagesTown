import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_android/in_app_purchase_android.dart';
import 'package:in_app_purchase_storekit/in_app_purchase_storekit.dart';
import 'package:in_app_purchase_storekit/store_kit_wrappers.dart';
import 'package:uuid/uuid.dart';
import 'package:in_app_purchase_storekit/store_kit_2_wrappers.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/constants/layout_constants.dart';
import '../data/models/player_character.dart';
import '../purchase_kit/purchase_kit.dart';
import 'legacy_store.dart';
import 'town_hero.dart';

const fullGameId = 'com.appgea.villages_town.full';
const _playOwnedKey = 'com.appgea.villages_town.full.play_owned';
const _checkoutKey = 'com.appgea.villages_town.full.checkout_open';

StoreSignal storeSignal(PurchaseStatus status) => switch (status) {
  PurchaseStatus.pending => StoreSignal.pending,
  PurchaseStatus.canceled => StoreSignal.cancelled,
  PurchaseStatus.purchased || PurchaseStatus.restored => StoreSignal.purchased,
  PurchaseStatus.error => StoreSignal.failed,
};

class FullGame extends ChangeNotifier {
  static final instance = FullGame();
  bool get supported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.android);

  LegacyStore? _legacy;
  bool owned = false;
  bool busy = false;
  bool pending = false;
  bool restoring = false;
  bool available = true;
  String? _attempt;
  String? _unresolvedAttempt;
  String? get unresolvedAttempt => _unresolvedAttempt;
  bool get _waitingForCheckout => checkoutOpen || pending;
  bool _launching = false;
  bool get checkoutOpen => _attempt != null;
  bool grantOwed = false;
  String message = '';
  ProductDetails? product;
  Future<void>? _startup;
  StreamSubscription<List<PurchaseDetails>>? _subscription;
  InAppPurchase get _store => InAppPurchase.instance;
  bool get _android => platformIsAndroid;
  PurchaseFacts get facts => PurchaseFacts(
    ProductKind.nonConsumable,
    available: available,
    checkoutOpen: checkoutOpen || busy,
    pendingApproval: pending,
    storeOwned: owned,
    grantOwed: grantOwed,
  );
  PurchaseView get view => PurchaseView.of(facts);

  @visibleForTesting
  Future<void> loadCheckout() async {
    final record = (await SharedPreferences.getInstance()).get(_checkoutKey);
    pending = record is String && record.startsWith('pending:');
    _attempt = record is String
        ? record.replaceFirst(RegExp(r'^pending:'), '')
        : record == true
        ? ''
        : null;
    _unresolvedAttempt = null;
  }

  Future<void> _saveCheckout(String? attempt, {bool approval = false}) async {
    final prefs = await SharedPreferences.getInstance();
    final saved = attempt == null
        ? await prefs.remove(_checkoutKey)
        : await prefs.setString(
            _checkoutKey,
            approval ? 'pending:$attempt' : attempt,
          );
    if (!saved) {
      await prefs.reload();
      throw StateError('Checkout record could not be saved');
    }
    _attempt = attempt;
    _unresolvedAttempt = null;
  }

  Future<void> _awaitApproval() async {
    try {
      if (_attempt != null) await _saveCheckout(_attempt, approval: true);
    } catch (error) {
      debugPrint('Could not save pending purchase approval: $error');
      _status(
        'Waiting for store approval. Try Restore purchase.',
        pending: true,
      );
      return;
    }
    _status('Waiting for store approval.', pending: true);
  }

  @visibleForTesting
  bool get platformIsAndroid => defaultTargetPlatform == TargetPlatform.android;

  @visibleForTesting
  Future<bool> storeKit2Owned() async =>
      (await SK2Transaction.currentEntitlements()).any(
        (p) => p.productId == fullGameId,
      );

  @visibleForTesting
  Future<bool> storeHasUnfinishedPayment() async =>
      (await SK2Transaction.unfinishedTransactions()).any(
        (tx) => tx.productId == fullGameId,
      );

  @visibleForTesting
  Future<void> storeRestore() => _store.restorePurchases();

  @visibleForTesting
  Future<List<PurchaseDetails>> playPurchases() async {
    final play = _store
        .getPlatformAddition<InAppPurchaseAndroidPlatformAddition>();
    final result = await play.queryPastPurchases();
    if (result.error != null) throw StateError('Play ownership check failed');
    return result.pastPurchases;
  }

  @visibleForTesting
  Future<void> completeStorePurchase(PurchaseDetails p) =>
      _store.completePurchase(p);

  Future<void> start() => _startup ??= _connect();

  Future<void> _connect() async {
    if (!supported) return;
    try {
      await loadCheckout();
      if (!_android && !await SKRequestMaker.supportsStoreKit2()) {
        _legacy = LegacyStore(
          fullGameId,
          legacyOwned,
          legacyStatus,
          onFailure: legacyFailure,
          onGrantOwed: () => grantOwed = true,
          acceptsAttempt: (id) => !checkoutOpen || (_attempt == (id ?? '')),
        );
        await _legacy!.start();
        await refresh();
        return;
      }
      if (_android && await _cachedPlayOwnership()) owned = true;
      _subscription ??= _store.purchaseStream.listen(
        handleUpdates,
        onError: (_) {
          _status(
            'The store could not confirm your purchase. Try Restore purchase.',
          );
        },
      );
      await refresh();
    } catch (_) {
      _startup = null;
      available = false;
      _status('The store is unavailable. Try again.');
    }
  }

  Future<void> onResume() async {
    if (!supported || (_subscription == null && _legacy == null)) return;
    try {
      await refresh();
    } catch (_) {
      if (!busy && !pending) _status('The store is unavailable. Try again.');
    }
  }

  Future<void> refresh() async {
    if (_legacy != null) {
      product = await _legacy!.offer();
      available = true;
      notifyListeners();
      return;
    }
    try {
      if (_android) {
        await _checkPlayOwnership();
      } else {
        owned = await storeKit2Owned();
      }
      available = true;
      if (owned) {
        pending = false;
        grantOwed = false;
        await _clearCheckoutSafely();
      }
    } catch (_) {
      available = false;
      rethrow;
    }
    notifyListeners();
    final response = await _store.queryProductDetails({fullGameId});
    product = response.productDetails
        .where((p) => p.id == fullGameId)
        .firstOrNull;
    if (!busy && !pending) {
      _status(product == null ? 'The store could not load the price.' : '');
    }
  }

  @visibleForTesting
  void legacyOwned(bool value) {
    owned = value;
    if (value) grantOwed = false;
    if (value && checkoutOpen) {
      unawaited(_clearCheckoutSafely());
    }
    _status('', pending: value ? false : null);
  }

  @visibleForTesting
  void legacyStatus(
    String text, {
    bool waiting = false,
    bool pending = false,
  }) => _status(text, waiting: waiting, pending: pending);

  @visibleForTesting
  Future<void> legacyFailure(String? attempt, StoreSignal signal) async {
    if (checkoutOpen && _attempt != (attempt ?? '')) return;
    await _clearCheckoutSafely();
    _status(
      CheckoutOutcome.of(signal, false) == CheckoutOutcome.cancelled
          ? ''
          : 'Purchase did not complete. You can try again.',
      pending: false,
    );
  }

  Future<void> _clearCheckoutSafely() async {
    try {
      if (checkoutOpen) await _saveCheckout(null);
    } catch (error) {
      debugPrint('Could not clear purchase recovery record: $error');
    }
  }

  Future<bool> _cachedPlayOwnership() async {
    try {
      return (await SharedPreferences.getInstance()).getBool(_playOwnedKey) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<void> _cachePlayOwnership(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    final saved = value
        ? await prefs.setBool(_playOwnedKey, true)
        : await prefs.remove(_playOwnedKey);
    if (!saved) {
      await prefs.reload();
      throw StateError('Ownership could not be saved');
    }
  }

  Future<void> _checkPlayOwnership({bool reconcilePending = false}) async {
    final List<PurchaseDetails> past;
    try {
      past = await playPurchases();
    } catch (_) {
      if (await _cachedPlayOwnership()) owned = true;
      rethrow;
    }
    final purchases = past.where(
      (p) =>
          p.productID == fullGameId &&
          storeSignal(p.status) == StoreSignal.purchased,
    );
    pending =
        (pending && !reconcilePending) ||
        past.any(
          (p) =>
              p.productID == fullGameId &&
              storeSignal(p.status) == StoreSignal.pending,
        );
    try {
      await _cachePlayOwnership(purchases.isNotEmpty);
    } catch (_) {
      grantOwed = purchases.isNotEmpty;
      rethrow;
    }
    owned = purchases.isNotEmpty;
    if (owned) grantOwed = false;
    for (final p in purchases) {
      if (p.pendingCompletePurchase) await completeStorePurchase(p);
    }
  }

  void _status(String text, {bool waiting = false, bool? pending}) {
    busy = waiting;
    this.pending = pending ?? this.pending;
    message = text;
    notifyListeners();
  }

  @visibleForTesting
  Future<void> handleUpdates(List<PurchaseDetails> updates) async {
    for (final p in updates) {
      final signal = storeSignal(p.status);
      if (p.productID != fullGameId) {
        if (_android &&
            p.productID.isEmpty &&
            checkoutOpen &&
            (signal == StoreSignal.cancelled || signal == StoreSignal.failed)) {
          _status(
            'The store could not confirm your purchase. Try Restore purchase.',
          );
        }
        continue;
      }
      if (checkoutOpen && signal != StoreSignal.purchased) {
        if (p is! GooglePlayPurchaseDetails ||
            _attempt != (p.billingClientPurchase.obfuscatedAccountId ?? ''))
          continue;
      }
      switch (CheckoutOutcome.of(signal, owned)) {
        case CheckoutOutcome.pending:
          await _awaitApproval();
        case CheckoutOutcome.cancelled:
          await _clearCheckoutSafely();
          _status('', pending: false);
        case CheckoutOutcome.failed:
          await _clearCheckoutSafely();
          _status('Purchase failed. You can try again.', pending: false);
        case CheckoutOutcome.bought:
        case CheckoutOutcome.paidNotDelivered:
          try {
            if (!_android) {
              if (!await storeKit2Owned()) {
                if (checkoutOpen &&
                    p is SK2PurchaseDetails &&
                    (p.appAccountToken ?? '').toLowerCase() != _attempt)
                  continue;
                grantOwed = true;
                _status(
                  'The App Store could not confirm this purchase.',
                  pending: false,
                );
                continue;
              }
            }
            if (_android) {
              if (checkoutOpen &&
                  (p is! GooglePlayPurchaseDetails ||
                      (p.billingClientPurchase.obfuscatedAccountId ?? '') !=
                          _attempt)) {
                await _checkPlayOwnership();
                if (owned) {
                  await _clearCheckoutSafely();
                  _status('', pending: false);
                }
                continue;
              } else {
                await _cachePlayOwnership(true);
              }
            }
            owned = true;
            grantOwed = false;
            final outcome = CheckoutOutcome.of(signal, owned);
            _status(
              outcome == CheckoutOutcome.bought
                  ? ''
                  : 'The store could not finish confirming your purchase.',
              pending: false,
            );
            if (p.pendingCompletePurchase) await completeStorePurchase(p);
            await _clearCheckoutSafely();
          } catch (_) {
            grantOwed = true;
            _status(
              'The store could not finish confirming your purchase.',
              pending: false,
            );
          }
      }
    }
  }

  Future<void> buy() async {
    if (_launching || busy || restoring || _waitingForCheckout || grantOwed)
      return;
    _launching = true;
    _status('Contacting the store…', waiting: true);
    try {
      await start();
      if (!available) await refresh();
      if (_waitingForCheckout || grantOwed || !available) {
        _status(
          'The store could not confirm your purchase. Try Restore purchase.',
        );
        return;
      }
      if (product == null) {
        await refresh();
        _status(product == null ? 'The store could not load the price.' : '');
        return;
      }
      if (owned) {
        _status('');
        return;
      }
      final attempt = const Uuid().v4();
      await _saveCheckout(attempt);
      final signal = await launchPurchase(product!, attempt);
      if (_attempt != attempt || signal == null) return;
      switch (CheckoutOutcome.of(signal, owned)) {
        case CheckoutOutcome.pending:
          await _awaitApproval();
        case CheckoutOutcome.cancelled:
        case CheckoutOutcome.failed:
          await _clearCheckoutSafely();
          _status(
            signal == StoreSignal.cancelled
                ? ''
                : 'The store could not start the purchase. Try again.',
            pending: false,
          );
        case CheckoutOutcome.bought:
          break;
        case CheckoutOutcome.paidNotDelivered:
          grantOwed = true;
          _status(
            'The App Store could not confirm this purchase.',
            pending: false,
          );
      }
    } catch (_) {
      _status(
        'The store could not confirm your purchase. Try Restore purchase.',
      );
    } finally {
      _launching = false;
    }
  }

  @visibleForTesting
  Future<StoreSignal?> launchPurchase(
    ProductDetails offer,
    String attempt,
  ) async {
    if (_legacy != null) {
      await _legacy!.buy(attempt);
      return null;
    }
    if (_android) {
      final launched = await _store.buyNonConsumable(
        purchaseParam: PurchaseParam(
          productDetails: offer,
          applicationUserName: attempt,
        ),
      );
      return launched ? null : StoreSignal.failed;
    }
    final result = await SK2Product.purchase(
      offer.id,
      options: SK2ProductPurchaseOptions(appAccountToken: attempt),
    );
    return switch (result) {
      SK2ProductPurchaseResult.pending => StoreSignal.pending,
      SK2ProductPurchaseResult.userCancelled => StoreSignal.cancelled,
      SK2ProductPurchaseResult.success => null,
      SK2ProductPurchaseResult.unverified => StoreSignal.purchased,
    };
  }

  Future<void> confirmCheckoutEnded(String attempt) async {
    if (attempt != _unresolvedAttempt ||
        attempt != _attempt ||
        owned ||
        grantOwed ||
        _launching ||
        restoring)
      return;
    _unresolvedAttempt = null;
    await _clearCheckoutSafely();
    if (!checkoutOpen) _status('', pending: false);
  }

  Future<void> restore() async {
    if (_launching || busy || restoring) return;
    _unresolvedAttempt = null;
    restoring = true;
    _status('Checking your purchases…', waiting: true);
    try {
      await start();
      if (_android) {
        await _checkPlayOwnership(reconcilePending: true);
      } else if (_legacy != null) {
        await _legacy!.restore();
        if (checkoutOpen && !owned)
          pending = await _legacy!.hasPendingPayment();
      } else {
        await storeRestore();
        owned = await storeKit2Owned();
        if (checkoutOpen && !owned) {
          if (await storeHasUnfinishedPayment()) {
            grantOwed = true;
          } else if (!grantOwed) {
            _unresolvedAttempt = _attempt;
          }
        }
      }
      if ((_android || _legacy != null) &&
          checkoutOpen &&
          !pending &&
          !grantOwed)
        await _clearCheckoutSafely();
      if (owned) grantOwed = false;
      available = true;
      final verdict = RestoreVerdict.of(
        RestoreFacts(
          owned ? RestoreOutcome.restored : RestoreOutcome.empty,
          productsFound: owned,
          paymentTracked: pending || checkoutOpen,
          grantsOwed: grantOwed,
        ),
      );
      switch (verdict.outcome) {
        case RestoreOutcome.restored:
          await _clearCheckoutSafely();
          _status('', pending: false);
        case RestoreOutcome.pending:
          _status('Waiting for store approval.');
        case RestoreOutcome.failed:
          _status('The store could not finish confirming your purchase.');
        case RestoreOutcome.empty:
          _status('No full-game purchase found for this store account.');
      }
    } on ConfirmationFailed {
      _status('The store could not finish confirming your purchase.');
    } catch (_) {
      available = false;
      _status('Restore failed. Check your connection and try again.');
    } finally {
      restoring = false;
      notifyListeners();
    }
  }
}

bool canEnterCity(PlayerCharacter pc, String city, {required bool owned}) =>
    owned || pc.trialCities.contains(city) || pc.trialCities.length < 2;

Future<bool> allowCity(
  BuildContext context,
  PlayerCharacter pc,
  String city, {
  required bool Function() travel,
  FullGame? billing,
}) async {
  final store = billing ?? FullGame.instance;
  if (!store.supported) return travel();
  if (!canEnterCity(pc, city, owned: store.owned)) {
    await store.start();
    if (!context.mounted || ModalRoute.of(context)?.isCurrent != true) {
      return false;
    }
    if (!store.owned) {
      final bought = await showModalBottomSheet<bool>(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        useSafeArea: true,
        builder: (_) => _FullGameSheet(store),
      );
      if (bought != true && !store.owned) return false;
    }
  }
  if (!context.mounted || !travel()) return false;
  if (pc.trialCities.length < 2) pc.trialCities.add(city);
  return true;
}

class _FullGameSheet extends StatefulWidget {
  const _FullGameSheet(this.store);
  final FullGame store;
  @override
  State<_FullGameSheet> createState() => _FullGameSheetState();
}

class _FullGameSheetState extends State<_FullGameSheet> {
  bool closing = false;
  bool _buying = false;
  bool _won = false;

  @override
  void initState() {
    super.initState();
    widget.store.addListener(_changed);
  }

  @override
  void dispose() {
    widget.store.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    final store = widget.store;
    if (!_buying) return;
    if (store.owned) {
      _buying = false;
      setState(() => _won = true);
      _celebrate();
    } else if (checkoutAnswer(store.view) == CheckoutOutcome.pending) {
      _buying = false;
    } else if (!store.busy) {
      _buying = false;
      if (store.message.isNotEmpty) _failed();
    }
  }

  Future<void> _celebrate() async {
    LayoutConstants.impactFeedback(style: HapticStyle.heavy);
    await Future<void>.delayed(const Duration(milliseconds: 110));
    LayoutConstants.impactFeedback(style: HapticStyle.medium);
    await Future<void>.delayed(const Duration(milliseconds: 110));
    LayoutConstants.impactFeedback(style: HapticStyle.heavy);
  }

  Future<void> _failed() async {
    LayoutConstants.impactFeedback();
    await Future<void>.delayed(const Duration(milliseconds: 90));
    LayoutConstants.impactFeedback();
  }

  void _buy() {
    LayoutConstants.impactFeedback(style: HapticStyle.medium);
    _buying = true;
    widget.store.buy();
  }

  Future<void> _restore() async {
    final store = widget.store;
    await store.restore();
    final attempt = store.unresolvedAttempt;
    if (!mounted || attempt == null || store.owned) return;
    final ended = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Did the previous purchase end?'),
        content: const Text(
          'If the purchase is still waiting for approval, keep waiting.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Keep waiting'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('It was cancelled or declined'),
          ),
        ],
      ),
    );
    if (ended == true) await store.confirmCheckoutEnded(attempt);
  }

  void _close() {
    if (mounted && ModalRoute.of(context)?.isCurrent == true) {
      Navigator.pop(context, true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final store = widget.store;
    final still = MediaQuery.disableAnimationsOf(context);
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final won = _won && store.owned;
        if (store.owned && !won && !_buying && !closing) {
          closing = true;
          WidgetsBinding.instance.addPostFrameCallback((_) => _close());
        }
        return PopScope(
          canPop: !won,
          onPopInvokedWithResult: (popped, _) {
            if (!popped) Navigator.pop(context, true);
          },
          child: SafeArea(
            top: false,
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TownHero(won: won, still: still),
                  const SizedBox(height: 16),
                  Text(
                    'Travel beyond the first two cities',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  if (!won) ...[
                    const SizedBox(height: 8),
                    const Text(
                      'Unlock every city with one purchase.',
                      textAlign: TextAlign.center,
                    ),
                  ],
                  if (store.message.isNotEmpty && !won)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Semantics(
                        liveRegion: true,
                        child: Text(store.message, textAlign: TextAlign.center),
                      ),
                    ),
                  const SizedBox(height: 16),
                  if (won)
                    FilledButton(
                      onPressed: _close,
                      child: const Text('Continue'),
                    )
                  else ...[
                    FilledButton(
                      onPressed:
                          (store.view != PurchaseView.canBuy &&
                                  store.view != PurchaseView.retry) ||
                              store.restoring
                          ? null
                          : _buy,
                      child: Text(
                        store.product == null
                            ? 'Check price'
                            : 'Unlock full game · ${store.product!.price}',
                      ),
                    ),
                    TextButton(
                      onPressed: store.busy || store.restoring
                          ? null
                          : _restore,
                      child: const Text('Restore purchase'),
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
