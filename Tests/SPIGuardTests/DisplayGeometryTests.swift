import CoreGraphics
import SPIGuard
import Testing

/// Which displays the window-on-display checks measure against (ofs-coo). A display that is asleep is online but not
/// active; these tests model that with a provider and never sleep, wake or touch a display.
@Suite("Display geometry", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct DisplayGeometryTests {
    static let awake = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    static let asleep = CGRect(x: 1920, y: 0, width: 1280, height: 800)

    /// Display 1 is awake, display 2 is online but asleep.
    static let provider = DisplayGeometry.Provider(
        onlineIDs: { [1, 2] }, activeIDs: { [1] },
        frame: { $0 == 1 ? awake : asleep })

    @Test("the frames include a display that is online but asleep")
    func framesIncludeAsleep() {
        #expect(DisplayGeometry.frames(Self.provider) == [Self.awake, Self.asleep])
    }

    @Test("a window on the asleep display counts, one on the awake display counts, one off every display does not")
    func windowOnAsleepDisplay() {
        let frames = DisplayGeometry.frames(Self.provider)
        #expect(DisplayGeometry.isOnDisplay(CGRect(x: 2160, y: 584, width: 1000, height: 200), displays: frames))
        #expect(DisplayGeometry.isOnDisplay(CGRect(x: 100, y: 100, width: 400, height: 300), displays: frames))
        #expect(!DisplayGeometry.isOnDisplay(CGRect(x: -20000, y: -20000, width: 400, height: 300), displays: frames))
        #expect(!DisplayGeometry.isOnDisplay(CGRect(x: 100, y: 100, width: 400, height: 300), displays: []))
    }

    @Test("a window straddling the edge of the asleep display counts; a zero-size one counts only where it lies on a display (CGRect.intersects, as before)")
    func edgeAndZeroSize() {
        let frames = DisplayGeometry.frames(Self.provider)
        #expect(DisplayGeometry.isOnDisplay(CGRect(x: 3100, y: 700, width: 400, height: 300), displays: frames))
        #expect(DisplayGeometry.isOnDisplay(CGRect(x: 2200, y: 300, width: 0, height: 0), displays: frames))
        #expect(!DisplayGeometry.isOnDisplay(CGRect(x: 9000, y: 300, width: 0, height: 0), displays: frames))
    }

    @Test("mirrored displays share one frame, and a window on it is found")
    func mirrored() {
        let mirrored = DisplayGeometry.Provider(onlineIDs: { [1, 2] }, activeIDs: { [1] }, frame: { _ in Self.awake })
        let frames = DisplayGeometry.frames(mirrored)
        #expect(frames.count == 2)
        #expect(DisplayGeometry.isOnDisplay(CGRect(x: 10, y: 10, width: 50, height: 50), displays: frames))
    }

    @Test("with no display online there is nothing to be on")
    func none() {
        let empty = DisplayGeometry.Provider(onlineIDs: { [] }, activeIDs: { [] }, frame: { _ in .zero })
        #expect(DisplayGeometry.frames(empty).isEmpty)
    }

    /// A sanity check on the real lists only; the asleep case is covered by the provider-based tests above.
    @Test("the system provider lists every active display among the online ones")
    func systemOnlineContainsActive() {
        let system = DisplayGeometry.Provider.system
        #expect(Set(system.activeIDs()).isSubset(of: Set(system.onlineIDs())))
    }
}
