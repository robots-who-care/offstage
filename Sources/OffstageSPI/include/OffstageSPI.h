// OffstageSPI.h
//
// Private WebKit, AppKit and libsystem declarations used by Offstage. These are SPI: not in
// the SDK, unsupported, and free to change in any macOS update.
//
// WebKit tag: WebKit-7625.1.29.11.27 (Safari 27.0), the public tag closest to the system
// WebKit on the development Mac (22625.1.29.11.28). Source headers: WKWebViewPrivate.h,
// WKPreferencesPrivate.h, WKWebViewConfigurationPrivate.h, WKProcessPoolPrivate.h,
// WKWebsiteDataStorePrivate.h, WKHTTPCookieStorePrivate.h, _WKTextExtraction.h,
// _WKResourceLoadDelegate.h, _WKResourceLoadInfo.h, _WKFeature.h, WKHistoryDelegatePrivate.h,
// WKUIDelegatePrivate.h. Spike evidence: spike 1, spike 9,
// spike 7, harness/fixtures/notes.
//
// Rules (docs/architecture.md, "The SPI module"):
//   - Only the SPIGuard target imports this header. Everything else calls SPIGuard's wrappers.
//   - Every symbol here is listed by `Offstage --capabilities`. The list is generated from this
//     file at build time (Plugins/SPISymbolTablePlugin), so a declaration added here shows up
//     there with no other edit. SPIGuard's feature catalog must name it, or a test fails.
//   - Keep the scanner's grammar: one @interface/@protocol block per group, members ending in
//     ';', C functions only through OFFSTAGE_SPI_FUNCTION, exported constants only through
//     OFFSTAGE_SPI_CONSTANT, and uncallable methods only through OFFSTAGE_SPI_PRESENCE_ONLY.
//     The scanner rejects anything else inside a block.

#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>

/// The WebKit tag these declarations were copied from. Reported by --capabilities.
#define OFFSTAGE_SPI_WEBKIT_TAG "WebKit-7625.1.29.11.27"

/// Declares a C function that SPIGuard resolves with dlsym, as a function-pointer typedef
/// named `<name>_function`. The function itself is never linked.
#define OFFSTAGE_SPI_FUNCTION(name, returnType, parameters) typedef returnType (*name##_function) parameters;

/// Declares an exported constant (an error userInfo key) that SPIGuard reads through dlsym, as a
/// pointer typedef named `<name>_pointer`; the constant itself is never linked. `value` is the
/// string WebKit gives it, as measured: check-boundaries.zsh refuses that literal outside the SPI
/// targets, so nothing reads the key by its value around the guard.
#define OFFSTAGE_SPI_CONSTANT(name, type, value) typedef type _Nullable const * _Nonnull name##_pointer;

/// Records a method that exists but must never be called from Swift or Objective-C, because
/// its return type is a C++ object. SPIGuard only checks that it is present.
#define OFFSTAGE_SPI_PRESENCE_ONLY(className, selectorName)

/// Names the WebKit runtime protocol that the next @protocol block mirrors. The block uses an
/// Offstage name so this image never registers a protocol under WebKit's name; SPIGuard
/// checks the callbacks against WebKit's own protocol when the runtime has it.
#define OFFSTAGE_SPI_MIRRORS_PROTOCOL(runtimeProtocolName)

NS_ASSUME_NONNULL_BEGIN

#pragma mark - Text extraction (macOS 26.4+, expanded in 27.0)

typedef NS_OPTIONS(NSUInteger, _WKTextExtractionFilterOptions) {
    _WKTextExtractionFilterNone = 0,
    _WKTextExtractionFilterTextRecognition = 1 << 0,
    _WKTextExtractionFilterClassifier = 1 << 1,
    _WKTextExtractionFilterRules = 1 << 2,
    _WKTextExtractionFilterAll = NSUIntegerMax,
};

typedef NS_ENUM(NSInteger, _WKTextExtractionNodeIdentifierInclusion) {
    _WKTextExtractionNodeIdentifierInclusionNone = 0,
    _WKTextExtractionNodeIdentifierInclusionEditableOnly,
    _WKTextExtractionNodeIdentifierInclusionInteractive,
    _WKTextExtractionNodeIdentifierInclusionAllContainers,
};

typedef NS_ENUM(NSInteger, _WKTextExtractionOutputFormat) {
    _WKTextExtractionOutputFormatTextTree = 0,
    _WKTextExtractionOutputFormatHTML,
    _WKTextExtractionOutputFormatMarkdown,
    _WKTextExtractionOutputFormatJSON,
    _WKTextExtractionOutputFormatPlainText,
};

typedef NS_ENUM(NSInteger, _WKTextExtractionAction) {
    _WKTextExtractionActionClick,
    _WKTextExtractionActionSelectText,
    _WKTextExtractionActionSelectMenuItem,
    _WKTextExtractionActionTextInput,
    _WKTextExtractionActionKeyPress,
    _WKTextExtractionActionHighlightText,
    _WKTextExtractionActionScroll,
    _WKTextExtractionActionHover,
};

@interface _WKTextExtractionConfiguration : NSObject
@property (nonatomic) _WKTextExtractionOutputFormat outputFormat;
@property (nonatomic) _WKTextExtractionNodeIdentifierInclusion nodeIdentifierInclusion;
@property (nonatomic) _WKTextExtractionFilterOptions filterOptions;
@property (nonatomic) BOOL includeRects;
// Frames extracted in addition to the main frame and its same-origin subframes. Cross-origin
// frames get node identifiers only through this (spike 9).
@property (nonatomic, copy, null_resettable) NSArray<WKFrameInfo *> *additionalFrames;
// Output switches the reader sets (ofs-vhe.3), each its own SPIGuard feature, so a WebKit without one
// degrades instead of failing. A missing switch changes the output silently, which the reader's canary page
// catches (docs/architecture.md, "Reader bridge"). includeClippedContent is newer than this header's tag: it is
// absent at WebKit-7625.1.29.11.27 and .18.27, present at WebKit-7626.1.17.10.8 and on the macOS 27.3 runtime
// (the spike 6 notes, criterion 5). Off, it drops content an ancestor clips away (a zero-height overflow:hidden
// box); WebKit's default keeps it.
// skipNearlyTransparentContent off keeps content under 0.05 opacity (GitHub's heading permalinks).
@property (nonatomic) BOOL includeClippedContent;
@property (nonatomic) BOOL skipNearlyTransparentContent;
// aria-* keys, label, alt, title, placeholder and role in the JSON.
@property (nonatomic) BOOL includeAccessibilityAttributes;
// nodeName in the JSON.
@property (nonatomic) BOOL includeTagName;
// url on links in the JSON.
@property (nonatomic) BOOL includeURLs;
// Adds `attributeName: attributeValue` to the node's entry in the JSON output (macOS 27.0). `node`
// must be a handle made in a content world that may create handles; one made by Offstage's
// private world works, so the reader script's candidates come back tagged next to their uids
// and nothing is written into the page (ofs-vhe.1, the spike 6 uid join).
- (void)addClientAttribute:(NSString *)attributeName value:(NSString *)attributeValue forNode:(WKJSHandle *)node
    NS_SWIFT_NAME(offstageAddClientAttribute(_:value:forNode:));
// Extracts only the subtree rooted at this node (macOS 27.0). With a handle made by Offstage's private world, the
// element's own node (found by a client attribute on the same handle) carries its uid when it counts as interactive,
// a subframe node's without its frame prefix: WebKit's answer to "which uid is this element", the identity check
// ofs-vhe.8 runs before input at a point (the spike 6 uid join: 25 of 25 misdirected marks caught, 0 false
// alarms in 1,484 honest checks, 0.1 to 0.5 ms per extraction).
@property (nonatomic, strong, nullable) WKJSHandle *targetNodeHandle;
@end

@interface _WKTextExtractionResult : NSObject
@property (nonatomic, readonly) NSString *textContent;
@property (nonatomic, readonly) BOOL filteredOutAnyText;
// Maps a `uid` from the extraction output to a public WKJSHandle (macOS 27.0).
- (void)requestHandleForNodeIdentifier:(nullable NSString *)nodeIdentifier
                            searchText:(nullable NSString *)searchText
                     completionHandler:(void (^)(WKJSHandle * _Nullable))completionHandler
    NS_SWIFT_NAME(offstageRequestHandle(forNodeIdentifier:searchText:completionHandler:)) NS_SWIFT_DISABLE_ASYNC;
@end

@interface _WKTextExtractionInteraction : NSObject
- (instancetype)init NS_UNAVAILABLE;
- (instancetype)initWithAction:(_WKTextExtractionAction)action;
@property (nonatomic, readonly) _WKTextExtractionAction action;
@property (nonatomic, copy, nullable) NSString *nodeIdentifier;
@property (nonatomic, copy, nullable) NSString *text;
@property (nonatomic) BOOL replaceAll;
// In web view coordinates (top-left origin). Must be inside the visible bounds.
@property (nonatomic) CGPoint location;
// For scroll (macOS 27.0): how far to scroll, in points; positive y scrolls down. Left at zero,
// WebKit scrolls one page down and wraps to the top at the end.
@property (nonatomic) CGSize scrollDelta;
@end

@interface _WKTextExtractionInteractionResult : NSObject
@property (nonatomic, readonly, nullable) NSError *error;
@property (nonatomic, readonly, nullable) NSString *summary;
// The element acted on, in main-frame coordinates (macOS 27.0).
@property (nonatomic, readonly) CGRect interactedElementBounds;
@end

#pragma mark - Resource loads (macOS 11.0+)

typedef NS_ENUM(NSInteger, _WKResourceLoadInfoResourceType) {
    _WKResourceLoadInfoResourceTypeApplicationManifest,
    _WKResourceLoadInfoResourceTypeBeacon,
    _WKResourceLoadInfoResourceTypeCSPReport,
    _WKResourceLoadInfoResourceTypeDocument,
    _WKResourceLoadInfoResourceTypeImage,
    _WKResourceLoadInfoResourceTypeFetch,
    _WKResourceLoadInfoResourceTypeFont,
    _WKResourceLoadInfoResourceTypeMedia,
    _WKResourceLoadInfoResourceTypeObject,
    _WKResourceLoadInfoResourceTypePing,
    _WKResourceLoadInfoResourceTypeScript,
    _WKResourceLoadInfoResourceTypeStylesheet,
    _WKResourceLoadInfoResourceTypeXMLHTTPRequest,
    _WKResourceLoadInfoResourceTypeXSLT,
    _WKResourceLoadInfoResourceTypeOther = -1,
};

@interface _WKResourceLoadInfo : NSObject
@property (nonatomic, readonly) uint64_t resourceLoadID;
@property (nonatomic, readonly) NSURL *originalURL;
@property (nonatomic, readonly) NSString *originalHTTPMethod;
@property (nonatomic, readonly) BOOL loadedFromCache;
@property (nonatomic, readonly) _WKResourceLoadInfoResourceType resourceType;
// The document that issued the load (an NSUUID in WebKit's header; a document load carries the id of the
// document it becomes), and the issuing frame's parent (a _WKFrameHandle; nil for the main frame). Typed id
// so a changed class is never bridged wrongly: SPIGuard checks the class of what comes back.
@property (nonatomic, readonly, nullable) id documentID;
@property (nonatomic, readonly, nullable) id parentFrame;
@end

OFFSTAGE_SPI_MIRRORS_PROTOCOL(_WKResourceLoadDelegate)
@protocol OffstageResourceLoadDelegate <NSObject>
@optional
- (void)webView:(WKWebView *)webView resourceLoad:(_WKResourceLoadInfo *)resourceLoad didSendRequest:(NSURLRequest *)request;
// A server redirect of the load: the redirect's response and the request sent next, whose method is the one after the
// redirect (a POST answered 301, 302 or 303 goes on as a GET; 307 and 308 keep the POST and its body).
- (void)webView:(WKWebView *)webView resourceLoad:(_WKResourceLoadInfo *)resourceLoad
    didPerformHTTPRedirection:(NSURLResponse *)response
                   newRequest:(NSURLRequest *)request;
// Can arrive without a matching didSendRequest (for example, a disk-cache hit).
- (void)webView:(WKWebView *)webView resourceLoad:(_WKResourceLoadInfo *)resourceLoad
    didCompleteWithError:(nullable NSError *)error
                response:(nullable NSURLResponse *)response;
@end

#pragma mark - Content rule list actions (macOS 11.0+)

// What a content rule list did to one load (_WKContentRuleListAction.h). WebKit reports it to the navigation delegate's
// private callback below for each load a list blocked: documents, fetch and XHR, a worker's fetch, pings and beacons,
// in popups too; never for a blocked WebSocket, a blocked worker script or a service worker's own fetch (measured on
// macOS 27.3, WebKit 22626.1.17.11.7). The read-only switch (ofs-5uz.32) tells the agent about each load its own list
// blocked. The callback names the list and the URL, not the method or the kind of load.
@interface _WKContentRuleListAction : NSObject
@property (nonatomic, readonly) BOOL blockedLoad;
@end

OFFSTAGE_SPI_MIRRORS_PROTOCOL(WKNavigationDelegatePrivate)
@protocol OffstageNavigationDelegate <WKNavigationDelegate>
@optional
- (void)_webView:(WKWebView *)webView contentRuleListWithIdentifier:(NSString *)identifier performedAction:(_WKContentRuleListAction *)action forURL:(NSURL *)url;
@end

#pragma mark - History (long-standing)

OFFSTAGE_SPI_MIRRORS_PROTOCOL(WKHistoryDelegatePrivate)
@protocol OffstageHistoryDelegate <NSObject>
@optional
- (void)_webView:(WKWebView *)webView didPerformClientRedirectFromURL:(NSURL *)sourceURL toURL:(NSURL *)destinationURL;
- (void)_webView:(WKWebView *)webView didPerformServerRedirectFromURL:(NSURL *)sourceURL toURL:(NSURL *)destinationURL;
- (void)_webView:(WKWebView *)webView didUpdateHistoryTitle:(NSString *)title forURL:(NSURL *)URL;
@end

#pragma mark - UI delegate: beforeunload (macOS 10.13+), print and storage access

// Without the beforeunload callback on the UI delegate, WebKit does not even fire `beforeunload`
// (harness/fixtures/notes/beforeunload.md).
//
// window.print() (ofs-5uz.15): the page's process sends PrintFrame to the app synchronously and waits. WebKit's
// UIDelegate asks this callback, when the delegate has it, and holds the page until the completion handler runs. With
// neither print callback, measured on macOS 27.3 (NativeSurfaceTests.printWithCallbackWithheld), window.print() returns at
// once and WebKit runs no print operation and asks for no print panel through any public entry point (PrintGate refused
// nothing). The public SDK has no print delegate method, only -[WKWebView printOperationWithPrintInfo:], which the app
// would have to run (Offstage never does). The older _webView:printFrame: exists too and is not used. The frame is a
// _WKFrameHandle, typed id here.
//
// document.requestStorageAccess() (ofs-5uz.15): when ITP lets a cross-site frame ask, WebKit asks these callbacks. A
// delegate without them gets WebKit's own storage access prompt instead (its strings are in the system WebKit; read from
// memory of WebKit's UIDelegate, not re-read here, and never probed), which a hidden view must never show. The quirk
// variant serves the organizations WebKit lists (several domains at once).
OFFSTAGE_SPI_MIRRORS_PROTOCOL(WKUIDelegatePrivate)
@protocol OffstageUIDelegate <WKUIDelegate>
@optional
- (void)_webView:(WKWebView *)webView runBeforeUnloadConfirmPanelWithMessage:(NSString *)message
    initiatedByFrame:(WKFrameInfo *)frame
   completionHandler:(void (^)(BOOL result))completionHandler;
- (void)_webView:(WKWebView *)webView printFrame:(id)frame
    pdfFirstPageSize:(CGSize)size
   completionHandler:(void (^)(void))completionHandler;
- (void)_webView:(WKWebView *)webView requestStorageAccessPanelForDomain:(NSString *)requestingDomain
    underCurrentDomain:(NSString *)currentDomain
     completionHandler:(void (^)(BOOL result))completionHandler;
- (void)_webView:(WKWebView *)webView requestStorageAccessPanelForDomain:(NSString *)requestingDomain
    underCurrentDomain:(NSString *)currentDomain
       forQuirkDomains:(NSDictionary *)quirkDomains
     completionHandler:(void (^)(BOOL result))completionHandler;
@end

#pragma mark - File chooser parameters (WKOpenPanelParametersPrivate.h)

// What an <input type=file> accepts, from its accept attribute (ofs-5uz.15): page text the chooser's refusal reports in
// the untrusted block, and what upload (ofs-xqd.6) will filter by.
@interface WKOpenPanelParameters (OffstageSPI)
@property (nonatomic, readonly, copy) NSArray<NSString *> *_acceptedMIMETypes;
@property (nonatomic, readonly, copy) NSArray<NSString *> *_acceptedFileExtensions;
@end

#pragma mark - Native pickers (ofs-5uz.15)

// WebKit's app-side picker objects: the color popover's controller, the date and time picker, and the datalist
// suggestion list. WebPageProxy makes one each time a page asks for that picker (a trusted activation the page guard
// missed, showPicker(), text typed into a datalist field), passing the web view as `view`, before anything is shown.
// SPIGuard's PickerRequestGate wraps the three initializers so a hidden session's request is told to its tab, windowless
// views included, where nothing else sees the date and datalist pickers at all (no window to attach them to), and refuses
// a hidden session's color picker (nil returned) before setAndShowPicker: can make the shared NSColorPanel. The first
// argument is a C++ reference (a WebCore::IntRect, the picker's parameters, the suggestion information): typed as a
// pointer here, passed through untouched and never read. Type encodings checked on macOS 27.3:
// @32@0:8r^{IntRect=...}16@24, @32@0:8^v16@24, @32@0:8^v16@24.
@interface WKColorPopoverMac : NSObject
- (id)initWithFrame:(const void *)rect inView:(NSView *)view;
@end

@interface WKDateTimePicker : NSObject
- (id)initWithParams:(void *)params inView:(NSView *)view;
@end

@interface WKDataListSuggestionsController : NSObject
- (id)initWithInformation:(void *)information inView:(NSView *)view;
@end

#pragma mark - WKWebView

// Which kinds of media a page has muted (WKWebViewPrivate.h, `_WKMediaMutedState`). Offstage
// only ever sets or clears the audio bit; capture muting is left as WebKit has it.
typedef NS_OPTIONS(NSUInteger, _WKMediaMutedState) {
    _WKMediaNoneMuted = 0,
    _WKMediaAudioMuted = 1 << 0,
    _WKMediaCaptureDevicesMuted = 1 << 1,
    _WKMediaScreenCaptureMuted = 1 << 2,
};

@interface WKWebView (OffstageSPI)
@property (nonatomic, readonly) _WKMediaMutedState _mediaMutedState;
- (void)_setPageMuted:(_WKMediaMutedState)mutedState;
@property (nonatomic, readonly) pid_t _webProcessIdentifier;
// The process a provisional (not yet committed) navigation is loading in; 0 when there is none.
@property (nonatomic, readonly) pid_t _provisionalWebProcessIdentifier;
@property (nonatomic, setter=_setWindowOcclusionDetectionEnabled:) BOOL _windowOcclusionDetectionEnabled;
@property (nonatomic, weak, setter=_setResourceLoadDelegate:) id <OffstageResourceLoadDelegate> _resourceLoadDelegate;
@property (nonatomic, weak, setter=_setHistoryDelegate:) id <OffstageHistoryDelegate> _historyDelegate;
- (void)_simulateMouseMove:(NSEvent *)event;
// Ends the page's WebContent process and its provisional one (WebProcessProxy::requestTermination
// with RequestedByClient: kill, shut the process proxy down, tell the page; no reload follows).
// Not _killWebContentProcess: on macOS 27.3 that one leaves the process running, with no
// termination callback, and once its page closes WebKit reaps it late: about 1 s in the app, and
// not within 8 s in the test runner (ofs-vhe.28).
- (void)_killWebContentProcessAndResetState;
- (void)_extractDebugTextWithConfiguration:(_WKTextExtractionConfiguration *)configuration
                         completionHandler:(void (^)(_WKTextExtractionResult *))completionHandler
    NS_SWIFT_NAME(offstageExtractDebugText(_:completionHandler:)) NS_SWIFT_DISABLE_ASYNC;
- (void)_performInteraction:(_WKTextExtractionInteraction *)interaction
          completionHandler:(void (^)(_WKTextExtractionInteractionResult *))completionHandler
    NS_SWIFT_NAME(offstagePerformInteraction(_:completionHandler:)) NS_SWIFT_DISABLE_ASYNC;
// Converts a rect in `frame`'s viewport to the main frame's viewport (macOS 26.0+). The only
// working mapper on 27.0.1: window.convertRectToMainFrameCoordinates does not exist (spike 9).
- (void)_convertRect:(CGRect)rect
                fromFrame:(WKFrameInfo *)frame
    toMainFrameCoordinates:(void (^)(CGRect, NSError * _Nullable))completionHandler
    NS_SWIFT_NAME(offstageConvertRect(_:from:completionHandler:)) NS_SWIFT_DISABLE_ASYNC;
// WebKit's own selectors for a node, as JSON data: {"version":1,"selectors":[[...]]}, each inner
// list alternatives, each outer step one shadow host deeper. Nil for a node in a subframe. The
// uid join's fallback for uid nodes the reader script's candidates miss (ofs-vhe.1).
- (void)_getSelectorPathData:(WKJSHandle *)node completionHandler:(void (^)(NSData * _Nullable))completionHandler
    NS_SWIFT_NAME(offstageSelectorPathData(_:completionHandler:)) NS_SWIFT_DISABLE_ASYNC;
@end

// Returns RetainPtr<NSPopUpButtonCell>, a C++ object: calling it through objc_msgSend would
// corrupt memory. Its presence says WebKit still tracks an open <select> popup this way.
OFFSTAGE_SPI_PRESENCE_ONLY(WKWebView, _activePopupButtonCell)

#pragma mark - Preferences, configuration and data store

// One of WebKit's feature flags (_WKFeature.h, macOS 13.3+), found by its key in +[WKPreferences _features]
// and switched per preferences object below. Offstage switches DOMPasteAccessRequestsEnabled (internal,
// on by default for mac: UnifiedWebPreferences.yaml) off on every web view (ofs-vhe.34). With it off,
// LocalFrame::requestDOMPasteAccess refuses before it asks the app, so navigator.clipboard.read and readText
// reject with NotAllowedError (Clipboard.cpp), and WebViewImpl::requestDOMPasteAccess never builds its native
// Paste menu, which it would pop up at the pointer with +[NSMenu popUpContextMenu:withEvent:forView:].
// The read-only switch (ofs-5uz.32) turns six more off before a view's first load: ServiceWorkersEnabled,
// BeaconAPIEnabled, WebSocketEnabled, WebTransportEnabled, PeerConnectionEnabled and SharedWorkerEnabled, which
// removes navigator.serviceWorker, sendBeacon, WebSocket, WebTransport, RTCPeerConnection and SharedWorker from the
// page (measured: set on a page already loaded, they apply from the next document, except sendBeacon).
@interface _WKFeature : NSObject
@property (nonatomic, readonly, copy) NSString *key;
@end

@interface WKPreferences (OffstageSPI)
// The feature flag list (WKPreferencesPrivate.h), and the switch for one flag on these preferences.
+ (NSArray<_WKFeature *> *)_features;
- (BOOL)_isEnabledForFeature:(_WKFeature *)feature;
- (void)_setEnabled:(BOOL)value forFeature:(_WKFeature *)feature;
@property (nonatomic, setter=_setTextExtractionEnabled:) BOOL _textExtractionEnabled;
@property (nonatomic, setter=_setHiddenPageDOMTimerThrottlingEnabled:) BOOL _hiddenPageDOMTimerThrottlingEnabled;
@property (nonatomic, setter=_setPageVisibilityBasedProcessSuppressionEnabled:) BOOL _pageVisibilityBasedProcessSuppressionEnabled;
// WebKit's MediaDevicesEnabled setting, which exposes navigator.mediaDevices and the legacy
// navigator.getUserMedia (Navigator+MediaDevices.idl, EnabledBySetting). Offstage pins it off:
// getUserMedia asks the system for camera or microphone access (a TCC prompt) before it asks the
// UI delegate (UserMediaPermissionRequestManagerProxy::processUserMediaPermissionValidRequest),
// so the delegate's deny cannot keep a prompt off the screen (ofs-vhe.17).
@property (nonatomic, setter=_setMediaDevicesEnabled:) BOOL _mediaDevicesEnabled;
@end

@interface WKWebViewConfiguration (OffstageSPI)
@property (nonatomic, setter=_setBackgroundTextExtractionEnabled:) BOOL _backgroundTextExtractionEnabled;
@end

@interface WKWebsiteDataStore (OffstageSPI)
- (void)_terminateNetworkProcess;
@end

// Asks the store's network process to write its cookie jar to disk now, and calls back when it
// has (WKHTTPCookieStorePrivate.h). Measured as the fix candidate for ofs-1t4.22: on macOS 27.3
// a persistent cookie set seconds before the app quits or the network process ends can be lost.
@interface WKHTTPCookieStore (OffstageSPI)
- (void)_flushCookiesToDiskWithCompletionHandler:(void (^)(void))completionHandler
    NS_SWIFT_NAME(offstageFlushCookiesToDisk(completionHandler:)) NS_SWIFT_DISABLE_ASYNC;
@end

#pragma mark - Process info (macOS 14.5+)

// _WKProcessState: 0 foreground, 1 background, 2 suspended.
// _WKWebContentProcessState: 0 prewarmed, 1 cached, 2 active.
@interface _WKProcessInfo : NSObject
@property (nonatomic, readonly) pid_t pid;
@property (nonatomic, readonly) NSInteger state;
@property (nonatomic, readonly) NSTimeInterval totalUserCPUTime;
@property (nonatomic, readonly) NSTimeInterval totalSystemCPUTime;
@property (nonatomic, readonly) size_t physicalFootprint;
@end

@interface _WKWebContentProcessInfo : _WKProcessInfo
@property (nonatomic, readonly) NSInteger webContentState;
@property (nonatomic, readonly) NSArray<WKWebView *> *webViews;
@property (nonatomic, readonly) NSTimeInterval totalSuspendedTime;
@end

@interface WKProcessPool (OffstageSPI)
+ (NSArray<_WKProcessInfo *> *)_webContentProcessInfo;
+ (NSArray<_WKProcessInfo *> *)_networkingProcessInfo;
+ (nullable _WKProcessInfo *)_gpuProcessInfo;
@end

#pragma mark - AppKit

// WebKit shows a <select> popup in the app process through the menu's implementation object:
// WebPopupMenuProxyMac::showPopupMenu calls PAL::popUpMenu, which sends the selector below to
// [menu _menuImpl] (an NSContextMenuImpl, which inherits it from NSCocoaMenuImpl; macOS 27.0.1).
// SPIGuard replaces it so a hidden session's menu never reaches the screen
// (harness/fixtures/notes/native-popups.md, bug ofs-vhe.24).
//
// highlightItem: highlights an item of a menu that is open and tracking, as the arrow keys would,
// so Return then chooses it; on a menu that is not open it changes nothing and shows nothing
// (measured on macOS 27.3). AppKit has no public way to highlight an item. The status menu uses
// it when a click on a notification opens the menu at a session: the question's Allow item is
// highlighted (ofs-4hx). Without it the session's rows still come first.
@interface NSMenu (OffstageSPI)
- (id)_menuImpl;
- (void)highlightItem:(nullable NSMenuItem *)item NS_SWIFT_NAME(offstageHighlightItem(_:));
@end

@interface NSCocoaMenuImpl : NSObject
- (void)popUpMenu:(NSMenu *)menu
          atLocation:(NSPoint)location
               width:(CGFloat)width
             forView:(nullable NSView *)view
    withSelectedItem:(NSInteger)selectedItem
            withFont:(nullable NSFont *)font
           withFlags:(NSUInteger)flags
         withOptions:(nullable NSDictionary *)options;
@end

#pragma mark - Errors

// The userInfo key that holds a JavaScript exception's message in WebKit's
// javaScriptExceptionOccurred errors (WKErrorPrivate.h); the public error says only "A JavaScript
// exception occurred". evaluate reads it to tell WebKit ending a call whose awaited promise was
// collected ("Completion handler for function call is no longer reachable") from any other
// exception, and the reader reports its own script's exceptions with it (ofs-5uz.23). The value is
// the key seen in those errors on macOS 27.3 (EvaluateMeasureTests).
OFFSTAGE_SPI_CONSTANT(_WKJavaScriptExceptionMessageErrorKey, NSString *, "WKJavaScriptExceptionMessage")

#pragma mark - libsystem

// Which process macOS holds responsible for `pid` (privacy prompts, energy). Spike 5a.
OFFSTAGE_SPI_FUNCTION(responsibility_get_pid_responsible_for_pid, pid_t, (pid_t))

NS_ASSUME_NONNULL_END
