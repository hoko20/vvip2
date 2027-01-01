// FileImportFix runtime for the SignInject tool.
//
// Injected as LC_LOAD_DYLIB into a target app's main executable when the
// project enables「修复文件导入」. Self-signed apps frequently hit a system
// restriction where SwiftUI's .fileImporter / UIDocumentPickerViewController
// in Open mode does nothing (the document picker view service rejects the
// call). Forcing every picker into Import / copy mode makes the picker open
// normally without changing the host app's code.
//
// Kept dependency-free (Foundation + UIKit + libSystem) so CI can compile it
// as a standalone dynamic library and it can be signed together with the IPA.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>

static IMP gOriginalInitWithDocumentTypesInMode = NULL;
static IMP gOriginalInitForOpeningContentTypesAsCopy = NULL;
static IMP gOriginalInitForOpeningContentTypes = NULL;

static id SIFileImportFix_initWithDocumentTypesInMode(id self, SEL _cmd, NSArray *types, UIDocumentPickerMode mode) {
    if (mode == UIDocumentPickerModeOpen) {
        mode = UIDocumentPickerModeImport;
    }
    id (*original)(id, SEL, NSArray *, UIDocumentPickerMode) =
        (id (*)(id, SEL, NSArray *, UIDocumentPickerMode))gOriginalInitWithDocumentTypesInMode;
    return original(self, _cmd, types, mode);
}

static id SIFileImportFix_initForOpeningContentTypesAsCopy(id self, SEL _cmd, NSArray *types, BOOL asCopy) {
    id (*original)(id, SEL, NSArray *, BOOL) =
        (id (*)(id, SEL, NSArray *, BOOL))gOriginalInitForOpeningContentTypesAsCopy;
    return original(self, _cmd, types, YES);
}

static id SIFileImportFix_initForOpeningContentTypes(id self, SEL _cmd, NSArray *types) {
    if (gOriginalInitForOpeningContentTypesAsCopy) {
        id (*asCopyOriginal)(id, SEL, NSArray *, BOOL) =
            (id (*)(id, SEL, NSArray *, BOOL))gOriginalInitForOpeningContentTypesAsCopy;
        return asCopyOriginal(self, @selector(initForOpeningContentTypes:asCopy:), types, YES);
    }
    id (*original)(id, SEL, NSArray *) =
        (id (*)(id, SEL, NSArray *))gOriginalInitForOpeningContentTypes;
    return original(self, _cmd, types);
}

static void SIFileImportFixSwap(Class cls, SEL sel, IMP replacement, IMP *original) {
    Method method = class_getInstanceMethod(cls, sel);
    if (!method || !replacement) {
        return;
    }
    *original = method_setImplementation(method, replacement);
}

__attribute__((constructor)) static void SIFileImportFixInit(void) {
    @autoreleasepool {
        Class pickerClass = NSClassFromString(@"UIDocumentPickerViewController");
        if (!pickerClass) {
            return;
        }
        // iOS 8 ~ 13 API: UIDocumentPickerModeOpen -> Import（复制一份到沙盒）
        SIFileImportFixSwap(pickerClass,
                            @selector(initWithDocumentTypes:inMode:),
                            (IMP)SIFileImportFix_initWithDocumentTypesInMode,
                            &gOriginalInitWithDocumentTypesInMode);
        // iOS 14+ API: initForOpeningContentTypes:asCopy: 强制 asCopy = YES
        SIFileImportFixSwap(pickerClass,
                            @selector(initForOpeningContentTypes:asCopy:),
                            (IMP)SIFileImportFix_initForOpeningContentTypesAsCopy,
                            &gOriginalInitForOpeningContentTypesAsCopy);
        // iOS 14+ API: initForOpeningContentTypes: 走 asCopy = YES 的实现
        SIFileImportFixSwap(pickerClass,
                            @selector(initForOpeningContentTypes:),
                            (IMP)SIFileImportFix_initForOpeningContentTypes,
                            &gOriginalInitForOpeningContentTypes);
        NSLog(@"[FileImportFix] UIDocumentPickerViewController hooks installed");
    }
}
