#import "VJDeckCEFBridge.h"
#import <Cocoa/Cocoa.h>
#import <IOSurface/IOSurface.h>
#import <objc/runtime.h>

#include <arpa/inet.h>
#include <netdb.h>
#include <netinet/in.h>

#include <algorithm>
#include <atomic>
#include <cfloat>
#include <functional>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <unordered_map>
#include <vector>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wcomma"
#include "include/cef_app.h"
#include "include/cef_application_mac.h"
#include "include/cef_browser.h"
#include "include/cef_browser_process_handler.h"
#include "include/cef_client.h"
#include "include/cef_cookie.h"
#include "include/cef_devtools_message_observer.h"
#include "include/cef_display_handler.h"
#include "include/cef_keyboard_handler.h"
#include "include/cef_life_span_handler.h"
#include "include/cef_load_handler.h"
#include "include/cef_render_handler.h"
#include "include/cef_request_handler.h"
#include "include/cef_resource_handler.h"
#include "include/cef_resource_request_handler.h"
#include "include/cef_response_filter.h"
#include "include/cef_task.h"
#include "include/cef_urlrequest.h"
#include "include/wrapper/cef_library_loader.h"
#pragma clang diagnostic pop

// MARK: - CefAppProtocol conformance for SwiftUI's NSApplication

// VJDeck uses the SwiftUI `App` lifecycle, so `NSApp` is SwiftUI's private `AppKitApplication`
// and Info.plist's `NSPrincipalClass` is ignored. Chromium messages `NSApp` directly with
// `-isHandlingSendEvent` / `-setHandlingSendEvent:` (e.g. inside CefShutdown), so add
// CefAppProtocol to NSApp's runtime class before CefInitialize.

namespace {

static BOOL g_nsAppHandlingSendEvent = NO; // main thread only
static IMP g_originalSendEventIMP = nullptr;

static BOOL VJDeckIsHandlingSendEvent(id, SEL) {
    return g_nsAppHandlingSendEvent;
}

static void VJDeckSetHandlingSendEvent(id, SEL, BOOL handling) {
    g_nsAppHandlingSendEvent = handling;
}

static void VJDeckSendEvent(id self, SEL cmd, NSEvent *event) {
    CefScopedSendingEvent sendingEventScoper;
    reinterpret_cast<void (*)(id, SEL, NSEvent *)>(g_originalSendEventIMP)(self, cmd, event);
}

static const char *ProtocolMethodTypes(Protocol *protocol, SEL selector) {
    return protocol_getMethodDescription(protocol, selector, YES, YES).types;
}

static void InstallCefAppProtocolOnNSApp() {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSApplication *app = [NSApplication sharedApplication];
        if ([app conformsToProtocol:@protocol(CefAppProtocol)]) return;
        Class cls = object_getClass(app);

        class_addMethod(cls, @selector(isHandlingSendEvent), (IMP)VJDeckIsHandlingSendEvent,
                        ProtocolMethodTypes(@protocol(CrAppProtocol), @selector(isHandlingSendEvent)));
        class_addMethod(cls, @selector(setHandlingSendEvent:), (IMP)VJDeckSetHandlingSendEvent,
                        ProtocolMethodTypes(@protocol(CrAppControlProtocol), @selector(setHandlingSendEvent:)));

        Method sendEvent = class_getInstanceMethod(cls, @selector(sendEvent:));
        g_originalSendEventIMP = method_getImplementation(sendEvent);
        if (!class_addMethod(cls, @selector(sendEvent:), (IMP)VJDeckSendEvent, method_getTypeEncoding(sendEvent))) {
            // `cls` defines its own -sendEvent:; wrap that implementation in place.
            g_originalSendEventIMP = method_setImplementation(sendEvent, (IMP)VJDeckSendEvent);
        }

        class_addProtocol(cls, @protocol(CrAppProtocol));
        class_addProtocol(cls, @protocol(CrAppControlProtocol));
        class_addProtocol(cls, @protocol(CefAppProtocol));
    });
}

} // namespace

// MARK: - External Message Pump (integrates CEF into SwiftUI/Cocoa NSApplicationMain)

namespace {

static std::atomic<bool> g_cefInitialized{false};
static std::atomic<bool> g_cefShuttingDown{false};
static std::atomic<bool> g_inDoWork{false};
static std::atomic<bool> g_reentrancyDetected{false};
static std::atomic<bool> g_cefInitFailed{false};
// CEF documents OnContextInitialized as the point after which browsers may be created; with an
// external pump that arrives on a later pump pass than CefInitialize() returning. Browser creations
// requested earlier wait here (main thread only).
static bool g_contextReady = false;
static NSMutableArray<dispatch_block_t> *g_pendingContextBlocks = nil;

static void PerformWhenContextReady(dispatch_block_t block) {
    if (g_contextReady) {
        block();
        return;
    }
    if (!g_pendingContextBlocks) g_pendingContextBlocks = [NSMutableArray array];
    [g_pendingContextBlocks addObject:[block copy]];
}
static std::atomic<int> g_liveBrowserCount{0};
static CefScopedLibraryLoader *g_libraryLoader = nullptr;

// The pump lives on CFRunLoop primitives in kCFRunLoopCommonModes (not GCD). Chromium's
// CATransactionCoordinator spins a nested run loop in its own common mode during live window
// resize while it waits for a frame at the new size; GCD's main queue is not drained there
// when the nested loop runs inside a main-queue block, which stalled resizing until timeout.
static CFRunLoopSourceRef g_workSource = nullptr;     // immediate work (thread-safe signal)
static CFRunLoopTimerRef g_delayedWorkTimer = nullptr; // delayed work, re-armed per request
static CFRunLoopTimerRef g_heartbeatTimer = nullptr;   // ~30 Hz safety net

class VJDeckTabClient;
static std::mutex g_clientsMutex;
static std::set<CefRefPtr<VJDeckTabClient>> g_activeTabClients;

static void SignalImmediateWork() {
    CFRunLoopSourceRef source = g_workSource;
    if (!source) return;
    CFRunLoopSourceSignal(source);
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

static void PerformCEFMessageLoopWork() {
    if (!g_cefInitialized.load() || g_cefShuttingDown.load()) return;
    if (g_inDoWork.exchange(true)) {
        // Re-entered from a nested run loop inside CefDoMessageLoopWork(); CEF must not be pumped
        // re-entrantly, so run again as soon as the outer call returns.
        g_reentrancyDetected.store(true);
        return;
    }
    CefDoMessageLoopWork();
    g_inDoWork.store(false);
    if (g_reentrancyDetected.exchange(false)) {
        SignalImmediateWork();
    }
}

static void ArmDelayedWorkTimer(int64_t delay_ms) {
    if (!g_delayedWorkTimer) return;
    CFRunLoopTimerSetNextFireDate(g_delayedWorkTimer, CFAbsoluteTimeGetCurrent() + delay_ms / 1000.0);
}

/// Called by CEF from any thread.
static void ScheduleCEFMessageLoopWork(int64_t delay_ms) {
    if (g_cefShuttingDown.load()) return;
    if (delay_ms <= 0) {
        SignalImmediateWork();
        return;
    }
    const int64_t clampedMs = std::min<int64_t>(delay_ms, 50);
    if (pthread_main_np()) {
        ArmDelayedWorkTimer(clampedMs);
        return;
    }
    CFRunLoopRef mainLoop = CFRunLoopGetMain();
    CFRunLoopPerformBlock(mainLoop, kCFRunLoopCommonModes, ^{
        ArmDelayedWorkTimer(clampedMs);
    });
    CFRunLoopWakeUp(mainLoop);
}

static void InstallMessagePumpRunLoopSources() {
    if (g_workSource) return;
    CFRunLoopRef mainLoop = CFRunLoopGetMain();

    CFRunLoopSourceContext context = {};
    context.perform = [](void *) { PerformCEFMessageLoopWork(); };
    g_workSource = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context);
    CFRunLoopAddSource(mainLoop, g_workSource, kCFRunLoopCommonModes);

    // Repeating with an effectively infinite interval so it stays valid and is re-armed with
    // CFRunLoopTimerSetNextFireDate (a one-shot timer would invalidate itself after firing).
    g_delayedWorkTimer = CFRunLoopTimerCreateWithHandler(
        kCFAllocatorDefault, DBL_MAX, 1.0e10, 0, 0, ^(CFRunLoopTimerRef) {
            PerformCEFMessageLoopWork();
        });
    CFRunLoopAddTimer(mainLoop, g_delayedWorkTimer, kCFRunLoopCommonModes);

    g_heartbeatTimer = CFRunLoopTimerCreateWithHandler(
        kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + 0.016, 1.0 / 30.0, 0, 0, ^(CFRunLoopTimerRef) {
            PerformCEFMessageLoopWork();
        });
    CFRunLoopTimerSetTolerance(g_heartbeatTimer, 0.005);
    CFRunLoopAddTimer(mainLoop, g_heartbeatTimer, kCFRunLoopCommonModes);
}

static void RemoveMessagePumpRunLoopSources() {
    // Invalidate but never release: CEF threads may still race a final Signal during shutdown.
    if (g_heartbeatTimer) CFRunLoopTimerInvalidate(g_heartbeatTimer);
    if (g_delayedWorkTimer) CFRunLoopTimerInvalidate(g_delayedWorkTimer);
    if (g_workSource) CFRunLoopSourceInvalidate(g_workSource);
}

class VJDeckCEFApp : public CefApp, public CefBrowserProcessHandler {
public:
    CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override {
        return this;
    }

    void OnBeforeCommandLineProcessing(const CefString &process_type,
                                       CefRefPtr<CefCommandLine> command_line) override {
        command_line->AppendSwitchWithValue("autoplay-policy", "no-user-gesture-required");
        command_line->AppendSwitch("disable-popup-blocking");
        command_line->AppendSwitch("disable-background-timer-throttling");
        command_line->AppendSwitch("disable-renderer-backgrounding");
        command_line->AppendSwitch("disable-backgrounding-occluded-windows");
        // Trade-off: cookies in ChromiumProfile are encrypted with Chromium's fixed mock key instead of a
        // Keychain secret. A real "Safe Storage" Keychain item makes macOS prompt for access (every
        // re-signed build, and when another Chromium-based app already owns the item), which must never
        // interrupt a live set. The profile is protected only by the user account's file permissions.
        command_line->AppendSwitch("use-mock-keychain");
    }

    void OnScheduleMessagePumpWork(int64_t delay_ms) override {
        ScheduleCEFMessageLoopWork(delay_ms);
    }

    void OnContextInitialized() override {
        g_contextReady = true;
        NSArray<dispatch_block_t> *pending = [g_pendingContextBlocks copy];
        [g_pendingContextBlocks removeAllObjects];
        for (dispatch_block_t block in pending) {
            block();
        }
    }

    IMPLEMENT_REFCOUNTING(VJDeckCEFApp);
};

// MARK: - Hidden OSR Shared-Texture Mirror Client (exact raw <video>/<canvas> IOSurface)

class VJDeckMirrorClient : public CefClient,
                           public CefRenderHandler,
                           public CefLifeSpanHandler {
public:
    VJDeckMirrorClient(NSUUID *tabID,
                       __weak id<VJDeckCEFTabDelegate> delegate,
                       bool isPreviewAtlas = false)
        : tab_id_(tabID),
          delegate_(delegate),
          is_preview_atlas_(isPreviewAtlas),
          width_(isPreviewAtlas ? 528 : 1280),
          height_(isPreviewAtlas ? 148 : 720) {}

    void UpdateSize(int width, int height) {
        int clampedW = std::max(2, std::min(3840, width));
        int clampedH = std::max(2, std::min(2160, height));
        CefRefPtr<CefBrowser> browser;
        bool changed = false;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (width_ != clampedW || height_ != clampedH) {
                width_ = clampedW;
                height_ = clampedH;
                changed = true;
            }
            browser = browser_;
        }
        if (changed && browser && browser->GetHost()) {
            browser->GetHost()->WasResized();
        }
    }

    /// Permanent close (tab closing): unlike CloseMirror() on navigation, a mirror that finishes
    /// creating afterwards is closed immediately.
    void Shutdown() {
        closed_.store(true);
        CloseMirror();
    }

    void CloseMirror() {
        CefRefPtr<CefBrowser> browser;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            browser = browser_;
            browser_ = nullptr;
        }
        if (browser && browser->GetHost()) {
            browser->GetHost()->CloseBrowser(true);
        }
    }

    CefRefPtr<CefRenderHandler> GetRenderHandler() override { return this; }
    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }

    /// The mirror only draws the tracker's canvas; it never opens windows.
    bool OnBeforePopup(CefRefPtr<CefBrowser> browser,
                       CefRefPtr<CefFrame> frame,
                       int popup_id,
                       const CefString &target_url,
                       const CefString &target_frame_name,
                       CefLifeSpanHandler::WindowOpenDisposition target_disposition,
                       bool user_gesture,
                       const CefPopupFeatures &popupFeatures,
                       CefWindowInfo &windowInfo,
                       CefRefPtr<CefClient> &client,
                       CefBrowserSettings &settings,
                       CefRefPtr<CefDictionaryValue> &extra_info,
                       bool *no_javascript_access) override {
        return true;
    }

    void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
        g_liveBrowserCount.fetch_add(1);
        if (closed_.load()) {
            if (browser->GetHost()) browser->GetHost()->CloseBrowser(true);
            return;
        }
        // A force close can run OnBeforeClose synchronously, which takes `mutex_`: close a replaced
        // mirror only after releasing the lock (it deadlocked the main thread when held).
        CefRefPtr<CefBrowser> replaced;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (browser_ && browser_.get() != browser.get()) {
                replaced = browser_;
            }
            browser_ = browser;
        }
        if (replaced && replaced->GetHost()) {
            replaced->GetHost()->CloseBrowser(true);
        }
        if (browser && browser->GetHost()) {
            browser->GetHost()->WasResized();
        }
    }

    void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
        g_liveBrowserCount.fetch_sub(1);
        std::lock_guard<std::mutex> lock(mutex_);
        if (browser_.get() == browser.get()) {
            browser_ = nullptr;
        }
    }

    void GetViewRect(CefRefPtr<CefBrowser> browser, CefRect &rect) override {
        std::lock_guard<std::mutex> lock(mutex_);
        rect = CefRect(0, 0, width_, height_);
    }

    bool GetScreenInfo(CefRefPtr<CefBrowser> browser, CefScreenInfo &screen_info) override {
        // Force 1.0x pixel density so 1920x1080 video renders an exact 1920x1080 IOSurface (no 2x Retina bloat).
        screen_info.device_scale_factor = 1.0f;
        CefRect rect;
        GetViewRect(browser, rect);
        screen_info.rect = rect;
        screen_info.available_rect = rect;
        return true;
    }

    void OnPaint(CefRefPtr<CefBrowser> browser,
                 PaintElementType type,
                 const RectList &dirtyRects,
                 const void *buffer,
                 int width,
                 int height) override {
        // Zero-copy path uses OnAcceleratedPaint exclusively.
    }

    void OnAcceleratedPaint(CefRefPtr<CefBrowser> browser,
                            PaintElementType type,
                            const RectList &dirtyRects,
                            const CefAcceleratedPaintInfo &info) override {
        if (type != PET_VIEW) return;
        IOSurfaceRef surface = reinterpret_cast<IOSurfaceRef>(info.shared_texture_io_surface);
        if (!surface) return;
        // Intentionally zero-copy. CEF documents this pooled surface as valid only during this callback
        // and asks clients to copy it into a texture they own; VJDeck instead hands the surface itself
        // to Decks and Master Output, which read it after the callback returns. That skips a
        // GPU copy per frame (measured at 0.4-0.7 ms of main thread per frame, ~3 ms if the copy is
        // waited for). Accepted cost: if Chromium reuses the buffer while a consumer is still reading
        // it, an output frame can tear or briefly show another frame's pixels.
        id<VJDeckCEFTabDelegate> del = delegate_;
        if (del) {
            if (is_preview_atlas_) {
                [del cefTab:tab_id_ didReceivePreviewAtlasIOSurface:surface];
            } else {
                [del cefTab:tab_id_ didReceiveZeroCopyIOSurface:surface];
            }
        }
    }

private:
    NSUUID *tab_id_;
    __weak id<VJDeckCEFTabDelegate> delegate_;
    bool is_preview_atlas_ = false;
    std::mutex mutex_;
    CefRefPtr<CefBrowser> browser_;
    int width_ = 1280;
    int height_ = 720;
    std::atomic<bool> closed_{false};

    IMPLEMENT_REFCOUNTING(VJDeckMirrorClient);
};

// MARK: - CORS Media Proxy (untaints cross-origin <video> for the WebGL mirror)

// A cross-origin <video> loaded without `crossorigin` is opaque to the page, so the tracker's
// texImage2D throws SecurityError and the Deck mirror stays black ("CORS blocked"). Many media CDNs
// answer GET without Access-Control-Allow-Origin, so the tracker cannot simply switch the element
// to CORS mode either: that would fail the load. Instead the tracker asks for its exact media URL to
// be proxied, then reloads the element with crossOrigin="anonymous". Matching media requests are
// fetched here in the browser process without cookies (the anonymous CORS contract) and answered
// with `Access-Control-Allow-Origin: *`. Only RT_MEDIA requests for allowlisted URLs are proxied;
// fetch()/XHR and every other resource keep Chromium's normal CORS checks. Every host the proxy
// connects to (the registered URL and each redirect hop) must resolve to public addresses only.

class VJDeckClosureTask : public CefTask {
public:
    explicit VJDeckClosureTask(std::function<void()> fn) : fn_(std::move(fn)) {}
    void Execute() override {
        if (fn_) fn_();
    }

private:
    std::function<void()> fn_;
    IMPLEMENT_REFCOUNTING(VJDeckClosureTask);
};

/// False when CEF refused the task (e.g. while shutting down); the closure then never runs.
static bool PostToCEFIOThread(std::function<void()> fn) {
    return CefPostTask(TID_IO, new VJDeckClosureTask(std::move(fn)));
}

/// Moves the media loader's Range header aside before CEF builds its stream loader, which would
/// otherwise apply the range a second time by skipping bytes of the already-ranged upstream body.
static const char kProxiedRangeHeader[] = "X-VJDeck-Proxied-Range";

static std::string StripURLFragment(const std::string &url) {
    const size_t hash = url.find('#');
    return hash == std::string::npos ? url : url.substr(0, hash);
}

static bool HeaderNameEquals(const CefString &name, const char *expected) {
    return strcasecmp(name.ToString().c_str(), expected) == 0;
}

static bool IsPublicIPv4(uint32_t address) { // host byte order
    const uint32_t a = address >> 24, b = (address >> 16) & 0xff, c = (address >> 8) & 0xff;
    if (a == 0 || a == 10 || a == 127 || a >= 224) return false;  // this-network, private, loopback, multicast/reserved
    if (a == 100 && b >= 64 && b <= 127) return false;            // carrier-grade NAT
    if (a == 169 && b == 254) return false;                       // link-local
    if (a == 172 && b >= 16 && b <= 31) return false;             // private
    if (a == 192 && b == 0 && c == 0) return false;               // IETF protocol assignments
    if (a == 192 && b == 168) return false;                       // private
    if (a == 198 && (b == 18 || b == 19)) return false;           // benchmarking
    return true;
}

static bool IsPublicSocketAddress(const struct sockaddr *address) {
    if (address->sa_family == AF_INET) {
        return IsPublicIPv4(ntohl(reinterpret_cast<const struct sockaddr_in *>(address)->sin_addr.s_addr));
    }
    if (address->sa_family != AF_INET6) return false;
    const uint8_t *b = reinterpret_cast<const struct sockaddr_in6 *>(address)->sin6_addr.s6_addr;
    static const uint8_t kV4MappedPrefix[12] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff};
    static const uint8_t kNAT64Prefix[12] = {0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0};
    if (memcmp(b, kV4MappedPrefix, 12) == 0 || memcmp(b, kNAT64Prefix, 12) == 0) {
        return IsPublicIPv4((uint32_t)b[12] << 24 | (uint32_t)b[13] << 16 | (uint32_t)b[14] << 8 | b[15]);
    }
    // Only global unicast (2000::/3) is public; this excludes ::, ::1, fc00::/7, fe80::/10, ff00::/8.
    return (b[0] & 0xe0) == 0x20;
}

/// Public http(s) media only: the proxy must never let a page read loopback, LAN or link-local
/// resources (IP cameras, routers) it could not read itself. Resolves the host, so it blocks:
/// never call it on the main (CEF UI) or CEF IO thread. A host whose DNS answer changes between
/// this check and the fetch (DNS rebinding) is not caught.
static bool IsProxyableMediaURL(NSString *urlString) {
    NSURL *url = [NSURL URLWithString:urlString];
    NSString *scheme = url.scheme.lowercaseString;
    if (!url || !([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"])) return false;
    NSString *host = url.host.lowercaseString;
    if (host.length == 0) return false;
    if ([host isEqualToString:@"localhost"] || [host hasSuffix:@".localhost"] || [host hasSuffix:@".local"] ||
        [host hasSuffix:@".internal"] || [host hasSuffix:@".lan"] || [host hasSuffix:@".home.arpa"]) {
        return false;
    }
    if (![host containsString:@"."] && ![host containsString:@":"]) return false; // single-label intranet names

    struct addrinfo hints = {};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    struct addrinfo *results = nullptr;
    if (getaddrinfo(host.UTF8String, nullptr, &hints, &results) != 0 || !results) return false;
    bool allPublic = true;
    for (struct addrinfo *entry = results; entry; entry = entry->ai_next) {
        if (!entry->ai_addr || !IsPublicSocketAddress(entry->ai_addr)) {
            allPublic = false;
            break;
        }
    }
    freeaddrinfo(results);
    return allPublic;
}

class VJDeckCORSMediaHandler : public CefResourceHandler, public CefURLRequestClient {
public:
    // Unread upstream bytes kept in memory. CefURLRequest has no backpressure, so past this the
    // upstream fetch is ended early; Chromium's media loader sees a short read and resumes with a
    // new Range request from where it stopped.
    static constexpr size_t kMaxBufferedBytes = 48 * 1024 * 1024;
    static constexpr int kMaxRedirects = 5;

    // CefResourceHandler (called in sequence on a CEF worker, not a fixed thread)
    bool Open(CefRefPtr<CefRequest> request, bool &handle_request, CefRefPtr<CefCallback> callback) override {
        CefRequest::HeaderMap original;
        request->GetHeaderMap(original);
        CefRequest::HeaderMap upstreamHeaders;
        for (const auto &entry : original) {
            if (HeaderNameEquals(entry.first, kProxiedRangeHeader)) {
                upstreamHeaders.insert(std::make_pair(CefString("Range"), entry.second));
            } else if (HeaderNameEquals(entry.first, "Range") || HeaderNameEquals(entry.first, "Origin") ||
                       HeaderNameEquals(entry.first, "Cookie")) {
                continue;
            } else {
                upstreamHeaders.insert(entry);
            }
        }

        CefRefPtr<CefRequest> upstream = CefRequest::Create();
        upstream->SetURL(request->GetURL());
        upstream->SetMethod("GET");
        upstream->SetHeaderMap(upstreamHeaders);
        upstream->SetReferrer(request->GetReferrerURL(), request->GetReferrerPolicy());
        // No UR_FLAG_ALLOW_STORED_CREDENTIALS: crossOrigin="anonymous" sends and saves no cookies.
        // Redirects are followed by hand (FollowRedirect) so every hop's host is checked first.
        upstream->SetFlags(UR_FLAG_STOP_ON_REDIRECT);

        {
            std::lock_guard<std::mutex> lock(mutex_);
            open_callback_ = callback;
        }
        CefRefPtr<VJDeckCORSMediaHandler> self(this);
        if (!PostToCEFIOThread([self, upstream]() { self->StartUpstreamOnIO(upstream); })) {
            std::lock_guard<std::mutex> lock(mutex_);
            open_callback_ = nullptr;
            handle_request = true; // cancel now
            return false;
        }
        handle_request = false;
        return true;
    }

    void GetResponseHeaders(CefRefPtr<CefResponse> response,
                            int64_t &response_length,
                            CefString &redirectUrl) override {
        std::lock_guard<std::mutex> lock(mutex_);
        response_length = -1;
        if (status_ <= 0) {
            response->SetError(ERR_FAILED);
            return;
        }
        response->SetStatus(status_);
        response->SetStatusText(status_text_);
        response->SetMimeType(mime_type_);
        if (!charset_.empty()) response->SetCharset(charset_);

        bool encoded = false;
        for (const auto &entry : headers_) {
            if (HeaderNameEquals(entry.first, "Content-Encoding")) {
                encoded = true;
                break;
            }
        }
        CefResponse::HeaderMap headers;
        int64_t contentLength = -1;
        for (const auto &entry : headers_) {
            // CefURLRequest already decoded any Content-Encoding, so neither it nor the encoded length
            // still describes the body handed on.
            if (HeaderNameEquals(entry.first, "Content-Encoding")) continue;
            if (HeaderNameEquals(entry.first, "Content-Length")) {
                if (encoded) continue;
                contentLength = strtoll(entry.second.ToString().c_str(), nullptr, 10);
            }
            if (HeaderNameEquals(entry.first, "Access-Control-Allow-Origin") ||
                HeaderNameEquals(entry.first, "Access-Control-Allow-Credentials") ||
                HeaderNameEquals(entry.first, "Set-Cookie")) {
                continue;
            }
            headers.insert(entry);
        }
        headers.insert(std::make_pair(CefString("Access-Control-Allow-Origin"), CefString("*")));
        response->SetHeaderMap(headers);
        if (contentLength > 0) response_length = contentLength;
    }

    bool Skip(int64_t bytes_to_skip, int64_t &bytes_skipped, CefRefPtr<CefResourceSkipCallback> callback) override {
        // Range is applied upstream (see kProxiedRangeHeader), so CEF has nothing to skip.
        bytes_skipped = bytes_to_skip == 0 ? 0 : -2;
        return bytes_to_skip == 0;
    }

    bool Read(void *data_out, int bytes_to_read, int &bytes_read, CefRefPtr<CefResourceReadCallback> callback) override {
        std::lock_guard<std::mutex> lock(mutex_);
        const size_t available = buffer_.size() - buffer_offset_;
        if (available > 0) {
            bytes_read = (int)CopyFromBufferLocked(data_out, (size_t)bytes_to_read);
            return true;
        }
        if (complete_) {
            bytes_read = failed_ ? ERR_FAILED : 0;
            return false;
        }
        pending_out_ = data_out;
        pending_length_ = bytes_to_read;
        pending_read_ = callback;
        bytes_read = 0;
        return true;
    }

    void Cancel() override {
        canceled_.store(true);
        {
            std::lock_guard<std::mutex> lock(mutex_);
            open_callback_ = nullptr;
            pending_read_ = nullptr;
            pending_out_ = nullptr;
        }
        CefRefPtr<VJDeckCORSMediaHandler> self(this);
        PostToCEFIOThread([self]() { self->ReleaseUpstream(true); });
    }

    // CefURLRequestClient (CEF IO thread, where the request was created)
    void OnRequestComplete(CefRefPtr<CefURLRequest> request) override {
        DeliverHeadersIfNeeded(request);
        std::string redirectTarget;
        CefRefPtr<CefResourceReadCallback> readCallback;
        int result = 0;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (redirect_pending_) {
                redirect_pending_ = false;
                redirectTarget.swap(redirect_target_);
            } else {
                complete_ = true;
                failed_ = request->GetRequestStatus() != UR_SUCCESS && !truncated_;
                if (pending_read_) {
                    readCallback = pending_read_;
                    pending_read_ = nullptr;
                    pending_out_ = nullptr;
                    result = failed_ ? ERR_FAILED : 0;
                }
            }
        }
        ReleaseUpstream(false);
        if (!redirectTarget.empty()) {
            FollowRedirect(redirectTarget);
            return;
        }
        if (readCallback) readCallback->Continue(result);
    }

    void OnUploadProgress(CefRefPtr<CefURLRequest>, int64_t, int64_t) override {}

    void OnDownloadProgress(CefRefPtr<CefURLRequest> request, int64_t, int64_t) override {
        DeliverHeadersIfNeeded(request);
    }

    void OnDownloadData(CefRefPtr<CefURLRequest> request, const void *data, size_t data_length) override {
        DeliverHeadersIfNeeded(request);
        if (canceled_.load() || data_length == 0) return;
        CefRefPtr<CefResourceReadCallback> readCallback;
        int delivered = 0;
        bool overBudget = false;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            // A redirect's own body, or a response whose head never reached the reader, is dropped.
            if (complete_ || redirect_pending_ || status_ <= 0) return;
            const char *bytes = static_cast<const char *>(data);
            size_t consumed = 0;
            if (pending_read_ && pending_out_) {
                consumed = std::min(data_length, (size_t)pending_length_);
                memcpy(pending_out_, bytes, consumed);
                delivered = (int)consumed;
                readCallback = pending_read_;
                pending_read_ = nullptr;
                pending_out_ = nullptr;
            }
            if (consumed < data_length) {
                buffer_.append(bytes + consumed, data_length - consumed);
            }
            if (buffer_.size() - buffer_offset_ > kMaxBufferedBytes) {
                // End the body here: the reader drains the buffer, then gets EOF.
                truncated_ = true;
                complete_ = true;
                overBudget = true;
            }
        }
        if (readCallback) readCallback->Continue(delivered);
        if (overBudget) ReleaseUpstream(true);
    }

    bool GetAuthCredentials(bool, const CefString &, int, const CefString &, const CefString &,
                            CefRefPtr<CefAuthCallback>) override {
        return false;
    }

private:
    /// CEF IO thread.
    void StartUpstreamOnIO(CefRefPtr<CefRequest> upstream) {
        if (canceled_.load()) return;
        current_upstream_ = upstream;
        url_request_ = CefURLRequest::Create(upstream, this, nullptr);
    }

    /// CEF IO thread. Checks the next hop off the IO thread (it resolves DNS), then fetches it with
    /// the same headers. The page only ever sees the final response, at the original URL.
    void FollowRedirect(const std::string &location) {
        if (canceled_.load()) return;
        CefRefPtr<CefRequest> previous = current_upstream_;
        if (!previous || ++redirect_count_ > kMaxRedirects) {
            FailBeforeHeaders();
            return;
        }
        NSString *base = [NSString stringWithUTF8String:previous->GetURL().ToString().c_str()];
        NSString *relative = [NSString stringWithUTF8String:location.c_str()];
        NSURL *baseURL = base ? [NSURL URLWithString:base] : nil;
        NSString *next = relative ? [NSURL URLWithString:relative relativeToURL:baseURL].absoluteString : nil;
        if (next.length == 0) {
            FailBeforeHeaders();
            return;
        }
        CefRequest::HeaderMap headers;
        previous->GetHeaderMap(headers);
        CefRefPtr<CefRequest> upstream = CefRequest::Create();
        upstream->SetURL([next UTF8String]);
        upstream->SetMethod("GET");
        upstream->SetHeaderMap(headers);
        upstream->SetReferrer(previous->GetReferrerURL(), previous->GetReferrerPolicy());
        upstream->SetFlags(UR_FLAG_STOP_ON_REDIRECT);

        CefRefPtr<VJDeckCORSMediaHandler> self(this);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            const bool allowed = IsProxyableMediaURL(next);
            PostToCEFIOThread([self, upstream, allowed]() {
                if (allowed) {
                    self->StartUpstreamOnIO(upstream);
                } else {
                    self->FailBeforeHeaders();
                }
            });
        });
    }

    void FailBeforeHeaders() {
        CefRefPtr<CefCallback> openCallback;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            headers_delivered_ = true;
            complete_ = true;
            failed_ = true;
            openCallback = open_callback_;
            open_callback_ = nullptr;
        }
        if (openCallback) openCallback->Cancel();
    }

    size_t CopyFromBufferLocked(void *out, size_t capacity) {
        const size_t available = buffer_.size() - buffer_offset_;
        const size_t count = std::min(available, capacity);
        memcpy(out, buffer_.data() + buffer_offset_, count);
        buffer_offset_ += count;
        if (buffer_offset_ == buffer_.size()) {
            buffer_.clear();
            buffer_offset_ = 0;
        } else if (buffer_offset_ > (1u << 20) && buffer_offset_ * 2 > buffer_.size()) {
            buffer_.erase(0, buffer_offset_);
            buffer_offset_ = 0;
        }
        return count;
    }

    /// The first progress/data/completion callback means the response head has arrived. A 3xx is
    /// held back instead and followed by OnRequestComplete.
    void DeliverHeadersIfNeeded(CefRefPtr<CefURLRequest> request) {
        CefRefPtr<CefCallback> openCallback;
        bool ok = false;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (headers_delivered_ || redirect_pending_) return;
            CefRefPtr<CefResponse> response = request->GetResponse();
            const int status = response ? response->GetStatus() : 0;
            if (status >= 300 && status < 400 && status != 304) {
                std::string location = response->GetHeaderByName("Location").ToString();
                if (location.empty()) location = response->GetURL().ToString();
                if (!location.empty() && location != request->GetRequest()->GetURL().ToString()) {
                    redirect_pending_ = true;
                    redirect_target_ = location;
                    return;
                }
            }
            headers_delivered_ = true;
            if (status > 0) {
                status_ = status;
                status_text_ = response->GetStatusText().ToString();
                mime_type_ = response->GetMimeType().ToString();
                charset_ = response->GetCharset().ToString();
                response->GetHeaderMap(headers_);
                ok = true;
            }
            openCallback = open_callback_;
            open_callback_ = nullptr;
        }
        if (!openCallback) return;
        if (ok) {
            openCallback->Continue();
        } else {
            openCallback->Cancel();
        }
    }

    /// IO thread only. Drops the CefURLRequest (which holds a reference back to this client).
    void ReleaseUpstream(bool cancel) {
        CefRefPtr<CefURLRequest> request = url_request_;
        url_request_ = nullptr;
        if (cancel && request && request->GetRequestStatus() == UR_IO_PENDING) {
            request->Cancel();
        }
    }

    std::mutex mutex_;
    CefRefPtr<CefCallback> open_callback_;
    bool headers_delivered_ = false;
    bool redirect_pending_ = false;
    std::string redirect_target_;
    int status_ = 0;
    std::string status_text_;
    std::string mime_type_;
    std::string charset_;
    CefResponse::HeaderMap headers_;
    std::string buffer_;
    size_t buffer_offset_ = 0;
    bool complete_ = false;
    bool failed_ = false;
    bool truncated_ = false;
    void *pending_out_ = nullptr;
    int pending_length_ = 0;
    CefRefPtr<CefResourceReadCallback> pending_read_;
    std::atomic<bool> canceled_{false};
    // CEF IO thread only:
    CefRefPtr<CefURLRequest> url_request_;
    CefRefPtr<CefRequest> current_upstream_;
    int redirect_count_ = 0;

    IMPLEMENT_REFCOUNTING(VJDeckCORSMediaHandler);
};

class VJDeckCORSMediaRequestHandler : public CefResourceRequestHandler {
public:
    ReturnValue OnBeforeResourceLoad(CefRefPtr<CefBrowser> browser,
                                     CefRefPtr<CefFrame> frame,
                                     CefRefPtr<CefRequest> request,
                                     CefRefPtr<CefCallback> callback) override {
        CefRequest::HeaderMap headers;
        request->GetHeaderMap(headers);
        CefRequest::HeaderMap rewritten;
        bool moved = false;
        for (const auto &entry : headers) {
            if (HeaderNameEquals(entry.first, "Range")) {
                rewritten.insert(std::make_pair(CefString(kProxiedRangeHeader), entry.second));
                moved = true;
            } else {
                rewritten.insert(entry);
            }
        }
        if (moved) request->SetHeaderMap(rewritten);
        return RV_CONTINUE;
    }

    CefRefPtr<CefResourceHandler> GetResourceHandler(CefRefPtr<CefBrowser> browser,
                                                     CefRefPtr<CefFrame> frame,
                                                     CefRefPtr<CefRequest> request) override {
        return new VJDeckCORSMediaHandler();
    }

private:
    IMPLEMENT_REFCOUNTING(VJDeckCORSMediaRequestHandler);
};

// MARK: - Passive Media Manifest Observer (HLS .m3u8 / DASH .mpd)

static std::string ToLowerASCII(std::string value) {
    std::transform(value.begin(), value.end(), value.begin(), [](unsigned char c) {
        return static_cast<char>(std::tolower(c));
    });
    return value;
}

static bool StringEndsWith(const std::string &str, const std::string &suffix) {
    return str.size() >= suffix.size() &&
           str.compare(str.size() - suffix.size(), suffix.size(), suffix) == 0;
}

static bool IsManifestResponse(const std::string &rawURL, const std::string &rawMime) {
    const std::string mime = ToLowerASCII(rawMime);
    if (mime == "application/vnd.apple.mpegurl" ||
        mime == "application/x-mpegurl" ||
        mime == "audio/mpegurl" ||
        mime == "audio/x-mpegurl" ||
        mime == "application/mpegurl" ||
        mime == "application/dash+xml") {
        return true;
    }

    // Strip query & fragment to inspect path extension.
    std::string path = rawURL;
    const size_t q = path.find_first_of("?#");
    if (q != std::string::npos) path.resize(q);
    path = ToLowerASCII(path);

    if (StringEndsWith(path, ".m3u8") || StringEndsWith(path, ".mpd")) {
        if (mime.empty() || mime.rfind("text/", 0) == 0 || mime.rfind("application/", 0) == 0 ||
            mime.rfind("audio/", 0) == 0) {
            return true;
        }
    }
    return false;
}

static NSDictionary<NSString *, NSString *> *ExtractSafeReplayHeaders(CefRefPtr<CefRequest> request) {
    NSDictionary<NSString *, NSString *> *result = nil;
    @autoreleasepool {
        NSMutableDictionary<NSString *, NSString *> *dict = [NSMutableDictionary dictionary];
        CefRequest::HeaderMap headers;
        request->GetHeaderMap(headers);
        for (const auto &entry : headers) {
            if (HeaderNameEquals(entry.first, "Referer") ||
                HeaderNameEquals(entry.first, "Origin") ||
                HeaderNameEquals(entry.first, "Authorization") ||
                HeaderNameEquals(entry.first, "Accept-Language")) {
                NSString *key = [NSString stringWithUTF8String:entry.first.ToString().c_str()];
                NSString *val = [NSString stringWithUTF8String:entry.second.ToString().c_str()];
                if (key && val) dict[key] = val;
            }
        }
        if (!dict[@"Referer"] && !dict[@"referer"]) {
            std::string ref = request->GetReferrerURL().ToString();
            if (!ref.empty()) {
                NSString *refNS = [NSString stringWithUTF8String:ref.c_str()];
                if (refNS) dict[@"Referer"] = refNS;
            }
        }
        result = [dict copy];
    }
    return result;
}

class VJDeckManifestCaptureFilter : public CefResponseFilter {
public:
    static constexpr size_t kMaxManifestBytes = 2 * 1024 * 1024;

    bool InitFilter() override { return true; }

    FilterStatus Filter(void *data_in,
                        size_t data_in_size,
                        size_t &data_in_read,
                        void *data_out,
                        size_t data_out_size,
                        size_t &data_out_written) override {
        if (data_in_size == 0) {
            data_in_read = 0;
            data_out_written = 0;
            return RESPONSE_FILTER_DONE;
        }
        const size_t toCopy = std::min(data_in_size, data_out_size);
        if (toCopy > 0 && data_in && data_out) {
            memcpy(data_out, data_in, toCopy);
            if (!overflowed_) {
                if (buffer_.size() + toCopy <= kMaxManifestBytes) {
                    buffer_.append(static_cast<const char *>(data_in), toCopy);
                } else {
                    overflowed_ = true;
                    buffer_.clear();
                    buffer_.shrink_to_fit();
                }
            }
        }
        data_in_read = toCopy;
        data_out_written = toCopy;
        return (toCopy < data_in_size) ? RESPONSE_FILTER_NEED_MORE_DATA : RESPONSE_FILTER_DONE;
    }

    bool overflowed() const { return overflowed_; }
    const std::string &buffer() const { return buffer_; }

private:
    std::string buffer_;
    bool overflowed_ = false;

    IMPLEMENT_REFCOUNTING(VJDeckManifestCaptureFilter);
};

class VJDeckMediaObserverRequestHandler : public CefResourceRequestHandler {
public:
    VJDeckMediaObserverRequestHandler(NSUUID *tabID,
                                      __weak id<VJDeckCEFTabDelegate> delegate,
                                      std::shared_ptr<std::atomic<uint64_t>> navGeneration,
                                      uint64_t capturedGen)
        : tab_id_(tabID),
          delegate_(delegate),
          nav_generation_(std::move(navGeneration)),
          captured_gen_(capturedGen) {}

    CefRefPtr<CefResponseFilter> GetResourceResponseFilter(CefRefPtr<CefBrowser> browser,
                                                           CefRefPtr<CefFrame> frame,
                                                           CefRefPtr<CefRequest> request,
                                                           CefRefPtr<CefResponse> response) override {
        @autoreleasepool {
            if (!request || !response) return nullptr;
            if (!nav_generation_ || nav_generation_->load(std::memory_order_acquire) != captured_gen_) {
                return nullptr;
            }
            const int status = response->GetStatus();
            if (status != 200) return nullptr;

            const std::string url = StripURLFragment(request->GetURL().ToString());
            const std::string mime = response->GetMimeType().ToString();
            if (!IsManifestResponse(url, mime)) return nullptr;

            CefString contentLengthStr = response->GetHeaderByName("Content-Length");
            if (!contentLengthStr.empty()) {
                const int64_t len = strtoll(contentLengthStr.ToString().c_str(), nullptr, 10);
                if (len > static_cast<int64_t>(VJDeckManifestCaptureFilter::kMaxManifestBytes)) {
                    return nullptr;
                }
            }

            url_ = url;
            mime_type_ = mime;
            headers_ = ExtractSafeReplayHeaders(request);
            filter_ = new VJDeckManifestCaptureFilter();
            return filter_;
        }
    }

    void OnResourceLoadComplete(CefRefPtr<CefBrowser> browser,
                                CefRefPtr<CefFrame> frame,
                                CefRefPtr<CefRequest> request,
                                CefRefPtr<CefResponse> response,
                                URLRequestStatus status,
                                int64_t received_content_length) override {
        @autoreleasepool {
            if (!filter_ || status != UR_SUCCESS || filter_->overflowed() || filter_->buffer().empty() ||
                !nav_generation_ || nav_generation_->load(std::memory_order_acquire) != captured_gen_) {
                filter_ = nullptr;
                headers_ = nil;
                return;
            }
            const std::string &buf = filter_->buffer();
            NSData *body = [NSData dataWithBytes:buf.data() length:buf.size()];
            NSString *nsURL = [NSString stringWithUTF8String:url_.c_str()];
            NSString *nsMime = [NSString stringWithUTF8String:mime_type_.c_str()] ?: @"";
            NSDictionary<NSString *, NSString *> *headers = headers_ ?: @{};
            filter_ = nullptr;
            headers_ = nil;
            if (!body || !nsURL) return;

            __weak id<VJDeckCEFTabDelegate> weakDel = delegate_;
            NSUUID *tid = tab_id_;
            std::shared_ptr<std::atomic<uint64_t>> navGen = nav_generation_;
            const uint64_t capturedGen = captured_gen_;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!navGen || navGen->load(std::memory_order_acquire) != capturedGen) return;
                [weakDel cefTab:tid didObserveMediaManifest:body url:nsURL mimeType:nsMime headers:headers];
            });
        }
    }

private:
    NSUUID *tab_id_;
    __weak id<VJDeckCEFTabDelegate> delegate_;
    std::shared_ptr<std::atomic<uint64_t>> nav_generation_;
    uint64_t captured_gen_ = 0;
    CefRefPtr<VJDeckManifestCaptureFilter> filter_;
    std::string url_;
    std::string mime_type_;
    NSDictionary<NSString *, NSString *> *headers_ = nil;

    IMPLEMENT_REFCOUNTING(VJDeckMediaObserverRequestHandler);
};

// MARK: - Zero-Disk-Cache In-Memory URL Fetch (origin-scoped read-only cookie snapshot)

static int EffectivePortForURL(NSURL *url) {
    if (!url) return -1;
    if (url.port != nil) {
        return url.port.intValue;
    }
    NSString *scheme = url.scheme.lowercaseString;
    if ([scheme isEqualToString:@"http"]) return 80;
    if ([scheme isEqualToString:@"https"]) return 443;
    return -1;
}

static bool HasSameOrigin(NSString *lhs, NSString *rhs) {
    if (lhs.length == 0 || rhs.length == 0) return false;
    NSURL *lhsURL = [NSURL URLWithString:lhs];
    NSURL *rhsURL = [NSURL URLWithString:rhs];
    if (!lhsURL || !rhsURL) return false;
    NSString *lhsScheme = lhsURL.scheme.lowercaseString;
    NSString *rhsScheme = rhsURL.scheme.lowercaseString;
    NSString *lhsHost = lhsURL.host.lowercaseString;
    NSString *rhsHost = rhsURL.host.lowercaseString;
    if (lhsScheme.length == 0 || rhsScheme.length == 0 || lhsHost.length == 0 || rhsHost.length == 0) {
        return false;
    }
    const int lhsPort = EffectivePortForURL(lhsURL);
    const int rhsPort = EffectivePortForURL(rhsURL);
    if (lhsPort < 0 || rhsPort < 0) return false;
    return [lhsScheme isEqualToString:rhsScheme] &&
           [lhsHost isEqualToString:rhsHost] &&
           lhsPort == rhsPort;
}

static bool IsRedirectStatusCode(int statusCode) {
    return statusCode == 301 || statusCode == 302 || statusCode == 303 ||
           statusCode == 307 || statusCode == 308;
}

/// Read-only cookie collector for same-origin in-memory fetches. CEF runs Visit() on the UI thread
/// and may skip Visit() altogether when 0 cookies match; the destructor always runs once visiting
/// ends, guaranteeing exactly one delivery back onto TID_IO (or an abort signal if CEF is shutting down).
class VJDeckCookieCollector : public CefCookieVisitor {
public:
    VJDeckCookieCollector(bool isHTTPS,
                          std::function<void(const std::string &, bool)> onComplete)
        : is_https_(isHTTPS), on_complete_(std::move(onComplete)) {}

    ~VJDeckCookieCollector() override {
        DeliverOnce();
    }

    bool Visit(const CefCookie &cookie,
               int count,
               int total,
               bool &deleteCookie) override {
        deleteCookie = false;
        const bool skipSecure = cookie.secure && !is_https_;
        const bool expired = cookie.has_expires && cookie.expires.val <= CefBaseTime::Now().val;
        if (!skipSecure && !expired) {
            std::string name = CefString(&cookie.name).ToString();
            std::string value = CefString(&cookie.value).ToString();
            auto hasControl = [](const std::string &s) {
                return s.find_first_of("\r\n\0", 0, 3) != std::string::npos;
            };
            if (!name.empty() && !hasControl(name) && !hasControl(value)) {
                if (!cookie_header_.empty()) cookie_header_.append("; ");
                cookie_header_.append(name);
                cookie_header_.push_back('=');
                cookie_header_.append(value);
            }
        }
        if (count + 1 >= total) {
            DeliverOnce();
        }
        return true;
    }

private:
    void DeliverOnce() {
        if (delivered_.exchange(true)) return;
        auto cb = std::make_shared<std::function<void(const std::string &, bool)>>(std::move(on_complete_));
        on_complete_ = nullptr;
        std::string header = std::move(cookie_header_);
        if (!cb || !(*cb)) return;
        if (!PostToCEFIOThread([cb, header = std::move(header)]() {
                (*cb)(header, true);
            })) {
            (*cb)(std::string(), false);
        }
    }

    bool is_https_ = false;
    std::string cookie_header_;
    std::atomic<bool> delivered_{false};
    std::function<void(const std::string &, bool)> on_complete_;

    IMPLEMENT_REFCOUNTING(VJDeckCookieCollector);
};

class VJDeckInMemoryFetchClient : public CefURLRequestClient {
public:
    static constexpr int kMaxRedirects = 5;

    using CompletionBlock = void (^)(NSData * _Nullable data,
                                     NSInteger statusCode,
                                     NSString * _Nullable mimeType,
                                     NSString * _Nullable finalURL,
                                     NSString * _Nullable contentRange,
                                     int64_t expectedTotalBytes);

    VJDeckInMemoryFetchClient(NSString *initialURL,
                              NSString * _Nullable pageOriginURL,
                              NSDictionary<NSString *, NSString *> * _Nullable headers,
                              size_t maxBytes,
                              NSTimeInterval timeoutSeconds,
                              CompletionBlock completion,
                              std::function<void()> onDone)
        : current_url_([initialURL copy]),
          page_origin_url_([pageOriginURL copy]),
          current_headers_(SanitizeInitialHeaders(headers)),
          max_bytes_(maxBytes),
          timeout_seconds_(timeoutSeconds),
          completion_([completion copy]),
          on_done_(std::move(onDone)),
          buffer_([NSMutableData data]) {}

    void StartOnIO(CefRefPtr<CefRequestContext> context) {
        if (cancelled_.load() || finished_flag_.load()) {
            buffer_ = nil;
            Finish(nil, 0, nil, current_url_, nil, -1);
            return;
        }
        request_context_ = context;
        if (timeout_seconds_ > 0 && !timeout_scheduled_) {
            timeout_scheduled_ = true;
            const int64_t delayMs = static_cast<int64_t>(timeout_seconds_ * 1000.0);
            if (delayMs > 0) {
                CefRefPtr<VJDeckInMemoryFetchClient> self(this);
                CefPostDelayedTask(TID_IO, new VJDeckClosureTask([self]() {
                    self->OnTimeoutOnIO();
                }), delayMs);
            }
        }
        BeginHopOnIO();
    }

    void Cancel() {
        cancelled_.store(true);
        CefRefPtr<VJDeckInMemoryFetchClient> self(this);
        // Report completion only after the IO thread has torn the request down, so the Swift caller
        // never resumes while Chromium is still receiving bytes for this fetch.
        if (!PostToCEFIOThread([self]() {
                @autoreleasepool {
                    self->buffer_ = nil;
                    self->request_context_ = nullptr;
                    if (self->url_request_) {
                        self->url_request_->Cancel();
                        self->url_request_ = nullptr;
                    }
                    self->Finish(nil, 0, nil, nil, nil, self->expected_total_.load());
                }
            })) {
            // IO thread no longer accepts tasks (CEF shutting down): nothing is in flight on it, so
            // finish now; buffer_ is released on destruction.
            Finish(nil, 0, nil, nil, nil, expected_total_.load());
        }
    }

    void OnRequestComplete(CefRefPtr<CefURLRequest> request) override {
        @autoreleasepool {
            url_request_ = nullptr;
            if (cancelled_.load() || finished_flag_.load()) {
                buffer_ = nil;
                request_context_ = nullptr;
                Finish(nil, 0, nil, current_url_, nil, expected_total_.load());
                return;
            }

            CefRefPtr<CefResponse> response = request ? request->GetResponse() : nullptr;
            const int statusCode = response ? response->GetStatus() : 0;
            NSString *mimeType = nil;
            NSString *contentRange = nil;
            int64_t total = expected_total_.load();

            if (response) {
                std::string mimeStr = response->GetMimeType().ToString();
                if (!mimeStr.empty()) mimeType = [NSString stringWithUTF8String:mimeStr.c_str()];

                if (IsRedirectStatusCode(statusCode) && !overflowed_.load()) {
                    std::string locationStr = response->GetHeaderByName("Location").ToString();
                    if (!locationStr.empty()) {
                        if (FollowRedirectOnIO(locationStr)) {
                            return;
                        }
                        buffer_ = nil;
                        request_context_ = nullptr;
                        Finish(nil, statusCode, mimeType, current_url_, nil, -1);
                        return;
                    }
                }

                if (total < 0) {
                    CefString cl = response->GetHeaderByName("Content-Length");
                    if (!cl.empty()) {
                        const int64_t parsed = strtoll(cl.ToString().c_str(), nullptr, 10);
                        if (parsed >= 0) total = parsed;
                    }
                }
                CefString cr = response->GetHeaderByName("Content-Range");
                if (!cr.empty()) {
                    const std::string crStr = cr.ToString();
                    contentRange = [NSString stringWithUTF8String:crStr.c_str()];
                    const size_t slash = crStr.find('/');
                    if (slash != std::string::npos && slash + 1 < crStr.size()) {
                        const int64_t parsedTotal = strtoll(crStr.c_str() + slash + 1, nullptr, 10);
                        if (parsedTotal > 0) total = parsedTotal;
                    }
                }
            }

            const bool ok = request &&
                            request->GetRequestStatus() == UR_SUCCESS &&
                            (statusCode == 200 || statusCode == 206) &&
                            !cancelled_.load() &&
                            !overflowed_.load();
            NSData *resultData = ok ? [buffer_ copy] : nil;
            NSString *finalURL = current_url_;
            buffer_ = nil;
            request_context_ = nullptr;
            Finish(resultData, statusCode, mimeType, finalURL, contentRange, total);
        }
    }

    void OnUploadProgress(CefRefPtr<CefURLRequest> request, int64_t current, int64_t total) override {}

    void OnDownloadProgress(CefRefPtr<CefURLRequest> request, int64_t current, int64_t total) override {
        CefRefPtr<CefResponse> response = request ? request->GetResponse() : nullptr;
        if (response && IsRedirectStatusCode(response->GetStatus())) return;
        if (total > 0) {
            expected_total_.store(total);
            if (static_cast<uint64_t>(total) > max_bytes_) {
                overflowed_.store(true);
                if (request) request->Cancel();
            }
        }
    }

    void OnDownloadData(CefRefPtr<CefURLRequest> request, const void *data, size_t data_length) override {
        if (cancelled_.load() || overflowed_.load() || !data || data_length == 0) return;
        CefRefPtr<CefResponse> response = request ? request->GetResponse() : nullptr;
        if (response && IsRedirectStatusCode(response->GetStatus())) return;
        if (!buffer_) return;
        if (buffer_.length + data_length > max_bytes_) {
            overflowed_.store(true);
            buffer_ = nil;
            if (request) request->Cancel();
            return;
        }
        [buffer_ appendBytes:data length:data_length];
    }

    bool GetAuthCredentials(bool isProxy,
                            const CefString &host,
                            int port,
                            const CefString &realm,
                            const CefString &scheme,
                            CefRefPtr<CefAuthCallback> callback) override {
        return false;
    }

private:
    static NSDictionary<NSString *, NSString *> *SanitizeInitialHeaders(
        NSDictionary<NSString *, NSString *> * _Nullable headers) {
        NSMutableDictionary<NSString *, NSString *> *result = [NSMutableDictionary dictionary];
        for (NSString *key in headers) {
            NSString *val = headers[key];
            if (![key isKindOfClass:[NSString class]] || ![val isKindOfClass:[NSString class]]) continue;
            if ([key caseInsensitiveCompare:@"Cookie"] == NSOrderedSame) continue;
            result[key] = val;
        }
        return [result copy];
    }

    static NSDictionary<NSString *, NSString *> *StripCredentialHeaders(
        NSDictionary<NSString *, NSString *> * _Nullable headers) {
        NSMutableDictionary<NSString *, NSString *> *result = [NSMutableDictionary dictionary];
        for (NSString *key in headers) {
            NSString *val = headers[key];
            if (![key isKindOfClass:[NSString class]] || ![val isKindOfClass:[NSString class]]) continue;
            if ([key caseInsensitiveCompare:@"Cookie"] == NSOrderedSame ||
                [key caseInsensitiveCompare:@"Authorization"] == NSOrderedSame ||
                [key caseInsensitiveCompare:@"Origin"] == NSOrderedSame) {
                continue;
            }
            result[key] = val;
        }
        return [result copy];
    }

    void OnTimeoutOnIO() {
        if (finished_flag_.load() || cancelled_.load()) return;
        cancelled_.store(true);
        @autoreleasepool {
            buffer_ = nil;
            request_context_ = nullptr;
            if (url_request_) {
                url_request_->Cancel();
                url_request_ = nullptr;
            }
        }
        Finish(nil, 0, nil, current_url_, nil, expected_total_.load());
    }

    void BeginHopOnIO() {
        @autoreleasepool {
            if (cancelled_.load() || finished_flag_.load() || current_url_.length == 0) {
                buffer_ = nil;
                request_context_ = nullptr;
                Finish(nil, 0, nil, current_url_, nil, -1);
                return;
            }

            if (HasSameOrigin(current_url_, page_origin_url_)) {
                // Read from the tab's own cookie jar (falls back to the global one).
                CefRefPtr<CefCookieManager> cookieManager =
                    request_context_ ? request_context_->GetCookieManager(nullptr) : nullptr;
                if (!cookieManager) {
                    cookieManager = CefCookieManager::GetGlobalManager(nullptr);
                }
                if (cookieManager) {
                    NSURL *parsed = [NSURL URLWithString:current_url_];
                    const bool isHTTPS = [parsed.scheme.lowercaseString isEqualToString:@"https"];
                    CefRefPtr<VJDeckInMemoryFetchClient> self(this);
                    CefRefPtr<VJDeckCookieCollector> visitor = new VJDeckCookieCollector(
                        isHTTPS,
                        [self](const std::string &cookieHeader, bool onIOThread) {
                            if (!onIOThread) {
                                self->cancelled_.store(true);
                                self->Finish(nil, 0, nil, nil, nil, -1);
                                return;
                            }
                            self->LaunchRequestOnIO(cookieHeader);
                        });
                    cookieManager->VisitUrlCookies([current_url_ UTF8String], true, visitor);
                    return;
                }
            }

            LaunchRequestOnIO(std::string());
        }
    }

    void LaunchRequestOnIO(const std::string &cookieHeader) {
        @autoreleasepool {
            if (cancelled_.load() || finished_flag_.load() || current_url_.length == 0) {
                buffer_ = nil;
                request_context_ = nullptr;
                Finish(nil, 0, nil, current_url_, nil, -1);
                return;
            }

            CefRefPtr<CefRequest> request = CefRequest::Create();
            request->SetURL([current_url_ UTF8String]);
            request->SetMethod("GET");
            // Never set UR_FLAG_ALLOW_STORED_CREDENTIALS: prevents Set-Cookie persistence into the
            // permanent Chromium profile and blocks automatic cross-origin SameSite cookie attachment.
            request->SetFlags(UR_FLAG_DISABLE_CACHE | UR_FLAG_STOP_ON_REDIRECT | UR_FLAG_NO_RETRY_ON_5XX);

            CefRequest::HeaderMap headerMap;
            for (NSString *key in current_headers_) {
                NSString *val = current_headers_[key];
                if (![key isKindOfClass:[NSString class]] || ![val isKindOfClass:[NSString class]]) continue;
                if ([key caseInsensitiveCompare:@"Cookie"] == NSOrderedSame) continue;
                if ([key caseInsensitiveCompare:@"Referer"] == NSOrderedSame) {
                    request->SetReferrer([val UTF8String], REFERRER_POLICY_DEFAULT);
                    continue;
                }
                headerMap.insert(std::make_pair(CefString([key UTF8String]), CefString([val UTF8String])));
            }
            if (!cookieHeader.empty()) {
                headerMap.insert(std::make_pair(CefString("Cookie"), CefString(cookieHeader)));
            }
            if (!headerMap.empty()) {
                request->SetHeaderMap(headerMap);
            }

            url_request_ = CefURLRequest::Create(request, this, request_context_);
            if (!url_request_) {
                buffer_ = nil;
                request_context_ = nullptr;
                Finish(nil, 0, nil, current_url_, nil, -1);
            }
        }
    }

    bool FollowRedirectOnIO(const std::string &locationStr) {
        if (redirect_count_ >= kMaxRedirects) return false;
        NSString *locationNS = [NSString stringWithUTF8String:locationStr.c_str()];
        NSURL *baseURL = current_url_ ? [NSURL URLWithString:current_url_] : nil;
        NSURL *resolved = (locationNS.length > 0 && baseURL)
            ? [NSURL URLWithString:locationNS relativeToURL:baseURL].absoluteURL
            : nil;
        NSString *nextScheme = resolved.scheme.lowercaseString;
        NSString *nextURL = resolved.absoluteString;
        if (!resolved || nextURL.length == 0 ||
            !([nextScheme isEqualToString:@"http"] || [nextScheme isEqualToString:@"https"])) {
            return false;
        }

        redirect_count_++;
        current_url_ = [nextURL copy];
        if (!HasSameOrigin(current_url_, page_origin_url_)) {
            current_headers_ = StripCredentialHeaders(current_headers_);
        }
        buffer_ = [NSMutableData data];
        expected_total_.store(-1);
        BeginHopOnIO();
        return true;
    }

    void Finish(NSData *data,
                NSInteger statusCode,
                NSString *mimeType,
                NSString *finalURL,
                NSString *contentRange,
                int64_t expectedTotal) {
        CompletionBlock completion = nil;
        std::function<void()> onDone;
        {
            std::lock_guard<std::mutex> lock(finish_mutex_);
            if (finished_) return;
            finished_ = true;
            finished_flag_.store(true);
            completion = completion_;
            completion_ = nil;
            onDone = std::move(on_done_);
        }
        if (onDone) onDone();
        if (completion) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                completion(data, statusCode, mimeType, finalURL, contentRange, expectedTotal);
            });
        }
    }

    NSString *current_url_;
    NSString *page_origin_url_;
    NSDictionary<NSString *, NSString *> *current_headers_;
    size_t max_bytes_;
    NSTimeInterval timeout_seconds_;
    bool timeout_scheduled_ = false;
    int redirect_count_ = 0;
    std::mutex finish_mutex_;
    bool finished_ = false;
    std::atomic<bool> finished_flag_{false};
    CompletionBlock completion_;
    std::function<void()> on_done_;
    NSMutableData *buffer_;
    std::atomic<bool> cancelled_{false};
    std::atomic<bool> overflowed_{false};
    std::atomic<int64_t> expected_total_{-1};
    CefRefPtr<CefRequestContext> request_context_;
    CefRefPtr<CefURLRequest> url_request_;

    IMPLEMENT_REFCOUNTING(VJDeckInMemoryFetchClient);
};

// MARK: - Main Visible Tab Client (Native Alloy NSView)

class VJDeckTabClient : public CefClient,
                        public CefLifeSpanHandler,
                        public CefLoadHandler,
                        public CefDisplayHandler,
                        public CefKeyboardHandler,
                        public CefRequestHandler {
public:
    VJDeckTabClient(NSUUID *tabID,
                    NSString *trackerScript,
                    __weak id<VJDeckCEFTabDelegate> delegate,
                    CefRefPtr<VJDeckMirrorClient> mirrorClient,
                    CefRefPtr<VJDeckMirrorClient> previewAtlasClient,
                    __weak NSView *containerView)
        : tab_id_(tabID),
          tracker_script_(trackerScript ? [trackerScript UTF8String] : ""),
          delegate_(delegate),
          mirror_client_(mirrorClient),
          preview_atlas_client_(previewAtlasClient),
          container_view_(containerView) {}

    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
    CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
    CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
    CefRefPtr<CefKeyboardHandler> GetKeyboardHandler() override { return this; }
    CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }

    /// CefBrowserHost::CreateBrowser only posts the creation, and CEF keeps the parent NSView as a
    /// raw pointer. Holding it here (CEF holds this client until creation runs) keeps a tab closed in
    /// that gap from freeing the view CEF is about to add the browser to. Main thread only.
    void HoldParentUntilCreated(NSView *parentView) {
        creation_parent_ = parentView;
    }

    CefRefPtr<CefBrowser> GetBrowser() {
        std::lock_guard<std::mutex> lock(mutex_);
        return browser_;
    }

    /// Loads `url` now, or right after Chromium finishes creating the browser: between
    /// CreateBrowser and OnAfterCreated there is no browser to navigate yet.
    void LoadURLWhenReady(const std::string &url) {
        CefRefPtr<CefBrowser> b;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            b = browser_;
            if (!b) pending_load_url_ = url;
        }
        if (b && b->GetMainFrame()) {
            b->GetMainFrame()->LoadURL(url);
        }
    }

    void SetPendingMuted(bool muted) {
        CefRefPtr<CefBrowser> b;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            pending_muted_ = muted;
            b = browser_;
        }
        if (b && b->GetHost()) {
            b->GetHost()->SetAudioMuted(muted);
        }
    }

    void SetPreviewAtlasAllowed(bool allowed) {
        preview_atlas_allowed_.store(allowed);
        if (!allowed && preview_atlas_client_) {
            preview_atlas_client_->CloseMirror();
        }
    }

    void CloseAll() {
        is_closing_.store(true);
        preview_atlas_allowed_.store(false);
        if (mirror_client_) {
            mirror_client_->Shutdown();
        }
        if (preview_atlas_client_) {
            preview_atlas_client_->Shutdown();
        }
        CefRefPtr<CefBrowser> b;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            b = browser_;
            browser_ = nullptr;
        }
        if (b) {
            CloseWindowedBrowser(b);
        }
    }

    // CefLifeSpanHandler
    void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
        g_liveBrowserCount.fetch_add(1);
        NSView *parentView = creation_parent_;
        creation_parent_ = nil;
        if (is_closing_.load()) {
            // The tab was closed while Chromium was still creating this browser, so CloseAll() had
            // nothing to close yet. OnBeforeClose still balances the live count. CEF is mid-creation
            // here and keeps using the browser after this returns, while tearing down its view
            // destroys it synchronously, so close from a later task. The task also carries the last
            // reference to the parent view: freeing it here would tear the browser view down now.
            std::function<void()> closeLater = [browser, parentView]() {
                CloseWindowedBrowser(browser);
                (void)parentView;
            };
            if (!CefPostTask(TID_UI, new VJDeckClosureTask(closeLater))) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    closeLater();
                });
            }
            return;
        }
        {
            std::lock_guard<std::mutex> lock(g_clientsMutex);
            g_activeTabClients.insert(this);
        }
        bool muted = false;
        std::string pendingURL;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            browser_ = browser;
            muted = pending_muted_;
            pendingURL.swap(pending_load_url_);
        }
        if (muted && browser->GetHost()) {
            browser->GetHost()->SetAudioMuted(true);
        }
        if (!pendingURL.empty() && browser->GetMainFrame()) {
            browser->GetMainFrame()->LoadURL(pendingURL);
        }
        __weak NSView *weakContainer = container_view_;
        CefWindowHandle handle = browser->GetHost() ? browser->GetHost()->GetWindowHandle() : nullptr;
        dispatch_async(dispatch_get_main_queue(), ^{
            NSView *container = weakContainer;
            if (!container) return;
            NSView *browserView = (__bridge NSView *)handle;
            if (browserView && browserView.superview == container) {
                browserView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
                browserView.frame = container.bounds;
            }
            for (NSView *sub in container.subviews) {
                sub.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
                sub.frame = container.bounds;
            }
        });
    }

    /// This browser is windowed: CEF hosts it in its own NSView inside the tab's container. Returning
    /// false (the default) makes CEF send -performClose: to that view's NSWindow, which is the whole
    /// Web Browser window. When the page has no beforeunload/unload handlers (the tracker script adds
    /// one, so this means a page it has not reached yet: a tab still loading, an error page) CEF
    /// calls DoClose synchronously inside CloseBrowser(), while the tab is still in the window, and
    /// the window closed with the tab. A page calling window.close() reaches here too. Returning true
    /// keeps the window open; tearing down the browser's NSView (CloseWindowedBrowser) is what
    /// completes the close.
    bool DoClose(CefRefPtr<CefBrowser> browser) override {
        return true;
    }

    void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
        g_liveBrowserCount.fetch_sub(1);
        if (mirror_client_) {
            mirror_client_->CloseMirror();
        }
        if (preview_atlas_client_) {
            preview_atlas_client_->CloseMirror();
        }
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (browser_.get() == browser.get()) {
                browser_ = nullptr;
            }
        }
        {
            std::lock_guard<std::mutex> lock(g_clientsMutex);
            g_activeTabClients.erase(this);
        }
    }

    bool OnBeforePopup(CefRefPtr<CefBrowser> browser,
                       CefRefPtr<CefFrame> frame,
                       int popup_id,
                       const CefString &target_url,
                       const CefString &target_frame_name,
                       CefLifeSpanHandler::WindowOpenDisposition target_disposition,
                       bool user_gesture,
                       const CefPopupFeatures &popupFeatures,
                       CefWindowInfo &windowInfo,
                       CefRefPtr<CefClient> &client,
                       CefBrowserSettings &settings,
                       CefRefPtr<CefDictionaryValue> &extra_info,
                       bool *no_javascript_access) override {
        // The tracker runs in the main frame and opens the mirror on about:blank. Any other frame
        // (an ad iframe, say) using the name gets ordinary popup handling, so it cannot take over
        // the shared-texture mirror that feeds the Decks.
        const std::string popupURL = target_url.ToString();
        const std::string targetName = target_frame_name.ToString();
        const bool isMainBlank = frame && frame->IsMain()
            && (popupURL.empty() || popupURL == "about:blank");
        if (targetName == "__vjdeck_mirror" && isMainBlank && !is_closing_.load()) {
            windowInfo.SetAsWindowless(nullptr);
            windowInfo.shared_texture_enabled = true;
            settings.windowless_frame_rate = 60;
            client = mirror_client_;
            *no_javascript_access = false;
            return false;
        }
        if (targetName == "__vjdeck_preview_atlas" && isMainBlank && preview_atlas_allowed_.load() && !is_closing_.load()) {
            windowInfo.SetAsWindowless(nullptr);
            windowInfo.shared_texture_enabled = true;
            settings.windowless_frame_rate = 30;
            client = preview_atlas_client_;
            *no_javascript_access = false;
            return false;
        }

        // Popup blocking is disabled globally so the tracker's script-opened mirror works; page popups are
        // filtered here instead, and only user-initiated ones (link clicks, buttons) become tabs.
        if (!user_gesture) return true;

        std::string urlStr = target_url.ToString();
        if (!urlStr.empty() && urlStr != "about:blank") {
            NSString *nsURL = [NSString stringWithUTF8String:urlStr.c_str()];
            __weak id<VJDeckCEFTabDelegate> weakDel = delegate_;
            NSUUID *tid = tab_id_;
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakDel cefTab:tid didRequestOpenPopupURL:nsURL];
            });
        }
        return true;
    }

    // CefLoadHandler
    void OnLoadingStateChange(CefRefPtr<CefBrowser> browser,
                              bool isLoading,
                              bool canGoBack,
                              bool canGoForward) override {
        __weak id<VJDeckCEFTabDelegate> weakDel = delegate_;
        NSUUID *tid = tab_id_;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakDel cefTab:tid
           didUpdateLoading:isLoading
                  canGoBack:canGoBack
               canGoForward:canGoForward];
        });
    }

    void OnLoadStart(CefRefPtr<CefBrowser> browser,
                     CefRefPtr<CefFrame> frame,
                     TransitionType transition_type) override {
        if (!frame->IsMain()) return;
        nav_generation_->fetch_add(1, std::memory_order_acq_rel);
        preview_atlas_allowed_.store(false);
        if (mirror_client_) {
            mirror_client_->CloseMirror();
        }
        if (preview_atlas_client_) {
            preview_atlas_client_->CloseMirror();
        }
        {
            std::lock_guard<std::mutex> lock(cors_mutex_);
            cors_media_urls_.clear();
            cors_generation_++;
        }
        __weak id<VJDeckCEFTabDelegate> weakDel = delegate_;
        NSUUID *tid = tab_id_;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakDel cefTabDidStartNavigation:tid];
        });
    }

    void OnLoadEnd(CefRefPtr<CefBrowser> browser,
                   CefRefPtr<CefFrame> frame,
                   int httpStatusCode) override {
        if (!frame->IsMain()) return;
        if (!tracker_script_.empty()) {
            frame->ExecuteJavaScript(tracker_script_, frame->GetURL(), 0);
        }
        __weak id<VJDeckCEFTabDelegate> weakDel = delegate_;
        NSUUID *tid = tab_id_;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakDel cefTabDidFinishNavigation:tid];
        });
    }

    void OnLoadError(CefRefPtr<CefBrowser> browser,
                     CefRefPtr<CefFrame> frame,
                     ErrorCode errorCode,
                     const CefString &errorText,
                     const CefString &failedUrl) override {
        if (!frame->IsMain()) return;
        if (errorCode == ERR_ABORTED) return;
        std::string errStr = errorText.ToString();
        NSString *nsErr = [NSString stringWithUTF8String:errStr.c_str()];
        __weak id<VJDeckCEFTabDelegate> weakDel = delegate_;
        NSUUID *tid = tab_id_;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakDel cefTab:tid didFailNavigationWithError:nsErr];
        });
    }

    // CefDisplayHandler
    void OnAddressChange(CefRefPtr<CefBrowser> browser,
                         CefRefPtr<CefFrame> frame,
                         const CefString &url) override {
        if (!frame->IsMain()) return;
        std::string u = url.ToString();
        const std::string nonFragment = StripURLFragment(u);
        if (!last_non_fragment_url_.empty() && nonFragment != last_non_fragment_url_) {
            nav_generation_->fetch_add(1, std::memory_order_acq_rel);
        }
        last_non_fragment_url_ = nonFragment;
        NSString *nsURL = [NSString stringWithUTF8String:u.c_str()];
        __weak id<VJDeckCEFTabDelegate> weakDel = delegate_;
        NSUUID *tid = tab_id_;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakDel cefTab:tid didUpdateURL:nsURL];
        });
    }

    void OnTitleChange(CefRefPtr<CefBrowser> browser, const CefString &title) override {
        std::string t = title.ToString();
        NSString *nsTitle = [NSString stringWithUTF8String:t.c_str()];
        __weak id<VJDeckCEFTabDelegate> weakDel = delegate_;
        NSUUID *tid = tab_id_;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakDel cefTab:tid didUpdateTitle:nsTitle];
        });
    }

    void OnFaviconURLChange(CefRefPtr<CefBrowser> browser, const std::vector<CefString> &icon_urls) override {
        NSMutableArray<NSString *> *urls = [NSMutableArray arrayWithCapacity:icon_urls.size()];
        for (const auto &iconURL : icon_urls) {
            std::string value = iconURL.ToString();
            NSString *string = value.empty() ? nil : [NSString stringWithUTF8String:value.c_str()];
            if (string) [urls addObject:string];
        }
        __weak id<VJDeckCEFTabDelegate> weakDel = delegate_;
        NSUUID *tid = tab_id_;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakDel cefTab:tid didUpdateFaviconURLs:urls];
        });
    }

    // CefKeyboardHandler
    // A focused Chromium view claims every key equivalent, so SwiftUI `.keyboardShortcut` buttons
    // never see ⌘T/⌘W/⌘D…. Keys the page leaves unhandled come back here before CEF offers them to
    // the main menu; window shortcuts are handed to the delegate and kept from the menu (⌘W would
    // otherwise close the whole window).
    bool OnKeyEvent(CefRefPtr<CefBrowser> browser,
                    const CefKeyEvent &event,
                    CefEventHandle os_event) override {
        NSEvent *nsEvent = (__bridge NSEvent *)os_event;
        if (!nsEvent || nsEvent.type != NSEventTypeKeyDown ||
            !(nsEvent.modifierFlags & NSEventModifierFlagCommand)) {
            return false;
        }
        id<VJDeckCEFTabDelegate> del = delegate_;
        if (!del) return false;
        // One key press can arrive as RAWKEYDOWN plus CHAR with the same NSEvent; perform it once.
        bool isPress = event.type == KEYEVENT_RAWKEYDOWN || event.type == KEYEVENT_KEYDOWN;
        bool perform = isPress && nsEvent != last_key_equivalent_;
        if (perform) last_key_equivalent_ = nsEvent;
        return [del cefTab:tab_id_ handleKeyEquivalent:nsEvent perform:perform];
    }

    void OnLoadingProgressChange(CefRefPtr<CefBrowser> browser, double progress) override {
        __weak id<VJDeckCEFTabDelegate> weakDel = delegate_;
        NSUUID *tid = tab_id_;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakDel cefTab:tid didUpdateProgress:progress];
        });
    }

    bool OnConsoleMessage(CefRefPtr<CefBrowser> browser,
                          cef_log_severity_t level,
                          const CefString &message,
                          const CefString &source,
                          int line) override {
        static const std::string kPrefix = "__VJDECK_MSG__:";
        static const std::string kCORSPrefix = "__VJDECK_CORS__:";
        static const std::string kCORSRevokePrefix = "__VJDECK_CORS_REVOKE__:";
        std::string raw = message.ToString();
        if (raw.rfind(kCORSPrefix, 0) == 0) {
            AllowCORSMediaURL(browser, raw.substr(kCORSPrefix.size()));
            return true;
        }
        if (raw.rfind(kCORSRevokePrefix, 0) == 0) {
            RevokeCORSMediaURL(browser, raw.substr(kCORSRevokePrefix.size()));
            return true;
        }
        if (raw.rfind(kPrefix, 0) != 0) {
            return false;
        }
        std::string jsonStr = raw.substr(kPrefix.size());
        NSData *data = [NSData dataWithBytes:jsonStr.data() length:jsonStr.size()];
        if (!data) return true;
        NSError *err = nil;
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
        if ([obj isKindOfClass:[NSDictionary class]]) {
            NSDictionary *dict = (NSDictionary *)obj;
            __weak id<VJDeckCEFTabDelegate> weakDel = delegate_;
            NSUUID *tid = tab_id_;
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakDel cefTab:tid didReceiveTrackerPayload:dict];
            });
        }
        return true;
    }

    // CefRequestHandler (IO thread)
    CefRefPtr<CefResourceRequestHandler> GetResourceRequestHandler(CefRefPtr<CefBrowser> browser,
                                                                   CefRefPtr<CefFrame> frame,
                                                                   CefRefPtr<CefRequest> request,
                                                                   bool is_navigation,
                                                                   bool is_download,
                                                                   const CefString &request_initiator,
                                                                   bool &disable_default_handling) override {
        if (is_navigation || is_download) return nullptr;
        const CefRequest::ResourceType resourceType = request->GetResourceType();
        if (resourceType == RT_MEDIA) {
            const std::string url = StripURLFragment(request->GetURL().ToString());
            std::lock_guard<std::mutex> lock(cors_mutex_);
            if (std::find(cors_media_urls_.begin(), cors_media_urls_.end(), url) != cors_media_urls_.end()) {
                return new VJDeckCORSMediaRequestHandler();
            }
        }
        if (resourceType == RT_XHR || resourceType == RT_MEDIA ||
            resourceType == RT_SUB_RESOURCE || resourceType == RT_PREFETCH) {
            const uint64_t capturedGen = nav_generation_->load(std::memory_order_acquire);
            return new VJDeckMediaObserverRequestHandler(tab_id_, delegate_, nav_generation_, capturedGen);
        }
        return nullptr;
    }

private:
    /// Closes a windowed tab browser. On macOS the browser's lifetime is tied to its CEF host NSView
    /// (the view CEF adds to the tab's container; only that superview owns it): removing the view
    /// deallocates it, and its dealloc calls WindowDestroyed, which force-closes the browser without
    /// consulting DoClose (runs unload handlers if the page has any, then OnBeforeClose). Calling
    /// CloseBrowser() afterwards would dispatch those handlers a second time, and before the removal
    /// it would only reach DoClose, which never destroys this browser. Runs on the main (CEF UI)
    /// thread, never from inside a CEF callback for the same browser.
    static void CloseWindowedBrowser(CefRefPtr<CefBrowser> browser) {
        CefRefPtr<CefBrowserHost> host = browser->GetHost();
        if (!host) return;
        @autoreleasepool {
            NSView *browserView = (__bridge NSView *)host->GetWindowHandle();
            [browserView removeFromSuperview];
        }
    }

    // Entries are never evicted: an element already reloaded in CORS mode depends on its URL staying
    // proxied for every later Range request. Past the cap new upgrades are simply not offered.
    static constexpr size_t kMaxCORSMediaURLs = 256;

    /// The tracker found its <video> tainted: proxy that media URL with CORS headers (see
    /// VJDeckCORSMediaHandler), then tell the page it may reload the element in CORS mode. The reply
    /// goes out only after the URL is registered, so the reload's request is always matched. The
    /// host check resolves DNS, so it runs off the main thread.
    void AllowCORSMediaURL(CefRefPtr<CefBrowser> browser, const std::string &rawURL) {
        const std::string url = StripURLFragment(rawURL);
        NSString *nsURL = [NSString stringWithUTF8String:url.c_str()];
        if (!nsURL || !browser) return;
        uint64_t generation;
        {
            std::lock_guard<std::mutex> lock(cors_mutex_);
            generation = cors_generation_;
        }
        CefRefPtr<VJDeckTabClient> self(this);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            if (!IsProxyableMediaURL(nsURL)) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                {
                    std::lock_guard<std::mutex> lock(self->cors_mutex_);
                    // The page navigated meanwhile: the URL belongs to a document that is gone.
                    if (self->cors_generation_ != generation) return;
                    auto &urls = self->cors_media_urls_;
                    if (std::find(urls.begin(), urls.end(), url) == urls.end()) {
                        if (urls.size() >= kMaxCORSMediaURLs) return;
                        urls.push_back(url);
                    }
                }
                self->ReplyToTracker(browser, "__vjdeckCorsUpgradeReady", nsURL);
            });
        });
    }

    /// The CORS reload failed (e.g. the media needs cookies). Stop proxying the URL before the
    /// tracker puts the element back in no-cors mode, so that reload reaches the network as the page
    /// first made it, with cookies.
    void RevokeCORSMediaURL(CefRefPtr<CefBrowser> browser, const std::string &rawURL) {
        const std::string url = StripURLFragment(rawURL);
        NSString *nsURL = [NSString stringWithUTF8String:url.c_str()];
        if (!nsURL) return;
        {
            std::lock_guard<std::mutex> lock(cors_mutex_);
            cors_media_urls_.erase(std::remove(cors_media_urls_.begin(), cors_media_urls_.end(), url),
                                   cors_media_urls_.end());
        }
        ReplyToTracker(browser, "__vjdeckCorsRevoked", nsURL);
    }

    void ReplyToTracker(CefRefPtr<CefBrowser> browser, const char *function, NSString *url) {
        NSData *json = [NSJSONSerialization dataWithJSONObject:@[url] options:0 error:nil];
        if (!json) return;
        NSString *array = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
        NSString *script = [NSString stringWithFormat:@"window.%s && window.%s.apply(null, %@);",
                                                      function, function, array];
        CefRefPtr<CefFrame> frame = browser ? browser->GetMainFrame() : nullptr;
        if (frame) frame->ExecuteJavaScript([script UTF8String], frame->GetURL(), 0);
    }

    NSUUID *tab_id_;
    std::string tracker_script_;
    __weak id<VJDeckCEFTabDelegate> delegate_;
    CefRefPtr<VJDeckMirrorClient> mirror_client_;
    CefRefPtr<VJDeckMirrorClient> preview_atlas_client_;
    __weak NSView *container_view_;
    NSView *creation_parent_ = nil; // main thread only; see HoldParentUntilCreated
    std::mutex mutex_;
    CefRefPtr<CefBrowser> browser_;
    bool pending_muted_ = false;
    std::string pending_load_url_;
    std::atomic<bool> preview_atlas_allowed_{false};
    std::atomic<bool> is_closing_{false};
    __weak NSEvent *last_key_equivalent_ = nil; // main thread only (OnKeyEvent)
    std::mutex cors_mutex_;
    std::vector<std::string> cors_media_urls_; // fragment-free media URLs proxied with CORS headers
    uint64_t cors_generation_ = 0;             // bumped on each main-frame load
    std::shared_ptr<std::atomic<uint64_t>> nav_generation_{std::make_shared<std::atomic<uint64_t>>(0)};
    std::string last_non_fragment_url_;        // main thread only (OnAddressChange)

    IMPLEMENT_REFCOUNTING(VJDeckTabClient);
};

// MARK: - Browsing Data Removal (Settings › Browser)

/// The Chromium profile directory (`root_cache_path` and `cache_path`).
static NSURL *VJDeckProfileDirectoryURL() {
    NSURL *appSupport = [[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory
                                                               inDomains:NSUserDomainMask].firstObject;
    return [appSupport URLByAppendingPathComponent:@"VJDeck/ChromiumProfile" isDirectory:YES];
}

static NSURL *VJDeckDefaultProfileURL() {
    return [VJDeckProfileDirectoryURL() URLByAppendingPathComponent:@"Default" isDirectory:YES];
}

/// Chromium on macOS keeps the disk cache (HTTP and code caches) out of Application Support, in the
/// matching ~/Library/Caches path.
static NSURL *VJDeckDiskCacheDirectoryURL() {
    NSURL *caches = [[NSFileManager defaultManager] URLsForDirectory:NSCachesDirectory
                                                           inDomains:NSUserDomainMask].firstObject;
    return [caches URLByAppendingPathComponent:@"VJDeck/ChromiumProfile" isDirectory:YES];
}

static NSString *const kDiskCacheTrashPrefix = @"ChromiumProfile-deleting-";

static BOOL VJDeckRemoveItemIfPresent(NSURL *url) {
    NSError *error = nil;
    if ([[NSFileManager defaultManager] removeItemAtURL:url error:&error]) return YES;
    return [error.domain isEqualToString:NSCocoaErrorDomain] && error.code == NSFileNoSuchFileError;
}

/// Chromium is not running: delete the cookie database directly.
static BOOL VJDeckDeleteCookieFilesOnDisk() {
    NSURL *profile = VJDeckDefaultProfileURL();
    BOOL ok = YES;
    for (NSString *directory in @[@"", @"Network"]) {
        NSURL *base = directory.length ? [profile URLByAppendingPathComponent:directory isDirectory:YES] : profile;
        for (NSString *name in @[@"Cookies", @"Cookies-journal"]) {
            ok = VJDeckRemoveItemIfPresent([base URLByAppendingPathComponent:name]) && ok;
        }
    }
    return ok;
}

/// Chromium is not running: move the disk cache aside at once, so a browser window opened meanwhile
/// starts with an empty cache, and delete it in the background (with any leftovers from an earlier
/// clear that was interrupted).
static BOOL VJDeckDeleteDiskCacheOnDisk() {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *cache = VJDeckDiskCacheDirectoryURL();
    NSURL *parent = cache.URLByDeletingLastPathComponent;
    NSString *trashName = [kDiskCacheTrashPrefix stringByAppendingString:[NSUUID UUID].UUIDString];
    NSError *error = nil;
    if (![fm moveItemAtURL:cache toURL:[parent URLByAppendingPathComponent:trashName] error:&error]) {
        BOOL missing = [error.domain isEqualToString:NSCocoaErrorDomain] && error.code == NSFileNoSuchFileError;
        if (!missing) return NO;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSFileManager *bgFM = [NSFileManager defaultManager];
        for (NSURL *item in [bgFM contentsOfDirectoryAtURL:parent includingPropertiesForKeys:nil options:0 error:nil]) {
            if ([item.lastPathComponent hasPrefix:kDiskCacheTrashPrefix]) {
                [bgFM removeItemAtURL:item error:nil];
            }
        }
    });
    return YES;
}

class VJDeckDeleteCookiesCallback : public CefDeleteCookiesCallback {
public:
    explicit VJDeckDeleteCookiesCallback(std::function<void()> fn) : fn_(std::move(fn)) {}
    void OnComplete(int) override {
        if (fn_) fn_();
    }

private:
    std::function<void()> fn_;
    IMPLEMENT_REFCOUNTING(VJDeckDeleteCookiesCallback);
};

class VJDeckCompletionCallback : public CefCompletionCallback {
public:
    explicit VJDeckCompletionCallback(std::function<void()> fn) : fn_(std::move(fn)) {}
    void OnComplete() override {
        if (fn_) fn_();
    }

private:
    std::function<void()> fn_;
    IMPLEMENT_REFCOUNTING(VJDeckCompletionCallback);
};

/// Deletes every cookie in the global request context (the one all tabs use) and flushes the store.
/// `done` runs on the CEF UI thread (the main thread).
static void VJDeckDeleteAllCookies(std::function<void(bool)> done) {
    CefRefPtr<CefCookieManager> manager = CefCookieManager::GetGlobalManager(nullptr);
    if (!manager) {
        done(false);
        return;
    }
    auto finished = std::make_shared<std::function<void(bool)>>(std::move(done));
    CefRefPtr<VJDeckDeleteCookiesCallback> callback = new VJDeckDeleteCookiesCallback([manager, finished] {
        // The cookies are already gone from the live store; a failed flush only delays writing it.
        if (!manager->FlushStore(new VJDeckCompletionCallback([finished] { (*finished)(true); }))) {
            (*finished)(true);
        }
    });
    if (!manager->DeleteCookies(CefString(), CefString(), callback)) {
        (*finished)(false);
    }
}

class VJDeckDevToolsMethodRunner;
static std::set<CefRefPtr<VJDeckDevToolsMethodRunner>> g_devToolsRunners; // main thread only

/// A hidden windowless about:blank browser that runs one DevTools method and then closes itself.
/// `Network.clearBrowserCache` clears the whole profile's cache but needs a browser to target, and
/// the Web Browser window may have no live tab.
class VJDeckDevToolsMethodRunner : public CefClient,
                                   public CefRenderHandler,
                                   public CefLifeSpanHandler,
                                   public CefDevToolsMessageObserver {
public:
    VJDeckDevToolsMethodRunner(std::string method, std::function<void(bool)> completion)
        : method_(std::move(method)), completion_(std::move(completion)) {}

    /// Main thread only, after the request context is ready.
    static void Run(const std::string &method, std::function<void(bool)> completion) {
        CefRefPtr<VJDeckDevToolsMethodRunner> runner = new VJDeckDevToolsMethodRunner(method, std::move(completion));
        g_devToolsRunners.insert(runner);

        CefWindowInfo windowInfo;
        windowInfo.SetAsWindowless(nullptr);
        CefBrowserSettings settings;
        settings.windowless_frame_rate = 1;
        if (!CefBrowserHost::CreateBrowser(windowInfo, runner.get(), "about:blank", settings, nullptr, nullptr)) {
            runner->Finish(false);
            g_devToolsRunners.erase(runner);
            return;
        }
        // Clearing a large cache can take a while, but never leave the caller waiting forever.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            runner->Finish(false);
        });
    }

    /// Runs the completion once and closes the browser. Main thread only.
    void Finish(bool success) {
        CefRefPtr<VJDeckDevToolsMethodRunner> keepAlive(this);
        if (!finished_) {
            finished_ = true;
            auto completion = std::move(completion_);
            completion_ = nullptr;
            if (completion) completion(success);
        }
        registration_ = nullptr;
        CefRefPtr<CefBrowser> browser = browser_;
        browser_ = nullptr;
        // A browser still being created is closed in OnAfterCreated.
        if (browser && browser->GetHost()) {
            browser->GetHost()->CloseBrowser(true);
        }
    }

    CefRefPtr<CefRenderHandler> GetRenderHandler() override { return this; }
    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }

    void GetViewRect(CefRefPtr<CefBrowser>, CefRect &rect) override { rect = CefRect(0, 0, 16, 16); }
    void OnPaint(CefRefPtr<CefBrowser>, PaintElementType, const RectList &, const void *, int, int) override {}

    bool OnBeforePopup(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, int, const CefString &, const CefString &,
                       CefLifeSpanHandler::WindowOpenDisposition, bool, const CefPopupFeatures &,
                       CefWindowInfo &, CefRefPtr<CefClient> &, CefBrowserSettings &,
                       CefRefPtr<CefDictionaryValue> &, bool *) override {
        return true;
    }

    void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
        g_liveBrowserCount.fetch_add(1);
        CefRefPtr<CefBrowserHost> host = browser->GetHost();
        if (finished_ || !host) {
            if (host) host->CloseBrowser(true);
            return;
        }
        browser_ = browser;
        registration_ = host->AddDevToolsMessageObserver(this);
        message_id_ = host->ExecuteDevToolsMethod(0, method_, nullptr);
        if (message_id_ == 0) Finish(false);
    }

    void OnDevToolsMethodResult(CefRefPtr<CefBrowser>, int message_id, bool success, const void *, size_t) override {
        if (message_id == message_id_) Finish(success);
    }

    void OnBeforeClose(CefRefPtr<CefBrowser>) override {
        g_liveBrowserCount.fetch_sub(1);
        CefRefPtr<VJDeckDevToolsMethodRunner> keepAlive(this);
        browser_ = nullptr;
        Finish(false); // No-op when the method already finished.
        g_devToolsRunners.erase(this);
    }

private:
    std::string method_;
    std::function<void(bool)> completion_;
    CefRefPtr<CefBrowser> browser_;
    CefRefPtr<CefRegistration> registration_;
    int message_id_ = 0;
    bool finished_ = false;

    IMPLEMENT_REFCOUNTING(VJDeckDevToolsMethodRunner);
};

} // namespace

// MARK: - Resizing NSView Container for Child Chromium NSView

@interface VJDeckCEFContainerView : NSView
@end

@implementation VJDeckCEFContainerView

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        self.clipsToBounds = YES;
        self.autoresizesSubviews = YES;
        self.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        self.wantsLayer = YES;
        self.layer.backgroundColor = NSColor.blackColor.CGColor;
    }
    return self;
}

- (BOOL)isOpaque {
    return YES;
}

- (void)didAddSubview:(NSView *)subview {
    [super didAddSubview:subview];
    subview.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    subview.frame = self.bounds;
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    for (NSView *subview in self.subviews) {
        subview.frame = self.bounds;
    }
}

- (void)resizeSubviewsWithOldSize:(NSSize)oldSize {
    [super resizeSubviewsWithOldSize:oldSize];
    for (NSView *subview in self.subviews) {
        subview.frame = self.bounds;
    }
}

- (void)layout {
    [super layout];
    for (NSView *subview in self.subviews) {
        if (!NSEqualRects(subview.frame, self.bounds)) {
            subview.frame = self.bounds;
        }
    }
}

@end

// MARK: - VJDeckCEFRuntime

@implementation VJDeckCEFRuntime

+ (BOOL)isInitialized {
    return g_cefInitialized.load();
}

+ (BOOL)isRunningMessageLoopWork {
    return g_inDoWork.load();
}

+ (BOOL)ensureInitialized {
    if (g_cefInitialized.load()) return YES;
    if (g_cefShuttingDown.load() || g_cefInitFailed.load()) return NO;

    InstallCefAppProtocolOnNSApp();

    if (!g_libraryLoader) {
        g_libraryLoader = new CefScopedLibraryLoader();
        if (!g_libraryLoader->LoadInMain()) {
            NSLog(@"[VJDeckCEF] Failed to load Chromium Embedded Framework.framework");
            delete g_libraryLoader;
            g_libraryLoader = nullptr;
            return NO;
        }
    }

    NSArray<NSString *> *args = [[NSProcessInfo processInfo] arguments];
    int argc = (int)args.count;
    std::vector<std::string> argStorage;
    std::vector<char *> argv;
    argStorage.reserve(argc);
    argv.reserve(argc);
    for (NSString *a in args) {
        argStorage.emplace_back([a UTF8String]);
        argv.push_back(const_cast<char *>(argStorage.back().c_str()));
    }

    CefMainArgs main_args(argc, argv.data());
    CefRefPtr<VJDeckCEFApp> app(new VJDeckCEFApp());

    CefSettings settings;
    settings.windowless_rendering_enabled = true;
    settings.external_message_pump = true;
    settings.no_sandbox = true;
    settings.log_severity = LOGSEVERITY_ERROR;

    NSURL *profileDir = VJDeckProfileDirectoryURL();
    if (profileDir) {
        [[NSFileManager defaultManager] createDirectoryAtURL:profileDir
                                 withIntermediateDirectories:YES
                                                  attributes:nil
                                                       error:nil];
        NSString *path = profileDir.path;
        CefString(&settings.root_cache_path).FromString([path UTF8String]);
        CefString(&settings.cache_path).FromString([path UTF8String]);
    }

    InstallMessagePumpRunLoopSources();
    if (!CefInitialize(main_args, settings, app.get(), nullptr)) {
        NSLog(@"[VJDeckCEF] CefInitialize failed");
        // CEF can only be initialized once per process; a second attempt crashes.
        g_cefInitFailed.store(true);
        RemoveMessagePumpRunLoopSources();
        return NO;
    }

    g_cefInitialized.store(true);
    SignalImmediateWork();
    return YES;
}

+ (void)shutdown {
    if (!g_cefInitialized.load() || g_cefShuttingDown.exchange(true)) return;

    RemoveMessagePumpRunLoopSources();
    // Blocks still waiting for the context check g_cefShuttingDown and only report failure (a pending
    // browsing-data clear must still call its completion).
    NSArray<dispatch_block_t> *pendingBlocks = [g_pendingContextBlocks copy];
    [g_pendingContextBlocks removeAllObjects];
    for (dispatch_block_t block in pendingBlocks) {
        block();
    }

    // Close any still-open tabs & OSR mirrors before CefShutdown().
    std::vector<CefRefPtr<VJDeckTabClient>> clients;
    {
        std::lock_guard<std::mutex> lock(g_clientsMutex);
        clients.assign(g_activeTabClients.begin(), g_activeTabClients.end());
    }
    for (auto &client : clients) {
        client->CloseAll();
    }
    clients.clear();
    std::vector<CefRefPtr<VJDeckDevToolsMethodRunner>> runners(g_devToolsRunners.begin(), g_devToolsRunners.end());
    for (auto &runner : runners) {
        runner->Finish(false);
    }
    runners.clear();

    if (g_inDoWork.load()) {
        // Reached from inside a CEF task (AppDelegate defers such quits, so this is a fallback):
        // pumping or CefShutdown() here would tear CEF down under its own stack. The helper processes
        // exit together with the browser process.
        NSLog(@"[VJDeckCEF] shutdown requested inside CEF work; skipping CefShutdown");
        return;
    }

    // Pump CEF work until all browsers complete OnBeforeClose (bounded to ~600ms).
    // A browsing-data runner counts as live from CreateBrowser on: its browser may still be in creation.
    for (int i = 0; i < 60 && (g_liveBrowserCount.load() > 0 || !g_devToolsRunners.empty()); i++) {
        CefDoMessageLoopWork();
        usleep(10000);
    }
    for (int i = 0; i < 4; i++) {
        CefDoMessageLoopWork();
        usleep(5000);
    }

    {
        std::lock_guard<std::mutex> lock(g_clientsMutex);
        g_activeTabClients.clear();
    }
    g_devToolsRunners.clear();

    CefShutdown();
    g_cefInitialized.store(false);
    // Intentionally keep the framework mapped (g_libraryLoader is not deleted): this runs during app
    // termination, and late CefRefPtr releases from deallocating tab controllers must never call into
    // an unloaded libcef.
}

// MARK: Browsing Data

+ (NSURL *)diskCacheDirectoryURL {
    return VJDeckDiskCacheDirectoryURL();
}

+ (void)clearBrowsingData:(VJDeckCEFBrowsingData)dataTypes completion:(void (^)(BOOL success))completion {
    void (^finish)(BOOL) = ^(BOOL success) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(success);
        });
    };
    const bool cookies = (dataTypes & VJDeckCEFBrowsingDataCookies) != 0;
    const bool cache = (dataTypes & VJDeckCEFBrowsingDataCache) != 0;

    if (g_cefShuttingDown.load()) {
        finish(NO);
        return;
    }
    if (!g_cefInitialized.load()) {
        // Nothing holds the files open, and Chromium can only start on this (the main) thread.
        BOOL ok = YES;
        if (cookies) ok = VJDeckDeleteCookieFilesOnDisk() && ok;
        if (cache) ok = VJDeckDeleteDiskCacheOnDisk() && ok;
        finish(ok);
        return;
    }

    // Chromium owns the files: clear through it once the request context is ready. Both parts run on
    // the CEF UI thread (the main thread), so the shared state needs no lock.
    __block NSInteger remaining = (cookies ? 1 : 0) + (cache ? 1 : 0);
    __block BOOL allSucceeded = YES;
    if (remaining == 0) {
        finish(YES);
        return;
    }
    void (^partDone)(BOOL) = ^(BOOL success) {
        allSucceeded = allSucceeded && success;
        if (--remaining == 0) finish(allSucceeded);
    };
    PerformWhenContextReady(^{
        if (g_cefShuttingDown.load()) {
            finish(NO);
            return;
        }
        if (cookies) {
            VJDeckDeleteAllCookies([partDone](bool success) { partDone(success); });
        }
        if (cache) {
            VJDeckDevToolsMethodRunner::Run("Network.clearBrowserCache",
                                            [partDone](bool success) { partDone(success); });
        }
    });
}

@end

// MARK: - VJDeckCEFTabController

/// Chromium's keyboard-focusable page view (RenderWidgetHostViewCocoa) inside a tab container.
static NSView *VJDeckFindWebContentView(NSView *root) {
    for (NSView *subview in root.subviews) {
        if ([NSStringFromClass([subview class]) containsString:@"RenderWidgetHostView"]) return subview;
        NSView *found = VJDeckFindWebContentView(subview);
        if (found) return found;
    }
    return nil;
}

@implementation VJDeckCEFTabController {
    NSUUID *_tabID;
    VJDeckCEFContainerView *_containerView;
    CefRefPtr<VJDeckMirrorClient> _mirrorClient;
    CefRefPtr<VJDeckMirrorClient> _previewAtlasClient;
    CefRefPtr<VJDeckTabClient> _tabClient;
    BOOL _browserCreationPending;
    std::string _pendingURL;
    std::mutex _fetchesMutex;
    std::unordered_map<std::string, CefRefPtr<VJDeckInMemoryFetchClient>> _activeFetches;
}

- (NSUUID *)tabID {
    return _tabID;
}

- (NSView *)containerView {
    return _containerView;
}

- (instancetype)initWithTabID:(NSUUID *)tabID
                   initialURL:(NSString *)initialURL
                trackerScript:(NSString *)trackerScript
                     delegate:(id<VJDeckCEFTabDelegate>)delegate {
    self = [super init];
    if (!self) return nil;

    _tabID = tabID;
    _containerView = [[VJDeckCEFContainerView alloc] initWithFrame:NSMakeRect(0, 0, 640, 360)];

    if (![VJDeckCEFRuntime ensureInitialized]) {
        return self;
    }

    _mirrorClient = new VJDeckMirrorClient(tabID, delegate, false);
    _previewAtlasClient = new VJDeckMirrorClient(tabID, delegate, true);
    _tabClient = new VJDeckTabClient(tabID, trackerScript, delegate, _mirrorClient, _previewAtlasClient, _containerView);
    _pendingURL = initialURL.length > 0 ? [initialURL UTF8String] : "https://www.youtube.com";
    _browserCreationPending = YES;

    __weak VJDeckCEFTabController *weakSelf = self;
    PerformWhenContextReady(^{
        [weakSelf createBrowserIfPending];
    });
    return self;
}

- (void)createBrowserIfPending {
    if (!_browserCreationPending || !_tabClient || g_cefShuttingDown.load()) return;
    _browserCreationPending = NO;

    CefWindowInfo windowInfo;
    NSRect bounds = _containerView.bounds;
    windowInfo.SetAsChild((__bridge CefWindowHandle)_containerView,
                          CefRect(0, 0, std::max(1, (int)bounds.size.width), std::max(1, (int)bounds.size.height)));
    windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;

    CefBrowserSettings browserSettings;
    _tabClient->HoldParentUntilCreated(_containerView);
    if (!CefBrowserHost::CreateBrowser(windowInfo, _tabClient.get(), _pendingURL, browserSettings, nullptr, nullptr)) {
        _tabClient->HoldParentUntilCreated(nil);
    }
}

- (void)dealloc {
    [self close];
}

- (void)loadURLString:(NSString *)urlString {
    if (!_tabClient || urlString.length == 0) return;
    if (_browserCreationPending) {
        _pendingURL = [urlString UTF8String];
        return;
    }
    _tabClient->LoadURLWhenReady([urlString UTF8String]);
}

- (void)goBack {
    if (!_tabClient) return;
    CefRefPtr<CefBrowser> browser = _tabClient->GetBrowser();
    if (browser && browser->CanGoBack()) browser->GoBack();
}

- (void)goForward {
    if (!_tabClient) return;
    CefRefPtr<CefBrowser> browser = _tabClient->GetBrowser();
    if (browser && browser->CanGoForward()) browser->GoForward();
}

- (void)reload {
    if (!_tabClient) return;
    CefRefPtr<CefBrowser> browser = _tabClient->GetBrowser();
    if (browser) browser->Reload();
}

- (void)stopLoading {
    if (!_tabClient) return;
    CefRefPtr<CefBrowser> browser = _tabClient->GetBrowser();
    if (browser) browser->StopLoad();
}

- (void)evaluateJavaScript:(NSString *)script {
    if (!_tabClient || script.length == 0) return;
    CefRefPtr<CefBrowser> browser = _tabClient->GetBrowser();
    if (browser && browser->GetMainFrame()) {
        CefRefPtr<CefFrame> frame = browser->GetMainFrame();
        frame->ExecuteJavaScript([script UTF8String], frame->GetURL(), 0);
    }
}

- (void)setAudioMuted:(BOOL)muted {
    if (!_tabClient) return;
    _tabClient->SetPendingMuted(muted ? true : false);
}

- (void)updateMirrorWidth:(NSInteger)width height:(NSInteger)height {
    if (!_mirrorClient) return;
    _mirrorClient->UpdateSize((int)width, (int)height);
}

- (void)updatePreviewAtlasWidth:(NSInteger)width height:(NSInteger)height {
    if (!_previewAtlasClient) return;
    _previewAtlasClient->UpdateSize((int)width, (int)height);
}

- (void)setPreviewAtlasAllowed:(BOOL)allowed {
    if (!_tabClient) return;
    _tabClient->SetPreviewAtlasAllowed(allowed ? true : false);
}

- (BOOL)pageHasKeyboardFocus {
    NSResponder *responder = _containerView.window.firstResponder;
    return [responder isKindOfClass:[NSView class]] && [(NSView *)responder isDescendantOf:_containerView];
}

- (void)focusPage {
    NSWindow *window = _containerView.window;
    if (!window) return;
    NSView *webView = VJDeckFindWebContentView(_containerView);
    if (webView && !webView.hiddenOrHasHiddenAncestor) {
        [window makeFirstResponder:webView];
        return;
    }
    if (!_tabClient) return;
    CefRefPtr<CefBrowser> browser = _tabClient->GetBrowser();
    if (browser) browser->GetHost()->SetFocus(true);
}

- (nullable NSUUID *)fetchInMemoryURL:(NSString *)urlString
                        pageOriginURL:(nullable NSString *)pageOriginURL
                              headers:(nullable NSDictionary<NSString *, NSString *> *)headers
                             maxBytes:(NSUInteger)maxBytes
                       timeoutSeconds:(NSTimeInterval)timeoutSeconds
                           completion:(void (^)(NSData * _Nullable data,
                                              NSInteger statusCode,
                                              NSString * _Nullable mimeType,
                                              NSString * _Nullable finalURL,
                                              NSString * _Nullable contentRange,
                                              int64_t expectedTotalBytes))completion {
    if (!completion) return nil;
    NSURL *parsedURL = urlString.length > 0 ? [NSURL URLWithString:urlString] : nil;
    NSString *scheme = parsedURL.scheme.lowercaseString;
    if (!parsedURL || !([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"]) ||
        maxBytes == 0 || !_tabClient || g_cefShuttingDown.load()) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            completion(nil, 0, nil, nil, nil, -1);
        });
        return nil;
    }

    CefRefPtr<CefBrowser> browser = _tabClient->GetBrowser();
    CefRefPtr<CefRequestContext> requestContext =
        (browser && browser->GetHost()) ? browser->GetHost()->GetRequestContext() : nullptr;

    NSUUID *token = [NSUUID UUID];
    std::string tokenKey = [token.UUIDString UTF8String];

    __weak VJDeckCEFTabController *weakSelf = self;
    CefRefPtr<VJDeckInMemoryFetchClient> client = new VJDeckInMemoryFetchClient(
        urlString,
        pageOriginURL,
        headers,
        static_cast<size_t>(maxBytes),
        timeoutSeconds,
        completion,
        [weakSelf, tokenKey]() {
            VJDeckCEFTabController *strongSelf = weakSelf;
            if (!strongSelf) return;
            std::lock_guard<std::mutex> lock(strongSelf->_fetchesMutex);
            strongSelf->_activeFetches.erase(tokenKey);
        }
    );

    {
        std::lock_guard<std::mutex> lock(_fetchesMutex);
        _activeFetches[tokenKey] = client;
    }

    if (!PostToCEFIOThread([client, requestContext]() {
            client->StartOnIO(requestContext);
        })) {
        client->Cancel();
        return nil;
    }
    return token;
}

- (void)cancelInMemoryFetch:(NSUUID *)token {
    if (!token) return;
    std::string tokenKey = [token.UUIDString UTF8String];
    CefRefPtr<VJDeckInMemoryFetchClient> client;
    {
        std::lock_guard<std::mutex> lock(_fetchesMutex);
        auto it = _activeFetches.find(tokenKey);
        if (it != _activeFetches.end()) {
            client = it->second;
            _activeFetches.erase(it);
        }
    }
    if (client) {
        client->Cancel();
    }
}

- (void)close {
    _browserCreationPending = NO;
    {
        std::vector<CefRefPtr<VJDeckInMemoryFetchClient>> pending;
        {
            std::lock_guard<std::mutex> lock(_fetchesMutex);
            pending.reserve(_activeFetches.size());
            for (auto &kv : _activeFetches) {
                pending.push_back(kv.second);
            }
            _activeFetches.clear();
        }
        for (auto &client : pending) {
            client->Cancel();
        }
    }
    if (_tabClient) {
        _tabClient->CloseAll();
        _tabClient = nullptr;
    }
    if (_mirrorClient) {
        _mirrorClient->Shutdown();
        _mirrorClient = nullptr;
    }
    if (_previewAtlasClient) {
        _previewAtlasClient->Shutdown();
        _previewAtlasClient = nullptr;
    }
}

@end
