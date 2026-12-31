//
//  SLDeviceEnvSpoof.m
//  SLtool
//
//  在 guest 启动链路里按容器配置覆盖设备与地区信息。
//  设计约束：
//   1. 只覆盖用户明确填写的字段，默认完全跟随真实系统；
//   2. hook 只装一次（dispatch_once），连续启动不同 guest 时仅更新静态配置，
//      避免把 orig 覆成自己导致自递归；
//   3. 只拦截具体键（hw.machine / hw.model / kern.osproductversion 等），
//      其余调用原实现，尽量不干扰宿主 UI。
//

#import "SLDeviceEnvSpoof.h"
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <errno.h>
#import <objc/runtime.h>
#import <stdlib.h>
#import <string.h>
#import <sys/utsname.h>
#import <unistd.h>
#import "litehook.h"

static dispatch_once_t slDeviceEnvOnce;

static NSString *slMachine = nil;
static NSString *slDeviceName = nil;
static NSString *slSystemVersion = nil;
static NSString *slLanguageCode = nil;
static NSString *slRegionCode = nil;
static NSString *slTimeZoneName = nil;

static int (*orig_sysctlbyname)(const char *, void *, size_t *, void *, size_t) = NULL;
static int (*orig_uname)(struct utsname *) = NULL;
static IMP orig_UIDeviceModel = NULL;
static IMP orig_UIDeviceName = NULL;
static IMP orig_UIDeviceSystemVersion = NULL;
static IMP orig_NSLocaleCurrentLocale = NULL;
static IMP orig_NSTimeZoneSystemTimeZone = NULL;
static IMP orig_NSTimeZoneLocalTimeZone = NULL;

static NSString *slClean(NSString *value) {
    if (![value isKindOfClass:NSString.class]) return nil;
    NSString *trimmed = [value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return trimmed.length > 0 ? trimmed : nil;
}

static void slSetCString(char *dst, size_t size, NSString *value) {
    if (!dst || size == 0 || value.length == 0) return;
    const char *src = value.UTF8String;
    if (!src) return;
    strncpy(dst, src, size - 1);
    dst[size - 1] = '\0';
}

static int sl_sysctlbyname(const char *name, void *oldp, size_t *oldlenp, void *newp, size_t newlen) {
    if (name && !newp && oldlenp) {
        NSString *override = nil;
        if (strcmp(name, "hw.machine") == 0 || strcmp(name, "hw.model") == 0) {
            override = slMachine;
        } else if (strcmp(name, "kern.osproductversion") == 0 || strcmp(name, "kern.osversion") == 0) {
            override = slSystemVersion;
        }
        if (override.length > 0) {
            const char *value = override.UTF8String;
            size_t len = strlen(value) + 1;
            if (!oldp) {
                *oldlenp = len;
                return 0;
            }
            if (*oldlenp < len) {
                memcpy(oldp, value, *oldlenp);
                *oldlenp = len;
                return ERANGE;
            }
            memcpy(oldp, value, len);
            *oldlenp = len;
            return 0;
        }
    }
    return orig_sysctlbyname ? orig_sysctlbyname(name, oldp, oldlenp, newp, newlen) : -1;
}

static int sl_uname(struct utsname *buf) {
    int ret = orig_uname ? orig_uname(buf) : -1;
    if (ret != 0 || !buf) return ret;
    if (slMachine.length > 0) {
        slSetCString(buf->machine, sizeof(buf->machine), slMachine);
    }
    if (slSystemVersion.length > 0) {
        slSetCString(buf->release, sizeof(buf->release), slSystemVersion);
    }
    return ret;
}

static NSString *slDisplayModel(NSString *machine) {
    if ([machine hasPrefix:@"iPhone"]) return @"iPhone";
    if ([machine hasPrefix:@"iPad"]) return @"iPad";
    if ([machine hasPrefix:@"iPod"]) return @"iPod touch";
    return machine;
}

static NSString *sl_UIDeviceModel(id self, SEL _cmd) {
    if (slMachine.length > 0) return slDisplayModel(slMachine);
    return orig_UIDeviceModel ? ((NSString *(*)(id, SEL))orig_UIDeviceModel)(self, _cmd) : @"iPhone";
}

static NSString *sl_UIDeviceName(id self, SEL _cmd) {
    if (slDeviceName.length > 0) return slDeviceName;
    return orig_UIDeviceName ? ((NSString *(*)(id, SEL))orig_UIDeviceName)(self, _cmd) : @"";
}

static NSString *sl_UIDeviceSystemVersion(id self, SEL _cmd) {
    if (slSystemVersion.length > 0) return slSystemVersion;
    return orig_UIDeviceSystemVersion ? ((NSString *(*)(id, SEL))orig_UIDeviceSystemVersion)(self, _cmd) : @"";
}

static NSLocale *sl_NSLocaleCurrentLocale(id self, SEL _cmd) {
    NSLocale *real = orig_NSLocaleCurrentLocale
        ? ((NSLocale *(*)(id, SEL))orig_NSLocaleCurrentLocale)(self, _cmd)
        : [NSLocale systemLocale];
    if (slRegionCode.length == 0) return real;
    NSString *lang = slLanguageCode.length > 0 ? slLanguageCode : (real.languageCode ?: @"en");
    NSLocale *spoofed = [[NSLocale alloc] initWithLocaleIdentifier:
                         [NSString stringWithFormat:@"%@_%@", lang, slRegionCode]];
    return spoofed ?: real;
}

static NSTimeZone *sl_ConfiguredTimeZone(void) {
    if (slTimeZoneName.length == 0) return nil;
    return [NSTimeZone timeZoneWithName:slTimeZoneName];
}

static NSTimeZone *sl_NSTimeZoneSystemTimeZone(id self, SEL _cmd) {
    NSTimeZone *configured = sl_ConfiguredTimeZone();
    if (configured) return configured;
    return orig_NSTimeZoneSystemTimeZone
        ? ((NSTimeZone *(*)(id, SEL))orig_NSTimeZoneSystemTimeZone)(self, _cmd)
        : [NSTimeZone timeZoneForSecondsFromGMT:0];
}

static NSTimeZone *sl_NSTimeZoneLocalTimeZone(id self, SEL _cmd) {
    NSTimeZone *configured = sl_ConfiguredTimeZone();
    if (configured) return configured;
    return orig_NSTimeZoneLocalTimeZone
        ? ((NSTimeZone *(*)(id, SEL))orig_NSTimeZoneLocalTimeZone)(self, _cmd)
        : [NSTimeZone timeZoneForSecondsFromGMT:0];
}

static void slSwizzleInstance(Class cls, SEL sel, IMP hook, IMP *origOut) {
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    if (origOut) *origOut = method_getImplementation(m);
    method_setImplementation(m, hook);
}

static void slSwizzleClass(Class cls, SEL sel, IMP hook, IMP *origOut) {
    if (!cls) return;
    Method m = class_getClassMethod(cls, sel);
    if (!m) return;
    if (origOut) *origOut = method_getImplementation(m);
    method_setImplementation(m, hook);
}

void SLDeviceEnvSpoofInit(NSString *machine,
                          NSString *deviceName,
                          NSString *systemVersion,
                          NSString *languageCode,
                          NSString *regionCode,
                          NSString *timeZoneName) {
    slMachine = slClean(machine);
    slDeviceName = slClean(deviceName);
    slSystemVersion = slClean(systemVersion);
    slLanguageCode = slClean(languageCode);
    slRegionCode = slClean(regionCode);
    slTimeZoneName = slClean(timeZoneName);

    // C 层 localtime() 也跟着时区走；关闭时恢复系统默认。
    if (slTimeZoneName.length > 0) {
        setenv("TZ", slTimeZoneName.UTF8String, 1);
    } else {
        unsetenv("TZ");
    }
    tzset();

    BOOL hasDeviceConfig = slMachine.length > 0 || slDeviceName.length > 0 || slSystemVersion.length > 0;
    BOOL hasLocaleConfig = slRegionCode.length > 0 || slTimeZoneName.length > 0;
    if (!hasDeviceConfig && !hasLocaleConfig) return;

    dispatch_once(&slDeviceEnvOnce, ^{
        void *sysctlSym = dlsym(RTLD_DEFAULT, "sysctlbyname");
        if (sysctlSym) {
            orig_sysctlbyname = (int (*)(const char *, void *, size_t *, void *, size_t))sysctlSym;
            litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, sysctlSym, (void *)sl_sysctlbyname, nil);
        }
        void *unameSym = dlsym(RTLD_DEFAULT, "uname");
        if (unameSym) {
            orig_uname = (int (*)(struct utsname *))unameSym;
            litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, unameSym, (void *)sl_uname, nil);
        }

        Class deviceClass = objc_getClass("UIDevice");
        slSwizzleInstance(deviceClass, @selector(model), (IMP)sl_UIDeviceModel, &orig_UIDeviceModel);
        slSwizzleInstance(deviceClass, @selector(name), (IMP)sl_UIDeviceName, &orig_UIDeviceName);
        slSwizzleInstance(deviceClass, @selector(systemVersion), (IMP)sl_UIDeviceSystemVersion, &orig_UIDeviceSystemVersion);

        slSwizzleClass([NSLocale class], @selector(currentLocale), (IMP)sl_NSLocaleCurrentLocale, &orig_NSLocaleCurrentLocale);
        slSwizzleClass([NSTimeZone class], @selector(systemTimeZone), (IMP)sl_NSTimeZoneSystemTimeZone, &orig_NSTimeZoneSystemTimeZone);
        slSwizzleClass([NSTimeZone class], @selector(localTimeZone), (IMP)sl_NSTimeZoneLocalTimeZone, &orig_NSTimeZoneLocalTimeZone);
    });
}
