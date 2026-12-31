// OffstageSPI.h
//
// Private WebKit declarations used by the Offstage spikes. These are SPI: not
// in the SDK, unsupported, and free to change in any macOS update.
//
// Copied (trimmed) from WebKit tag WebKit-7625.1.29.11.27 (Safari 27.0), the
// public tag closest to the system WebKit on the development Mac
// (22625.1.29.11.28). Headers: WKWebViewPrivate.h, WKPreferencesPrivate.h,
// WKWebViewConfigurationPrivate.h, WKProcessPoolPrivate.h, _WKTextExtraction.h,
// _WKContentRuleListAction.h, WKNavigationDelegatePrivate.h, WKNavigationActionPrivate.h.
//
// Rule for callers: check every selector with respondsToSelector: (and every
// class with NSClassFromString) before use, so a missing SPI degrades a
// feature instead of crashing. The Swift wrappers in each spike do this.

#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>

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
@end

@interface _WKTextExtractionResult : NSObject
@property (nonatomic, readonly) NSString *textContent;
@property (nonatomic, readonly) BOOL filteredOutAnyText;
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
@end

@interface _WKTextExtractionInteractionResult : NSObject
@property (nonatomic, readonly, nullable) NSError *error;
@property (nonatomic, readonly, nullable) NSString *summary;
@end

#pragma mark - WKWebView

@interface WKWebView (OffstageSPI)
@property (nonatomic, readonly) pid_t _webProcessIdentifier;
@property (nonatomic, setter=_setWindowOcclusionDetectionEnabled:) BOOL _windowOcclusionDetectionEnabled;
- (void)_simulateMouseMove:(NSEvent *)event;
- (void)_extractDebugTextWithConfiguration:(_WKTextExtractionConfiguration *)configuration
                         completionHandler:(void (^)(_WKTextExtractionResult *))completionHandler
    NS_SWIFT_NAME(offstageExtractDebugText(_:completionHandler:)) NS_SWIFT_DISABLE_ASYNC;
- (void)_performInteraction:(_WKTextExtractionInteraction *)interaction
          completionHandler:(void (^)(_WKTextExtractionInteractionResult *))completionHandler
    NS_SWIFT_NAME(offstagePerformInteraction(_:completionHandler:)) NS_SWIFT_DISABLE_ASYNC;
@end

#pragma mark - Preferences and configuration

@interface WKPreferences (OffstageSPI)
@property (nonatomic, setter=_setTextExtractionEnabled:) BOOL _textExtractionEnabled;
@property (nonatomic, setter=_setHiddenPageDOMTimerThrottlingEnabled:) BOOL _hiddenPageDOMTimerThrottlingEnabled;
@property (nonatomic, setter=_setPageVisibilityBasedProcessSuppressionEnabled:) BOOL _pageVisibilityBasedProcessSuppressionEnabled;
@end

@interface WKWebViewConfiguration (OffstageSPI)
@property (nonatomic, setter=_setBackgroundTextExtractionEnabled:) BOOL _backgroundTextExtractionEnabled;
@end

#pragma mark - Content rule list reports and redirect asks (write blocking, ofs-5uz.31)

// What a content rule list did to one load, as WebKit reports it to the navigation delegate
// (_WKContentRuleListAction.h and WKNavigationDelegatePrivate.h). The write-blocking measurements
// (Tests/WebKitEngineTests/WriteBlockingSpikeTests.swift) implement the callback by its selector and
// read these properties by key, each behind respondsToSelector:. The resource-load delegate those
// measurements also use is the product's (Sources/OffstageSPI), reached through SPIGuard's
// ResourceLoadObserver; it only reports loads and cannot refuse one.
@interface _WKContentRuleListAction : NSObject
@property (nonatomic, readonly) BOOL blockedLoad;
@property (nonatomic, readonly) BOOL blockedCookies;
@property (nonatomic, readonly) BOOL madeHTTPS;
@property (nonatomic, readonly) BOOL redirected;
@property (nonatomic, readonly) BOOL modifiedHeaders;
@property (nonatomic, readonly, copy) NSArray<NSString *> *notifications;
@end

// Mirrors the optional WKNavigationDelegatePrivate method; a navigation delegate that responds to it
// hears every rule list action, a blocked load included.
@protocol OffstageContentRuleListReporting <NSObject>
@optional
- (void)_webView:(WKWebView *)webView contentRuleListWithIdentifier:(NSString *)identifier
    performedAction:(_WKContentRuleListAction *)action forURL:(NSURL *)url;
@end

@interface WKNavigationAction (OffstageSPI)
// True on the second policy ask a server redirect of a navigation makes (the request then carries the
// method the redirect leaves: GET after 301, 302 or 303 from a POST; POST kept after 307 or 308).
@property (nonatomic, readonly) BOOL _isRedirect;
@end

#pragma mark - Process info (macOS 14.5+)

// _WKProcessState: 0 foreground, 1 background, 2 suspended.
// _WKWebContentProcessState: 0 prewarmed, 1 cached, 2 active.
// Declared as NSInteger here so the spikes need no enum declarations.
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

NS_ASSUME_NONNULL_END
