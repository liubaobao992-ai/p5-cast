import XCTest
@testable import VeyraCore

final class LiveCanvasTests: XCTestCase {
    func testFullscreenUsesTheHostingDisplaysBackingPixels() {
        let dellPoints = CGSize(width: 1920, height: 1080)
        XCTAssertEqual(LiveCanvas.fullscreenSize(points: dellPoints, backingScale: 2, mode: .uhd),
                       CGSize(width: 3840, height: 2160))
        XCTAssertEqual(LiveCanvas.fullscreenSize(points: dellPoints, backingScale: 2, mode: .qhd),
                       CGSize(width: 2560, height: 1440))
        let otherScreen = CGSize(width: 2048, height: 1280)
        XCTAssertEqual(LiveCanvas.fullscreenSize(points: otherScreen, backingScale: 1, mode: .uhd), otherScreen)
        XCTAssertNil(LiveCanvas.fullscreenSize(points: .zero, backingScale: 2, mode: .uhd))
    }

    func testFullscreenLiveOnRetina() {
        let target = LiveCanvas.limit(width: 3840, height: 2160, live: true, fullscreen: true, qhd: true)
        XCTAssertEqual(target, CGSize(width: 2560, height: 1440))
    }
    func testAutomaticSizingForSmallerDisplaysAndOtherModes() {
        for (w,h) in [(1920,1080),(2560,1440),(0,0)] {
            XCTAssertNil(LiveCanvas.limit(width: Double(w),height: Double(h),live:true,fullscreen:true,qhd:true))
        }
        for (live,full,cap) in [(false,true,true),(true,false,true),(true,true,false)] {
            XCTAssertNil(LiveCanvas.limit(width:3840,height:2160,live:live,fullscreen:full,qhd:cap))
        }
    }
    func testKeepAspectRatioWithoutStretching() {
        XCTAssertEqual(LiveCanvas.limit(width: 5120, height: 2160, live:true, fullscreen:true, qhd:true),
                       CGSize(width:2560, height:1080))
        XCTAssertEqual(LiveCanvas.limit(width: 2880, height: 1800, live:true, fullscreen:true, qhd:true),
                       CGSize(width:2304, height:1440))
    }

    func testUHDUsesDisplayPixelsAndLowLatencyInterpolation() {
        XCTAssertNil(LiveCanvas.limit(width: 3840, height: 2160, live: true, fullscreen: true, mode: .uhd))
        XCTAssertEqual(LiveCanvas.limit(width: 7680, height: 4320, live: true, fullscreen: true, mode: .uhd),
                       CGSize(width: 3840, height: 2160))
        XCTAssertNil(LiveCanvas.limit(width: 1920, height: 1080, live: true, fullscreen: true, mode: .uhd))
        XCTAssertTrue(CaptureFullscreenMode.uhd.lowLatency)
        XCTAssertTrue(CaptureFullscreenMode.qhd.lowLatency)
        XCTAssertFalse(CaptureFullscreenMode.native.lowLatency)
    }
    func testSavedFullscreenSelection() {
        XCTAssertEqual(CaptureFullscreenMode.preferred(stored: nil, legacyQHD: nil), .uhd)
        XCTAssertEqual(CaptureFullscreenMode.preferred(stored: nil, legacyQHD: true), .qhd)
        XCTAssertEqual(CaptureFullscreenMode.preferred(stored: nil, legacyQHD: false), .native)
        XCTAssertEqual(CaptureFullscreenMode.preferred(stored: "qhd", legacyQHD: true), .qhd)
        XCTAssertEqual(CaptureFullscreenMode.preferred(stored: "uhd", legacyQHD: false), .uhd)
    }
}
