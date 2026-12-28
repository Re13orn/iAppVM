#import "FoundationPrivate.h"
#import "LCMachOUtils.h"
#import "LCSharedUtils.h"
#import "UIKitPrivate.h"
#import "utils.h"
#import "iOSVMRuntime.h"
#import "IOSVMNetwork.h"
#import "IOSVMGuestSession.h"
#import "IOSVMDebugCompatibility.h"

#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <mach-o/dyld_images.h>
#include <objc/runtime.h>
#include <objc/message.h>

#include <dlfcn.h>
#include <errno.h>
#include <execinfo.h>
#include <signal.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <stdlib.h>
#include "../litehook/src/litehook.h"
#import "Tweaks/Tweaks.h"
#include <mach-o/ldsyms.h>

extern char **environ;
static int (*appMain)(int, char**, char**);
NSUserDefaults *lcUserDefaults;
NSUserDefaults *lcSharedDefaults;
NSString *lcAppGroupPath;
NSString* lcAppUrlScheme;
NSBundle* lcMainBundle;
NSDictionary* guestAppInfo;
NSDictionary* guestContainerInfo;
NSString* lcGuestAppId;
NSString* lcLaunchURL;
bool isLiveProcess = false;
bool isSharedBundle = false;
bool isSideStore = false;
bool sideStoreExist = false;

@implementation NSUserDefaults(LiveContainer)
+ (instancetype)lcUserDefaults {
    return lcUserDefaults;
}
+ (instancetype)lcSharedDefaults {
    if(!lcUserDefaults) {
        lcSharedDefaults = [[NSUserDefaults alloc] initWithSuiteName: [LCSharedUtils appGroupID]];
    }
    return lcSharedDefaults;
}
+ (NSString *)lcAppGroupPath {
    return lcAppGroupPath;
}
+ (NSString *)lcAppUrlScheme {
    return lcAppUrlScheme;
}
+ (NSBundle *)lcMainBundle {
    return lcMainBundle;
}
+ (NSDictionary *)guestAppInfo {
    return guestAppInfo;
}

+ (NSDictionary *)guestContainerInfo {
    return guestContainerInfo;
}

+ (bool)isLiveProcess {
    return isLiveProcess;
}
+ (bool)isSharedApp {
    return isSharedBundle;
}
+ (bool)isSideStore {
    return isSideStore;
}
+ (bool)sideStoreExist {
    return sideStoreExist;
}

+ (NSString*)lcGuestAppId {
    return lcGuestAppId;
}
+ (NSString*)lcLaunchURL {
    return lcLaunchURL;
}
@end

static NSString *IOSVMScreenshotRequestDirectory = nil;
static NSString *IOSVMScreenshotResultDirectory = nil;
static NSString *IOSVMScreenshotApp = nil;
static NSString *IOSVMScreenshotContainer = nil;
static dispatch_source_t IOSVMScreenshotTimer = nil;

typedef __unsafe_unretained id (*IOSVMMessageSendObject)(id, SEL);
typedef BOOL (*IOSVMMessageSendBool)(id, SEL);
typedef CGRect (*IOSVMMessageSendRect)(id, SEL);
typedef BOOL (*IOSVMDrawHierarchy)(id, SEL, CGRect, BOOL);
typedef void (*IOSVMBeginImageContext)(CGSize, BOOL, CGFloat);
typedef id (*IOSVMGetImageContext)(void);
typedef void (*IOSVMEndImageContext)(void);
typedef NSData *(*IOSVMImagePNGRepresentation)(id);

static NSArray *IOSVMGuestWindows(void) {
    Class appClass = NSClassFromString(@"UIApplication");
    if (!appClass) return nil;
    id app = ((IOSVMMessageSendObject)objc_msgSend)((id)appClass, sel_registerName("sharedApplication"));
    if (!app) return nil;
    id result = ((IOSVMMessageSendObject)objc_msgSend)(app, sel_registerName("windows"));
    return [result isKindOfClass:NSArray.class] ? result : nil;
}

static id IOSVMCurrentGuestWindow(void) {
    id fallback = nil;
    for (id window in IOSVMGuestWindows()) {
        if (![window isKindOfClass:NSClassFromString(@"UIWindow")]) continue;
        if (((IOSVMMessageSendBool)objc_msgSend)(window, sel_registerName("isHidden"))) continue;
        if (!fallback) fallback = window;
        if (((IOSVMMessageSendBool)objc_msgSend)(window, sel_registerName("isKeyWindow"))) return window;
    }
    return fallback;
}

static NSData *IOSVMCaptureGuestWindowPNG(NSString **errorMessage) {
    id window = IOSVMCurrentGuestWindow();
    if (!window) {
        if (errorMessage) *errorMessage = @"测试窗口尚未建立。";
        return nil;
    }
    IOSVMBeginImageContext begin = (IOSVMBeginImageContext)dlsym(RTLD_DEFAULT, "UIGraphicsBeginImageContextWithOptions");
    IOSVMGetImageContext getImage = (IOSVMGetImageContext)dlsym(RTLD_DEFAULT, "UIGraphicsGetImageFromCurrentImageContext");
    IOSVMEndImageContext end = (IOSVMEndImageContext)dlsym(RTLD_DEFAULT, "UIGraphicsEndImageContext");
    IOSVMImagePNGRepresentation pngRepresentation = (IOSVMImagePNGRepresentation)dlsym(RTLD_DEFAULT, "UIImagePNGRepresentation");
    if (!begin || !getImage || !end || !pngRepresentation) {
        if (errorMessage) *errorMessage = @"测试进程中没有可用的 UIKit 绘图接口。";
        return nil;
    }
    CGRect bounds = ((IOSVMMessageSendRect)objc_msgSend)(window, sel_registerName("bounds"));
    if (bounds.size.width <= 0 || bounds.size.height <= 0) {
        if (errorMessage) *errorMessage = @"测试窗口尺寸无效。";
        return nil;
    }
    begin(bounds.size, NO, 0.0);
    ((IOSVMDrawHierarchy)objc_msgSend)(window, sel_registerName("drawViewHierarchyInRect:afterScreenUpdates:"), bounds, YES);
    id image = getImage();
    end();
    if (!image) {
        if (errorMessage) *errorMessage = @"绘制测试窗口失败。";
        return nil;
    }
    NSData *png = pngRepresentation(image);
    if (!png.length) {
        if (errorMessage) *errorMessage = @"编码测试窗口截图失败。";
        return nil;
    }
    return png;
}

static void IOSVMFinishScreenshotRequest(NSString *requestID, NSURL *claimedURL) {
    NSString *captureError = nil;
    NSData *png = IOSVMCaptureGuestWindowPNG(&captureError);
    NSMutableDictionary *result = [@{
        @"id": requestID,
        @"app": IOSVMScreenshotApp,
        @"container": IOSVMScreenshotContainer,
        @"capturedAt": @(NSDate.date.timeIntervalSince1970)
    } mutableCopy];
    NSURL *resultDirectory = [NSURL fileURLWithPath:IOSVMScreenshotResultDirectory isDirectory:YES];
    NSError *writeError = nil;
    if (png) {
        NSURL *imageURL = [resultDirectory URLByAppendingPathComponent:[requestID stringByAppendingString:@".png"]];
        if ([png writeToURL:imageURL options:NSDataWritingAtomic error:&writeError]) {
            [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions:@0600} ofItemAtPath:imageURL.path error:nil];
            result[@"status"] = @"ok";
            result[@"bytes"] = @(png.length);
        } else {
            result[@"status"] = @"error";
            result[@"error"] = writeError.localizedDescription ?: @"无法写入测试窗口截图。";
        }
    } else {
        result[@"status"] = @"error";
        result[@"error"] = captureError ?: @"无法截取测试窗口。";
    }
    NSData *resultData = [NSJSONSerialization dataWithJSONObject:result options:NSJSONWritingSortedKeys error:nil];
    NSURL *resultURL = [resultDirectory URLByAppendingPathComponent:[requestID stringByAppendingString:@".json"]];
    if (resultData) {
        [resultData writeToURL:resultURL options:NSDataWritingAtomic error:nil];
        [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions:@0600} ofItemAtPath:resultURL.path error:nil];
    }
    [NSFileManager.defaultManager removeItemAtURL:claimedURL error:nil];
}

static void IOSVMPollScreenshotRequests(void) {
    if (!NSClassFromString(@"UIApplication")) return;
    NSArray<NSURL *> *requests = [NSFileManager.defaultManager contentsOfDirectoryAtURL:[NSURL fileURLWithPath:IOSVMScreenshotRequestDirectory isDirectory:YES]
                                                                              includingPropertiesForKeys:nil
                                                                                                 options:NSDirectoryEnumerationSkipsHiddenFiles
                                                                                                   error:nil];
    for (NSURL *file in requests) {
        if (![file.pathExtension isEqualToString:@"json"]) continue;
        NSData *data = [NSData dataWithContentsOfURL:file];
        if (!data.length || data.length > 65536) continue;
        NSDictionary *request = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![request isKindOfClass:NSDictionary.class]) continue;
        NSString *requestID = request[@"id"];
        if (![requestID isKindOfClass:NSString.class]) continue;
        NSUUID *identifier = [[NSUUID alloc] initWithUUIDString:requestID];
        if (!identifier || ![file.lastPathComponent isEqualToString:[requestID stringByAppendingString:@".json"]]) continue;
        NSTimeInterval deadline = [request[@"deadline"] doubleValue];
        if (deadline <= 0 || deadline < NSDate.date.timeIntervalSince1970) {
            [NSFileManager.defaultManager removeItemAtURL:file error:nil];
            continue;
        }
        if (![request[@"app"] isEqual:IOSVMScreenshotApp] ||
            ![request[@"container"] isEqual:IOSVMScreenshotContainer]) continue;
        NSURL *claimed = [file.URLByDeletingLastPathComponent URLByAppendingPathComponent:[requestID stringByAppendingString:@".processing"]];
        if (![NSFileManager.defaultManager moveItemAtURL:file toURL:claimed error:nil]) continue;
        dispatch_async(dispatch_get_main_queue(), ^{
            IOSVMFinishScreenshotRequest(requestID, claimed);
        });
        return;
    }
}

static void IOSVMStartGuestScreenshotResponder(NSString *app, NSString *container, NSString *homePath) {
    if (!app.length || !container.length || !homePath.length) return;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        IOSVMScreenshotApp = [app copy];
        IOSVMScreenshotContainer = [container copy];
        NSURL *root = [[NSURL fileURLWithPath:homePath isDirectory:YES]
            URLByAppendingPathComponent:@"Library/iOSVM/MCP/Screenshots" isDirectory:YES];
        NSURL *requests = [root URLByAppendingPathComponent:@"requests" isDirectory:YES];
        NSURL *results = [root URLByAppendingPathComponent:@"results" isDirectory:YES];
        NSFileManager *fm = NSFileManager.defaultManager;
        for (NSURL *directory in @[root, requests, results]) {
            [fm createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions:@0700} error:nil];
            [fm setAttributes:@{NSFilePosixPermissions:@0700} ofItemAtPath:directory.path error:nil];
        }
        IOSVMScreenshotRequestDirectory = requests.path;
        IOSVMScreenshotResultDirectory = results.path;
        dispatch_queue_t queue = dispatch_queue_create("com.iappvm.guest-screenshot", DISPATCH_QUEUE_SERIAL);
        IOSVMScreenshotTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
        dispatch_source_set_timer(IOSVMScreenshotTimer,
                                  dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC),
                                  50 * NSEC_PER_MSEC,
                                  15 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(IOSVMScreenshotTimer, ^{
            @autoreleasepool { IOSVMPollScreenshotRequests(); }
        });
        dispatch_resume(IOSVMScreenshotTimer);
    });
}

static BOOL checkJITEnabled() {
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
    return YES;
#else
    if([lcUserDefaults boolForKey:@"LCIgnoreJITOnLaunch"]) {
        return NO;
    }
    // check if jailbroken
    if (access("/usr/lib/systemhook.dylib", R_OK) == 0) {
        return YES;
    }
    
    // check csflags
    int flags;
    csops(getpid(), 0, &flags, sizeof(flags));
    return (flags & CS_DEBUGGED) != 0;
#endif
}

static uint64_t rnd64(uint64_t v, uint64_t r) {
    r--;
    return (v + r) & ~r;
}

void overwriteMainCFBundle(void) {
    // Overwrite CFBundleGetMainBundle
    uint32_t *pc = (uint32_t *)CFBundleGetMainBundle;
    void **mainBundleAddr = 0;
    
#if !TARGET_OS_SIMULATOR
    if(@available(iOS 27.0, *)) {
        // at least in iOS 27.0 db1, the logic is inversed and the __mainBundle is right after the first tbz instruction
        while (true) {
            bool isTbz = ((*pc) & 0x7F000000) == 0x36000000;
            if (isTbz) {
                // adrp <- pc-1
                // tbz <- pc
                // ldr  <- addr
                mainBundleAddr = (void **)aarch64_emulate_adrp_ldr(*(pc-1), *(uint32_t *)(pc+1), (uint64_t)(pc-1));
                break;
            }
            ++pc;
        }
    } else {
#endif
        while (true) {
            uint64_t addr = aarch64_get_tbnz_jump_address(*pc, (uint64_t)pc);
            if (addr) {
                // adrp <- pc-1
                // tbnz <- pc
                // ...
                // ldr  <- addr
                mainBundleAddr = (void **)aarch64_emulate_adrp_ldr(*(pc-1), *(uint32_t *)addr, (uint64_t)(pc-1));
                break;
            }
            ++pc;
        }
#if !TARGET_OS_SIMULATOR
    }
#endif
    assert(mainBundleAddr != NULL);
    *mainBundleAddr = (__bridge void *)NSBundle.mainBundle._cfBundle;
}

void overwriteMainNSBundle(NSBundle *newBundle) {
    // Overwrite NSBundle.mainBundle
    // iOS 16: x19 is _MergedGlobals
    // iOS 17: x19 is _MergedGlobals+4

    NSString *oldPath = NSBundle.mainBundle.executablePath;
    uint32_t *mainBundleImpl = (uint32_t *)method_getImplementation(class_getClassMethod(NSBundle.class, @selector(mainBundle)));
    for (int i = 0; i < 20; i++) {
        void **_MergedGlobals = (void **)aarch64_emulate_adrp_add(mainBundleImpl[i], mainBundleImpl[i+1], (uint64_t)&mainBundleImpl[i]);
        if (!_MergedGlobals) continue;

        // In iOS 17, adrp+add gives _MergedGlobals+4, so it uses ldur instruction instead of ldr
        if ((mainBundleImpl[i+4] & 0xFF000000) == 0xF8000000) {
            uint64_t ptr = (uint64_t)_MergedGlobals - 4;
            _MergedGlobals = (void **)ptr;
        }

        for (int mgIdx = 0; mgIdx < 20; mgIdx++) {
            if (_MergedGlobals[mgIdx] == (__bridge void *)NSBundle.mainBundle) {
                _MergedGlobals[mgIdx] = (__bridge void *)newBundle;
                break;
            }
        }
    }

    assert(![NSBundle.mainBundle.executablePath isEqualToString:oldPath]);
}

typedef struct {
    void *gap_0x0[2];                  // 0x00, 0x08
    char *mainExecutablePath_old;      // 0x10
    void *gap_0x18;                    // 0x18
    char *mainExecutablePath_18_4;     // 0x20
    size_t mainExecutablePathLen_27_0; // 0x28
} DyldConfig;
typedef struct {
    void *gap_0x0;
    DyldConfig *dyldConfig;
} DyldAPI;

int hook__NSGetExecutablePath_overwriteExecPath(DyldAPI* dyldApiInstancePtr, char* newPath, uint32_t* bufsize) {
    assert(dyldApiInstancePtr != 0);
    DyldConfig* dyldConfig = dyldApiInstancePtr->dyldConfig;
    assert(dyldConfig != 0);
    
    char** mainExecutablePathPtr = 0;
    // mainExecutablePath is at 0x10 for iOS 15~18.3.2, 0x20 for iOS 18.4+
    if(dyldConfig->mainExecutablePath_old != 0 && dyldConfig->mainExecutablePath_old[0] == '/') {
        mainExecutablePathPtr = &(dyldConfig->mainExecutablePath_old);
    } else if (dyldConfig->mainExecutablePath_18_4 != 0 && dyldConfig->mainExecutablePath_18_4[0] == '/') {
        mainExecutablePathPtr = &(dyldConfig->mainExecutablePath_18_4);
    } else {
        assert(mainExecutablePathPtr != 0);
    }

    kern_return_t ret = builtin_vm_protect(mach_task_self(), (mach_vm_address_t)dyldConfig, sizeof(dyldConfig), false, PROT_READ | PROT_WRITE);
    if(ret != KERN_SUCCESS) {
        assert(os_tpro_is_supported());
        os_thread_self_restrict_tpro_to_rw();
    }
    *mainExecutablePathPtr = newPath;
    
    // in iOS 27, the length is also cached, it's at +0x28
    if(@available(iOS 27.0, *)) {
        dyldConfig->mainExecutablePathLen_27_0 = strlen(newPath);
    }
    
    if(ret != KERN_SUCCESS) {
        os_thread_self_restrict_tpro_to_ro();
    }

    return 0;
}

void overwriteExecPath(const char *newExecPath) {
    // dyld4 stores executable path in a different place (iOS 15.0 +)
    // https://github.com/apple-oss-distributions/dyld/blob/ce1cc2088ef390df1c48a1648075bbd51c5bbc6a/dyld/DyldAPIs.cpp#L802
    int (*orig__NSGetExecutablePath)(void* dyldPtr, char* buf, uint32_t* bufsize);
    performHookDyldApi("_NSGetExecutablePath", 2, (void**)&orig__NSGetExecutablePath, hook__NSGetExecutablePath_overwriteExecPath);
    _NSGetExecutablePath((char*)newExecPath, NULL);
    // put the original function back
    performHookDyldApi("_NSGetExecutablePath", 2, (void**)&orig__NSGetExecutablePath, orig__NSGetExecutablePath);
}

static void *getAppEntryPoint(void *handle) {
    uint32_t entryoff = 0;
    const struct mach_header_64 *header = (struct mach_header_64 *)getGuestAppHeader();
    uint8_t *imageHeaderPtr = (uint8_t*)header + sizeof(struct mach_header_64);
    struct load_command *command = (struct load_command *)imageHeaderPtr;
    for(int i = 0; i < header->ncmds; ++i) {
        if(command->cmd == LC_MAIN) {
            struct entry_point_command ucmd = *(struct entry_point_command *)imageHeaderPtr;
            entryoff = ucmd.entryoff;
            break;
        }
        imageHeaderPtr += command->cmdsize;
        command = (struct load_command *)imageHeaderPtr;
    }
    assert(entryoff > 0);
    return (void *)header + entryoff;
}

// The Tweaks folder can be created by desktop tooling (devicectl transfers) or
// by an older installation, with a POSIX owner that no longer matches this
// process. Reads still succeed, but creating a file inside fails with EACCES
// without any sandbox trace, and the guest then dies with "Library not
// loaded: @loader_path/../../Tweaks/TweakLoader.dylib". The parent
// (Documents or the app group) stays writable, so the foreign folder is
// swapped for a copy owned by this process; the original is kept as a
// hidden backup.
static BOOL copyTweakEntry(NSString *source, NSString *destination) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDictionary *attrs = [fm attributesOfItemAtPath:source error:nil];
    NSString *type = attrs[NSFileType];
    if (!type) {
        return NO;
    }
    // Host-managed links (a stale TweakLoader.dylib pointing into an older
    // bundle) are recreated by the caller after the swap, not copied.
    if ([type isEqualToString:NSFileTypeSymbolicLink]) {
        return YES;
    }
    if ([type isEqualToString:NSFileTypeDirectory]) {
        if (![fm createDirectoryAtPath:destination withIntermediateDirectories:YES attributes:nil error:nil]) {
            return NO;
        }
        for (NSString *child in [fm contentsOfDirectoryAtPath:source error:nil]) {
            if (!copyTweakEntry([source stringByAppendingPathComponent:child],
                                [destination stringByAppendingPathComponent:child])) {
                return NO;
            }
        }
        return YES;
    }
    if ([type isEqualToString:NSFileTypeRegular]) {
        return [fm copyItemAtPath:source toPath:destination error:nil];
    }
    return NO;
}

static BOOL publishOwnedTweakFolder(NSString *tweakFolder) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *parent = tweakFolder.stringByDeletingLastPathComponent;
    NSString *nonce = NSUUID.UUID.UUIDString;
    NSString *stage = [parent stringByAppendingPathComponent:[@".tweaks-repair-" stringByAppendingString:nonce]];
    NSString *backup = [parent stringByAppendingPathComponent:[@".tweaks-backup-" stringByAppendingString:nonce]];
    if (![fm createDirectoryAtPath:stage withIntermediateDirectories:NO attributes:nil error:nil]) {
        NSLog(@"[LCBootstrap] tweak repair stage create failed");
        return NO;
    }
    for (NSString *item in [fm contentsOfDirectoryAtPath:tweakFolder error:nil]) {
        if (!copyTweakEntry([tweakFolder stringByAppendingPathComponent:item],
                            [stage stringByAppendingPathComponent:item])) {
            NSLog(@"[LCBootstrap] tweak repair copy failed for %@", item);
            [fm removeItemAtPath:stage error:nil];
            return NO;
        }
    }
    errno = 0;
    if (rename(tweakFolder.UTF8String, backup.UTF8String) != 0) {
        int renameErrno = errno;
        NSLog(@"[LCBootstrap] tweak repair rename failed errno=%d", renameErrno);
        [fm removeItemAtPath:stage error:nil];
        return NO;
    }
    errno = 0;
    if (rename(stage.UTF8String, tweakFolder.UTF8String) != 0) {
        int renameErrno = errno;
        NSLog(@"[LCBootstrap] tweak repair publish failed errno=%d", renameErrno);
        rename(backup.UTF8String, tweakFolder.UTF8String);
        return NO;
    }
    NSLog(@"[LCBootstrap] repaired tweak folder ownership for %@ (backup %@)",
          tweakFolder.lastPathComponent, backup.lastPathComponent);
    return YES;
}

static NSString* invokeAppMain(NSString *selectedApp, NSString *selectedContainer, int argc, char *argv[]) {
    NSString *appError = nil;
    // Test builds clear a stale "wait for debugger" toggle: leaving it on makes
    // every guest launch sleep past the 20s process-launch watchdog (0x8BADF00D)
    // on device, which looks like a black screen instead of a debug pause.
    if ([[lcUserDefaults objectForKey:@"LCWaitForDebugger"] boolValue]
        && [NSBundle.mainBundle.infoDictionary[@"IOSVMTestWindowsEnabled"] boolValue]) {
        [lcUserDefaults setBool:NO forKey:@"LCWaitForDebugger"];
    }
    if([[lcUserDefaults objectForKey:@"LCWaitForDebugger"] boolValue]) {
        sleep(100);
    }
    // A Mac can sign a private guest with the host's certificate, keeping its
    // private key off the phone. This explicit mode still requires the kernel's
    // library-validation check; it does not enable unsigned code or JIT.
    NSString *codeCacheRoot = nil;
    if (isLiveProcess && getenv("LC_CODE_CACHE_ROOT") && getenv("LP_HOME_PATH")) {
        NSString *candidate = [NSString stringWithUTF8String:getenv("LC_CODE_CACHE_ROOT")].stringByStandardizingPath.stringByResolvingSymlinksInPath;
        NSString *permitted = [[NSString stringWithUTF8String:getenv("LP_HOME_PATH")] stringByAppendingPathComponent:@"Documents/iOSVMCodeCache"].stringByStandardizingPath.stringByResolvingSymlinksInPath;
        if (![candidate hasPrefix:[permitted stringByAppendingString:@"/"]]) return @"测试窗口的代码缓存路径无效。";
        codeCacheRoot = candidate;
    }
    NSString *privateBundlePath = [[NSString stringWithFormat:@"%s/Documents/Applications", getenv("LC_HOME_PATH")] stringByAppendingPathComponent:selectedApp];
    if (codeCacheRoot) privateBundlePath = [[codeCacheRoot stringByAppendingPathComponent:@"Applications"] stringByAppendingPathComponent:selectedApp];
    BOOL externallySigned = NO;
    if (!isSideStore) {
        NSString *guestPath = privateBundlePath;
        NSDictionary *externalInfo = [NSDictionary dictionaryWithContentsOfFile:[guestPath stringByAppendingPathComponent:@"LCAppInfo.plist"]];
        NSString *requestPath = [[NSString stringWithFormat:@"%s/Documents/iOSVM/SigningRequests", getenv("LC_HOME_PATH")]
            stringByAppendingPathComponent:[selectedApp stringByAppendingString:@".json"]];
        NSData *requestData = [NSData dataWithContentsOfFile:requestPath options:NSDataReadingMappedIfSafe error:nil];
        if (requestData.length > 262144) requestData = nil;
        NSDictionary *request = requestData ? [NSJSONSerialization JSONObjectWithData:requestData options:0 error:nil] : nil;
        NSString *signingGeneration = [externalInfo[@"IOSVMSigningGeneration"] isKindOfClass:NSString.class] ? externalInfo[@"IOSVMSigningGeneration"] : nil;
        BOOL requestReady = [request[@"state"] isEqual:@"ready"] &&
            (!signingGeneration || [request[@"id"] isEqual:signingGeneration]);
        if ([externalInfo[@"IOSVMNeedsExternalSigning"] boolValue] || (request[@"state"] && !requestReady)) {
            return @"此 App 尚未完成签名。请返回管理页，在 Frida 调试中完成手机签名，或使用电脑签名。";
        }
        if ([externalInfo[@"IOSVMExternallySigned"] boolValue] || [externalInfo[@"IOSVMDeviceSigned"] boolValue]) {
            NSDictionary *bundleInfo = [NSDictionary dictionaryWithContentsOfFile:[guestPath stringByAppendingPathComponent:@"Info.plist"]];
            NSString *executable = bundleInfo[@"CFBundleExecutable"];
            if (!executable || !checkCodeSignature([guestPath stringByAppendingPathComponent:executable].fileSystemRepresentation)) {
                return @"The externally signed guest did not pass iOS library validation. Sign it on the Mac using the host's certificate and transfer it again.";
            }
            externallySigned = YES;
        }
    }
    if (!LCSharedUtils.certificatePassword && !isSideStore && !externallySigned) {
#if !TARGET_OS_SIMULATOR
        if(@available(iOS 26.0 ,*))  {
            return @"JITLess mode is required since iOS 26. Please set it up in settings. \nPlease go to LiveContainer settings -> tap \"Import Certificate from SideStore\" / \"Import Certificate\"";
        }
#endif
        // First of all, let's check if we have JIT
        for (int i = 0; i < 10 && !checkJITEnabled(); i++) {
            usleep(1000*100);
        }
        if (!checkJITEnabled()) {
            appError = @"JIT was not enabled. If you want to use LiveContainer without JIT, setup JITLess mode in settings.";
            return appError;
        }
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *docPath = [NSString stringWithFormat:@"%s/Documents", getenv("LC_HOME_PATH")];
    
    NSURL *appGroupFolder = nil;
    
    NSString *bundlePath = 0;
    if(!isSideStore) {
        bundlePath = privateBundlePath;
    } else if (isLiveProcess) {
        bundlePath = [[NSBundle.mainBundle.bundleURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"] path];
    } else {
        bundlePath = [[NSBundle.mainBundle.bundleURL URLByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"] path];
    }
    

    guestAppInfo = [NSDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/LCAppInfo.plist", bundlePath]];

    // not found locally, let's look for the app in shared folder
    if(!guestAppInfo) {
        NSURL *appGroupPath = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:[LCSharedUtils appGroupID]];
        appGroupFolder = [appGroupPath URLByAppendingPathComponent:@"LiveContainer"];
        bundlePath = [NSString stringWithFormat:@"%@/Applications/%@", appGroupFolder.path, selectedApp];
        guestAppInfo = [NSDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/LCAppInfo.plist", bundlePath]];
        isSharedBundle = true;
    }
    
    if(!guestAppInfo) {
        return @"App bundle not found! Unable to read LCAppInfo.plist.";
    }
    
    if([guestAppInfo[@"doUseLCBundleId"] boolValue] ) {
        NSMutableDictionary* infoPlist = [NSMutableDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/Info.plist", bundlePath]];
        CFErrorRef error = NULL;
        void* taskSelf = SecTaskCreateFromSelf(NULL);
        CFTypeRef value = SecTaskCopyValueForEntitlement(taskSelf, CFSTR("application-identifier"), &error);
        CFRelease(taskSelf);
        if (value) {
            NSString *entStr = (__bridge NSString *)value;
            CFRelease(value);
            NSRange dotRange = [entStr rangeOfString:@"."];
            if (dotRange.location != NSNotFound) {
                NSString *expectedBundleId = [entStr substringFromIndex:dotRange.location + 1];
                if(![infoPlist[@"CFBundleIdentifier"] isEqualToString:expectedBundleId]) {
                    infoPlist[@"CFBundleIdentifier"] = expectedBundleId;
                    [infoPlist writeBinToFile:[NSString stringWithFormat:@"%@/Info.plist", bundlePath] atomically:YES];
                }
            }
        }
    }
    
    NSBundle *appBundle = [[NSBundle alloc] initWithPathForMainBundle:bundlePath];
    
    if(!appBundle) {
        return @"App not found";
    }
    
    // find container in Info.plist
    NSString* dataUUID = selectedContainer;
    if(!dataUUID) {
        dataUUID = guestAppInfo[@"LCDataUUID"];
    }

    if(dataUUID == nil) {
        return @"Container not found!";
    }
    
    if(isLiveProcess && !isSideStore) {
        lcAppUrlScheme = [lcUserDefaults stringForKey:@"hostUrlScheme"];
        [lcUserDefaults removeObjectForKey:@"hostUrlScheme"];
    }
    
    NSError *error;

    // Setup tweak loader
    NSString *tweakFolder = nil;
    if (isSharedBundle) {
        tweakFolder = [appGroupFolder.path  stringByAppendingPathComponent:@"Tweaks"];
    } else {
        tweakFolder = [(codeCacheRoot ?: docPath) stringByAppendingPathComponent:@"Tweaks"];
    }
    setenv("LC_GLOBAL_TWEAKS_FOLDER", tweakFolder.UTF8String, 1);

    // Update TweakLoader symlink
    NSString *tweakLoaderPath = [tweakFolder stringByAppendingPathComponent:@"TweakLoader.dylib"];
    NSString *tweakLoaderTarget = nil;
    {
        NSString *bundlePath = NSBundle.mainBundle.bundlePath;
        if([bundlePath hasSuffix:@"PlugIns/LiveProcess.appex"]) {
            // traverse back to LiveContainer.app
            bundlePath = bundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
        }
        tweakLoaderTarget = [bundlePath stringByAppendingPathComponent:@"Frameworks/TweakLoader.dylib"];
    }
    {
        struct stat folderStat = {0};
        BOOL haveFolderStat = lstat(tweakFolder.UTF8String, &folderStat) == 0;
        BOOL loaderExists = [fm fileExistsAtPath:tweakLoaderPath];
        NSLog(@"[LCBootstrap] tweak folder %@ uid=%d mode=%o loaderExists=%d home=%s",
              tweakFolder, haveFolderStat ? folderStat.st_uid : -1,
              haveFolderStat ? folderStat.st_mode : 0, loaderExists, getenv("LC_HOME_PATH"));
    }
    if (![fm fileExistsAtPath:tweakLoaderPath]) {
        remove(tweakLoaderPath.UTF8String);
        errno = 0;
        symlink(tweakLoaderTarget.UTF8String, tweakLoaderPath.UTF8String);
        int symlinkErrno = errno;
        if (![fm fileExistsAtPath:tweakLoaderPath]) {
            struct stat tweakStat = {0};
            BOOL haveStat = lstat(tweakFolder.UTF8String, &tweakStat) == 0;
            NSDictionary *itemAttrs = [fm attributesOfItemAtPath:tweakLoaderPath error:nil];
            NSLog(@"[LCBootstrap] TweakLoader symlink failed errno=%d for %@ (folder uid=%d euid=%d mode=%o exists=%d)",
                  symlinkErrno, tweakFolder, haveStat ? tweakStat.st_uid : -1, getuid(),
                  haveStat ? tweakStat.st_mode : 0, itemAttrs != nil);
            if (symlinkErrno == ENOENT) {
                [fm createDirectoryAtPath:tweakFolder withIntermediateDirectories:YES attributes:nil error:nil];
            } else if (symlinkErrno == EACCES || symlinkErrno == EPERM || symlinkErrno == EROFS || symlinkErrno == EEXIST) {
                // Case 1: we own the folder but its mode denies write (desktop
                // transfers often publish trees without owner-write bits).
                // Case 2: the folder (or a stale link inside it) is owned by a
                // different uid; swap it for a copy owned by this process so
                // the retry below can create the link.
                if (haveStat && tweakStat.st_uid == getuid() && chmod(tweakFolder.UTF8String, 0755) == 0) {
                    NSLog(@"[LCBootstrap] restored owner-write on tweak folder");
                } else {
                    publishOwnedTweakFolder(tweakFolder);
                }
            }
            remove(tweakLoaderPath.UTF8String);
            errno = 0;
            symlink(tweakLoaderTarget.UTF8String, tweakLoaderPath.UTF8String);
            int retryErrno = errno;
            if (![fm fileExistsAtPath:tweakLoaderPath]) {
                NSLog(@"[LCBootstrap] TweakLoader symlink still missing after repair errno=%d", retryErrno);
            }
        }
    }

    // If JIT is enabled, bypass library validation so we can load arbitrary binaries
    bool isJitEnabled = checkJITEnabled();
    if (isJitEnabled) {
        init_bypassDyldLibValidation();
    }

    // Locate dyld image name address
    const char **path = _CFGetProcessPath();
    const char *oldPath = *path;
    
    // Overwrite @executable_path
    const char *appExecPath = appBundle.executablePath.fileSystemRepresentation;
    *path = appExecPath;
    overwriteExecPath(appExecPath);
    
    // Overwrite NSUserDefaults
    if([guestAppInfo[@"doUseLCBundleId"] boolValue]) {
        lcGuestAppId = guestAppInfo[@"LCOrignalBundleIdentifier"];
    } else {
        lcGuestAppId = appBundle.bundleIdentifier;
        
    }

    // Overwrite home and tmp path
    NSString *newHomePath = nil;
    NSArray<NSDictionary*>* containers = guestAppInfo[@"LCContainers"];
    NSURL* bookmarkURL = nil;

    // see if the container contains a bookmark. if so, resolve it and report error upon failure.
    if(containers && [containers isKindOfClass:NSArray.class]) {
        for(NSDictionary* container in containers){
            if(![container isKindOfClass:NSDictionary.class]) {
                continue;
            }
            if([container[@"folderName"] isEqualToString:dataUUID]) {
                NSData* bookmarkData = container[@"bookmarkData"];
                if(bookmarkData && [bookmarkData isKindOfClass:NSData.class]) {
                    // we will be killed by watchdog before timedout, so we set this error beforehand.
                    [lcUserDefaults setObject:@"Bookmark resolution timed out. Is the data storage offline?" forKey:@"error"];
                    NSError* err = nil;
                    BOOL isStale = false;
                    bookmarkURL = [NSURL URLByResolvingBookmarkData:bookmarkData options:0 relativeToURL:nil bookmarkDataIsStale:&isStale error:&err];
                    bool access = [bookmarkURL startAccessingSecurityScopedResource];
                    if(!bookmarkURL || !access) {
                        return [@"Bookmark resolution failed or unable to access the container. You might need to readd the data storage. %@" stringByAppendingString:err.localizedDescription];
                    }
                    [lcUserDefaults removeObjectForKey:@"error"];
                }
                break;
            }
        }
    }
    
    if(isSideStore) {
        if(isLiveProcess) {
            newHomePath = [lcUserDefaults stringForKey:@"specifiedSideStoreContainerPath"];;
            [lcUserDefaults removeObjectForKey:@"specifiedSideStoreContainerPath"];
        } else {
            newHomePath = [docPath stringByAppendingPathComponent:@"SideStore"];
        }
    } else if (bookmarkURL) {
        newHomePath = bookmarkURL.path;
    } else if(isSharedBundle) {
        newHomePath = [NSString stringWithFormat:@"%@/Data/Application/%@", appGroupFolder.path, dataUUID];
        
    } else {
        newHomePath = [NSString stringWithFormat:@"%@/Data/Application/%@", docPath, dataUUID];
    }
    
    
    NSString *newTmpPath = [newHomePath stringByAppendingPathComponent:@"tmp"];
    remove(newTmpPath.UTF8String);
    symlink(getenv("TMPDIR"), newTmpPath.UTF8String);
    
    if([guestAppInfo[@"doSymlinkInbox"] boolValue]) {
        NSString* inboxSymlinkPath = [NSString stringWithFormat:@"%s/%@-Inbox", getenv("TMPDIR"), [appBundle bundleIdentifier]];
        NSString* inboxPath = [newHomePath stringByAppendingPathComponent:@"Inbox"];
        
        if (![fm fileExistsAtPath:inboxPath]) {
            [fm createDirectoryAtPath:inboxPath withIntermediateDirectories:YES attributes:nil error:&error];
        }
        if([fm fileExistsAtPath:inboxSymlinkPath]) {
            NSString* fileType = [fm attributesOfItemAtPath:inboxSymlinkPath error:&error][NSFileType];
            if(fileType == NSFileTypeDirectory) {
                NSArray* contents = [fm contentsOfDirectoryAtPath:inboxSymlinkPath error:&error];
                for(NSString* content in contents) {
                    [fm moveItemAtPath:[inboxSymlinkPath stringByAppendingPathComponent:content] toPath:[inboxPath stringByAppendingPathComponent:content] error:&error];
                }
                [fm removeItemAtPath:inboxSymlinkPath error:&error];
            }
        }
        

        symlink(inboxPath.UTF8String, inboxSymlinkPath.UTF8String);
    } else {
        NSString* inboxSymlinkPath = [NSString stringWithFormat:@"%s/%@-Inbox", getenv("TMPDIR"), [appBundle bundleIdentifier]];
        NSDictionary* targetAttribute = [fm attributesOfItemAtPath:inboxSymlinkPath error:&error];
        if(targetAttribute) {
            if(targetAttribute[NSFileType] == NSFileTypeSymbolicLink) {
                [fm removeItemAtPath:inboxSymlinkPath error:&error];
            }
        }

    }
    
    setenv("CFFIXED_USER_HOME", newHomePath.UTF8String, 1);
    setenv("HOME", newHomePath.UTF8String, 1);
    if (isLiveProcess) {
        IOSVMStartGuestScreenshotResponder(selectedApp, dataUUID, newHomePath);
    }
    // we don't change TMP's env in case some apps clear cache by directly deleting the tmp folder,
    // which if symlinked, the new tmp cannot be recreated (#1040, #1125) or the app may camplain about the tmp folder being a symlimk (#884)

    // Setup directories
    NSArray *dirList = @[@"Library/Caches", @"Library/Cookies", @"Documents", @"SystemData"];
    for (NSString *dir in dirList) {
        NSString *dirPath = [newHomePath stringByAppendingPathComponent:dir];
        [fm createDirectoryAtPath:dirPath withIntermediateDirectories:YES attributes:nil error:nil];
    }
    
    NSString* containerInfoPath = [newHomePath stringByAppendingPathComponent:@"LCContainerInfo.plist"];
    guestContainerInfo = [NSDictionary dictionaryWithContentsOfFile:containerInfoPath];

    NSString *selectedPlugins = [guestAppInfo[@"LCTweakFolder"] isKindOfClass:NSString.class] ? guestAppInfo[@"LCTweakFolder"] : nil;
    NSString *fridaFolder = selectedPlugins.length ? [tweakFolder stringByAppendingPathComponent:selectedPlugins] : nil;
    NSData *fridaData = fridaFolder ? [NSData dataWithContentsOfFile:[fridaFolder stringByAppendingPathComponent:@"iOSVMFrida.json"]] : nil;
    NSDictionary *frida = fridaData.length <= 65536 ? [NSJSONSerialization JSONObjectWithData:fridaData ?: [NSData data] options:0 error:nil] : nil;
    if ([frida isKindOfClass:NSDictionary.class] && [frida[@"version"] isEqual:@1]) {
        [IOSVMRuntime configureDebug:@{@"automatic":@([frida[@"automatic"] boolValue]),
            @"revision":[frida[@"revision"] isKindOfClass:NSString.class] ? frida[@"revision"] : @"",
            @"scriptCount":@([frida[@"automatic"] boolValue] && [frida[@"scripts"] isKindOfClass:NSArray.class] ? [frida[@"scripts"] count] : 0),
            @"scriptSource":[frida[@"automatic"] boolValue] ? @"phone-auto" : @"computer-listen",
            @"scriptIDs":[frida[@"scripts"] isKindOfClass:NSArray.class] ? frida[@"scripts"] : @[],
            @"scriptNames":[frida[@"phoneScriptNames"] isKindOfClass:NSDictionary.class] ? frida[@"phoneScriptNames"] : @{},
            @"phoneConfiguredScriptCount":@([frida[@"scripts"] isKindOfClass:NSArray.class] ? [frida[@"scripts"] count] : 0),
            @"computerConfiguredScriptCount":@([frida[@"computerScripts"] isKindOfClass:NSArray.class] ? [frida[@"computerScripts"] count] : 0),
            @"gadgetVersion":[frida[@"gadgetVersion"] isKindOfClass:NSString.class] ? frida[@"gadgetVersion"] : @"unknown",
            @"captureConsole":@([frida[@"captureConsole"] boolValue])}];
    }

    NSArray<NSString *> *testingArguments = nil;
    NSError *testingError = nil;
    if (![IOSVMRuntime prepareAtRoot:newHomePath executable:appBundle.executablePath ?: @"" arguments:&testingArguments error:&testingError]) {
        return testingError.localizedDescription ?: @"Testing runtime configuration failed.";
    }
    
    [LCSharedUtils setContainerUsingByLC:lcAppUrlScheme folderName:dataUUID auditToken:0];

    // Overwrite NSBundle
    overwriteMainNSBundle(appBundle);

    // Overwrite CFBundle
    overwriteMainCFBundle();

    // Overwrite executable info
    if(!appBundle.executablePath) {
        return @"App's executable path not found. Please try force re-signing or reinstalling this app.";
    }

    NSMutableArray<NSString *> *objcArgv = (testingArguments ?: NSProcessInfo.processInfo.arguments).mutableCopy;
    objcArgv[0] = appBundle.executablePath;
    [NSProcessInfo.processInfo performSelector:@selector(setArguments:) withObject:objcArgv];
    NSProcessInfo.processInfo.processName = appBundle.infoDictionary[@"CFBundleExecutable"];
    *_CFGetProgname() = NSProcessInfo.processInfo.processName.UTF8String;
    Class swiftNSProcessInfo = NSClassFromString(@"_NSSwiftProcessInfo");
    if(swiftNSProcessInfo) {
        // Swizzle the arguments method to return the ObjC arguments
        SEL selector = @selector(arguments);
        method_setImplementation(class_getInstanceMethod(swiftNSProcessInfo, selector), class_getMethodImplementation(NSProcessInfo.class, selector));
    }
    
    // hook NSUserDefault before running libraries' initializers
    NUDGuestHooksInit();
    NSDictionary *compatibility = IOSVMApplyDebugCompatibility(
        [guestAppInfo[@"IOSVMSuppressKnownDebugAlerts"] boolValue], lcGuestAppId,
        appBundle.infoDictionary, appBundle.executablePath, NSUserDefaults.standardUserDefaults);
    [IOSVMRuntime stage:@"debugCompatibility" details:@{@"debugCompatibility": compatibility}];
    NSLog(@"[iAppVM] Debug compatibility: %@", compatibility);
    if(!isSideStore) {
        SecItemGuestHooksInit();
        NSFMGuestHooksInit();
        initDead10ccFix();
    }
    if(isLiveProcess) {
        NSURLSCGuestHooksInit();
    }
    NSString *networkSettings = [IOSVMGuestAccess networkSettingsForBundle:selectedApp documents:[NSURL fileURLWithPath:docPath]].path;
    NSError *networkError = nil;
    if (![IOSVMNetwork startWithSettings:networkSettings root:newHomePath error:&networkError]) {
        return networkError.localizedDescription ?: @"Network configuration failed.";
    }
    // ignore setting handler from guest app
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, NSSetUncaughtExceptionHandler, hook_do_nothing, nil);
    
    BOOL hookDlopen = !codeCacheRoot && !isSideStore && !isSharedBundle && LCSharedUtils.certificatePassword && isLiveProcess;
    DyldHooksInit([guestAppInfo[@"hideLiveContainer"] boolValue], hookDlopen, [guestAppInfo[@"spoofSDKVersion"] unsignedIntValue]);
    
    if([guestContainerInfo[@"spoofIdentifierForVendor"] boolValue]) {
        NSString* idForVendorStr = guestContainerInfo[@"spoofedIdentifierForVendor"];
        if([idForVendorStr isKindOfClass:NSString.class]) {
            NSUUID* idForVendorUUID = [[NSUUID UUID] initWithUUIDString:idForVendorStr];
            if(idForVendorUUID) {
                IDFVHookInit(idForVendorUUID);
            }
        }
    }
    
    bool is32bit = [guestAppInfo[@"is32bit"] boolValue];
    if(is32bit) {
        [lcUserDefaults removeObjectForKey:@"LC32BitTranslationLayerLogFile"];
        if (!isJitEnabled) {
            return @"JIT is required to run 32-bit apps.";
        }
        
        NSString *selected32BitLayer = guestAppInfo[@"selected32BitEmulator"] ?: [lcSharedDefaults stringForKey:@"LCSelected32BitEmulator"];
        if(selected32BitLayer.length == 0) {
            appError = @"No 32-bit emulator selected";
            NSLog(@"[LCBootstrap] %@", appError);
            *path = oldPath;
            return appError;
        }
        NSBundle *selected32bitLayerBundle = [NSBundle bundleWithPath:[NSString stringWithFormat:@"%@/Applications/%@", docPath, selected32BitLayer]];
        if(!selected32bitLayerBundle) {
            selected32bitLayerBundle = [NSBundle bundleWithPath:[NSString stringWithFormat:@"%@/Applications/%@", appGroupFolder.path, selected32BitLayer]];
        }
        if(!selected32bitLayerBundle) {
            appError = @"The specified 32-bit emulator app is not found";
            NSLog(@"[LCBootstrap] %@", appError);
            *path = oldPath;
            return appError;
        }
        // maybe need to save selected32bitLayerBundle to static variable?
        appExecPath = strdup(selected32bitLayerBundle.executablePath.UTF8String);
        overwriteExecPath(appExecPath);
    }
    if(![guestAppInfo[@"dontInjectTweakLoader"] boolValue]) {
        tweakLoaderLoaded = true;
    }
    
    // Preload executable to bypass RT_NOLOAD
    [IOSVMRuntime stage:@"loadingExecutable" details:nil];
    appMainImageIndex = _dyld_image_count();
    __block void *appHandle = 0;
    void (^dlopenBlock)(void) = ^{
        appHandle = dlopen_nolock(appExecPath, RTLD_LAZY|RTLD_GLOBAL|RTLD_FIRST);
    };
    
    BOOL is27up = false;
    if(@available(iOS 27, *)) { is27up = true; }
    if(is27up && [guestAppInfo[@"segCountMismatch"] boolValue]) {
        bypass_seg_count_check(dlopenBlock);
    } else {
        dlopenBlock();
    }

    appExecutableHandle = appHandle;
    const char *dlerr = dlerror();
    
    if (!appHandle || (uint64_t)appHandle > 0xf00000000000) {
        if (dlerr) {
            appError = @(dlerr);
        } else {
            appError = @"dlopen: an unknown error occurred";
        }
        NSLog(@"[LCBootstrap] %@", appError);
        *path = oldPath;
        return appError;
    }
    
    if([guestAppInfo[@"dontInjectTweakLoader"] boolValue] && ![guestAppInfo[@"dontLoadTweakLoader"] boolValue]) {
        tweakLoaderLoaded = true;
        if([guestAppInfo[@"hideLiveContainer"] boolValue]) {
            dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/TweakLoader.dylib"].UTF8String, RTLD_LAZY|RTLD_GLOBAL);
        } else {
            dlopen("@loader_path/../TweakLoader.dylib", RTLD_LAZY|RTLD_GLOBAL);
        }
    }
    
    if(isSideStore) {
        tweakLoaderLoaded = true;
        dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/TweakLoader.dylib"].UTF8String, RTLD_LAZY|RTLD_GLOBAL);
    }
    
    if(sideStoreExist) {
        if (!isLiveProcess && (isSideStore || ![guestAppInfo[@"dontInjectTweakLoader"] boolValue])) {
            dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/SideStoreSupport.framework/SideStoreSupport"].UTF8String, RTLD_LAZY);
        } else if (isLiveProcess && isSideStore) {
            dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"../../Frameworks/SideStoreSupport.framework/SideStoreSupport"].UTF8String, RTLD_LAZY);
        }
    }
    
    // Fix dynamic properties of some apps
    [NSUserDefaults performSelector:@selector(initialize)];

    // Attempt to load the bundle. 32-bit bundle will always fail because of 32-bit main executable, so ignore it
    if (!is32bit && ![appBundle loadAndReturnError:&error]) {
        // loadAndReturnError: can fail without populating the error object;
        // returning nil here would be misread as success and we would jump
        // through a garbage entry point.
        appError = error.localizedDescription ?: @"Failed to load Guest bundle (unknown error)";
        NSLog(@"[LCBootstrap] loading bundle failed: %@", error);
        *path = oldPath;
        return appError;
    }
    NSLog(@"[LCBootstrap] loaded bundle");

    // Find main()
    appMain = getAppEntryPoint(appHandle);
    if (!appMain) {
        appError = @"Could not find the main entry point";
        NSLog(@"[LCBootstrap] %@", appError);
        *path = oldPath;
        return appError;
    }

    // Go!
    [IOSVMRuntime stage:@"mainEntered" details:nil];
    NSLog(@"[LCBootstrap] jumping to main %p", appMain);
    int ret;
    if(!is32bit) {
        if (testingArguments) {
            argc = (int)testingArguments.count;
            argv = calloc(argc + 1, sizeof(char *));
            if (!argv) return @"Unable to allocate Guest arguments.";
            for (int i = 0; i < argc; i++) {
                argv[i] = i == 0 ? (char *)appExecPath : strdup(testingArguments[i].UTF8String);
                if (!argv[i]) return @"Unable to allocate Guest argument.";
            }
        }
        argv[0] = (char *)appExecPath;
        ret = appMain(argc, argv, environ);
    } else {
        char *argv32[] = {(char*)appExecPath, (char*)*path, NULL};
        ret = appMain(sizeof(argv32)/sizeof(*argv32) - 1, argv32, environ);
    }
    return [NSString stringWithFormat:@"App returned from its main function with code %d.", ret];
}

static void exceptionHandler(NSException *exception) {
    NSString *error = [NSString stringWithFormat:@"%@\nCall stack: %@", exception.reason, exception.callStackSymbols];
    if(isLiveProcess) {
        NSExtensionContext *context = [NSClassFromString(@"LiveProcessHandler") extensionContext];
        [context cancelRequestWithError:[NSError errorWithDomain:@"LiveProcess" code:1 userInfo:@{NSLocalizedDescriptionKey: error}]];
    } else {
        [lcUserDefaults setObject:error forKey:@"error"];
    }
}

int LiveContainerMain(int argc, char *argv[]) {
    lcMainBundle = [NSBundle mainBundle];
    lcUserDefaults = NSUserDefaults.standardUserDefaults;
    
    lcSharedDefaults = [[NSUserDefaults alloc] initWithSuiteName: [LCSharedUtils appGroupID]];
    lcAppUrlScheme = NSBundle.mainBundle.infoDictionary[@"CFBundleURLTypes"][0][@"CFBundleURLSchemes"][0];
    lcAppGroupPath = [[NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:[NSClassFromString(@"LCSharedUtils") appGroupID]] path];
    isLiveProcess = [lcAppUrlScheme isEqualToString:@"liveprocess"];
    setenv("LC_HOME_PATH", getenv("HOME"), 0);

    NSString *selectedApp = [lcUserDefaults stringForKey:@"selected"];
    NSString *selectedContainer = [lcUserDefaults stringForKey:@"selectedContainer"];
    NSString *launchUrl = nil;
    do {
        if(selectedApp) {
            launchUrl = [lcUserDefaults stringForKey:@"launchAppUrlScheme"];
            break;
        }
        // check launch task in shared defaults
        NSString* scheemFromLaunchExtension = [lcSharedDefaults stringForKey:@"LCLaunchExtensionScheme"];
        if(![scheemFromLaunchExtension isEqualToString:lcAppUrlScheme]) break;
        NSString* selectedAppFromLaunchExtension = [lcSharedDefaults stringForKey:@"LCLaunchExtensionBundleID"];
        if(!selectedAppFromLaunchExtension) break;
        NSDate* launchDate = [lcSharedDefaults objectForKey:@"LCLaunchExtensionLaunchDate"];
        NSTimeInterval secondsSinceDate = [launchDate timeIntervalSinceNow];
        if (secondsSinceDate >= 0 || secondsSinceDate < -3.0) break;
        
        selectedApp = selectedAppFromLaunchExtension;
        selectedContainer = [lcSharedDefaults stringForKey:@"LCLaunchExtensionContainerName"];
        launchUrl = [lcSharedDefaults stringForKey:@"LCLaunchExtensionLaunchURL"];
        
        [lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionBundleID"];
        if (selectedContainer) [lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionContainerName"];
        if (launchUrl) [lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionLaunchURL"];
    } while (0);
    
    NSString* lastLaunchDataUUID;
    if(!isLiveProcess) {
        lastLaunchDataUUID = [lcUserDefaults objectForKey:@"lastLaunchDataUUID"];
    } else {
        lastLaunchDataUUID = selectedContainer;
    }
    
    // we put all files in app group after fixing 0xdead10cc. This call is here in case user upgraded lc with app's data in private Library/SharedDocuments
    [LCSharedUtils moveSharedAppFolderBack];
    
    if(lastLaunchDataUUID) {
        NSString* lastLaunchType = [lcUserDefaults objectForKey:@"lastLaunchType"];
        NSString* preferencesTo;
        if([lastLaunchType isEqualToString:@"Shared"]) {
            preferencesTo = [LCSharedUtils.appGroupPath.path stringByAppendingPathComponent:[NSString stringWithFormat:@"LiveContainer/Data/Application/%@/Library/Preferences", lastLaunchDataUUID]];
        } else {
            NSString *docPath = [NSString stringWithFormat:@"%s/Documents", getenv("LC_HOME_PATH")];
            preferencesTo = [docPath stringByAppendingPathComponent:[NSString stringWithFormat:@"Data/Application/%@/Library/Preferences", lastLaunchDataUUID]];
        }
        // recover preferences
        // this is not needed anymore, it's here for backward competability
        [LCSharedUtils dumpPreferenceToPath:preferencesTo dataUUID:lastLaunchDataUUID];
        if(!isLiveProcess) {
            [lcUserDefaults removeObjectForKey:@"lastLaunchDataUUID"];
            [lcUserDefaults removeObjectForKey:@"lastLaunchType"];
        }
    }
    // in case some weird apps remove the tmp folder
    [NSFileManager.defaultManager createDirectoryAtPath:@(getenv("TMPDIR")) withIntermediateDirectories:YES attributes:nil error:nil];
    
    if([selectedApp isEqualToString:@"ui"]) {
        // The Mac launcher uses -selected ui to reach management. Argument-domain values
        // otherwise override later UI selections even after removeObjectForKey:.
        NSMutableDictionary *arguments = [[lcUserDefaults volatileDomainForName:NSArgumentDomain] mutableCopy];
        [arguments removeObjectForKey:@"selected"];
        [arguments removeObjectForKey:@"selectedContainer"];
        if (arguments) [lcUserDefaults setVolatileDomain:arguments forName:NSArgumentDomain];
        selectedApp = nil;
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
    }
    
    if(isLiveProcess) {
        sideStoreExist = [NSFileManager.defaultManager fileExistsAtPath:[lcMainBundle.bundlePath stringByAppendingPathComponent:@"../../Frameworks/SideStoreApp.framework"]];
    } else {
        sideStoreExist = [NSFileManager.defaultManager fileExistsAtPath:[lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"]];
    }

    if([lcUserDefaults boolForKey:@"LCOpenSideStore"] || [selectedApp isEqualToString:@"builtinSideStore"]) {
        if(sideStoreExist) {
            isSideStore = true;
        } else {
            [lcUserDefaults setBool:NO forKey:@"LCOpenSideStore"];
        }
    }
    
    if(selectedApp && !isSideStore && !selectedContainer) {
        selectedContainer = [LCSharedUtils findDefaultContainerWithBundleId:selectedApp];
    }
    NSString* runningLC = [LCSharedUtils getContainerUsingLCSchemeWithFolderName:selectedContainer];
    // if another instance is running, we just switch to that one, these should be called after uiapplication initialized
    // however if the running lc is liveprocess and current lc is livecontainer1 we just continue
    if(selectedApp && runningLC) {
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
        
        if([runningLC hasSuffix:@"liveprocess"]) {
            runningLC = runningLC.stringByDeletingPathExtension;
        }
        
        NSString* selectedAppBackUp = selectedApp;
        selectedApp = nil;
        dispatch_time_t delay = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC));
        dispatch_after(delay, dispatch_get_main_queue(), ^{
            // Base64 encode the data
            NSString* urlStr;
            if(selectedContainer) {
                urlStr = [NSString stringWithFormat:@"%@://livecontainer-launch?bundle-name=%@&container-folder-name=%@", runningLC, selectedAppBackUp, selectedContainer];
            } else {
                urlStr = [NSString stringWithFormat:@"%@://livecontainer-launch?bundle-name=%@", runningLC, selectedAppBackUp];
            }
            
            NSURL* url = [NSURL URLWithString:urlStr];
            if([[NSClassFromString(@"UIApplication") sharedApplication] canOpenURL:url]){
                [[NSClassFromString(@"UIApplication") sharedApplication] openURL:url options:@{} completionHandler:nil];
                
                NSString *launchUrl = [lcUserDefaults stringForKey:@"launchAppUrlScheme"];
                // also pass url scheme to another lc
                if(launchUrl) {
                    [lcUserDefaults removeObjectForKey:@"launchAppUrlScheme"];

                    // Base64 encode the data
                    NSData *data = [launchUrl dataUsingEncoding:NSUTF8StringEncoding];
                    NSString *encodedUrl = [data base64EncodedStringWithOptions:0];
                    
                    NSString* finalUrl = [NSString stringWithFormat:@"%@://open-url?url=%@", runningLC, encodedUrl];
                    NSURL* url = [NSURL URLWithString: finalUrl];
                    
                    [[NSClassFromString(@"UIApplication") sharedApplication] openURL:url options:@{} completionHandler:nil];

                }
            }
        });

    }
    NSSetUncaughtExceptionHandler(&exceptionHandler);
    if (selectedApp || isSideStore) {
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
        if(launchUrl) {
            lcLaunchURL = launchUrl;
            [lcUserDefaults removeObjectForKey:@"launchAppUrlScheme"];
        }
        NSString *appError = invokeAppMain(selectedApp, selectedContainer, argc, argv);
        if (appError) {
            [IOSVMRuntime stage:@"launchFailed" details:@{@"error": appError}];
            NSLog(@"[iOSVM] Guest launch failed: %@", appError);
            if(isLiveProcess) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(100 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    NSExtensionContext *context = [NSClassFromString(@"LiveProcessHandler") extensionContext];
                    [context cancelRequestWithError:[NSError errorWithDomain:@"LiveProcess" code:1 userInfo:@{NSLocalizedDescriptionKey: appError}]];
                    exit(1);
                });
                // spin and wait for iOS to terminate
                CFRunLoopRun();
            } else {
                [lcUserDefaults setObject:appError forKey:@"error"];
                [lcUserDefaults synchronize];
                // potentially unrecovable state, exit now
                return 1;
            }
        }
    }
    
    if(isLiveProcess) {
        NSLog(@"LiveProcess should not launch lcui!");
        return 0;
    }
    
    // put back cookies
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *libraryURL = [fm URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask].firstObject;;
    NSURL *cookies2URL = [libraryURL URLByAppendingPathComponent:@"Cookies2"];
    
    BOOL isDir = NO;
    if ([fm fileExistsAtPath:cookies2URL.path isDirectory:&isDir] && isDir) {
        NSError *error = nil;
        NSURL *cookiesURL  = [libraryURL URLByAppendingPathComponent:@"Cookies"];
        // Remove old Caches folder if exists
        if ([fm fileExistsAtPath:cookiesURL.path]) {
            if ([fm removeItemAtURL:cookiesURL error:&error]) {
                [fm moveItemAtURL:cookies2URL toURL:cookiesURL error:&error];
            } else{
                NSLog(@"Failed to remove old Cookies folder: %@", error);
            }
        }
    }
    
    void *LiveContainerSwiftUIHandle = dlopen("@executable_path/Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI", RTLD_LAZY);
    NSCAssert(LiveContainerSwiftUIHandle, @"%s", dlerror());
    
    if(sideStoreExist) {
        void* sideStoreHandle = dlopen("@executable_path/Frameworks/SideStoreSupport.framework/SideStoreSupport", RTLD_LAZY);
    }

    if ([lcUserDefaults boolForKey:@"LCLoadTweaksToSelf"]) {
        NSString *tweakFolder = nil;
        if (isSharedBundle) {
            NSURL *appGroupPath = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:[LCSharedUtils appGroupID]];
            tweakFolder = [appGroupPath.path stringByAppendingPathComponent:@"LiveContainer/Tweaks"];
        } else {
            NSString *docPath = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject.path;
            tweakFolder = [docPath stringByAppendingPathComponent:@"Tweaks"];
        }
        setenv("LC_GLOBAL_TWEAKS_FOLDER", tweakFolder.UTF8String, 1);
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
        extern void DyldHookLoadableIntoProcess(void);
        DyldHookLoadableIntoProcess();
#endif
        dlopen("@executable_path/Frameworks/TweakLoader.dylib", RTLD_LAZY);
    }

    int (*LiveContainerSwiftUIMain)(void) = dlsym(LiveContainerSwiftUIHandle, "main");
    return LiveContainerSwiftUIMain();

}

#ifdef DEBUG
int callAppMain(int argc, char *argv[], char *envp[]) {
    assert(appMain != NULL);
    __attribute__((musttail)) return appMain(argc, argv, envp);
}
#endif
