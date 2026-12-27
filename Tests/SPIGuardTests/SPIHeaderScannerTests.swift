import SPIHeaderScanner
import Testing

@Suite("SPI header scanner", .registryIsolated, .timeLimit(.hangBackstop))
struct SPIHeaderScannerTests {
    @Test("reads private classes, properties with custom setters, and read-only properties")
    func classesAndProperties() throws {
        let declarations = try SPIHeaderScanner.scan("""
        @interface _Thing : NSObject
        @property (nonatomic, setter=_setEnabled:) BOOL _enabled;
        @property (nonatomic, readonly) NSString *label;
        @property (nonatomic, copy, null_resettable) NSArray<WKFrameInfo *> *frames;
        @end
        """)
        #expect(declarations.map(\.identifier) == ["@class _Thing", "-[_Thing _enabled]", "-[_Thing label]", "-[_Thing frames]"])
        #expect(declarations[1].setter == "_setEnabled:")
        #expect(declarations[2].setter == nil)
        #expect(declarations[3].setter == "setFrames:")
    }

    @Test("joins multi-line methods into one selector and ignores argument names and macros")
    func multiLineMethods() throws {
        let declarations = try SPIHeaderScanner.scan("""
        @interface WKWebView (Category)
        - (void)_doThing:(Thing *)thing
               completionHandler:(void (^)(Result *))completionHandler
            NS_SWIFT_NAME(doThing(_:completionHandler:)) NS_SWIFT_DISABLE_ASYNC;
        - (void)_kill;
        + (NSArray<Info *> *)_infos;
        - (instancetype)init NS_UNAVAILABLE;
        @end
        """)
        #expect(declarations.map(\.identifier) == [
            "-[WKWebView _doThing:completionHandler:]", "-[WKWebView _kill]", "+[WKWebView _infos]",
        ])
        #expect(declarations.map(\.headerLine) == [2, 5, 6])
    }

    @Test("names mirrored protocol callbacks after WebKit's runtime protocol")
    func mirroredProtocols() throws {
        let declarations = try SPIHeaderScanner.scan("""
        OFFSTAGE_SPI_MIRRORS_PROTOCOL(WKSecretDelegate)
        @protocol OffstageSecretDelegate <NSObject>
        @optional
        - (void)_webView:(WKWebView *)webView didThing:(NSURL *)url;
        @end
        """)
        #expect(declarations == [SPIDeclaration(kind: .delegateCallback, owner: "WKSecretDelegate",
                                                name: "_webView:didThing:", headerLine: 4)])
    }

    @Test("reads the function, presence-only and constant macros, and skips their #define lines")
    func macros() throws {
        let declarations = try SPIHeaderScanner.scan("""
        #define OFFSTAGE_SPI_FUNCTION(name, returnType, parameters) typedef returnType (*name##_function) parameters;
        #define OFFSTAGE_SPI_CONSTANT(name, type, value) typedef type _Nullable const * _Nonnull name##_pointer;
        // OFFSTAGE_SPI_FUNCTION(commented_out, int, (int))
        OFFSTAGE_SPI_FUNCTION(some_private_call, pid_t, (pid_t))
        OFFSTAGE_SPI_PRESENCE_ONLY(WKWebView, _hiddenThing)
        OFFSTAGE_SPI_CONSTANT(_SomeErrorKey, NSString *, "SomeKeyValue")
        """)
        #expect(declarations.map(\.identifier) == ["some_private_call()", "-[WKWebView _hiddenThing]", "extern _SomeErrorKey"])
        #expect(declarations.map(\.kind) == [.function, .presenceOnly, .constant])
        #expect(declarations.last?.runtimeNames == ["_SomeErrorKey"])
    }

    @Test("a constant needs a plain name, a type and its value as a string literal")
    func constantGrammar() {
        for line in ["OFFSTAGE_SPI_CONSTANT(_SomeErrorKey, NSString *)", "OFFSTAGE_SPI_CONSTANT(_SomeErrorKey, NSString *, SomeKeyValue)",
                     "OFFSTAGE_SPI_CONSTANT(_Some ErrorKey, NSString *, \"SomeKeyValue\")", "OFFSTAGE_SPI_CONSTANT(_SomeErrorKey, NSString *, \"\")"] {
            #expect(throws: SPIHeaderScanError.unrecognizedStatement(line: 1, text: line)) { try SPIHeaderScanner.scan(line) }
        }
    }

    @Test("rejects what it cannot read instead of skipping it")
    func strictness() {
        #expect(throws: SPIHeaderScanError.unrecognizedStatement(line: 2, text: "int notAMember")) {
            try SPIHeaderScanner.scan("@interface WKWebView (C)\nint notAMember;\n@end")
        }
        #expect(throws: SPIHeaderScanError.protocolWithoutMirror(line: 1, name: "Unmirrored")) {
            try SPIHeaderScanner.scan("@protocol Unmirrored <NSObject>\n@end")
        }
        #expect(throws: SPIHeaderScanError.unterminatedBlock(line: 1, name: "WKWebView")) {
            try SPIHeaderScanner.scan("@interface WKWebView (C)\n- (void)_x;")
        }
        #expect(throws: SPIHeaderScanError.outsideBlock(line: 1, text: "- (void)_loose;")) {
            try SPIHeaderScanner.scan("- (void)_loose;")
        }
        #expect(throws: SPIHeaderScanError.duplicate(line: 3, identifier: "-[WKWebView _x]")) {
            try SPIHeaderScanner.scan("@interface WKWebView (C)\n- (void)_x;\n- (void)_x;\n@end")
        }
    }
}
