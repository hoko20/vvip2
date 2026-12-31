//
//  IDFV.m
//  LiveContainer
//
//  Created by s s on 2026/4/25.
//
@import Foundation;
@import ObjectiveC;

/// 每个容器独立的 IDFV。为 nil 时完全走系统原实现，不影响宿主。
static NSUUID *idForVendorUUID = nil;
static dispatch_once_t idfvHookOnce;
static NSUUID *(*orig_UIDeviceIDFV)(id, SEL) = NULL;

static NSUUID *sl_UIDeviceIDFV(id self, SEL _cmd) {
    if (idForVendorUUID) return idForVendorUUID;
    if (orig_UIDeviceIDFV) return orig_UIDeviceIDFV(self, _cmd);
    return nil;
}

static NSUUID *sl_LSApplicationWorkspaceIDFV(id self, SEL _cmd) {
    return idForVendorUUID;
}

void IDFVHookInit(NSUUID *uuid) {
    if (!uuid) return;
    idForVendorUUID = [uuid copy];

    // 只装一次 hook；连续启动不同 guest 时通过更新 idForVendorUUID 切换，
    // 避免 method_setImplementation 覆盖 orig 造成自递归。
    dispatch_once(&idfvHookOnce, ^{
        Class deviceClass = objc_getClass("UIDevice");
        if (deviceClass) {
            Method m = class_getInstanceMethod(deviceClass, @selector(identifierForVendor));
            if (m) {
                orig_UIDeviceIDFV = (NSUUID *(*)(id, SEL))method_getImplementation(m);
                method_setImplementation(m, (IMP)sl_UIDeviceIDFV);
            }
        }
        // LiveContainer 原版只处理了 LSApplicationWorkspace 的私有实例方法。
        // 判空保护：个别系统版本上类或方法不存在时直接返回，不能让 method_setImplementation(NULL) 崩掉。
        Class workspaceClass = objc_getClass("LSApplicationWorkspace");
        if (workspaceClass) {
            Method im = class_getInstanceMethod(workspaceClass, @selector(deviceIdentifierForVendor));
            if (im) {
                method_setImplementation(im, (IMP)sl_LSApplicationWorkspaceIDFV);
            }
            Method cm = class_getClassMethod(workspaceClass, @selector(deviceIdentifierForVendor));
            if (cm) {
                method_setImplementation(cm, (IMP)sl_LSApplicationWorkspaceIDFV);
            }
        }
    });
}
