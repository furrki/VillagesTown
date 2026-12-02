import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:in_app_purchase_storekit/in_app_purchase_storekit.dart';
import 'package:in_app_purchase_storekit/store_kit_wrappers.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../purchase_kit/purchase_kit.dart';

class ConfirmationFailed implements Exception {}

class LegacyStore implements SKTransactionObserverWrapper {
  LegacyStore(
    this.id,
    this.onOwned,
    this.onStatus, {
    Future<String> Function()? receipt,
    Future<void> Function(SKPaymentTransactionWrapper)? finish,
    Future<void> Function()? restoreTransactions,
    Future<bool> Function(String)? saveReceipt,
    this.onFailure,
    this.onGrantOwed,
    this.acceptsAttempt,
  }) : _receipt = receipt ?? SKReceiptManager.retrieveReceiptData,
       _finish = finish,
       _restoreTransactions = restoreTransactions,
       _saveReceipt = saveReceipt;
  final Future<bool> Function(String)? _saveReceipt;
  final Future<void> Function(String?, StoreSignal)? onFailure;
  final bool Function(String?)? acceptsAttempt;
  final void Function()? onGrantOwed;
  final String id;
  final void Function(bool) onOwned;
  final void Function(String, {bool waiting, bool pending}) onStatus;
  final Future<String> Function() _receipt;
  final Future<void> Function(SKPaymentTransactionWrapper)? _finish;
  final Future<void> Function()? _restoreTransactions;
  final queue = SKPaymentQueueWrapper();
  final _inFlight = <Future<void>>{};
  Completer<void>? _restore;
  bool _found = false;
  bool _confirmFailed = false;

  Future<void> start() async {
    final prefs = await SharedPreferences.getInstance();
    final confirmed = prefs.getString(id);
    if (confirmed != null) {
      final receipt = await _receipt().then<String?>(
        (value) => value,
        onError: (_) => null,
      );
      if (receipt != null) onOwned(confirmed == receipt);
    }
    queue.setTransactionObserver(this);
    await queue.startObservingTransactionQueue();
  }

  Future<AppStoreProductDetails?> offer() async {
    final result = await SKRequestMaker().startProductRequest([id]);
    final product = result.products
        .where((p) => p.productIdentifier == id)
        .firstOrNull;
    return product == null
        ? null
        : AppStoreProductDetails.fromSKProduct(product);
  }

  Future<void> buy(String attempt) => queue.addPayment(
    SKPaymentWrapper(productIdentifier: id, applicationUsername: attempt),
  );

  Future<bool> hasPendingPayment() async => (await queue.transactions()).any(
    (tx) =>
        tx.payment.productIdentifier == id &&
        (tx.transactionState == SKPaymentTransactionStateWrapper.purchasing ||
            tx.transactionState == SKPaymentTransactionStateWrapper.deferred),
  );

  Future<void> restore() async {
    _found = false;
    _confirmFailed = false;
    final result = Completer<void>();
    _restore = result;
    await (_restoreTransactions?.call() ?? queue.restoreTransactions());
    await result.future;
    while (_inFlight.isNotEmpty) {
      await Future.wait(_inFlight.toList());
    }
    if (!_found && _confirmFailed) throw ConfirmationFailed();
    if (!_found) {
      final prefs = await SharedPreferences.getInstance();
      if (!await prefs.remove(id)) throw ConfirmationFailed();
      onOwned(false);
    }
  }

  @override
  void updatedTransactions({
    required List<SKPaymentTransactionWrapper> transactions,
  }) {
    late final Future<void> work;
    work = handleTransactions(
      transactions,
    ).whenComplete(() => _inFlight.remove(work));
    _inFlight.add(work);
  }

  @visibleForTesting
  Future<void> handleTransactions(
    List<SKPaymentTransactionWrapper> transactions,
  ) async {
    for (final tx in transactions.where(
      (tx) => tx.payment.productIdentifier == id,
    )) {
      var delivered = false;
      try {
        switch (tx.transactionState) {
          case SKPaymentTransactionStateWrapper.purchased:
          case SKPaymentTransactionStateWrapper.restored:
            final receipt = await _receipt();
            if (receipt.isEmpty) throw StateError('Receipt missing');
            final saved =
                await (_saveReceipt?.call(receipt) ?? _prefsSave(receipt));
            if (!saved) throw StateError('Receipt not saved');
            delivered = true;
            _found = true;
            onOwned(true);
            await _finishTransaction(tx);
          case SKPaymentTransactionStateWrapper.failed:
            final code = tx.error?.code;
            await onFailure?.call(
              tx.payment.applicationUsername,
              code == 2 || code == 15
                  ? StoreSignal.cancelled
                  : StoreSignal.failed,
            );
            await _finishTransaction(tx);
          case SKPaymentTransactionStateWrapper.deferred:
            if (acceptsAttempt?.call(tx.payment.applicationUsername) == false)
              continue;
            onStatus('Waiting for store approval.', pending: true);
          case SKPaymentTransactionStateWrapper.purchasing:
            if (acceptsAttempt?.call(tx.payment.applicationUsername) == false)
              continue;
            onStatus('Waiting for store approval.', waiting: true);
          default:
            break;
        }
      } catch (_) {
        if (!delivered &&
            (tx.transactionState ==
                    SKPaymentTransactionStateWrapper.purchased ||
                tx.transactionState ==
                    SKPaymentTransactionStateWrapper.restored)) {
          _confirmFailed = true;
          onGrantOwed?.call();
        }
        onStatus('The store could not finish confirming your purchase.');
      }
    }
  }

  Future<bool> _prefsSave(String receipt) async =>
      (await SharedPreferences.getInstance()).setString(id, receipt);

  Future<void> _finishTransaction(SKPaymentTransactionWrapper tx) =>
      _finish?.call(tx) ?? queue.finishTransaction(tx);

  @override
  void paymentQueueRestoreCompletedTransactionsFinished() {
    final request = _restore;
    _restore = null;
    request?.complete();
  }

  @override
  void restoreCompletedTransactionsFailed({required SKError error}) {
    final request = _restore;
    _restore = null;
    request?.completeError(StateError('Restore failed'));
  }

  @override
  void removedTransactions({
    required List<SKPaymentTransactionWrapper> transactions,
  }) {}
  @override
  bool shouldAddStorePayment({
    required SKPaymentWrapper payment,
    required SKProductWrapper product,
  }) => payment.productIdentifier == id;
}
