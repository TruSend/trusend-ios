#import <React/RCTBridgeModule.h>
#import <React/RCTEventEmitter.h>

// Every line must match the Swift method in TruSendModule.swift exactly.
@interface RCT_EXTERN_MODULE(TruSendModule, RCTEventEmitter)
RCT_EXTERN_METHOD(configure:(NSString *)appId options:(NSDictionary *)options)
RCT_EXTERN_METHOD(identify)
RCT_EXTERN_METHOD(logout)
RCT_EXTERN_METHOD(present)
RCT_EXTERN_METHOD(setScreen:(nullable NSString *)name)
RCT_EXTERN_METHOD(setConsent:(BOOL)granted)
RCT_EXTERN_METHOD(setShopifyCart:(nullable NSString *)cartId)
RCT_EXTERN_METHOD(unreadCount:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject)
RCT_EXTERN_METHOD(setHandlers:(BOOL)cart links:(BOOL)links)
RCT_EXTERN_METHOD(answer:(NSString *)question value:(nullable NSString *)value)
@end
