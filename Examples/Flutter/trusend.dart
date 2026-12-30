import 'package:flutter/services.dart';

/// Dart side of the TruSend bridge, the same on both platforms. The native side is `TruSendBridge.swift` on
/// iOS and `TruSendBridge.kt` on Android.
class TruSend {
  static const _channel = MethodChannel('trusend');

  static Future<String?> Function()? _token;
  static Future<bool> Function(Map<String, dynamic> item)? _cart;
  static Future<bool> Function(Uri url)? _links;

  /// Called with the new number of unread messages.
  static void Function(int count)? onUnreadCountChange;

  /// Once at app start.
  static Future<void> configure(String appId, {String? locale, String theme = 'system'}) {
    _channel.setMethodCallHandler(_fromNative);
    return _channel.invokeMethod('configure', {'appId': appId, 'locale': locale, 'theme': theme});
  }

  /// [getToken] returns a token issued by your backend. The SDK calls it again before the token expires.
  static Future<void> identify(Future<String?> Function() getToken) {
    _token = getToken;
    return _channel.invokeMethod('identify');
  }

  static Future<void> logout() {
    _token = null;
    return _channel.invokeMethod('logout');
  }

  /// Opens Home over the current screen.
  static Future<void> present() => _channel.invokeMethod('present');

  static Future<void> setScreen(String? name) => _channel.invokeMethod('setScreen', {'name': name});
  static Future<void> setConsent(bool granted) => _channel.invokeMethod('setConsent', {'granted': granted});
  static Future<void> setShopifyCart(String? cartId) => _channel.invokeMethod('setShopifyCart', {'cartId': cartId});
  static Future<int> unreadCount() async => await _channel.invokeMethod<int>('unreadCount') ?? 0;

  /// Return `true` when the product is in the cart. `null` removes the "Add to cart" button.
  /// The item has `productRef`, `variantId`, `title`, `url` and `quantity`.
  static Future<void> setOnAddToCart(Future<bool> Function(Map<String, dynamic> item)? handler) {
    _cart = handler;
    return _handlers();
  }

  /// Return `true` when your app opened the link; otherwise the SDK opens the browser.
  static Future<void> setOnOpenURL(Future<bool> Function(Uri url)? handler) {
    _links = handler;
    return _handlers();
  }

  static Future<void> _handlers() =>
      _channel.invokeMethod('setHandlers', {'cart': _cart != null, 'links': _links != null});

  static Future<dynamic> _fromNative(MethodCall call) async {
    switch (call.method) {
      case 'unread':
        onUnreadCountChange?.call(call.arguments as int);
        return null;
      case 'token':
        return await _token?.call();
      case 'addToCart':
        return await _cart?.call(Map<String, dynamic>.from(call.arguments as Map)) ?? false;
      case 'openURL':
        return await _links?.call(Uri.parse(call.arguments as String)) ?? false;
    }
    throw MissingPluginException();
  }
}
