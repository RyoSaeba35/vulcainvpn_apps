import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_android/in_app_purchase_android.dart';
import 'auth_service.dart';
import 'language_service.dart';
import '../l10n/auth_strings.dart';

/// One subscription choice shown on the paywall: a Play base plan on
/// Android, an App Store subscription product on iOS.
class PlanOption {
  final ProductDetails details;
  final String basePlanId; // Empty on iOS (Apple has one product per period)
  final String price; // Localized by the store, e.g. "4,99 €"
  final String period; // "week" | "month" | "year"

  const PlanOption(this.details, this.basePlanId, this.price, this.period);
}

/// Outcome of a purchase or restore, pushed to whoever is listening (paywall).
class BillingEvent {
  final bool success;
  final bool pending;
  final String message;

  const BillingEvent({required this.success, this.pending = false, required this.message});
}

/// Store subscriptions: Google Play on Android, App Store on iOS.
///
/// Flow: the purchase happens in the store, the proof of purchase is sent to
/// our backend, which verifies it with the store and activates the
/// subscription. The app never decides on its own that a user is subscribed.
///   Android: purchase token  -> POST /api/purchases/google
///   iOS:     signed StoreKit 2 transaction (JWS) -> POST /api/purchases/apple
class BillingService {
  BillingService._();
  static final BillingService instance = BillingService._();

  static const String _baseUrl = 'https://api.vulcainvpn.com/api';
  static const Duration _timeout = Duration(seconds: 20);

  final InAppPurchase _iap = InAppPurchase.instance;
  final StreamController<BillingEvent> _events = StreamController<BillingEvent>.broadcast();
  StreamSubscription<List<PurchaseDetails>>? _purchaseSub;

  String? _productId;
  String? _accountId;

  /// App Store product ids, one per period. Must match App Store Connect
  /// (one subscription group). The backend can override them with
  /// `apple_product_ids` in /billing/config.
  static const List<String> _defaultAppleProductIds = [
    'vulcain_premium_week',
    'vulcain_premium_month',
  ];
  List<String> _appleProductIds = _defaultAppleProductIds;

  /// False when the server is not taking new subscriptions right now
  /// (maintenance, or the VPN pool is full). Same rule as the website.
  bool newSubscriptionsAvailable = true;

  bool get isSupported => Platform.isAndroid || Platform.isIOS;
  bool get _isApple => Platform.isIOS;
  Stream<BillingEvent> get events => _events.stream;

  /// Call once at startup: purchases finished while the app was closed (or
  /// pending payments and App Store renewals) arrive on this stream.
  void start() {
    if (!isSupported || _purchaseSub != null) return;
    _purchaseSub = _iap.purchaseStream.listen(
      _onPurchases,
      onError: (e) => _events.add(BillingEvent(success: false, message: AuthStrings.current.playError(e))),
    );
  }

  /// Product id + obfuscated account id (+ availability) from the backend.
  /// [refresh] re-asks the server: availability changes over time.
  Future<bool> _loadConfig({bool refresh = false}) async {
    if (!refresh && _productId != null && _accountId != null) return true;
    if (!refresh && _isApple && _accountId != null) return true;

    final token = await AuthService.getValidAccessToken();
    if (token == null) return false;

    final response = await http.get(
      Uri.parse('$_baseUrl/billing/config'),
      headers: {'Authorization': 'Bearer $token'},
    ).timeout(_timeout);

    if (response.statusCode != 200) return false;
    final data = json.decode(response.body) as Map<String, dynamic>;
    _productId = data['product_id'] as String?;
    _accountId = data['account_id'] as String?;
    // Older servers don't send it: treat as open
    newSubscriptionsAvailable = data['available'] != false;

    if (_isApple) {
      final ids = data['apple_product_ids'];
      if (ids is List && ids.isNotEmpty) {
        _appleProductIds = ids.map((e) => e.toString()).toList();
      }
      // The account id is optional on iOS: it is only used as appAccountToken
      return true;
    }
    return _productId != null && _accountId != null;
  }

  /// Base plans of the subscription, cheapest period first.
  /// Throws a readable message when Play or the backend is unavailable.
  Future<List<PlanOption>> loadPlans() async {
    if (!isSupported) return [];
    start();

    if (!await _iap.isAvailable()) {
      throw AuthStrings.current.playUnavailable;
    }
    if (!await _loadConfig(refresh: true)) {
      throw AuthStrings.current.couldNotLoadPlans;
    }

    if (_isApple) return _loadApplePlans();

    final response = await _iap.queryProductDetails({_productId!});
    if (response.error != null) {
      throw AuthStrings.current.playError(response.error!.message);
    }

    final plans = <PlanOption>[];
    for (final pd in response.productDetails) {
      if (pd is! GooglePlayProductDetails) continue;
      final index = pd.subscriptionIndex;
      final offers = pd.productDetails.subscriptionOfferDetails;
      if (index == null || offers == null || index >= offers.length) continue;

      final offer = offers[index];
      if (offer.offerId != null) continue; // base plans only (no promo offers for now)

      final billingPeriod = offer.pricingPhases.isNotEmpty ? offer.pricingPhases.last.billingPeriod : '';
      plans.add(PlanOption(pd, offer.basePlanId, pd.price, _periodName(billingPeriod)));
    }

    const order = {'week': 0, 'month': 1, 'year': 2};
    plans.sort((a, b) => (order[a.period] ?? 9).compareTo(order[b.period] ?? 9));
    return plans;
  }

  /// One App Store product per period. The period comes from the product id
  /// suffix (_week, _month, _year) so it works with StoreKit 1 and 2.
  Future<List<PlanOption>> _loadApplePlans() async {
    final response = await _iap.queryProductDetails(_appleProductIds.toSet());
    if (response.error != null) {
      throw AuthStrings.current.playError(response.error!.message);
    }

    final plans = response.productDetails
        .map((pd) => PlanOption(pd, '', pd.price, _periodFromId(pd.id)))
        .toList();
    const order = {'week': 0, 'month': 1, 'year': 2};
    plans.sort((a, b) => (order[a.period] ?? 9).compareTo(order[b.period] ?? 9));
    return plans;
  }

  static String _periodFromId(String id) {
    if (id.endsWith('_week') || id.contains('week')) return 'week';
    if (id.endsWith('_year') || id.contains('year')) return 'year';
    return 'month';
  }

  /// StoreKit 2 only accepts a UUID as appAccountToken
  static final RegExp _uuid = RegExp(
      r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$');

  /// Opens the store purchase sheet. The result arrives on [events].
  Future<void> buy(PlanOption plan) async {
    if (!await _loadConfig(refresh: true)) {
      _events.add(BillingEvent(success: false, message: AuthStrings.current.signInAgainRetry));
      return;
    }
    // Checked again right before paying: the paywall may have been open a while
    if (!newSubscriptionsAvailable) {
      _events.add(BillingEvent(success: false, message: AuthStrings.current.subscriptionsFull));
      return;
    }
    if (_isApple) {
      final account = _accountId;
      await _iap.buyNonConsumable(
        purchaseParam: PurchaseParam(
          productDetails: plan.details,
          // Ties the transaction to this Vulcain account when the backend
          // sends a UUID account id; the signed-in POST links it anyway.
          applicationUserName: account != null && _uuid.hasMatch(account) ? account : null,
        ),
      );
      return;
    }
    final param = GooglePlayPurchaseParam(
      productDetails: plan.details,
      applicationUserName: _accountId, // Ties the purchase to this Vulcain account
    );
    await _iap.buyNonConsumable(purchaseParam: param);
  }

  /// Re-sends existing store subscriptions to the backend
  /// (new phone, reinstall, or a purchase that was not activated).
  Future<void> restore() async {
    if (!isSupported) return;
    start();
    await _loadConfig();
    if (_isApple) {
      await _iap.restorePurchases();
      return;
    }
    await _iap.restorePurchases(applicationUserName: _accountId);
  }

  Future<void> _onPurchases(List<PurchaseDetails> purchases) async {
    for (final purchase in purchases) {
      switch (purchase.status) {
        case PurchaseStatus.pending:
          _events.add(BillingEvent(
            success: false,
            pending: true,
            message: AuthStrings.current.paymentPending,
          ));
          break;

        case PurchaseStatus.purchased:
        case PurchaseStatus.restored:
          await _verifyAndComplete(purchase);
          break;

        case PurchaseStatus.error:
          _events.add(BillingEvent(
            success: false,
            message: purchase.error?.message ?? AuthStrings.current.purchaseFailed,
          ));
          if (purchase.pendingCompletePurchase) await _iap.completePurchase(purchase);
          break;

        case PurchaseStatus.canceled:
          _events.add(BillingEvent(success: false, message: AuthStrings.current.purchaseCancelled));
          if (purchase.pendingCompletePurchase) await _iap.completePurchase(purchase);
          break;
      }
    }
  }

  Future<void> _verifyAndComplete(PurchaseDetails purchase) async {
    final proof = purchase.verificationData.serverVerificationData;

    try {
      final token = await AuthService.getValidAccessToken();
      if (token == null) {
        // Not signed in: the backend still activates it from the store's
        // notification, and the next restore links it.
        return;
      }

      final body = _isApple
          ? {
              // StoreKit 2: JWS signed by Apple (jwsRepresentation)
              'signed_transaction': proof,
              'transaction_id': purchase.purchaseID,
              'product_id': purchase.productID,
            }
          : {'purchase_token': proof};

      final response = await http.post(
        Uri.parse('$_baseUrl/purchases/${_isApple ? 'apple' : 'google'}'),
        headers: {
          'Content-Type': 'application/json',
          ...LanguageService.headers,
          'Authorization': 'Bearer $token',
        },
        body: json.encode(body),
      ).timeout(_timeout);

      if (response.statusCode == 200) {
        // Acknowledge only after the backend has it, so it's never lost
        if (purchase.pendingCompletePurchase) await _iap.completePurchase(purchase);
        _events.add(BillingEvent(success: true, message: AuthStrings.current.subscriptionActive));
      } else {
        String? error;
        try {
          error = json.decode(response.body)['error'] as String?;
        } catch (_) {}
        _events.add(BillingEvent(success: false, message: error ?? AuthStrings.current.couldNotActivate));
      }
    } catch (e) {
      print('❌ Purchase verification error: $e');
      _events.add(BillingEvent(
        success: false,
        message: AuthStrings.current.purchaseSafe,
      ));
    }
  }

  static String _periodName(String iso) {
    switch (iso) {
      case 'P1W':
        return 'week';
      case 'P1Y':
        return 'year';
      default:
        return 'month';
    }
  }
}
