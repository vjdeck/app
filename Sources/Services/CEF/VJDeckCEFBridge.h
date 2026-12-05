#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>

NS_ASSUME_NONNULL_BEGIN

@protocol VJDeckCEFTabDelegate <NSObject>
- (void)cefTab:(NSUUID *)tabID
didUpdateLoading:(BOOL)isLoading
     canGoBack:(BOOL)canGoBack
  canGoForward:(BOOL)canGoForward;
- (void)cefTab:(NSUUID *)tabID didUpdateURL:(NSString *)urlString;
- (void)cefTab:(NSUUID *)tabID didUpdateTitle:(NSString *)title;
- (void)cefTab:(NSUUID *)tabID didUpdateFaviconURLs:(NSArray<NSString *> *)urls;
- (void)cefTab:(NSUUID *)tabID didUpdateProgress:(double)progress;
- (void)cefTabDidStartNavigation:(NSUUID *)tabID;
- (void)cefTabDidFinishNavigation:(NSUUID *)tabID;
- (void)cefTab:(NSUUID *)tabID didFailNavigationWithError:(NSString *)errorDescription;
- (void)cefTab:(NSUUID *)tabID didReceiveTrackerPayload:(NSDictionary<NSString *, id> *)payload;
- (void)cefTab:(NSUUID *)tabID didRequestOpenPopupURL:(NSString *)urlString;
/// Called synchronously on the main thread for a ⌘ key event the page did not handle. Return YES
/// when the event is a window shortcut so it does not reach the main menu. Perform the command only
/// when `perform` is YES (once per key press), and after this call returns.
- (BOOL)cefTab:(NSUUID *)tabID handleKeyEquivalent:(NSEvent *)event perform:(BOOL)perform;
/// Delivered synchronously from CEF `OnAcceleratedPaint` on the CEF UI thread (the main thread under
/// `external_message_pump`) for zero-copy Metal/CVPixelBuffer handoff. The surface is CEF's pooled
/// shared texture, used past the callback on purpose (see OnAcceleratedPaint in the bridge).
/// Implementations must tolerate being called off the main thread.
- (void)cefTab:(NSUUID *)tabID didReceiveZeroCopyIOSurface:(IOSurfaceRef)surface;
/// Delivered synchronously from CEF `OnAcceleratedPaint` for the on-demand multi-source preview
/// atlas popup (`__vjdeck_preview_atlas`).
- (void)cefTab:(NSUUID *)tabID didReceivePreviewAtlasIOSurface:(IOSurfaceRef)surface;
/// Delivered on the main thread when CEF observes a completed HLS (`.m3u8`) or DASH (`.mpd`)
/// manifest response in this tab, along with safe replay headers (Referer, Origin, etc.).
- (void)cefTab:(NSUUID *)tabID
didObserveMediaManifest:(NSData *)body
           url:(NSString *)urlString
      mimeType:(NSString *)mimeType
       headers:(NSDictionary<NSString *, NSString *> *)headers;
@end

typedef NS_OPTIONS(NSUInteger, VJDeckCEFBrowsingData) {
    VJDeckCEFBrowsingDataCookies = 1 << 0,
    /// Chromium's HTTP and code caches.
    VJDeckCEFBrowsingDataCache = 1 << 1,
};

@interface VJDeckCEFRuntime : NSObject
+ (BOOL)ensureInitialized;
+ (BOOL)isInitialized;
/// True while a CEF task runs on the main thread (inside CefDoMessageLoopWork). Quitting from there,
/// e.g. Cmd+Q forwarded from a focused web page, must be deferred until the work returns.
+ (BOOL)isRunningMessageLoopWork;
+ (void)shutdown;
/// Where Chromium keeps its disk cache: the ~/Library/Caches counterpart of the profile directory.
+ (nullable NSURL *)diskCacheDirectoryURL;
/// Deletes the Web Browser's cookies and/or disk cache. While Chromium is running this goes through
/// Chromium; otherwise the files are removed directly. `completion` runs on the main thread with NO
/// when any requested part failed. Call on the main thread.
+ (void)clearBrowsingData:(VJDeckCEFBrowsingData)dataTypes
               completion:(void (^)(BOOL success))completion
    NS_SWIFT_NAME(clearBrowsingData(_:completion:));
@end

@interface VJDeckCEFTabController : NSObject
@property (nonatomic, readonly) NSUUID *tabID;
@property (nonatomic, readonly) NSView *containerView;
/// YES when the window's first responder is this tab's web page.
@property (nonatomic, readonly) BOOL pageHasKeyboardFocus;

- (instancetype)initWithTabID:(NSUUID *)tabID
                   initialURL:(NSString *)initialURL
                trackerScript:(NSString *)trackerScript
                     delegate:(id<VJDeckCEFTabDelegate>)delegate;

- (void)loadURLString:(NSString *)urlString;
- (void)goBack;
- (void)goForward;
- (void)reload;
- (void)stopLoading;
- (void)evaluateJavaScript:(NSString *)script;
- (void)setAudioMuted:(BOOL)muted;
- (void)updateMirrorWidth:(NSInteger)width height:(NSInteger)height;
- (void)updatePreviewAtlasWidth:(NSInteger)width height:(NSInteger)height;
- (void)setPreviewAtlasAllowed:(BOOL)allowed;
/// Gives keyboard focus to the web page (no-op until the browser view exists).
- (void)focusPage;
/// Fetches an http(s) URL purely into RAM using this tab's Chromium request context.
/// Passes `UR_FLAG_DISABLE_CACHE | UR_FLAG_STOP_ON_REDIRECT | UR_FLAG_NO_RETRY_ON_5XX`
/// without `UR_FLAG_ALLOW_STORED_CREDENTIALS` so zero bytes are written to disk and `Set-Cookie`
/// responses are never persisted. Same-origin requests relative to `pageOriginURL` receive a
/// read-only snapshot of live cookies from Chromium's cookie store; cross-origin hops strip
/// credentials. Cancels immediately if Content-Length or received bytes exceed `maxBytes`, or
/// after `timeoutSeconds` if > 0. Returns a token that can be passed to `-cancelInMemoryFetch:`.
/// Completion always runs once.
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
                                              int64_t expectedTotalBytes))completion;
- (void)cancelInMemoryFetch:(NSUUID *)token;
- (void)close;
@end

NS_ASSUME_NONNULL_END
