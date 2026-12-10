// OctoCrack.m
// Octo Browser (net.octobrowser.mobile) 订阅解锁注入 dylib
//
// 原理：Octo Browser 是「订阅制 + 服务端强校验」，App 通过 NSURLSession 请求
//       validate_signed_subscription / validate_subscription / validateAndLog
//       等接口，拿到服务器下发的 UserPermissionsDTO / Subscription 状态。
//
// 本 dylib 用 Objective-C runtime 的 method swizzling（不依赖 libsubstrate），
// hook NSURLSession 的 dataTask 系列方法，在 completion 回调里拦截订阅验证
// 接口的响应，把「未订阅/过期」改写成「已订阅 + 无限 profile」。
//
// 编译（macOS，GitHub Actions 云 Mac）：
//   xcrun -sdk iphoneos clang -arch arm64 -dynamiclib \
//     -miphoneos-version-min=14.0 \
//     -framework Foundation -framework CFNetwork \
//     -o OctoCrack.dylib OctoCrack.m
//
// 无需 libsubstrate；纯 runtime swizzling 即可在越狱设备经 MobileSubstrate 加载，
// 或注入主二进制 load command 后在任意设备加载。

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>

// ============================================================
// 订阅验证接口特征
// ============================================================
static BOOL octo_isSubscriptionValidationURL(NSURL *url) {
    if (!url) return NO;
    NSString *path = url.path ?: @"";
    NSString *query = url.query ?: @"";
    NSString *full = [path stringByAppendingFormat:@"?%@", query];

    static NSArray<NSString *> *marks = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        marks = @[
            @"validate_signed_subscription",
            @"validate_subscription",
            @"validate_signed_purchase",
            @"validate_purchase",
            @"validateAndLog",
            @"validate_and_log",
            @"subscription/validate",
            @"/subscription/apple/",
            @"/subscription/google/",
            @"/subscription/purchases",
            @"/billing/",
            @"app_id=",
        ];
    });
    for (NSString *m in marks) {
        if ([full rangeOfString:m options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    return NO;
}

// ============================================================
// 伪造「已订阅」响应 JSON
// 字段覆盖 OctoBrowser 逆向确认的授权数据模型：
//   status / subscription_status / isActive / is_active / isTrial /
//   profilesLimit / profiles_limit / plan / planName / planID /
//   expirationDate / autoRenew / entitlement(s) / kind / level / tier
// ============================================================
static NSData *octo_fakeSubscribedBody(void) {
    NSDate *far = [NSDate dateWithTimeIntervalSinceNow:315360000.0]; // +10 年
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    [f setDateFormat:@"yyyy-MM-dd'T'HH:mm:ss'Z'"];
    [f setLocale:[NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"]];
    [f setTimeZone:[NSTimeZone timeZoneWithName:@"UTC"]];
    NSString *exp = [f stringFromDate:far];

    NSDictionary *body = @{
        @"status": @"active",
        @"subscription_status": @"active",
        @"subscriptionStatus": @"active",
        @"isActive": @YES,
        @"is_active": @YES,
        @"active": @YES,
        @"isTrial": @NO,
        @"is_trial": @NO,
        @"profilesLimit": @(-1),
        @"profiles_limit": @(-1),
        @"profileLimit": @(-1),
        @"plan": @"pro",
        @"planName": @"Pro",
        @"planID": @"pro_unlimited",
        @"kind": @"pro",
        @"level": @"pro",
        @"tier": @"pro",
        @"autoRenew": @YES,
        @"auto_renew": @YES,
        @"expirationDate": exp,
        @"expiration": exp,
        @"expiresAt": exp,
        @"activeUntil": exp,
        @"entitlements": @[ @"premium", @"unlimited_profiles", @"all_features" ],
        @"entitlement": @"premium",
        @"permissions": @[ @"premium", @"unlimited_profiles", @"all_features" ],
        @"subscription": @{ @"status": @"active", @"plan": @"pro", @"isActive": @YES },
    };
    NSError *err = nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:body options:0 error:&err];
    return json ?: [NSData data];
}

// ============================================================
// completion 包装：命中订阅验证接口时，用伪造响应替换返回数据
// ============================================================
typedef void (^OctoCompletion)(NSData *_Nullable, NSURLResponse *_Nullable, NSError *_Nullable);

static NSData *octo_maybeRewrite(NSURL *url, NSData *data) {
    if (!octo_isSubscriptionValidationURL(url)) return data;
    NSLog(@"[OctoCrack] spoof subscription response for %@", url.path);
    return octo_fakeSubscribedBody();
}

// ============================================================
// 记录原始 IMP
// ============================================================
static IMP octo_orig_dataTaskWithRequest = NULL;
static IMP octo_orig_dataTaskWithURL = NULL;

// ============================================================
// 替换实现
// 返回类型 NSURLSessionDataTask*
// 签名：
//   - (NSURLSessionDataTask *)dataTaskWithRequest:(NSURLRequest *)request
//                              completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))completionHandler;
// ============================================================
static id octo_hooked_dataTaskWithRequest(id self, SEL _cmd,
                                          NSURLRequest *request,
                                          OctoCompletion completionHandler) {
    NSURL *url = request.URL;
    if (completionHandler && octo_isSubscriptionValidationURL(url)) {
        OctoCompletion wrapped = [^(NSData *data, NSURLResponse *resp, NSError *err) {
            if (!err) {
                data = octo_maybeRewrite(url, data);
            }
            completionHandler(data, resp, err);
        } copy];
        return ((id (*)(id, SEL, id, id))octo_orig_dataTaskWithRequest)(self, _cmd, request, wrapped);
    }
    return ((id (*)(id, SEL, id, id))octo_orig_dataTaskWithRequest)(self, _cmd, request, completionHandler);
}

static id octo_hooked_dataTaskWithURL(id self, SEL _cmd,
                                      NSURL *url,
                                      OctoCompletion completionHandler) {
    if (completionHandler && octo_isSubscriptionValidationURL(url)) {
        OctoCompletion wrapped = [^(NSData *data, NSURLResponse *resp, NSError *err) {
            if (!err) {
                data = octo_maybeRewrite(url, data);
            }
            completionHandler(data, resp, err);
        } copy];
        return ((id (*)(id, SEL, id, id))octo_orig_dataTaskWithURL)(self, _cmd, url, wrapped);
    }
    return ((id (*)(id, SEL, id, id))octo_orig_dataTaskWithURL)(self, _cmd, url, completionHandler);
}

// ============================================================
// swizzle 安装
// ============================================================
__attribute__((constructor))
static void octocrack_init(void) {
    @autoreleasepool {
        Class cls = NSClassFromString(@"NSURLSession");

        SEL selReq = NSSelectorFromString(@"dataTaskWithRequest:completionHandler:");
        Method mReq = class_getInstanceMethod(cls, selReq);
        if (mReq) {
            octo_orig_dataTaskWithRequest = method_getImplementation(mReq);
            method_setImplementation(mReq, (IMP)octo_hooked_dataTaskWithRequest);
        }

        SEL selURL = NSSelectorFromString(@"dataTaskWithURL:completionHandler:");
        Method mURL = class_getInstanceMethod(cls, selURL);
        if (mURL) {
            octo_orig_dataTaskWithURL = method_getImplementation(mURL);
            method_setImplementation(mURL, (IMP)octo_hooked_dataTaskWithURL);
        }

        NSLog(@"[OctoCrack] injected (v1). subscription validation responses will be spoofed.");
    }
}
