import XCTest
import CoreGraphics
@testable import ViewerCore

final class PictureGeometryTests: XCTestCase {
    let canvas = CGSize(width: 1920, height: 1080)

    func testAspectPresetsTrimTheLongerSideOnly() {
        let fourThree = PictureCrop.aspect(4.0 / 3.0, frame: canvas)
        XCTAssertEqual(fourThree.x, 0.125, accuracy: 1e-9); XCTAssertEqual(fourThree.width, 0.75, accuracy: 1e-9)
        XCTAssertEqual(fourThree.y, 0); XCTAssertEqual(fourThree.height, 1)
        XCTAssertEqual(fourThree.rect(in: canvas), CGRect(x: 240, y: 0, width: 1440, height: 1080))
        let sixteenNine = PictureCrop.aspect(16.0 / 9.0, frame: CGSize(width: 1440, height: 1080))
        XCTAssertEqual(sixteenNine.y, 0.125, accuracy: 1e-9); XCTAssertEqual(sixteenNine.height, 0.75, accuracy: 1e-9)
        XCTAssertEqual(sixteenNine.width, 1)
        XCTAssertEqual(PictureCrop.aspect(16.0 / 9.0, frame: canvas), .full)
        XCTAssertEqual(PictureCrop.aspect(0, frame: canvas), .full)
        XCTAssertEqual(PictureCrop.aspect(4.0 / 3.0, frame: .zero), .full)
    }

    func testFitShowsOnlyTheCropAndKeepsItCentered() {
        let container = CGSize(width: 1024, height: 768)
        let plain = PictureLayout.fit(frame: canvas, crop: .full, zoom: 1, in: container)
        XCTAssertEqual(plain.surface, plain.visible)
        XCTAssertEqual(plain.visible.width, 1024, accuracy: 0.01); XCTAssertEqual(plain.visible.height, 576, accuracy: 0.01)
        XCTAssertEqual(plain.visible.midY, 384, accuracy: 0.01)

        let cropped = PictureLayout.fit(frame: canvas, crop: .aspect(4.0 / 3.0, frame: canvas), zoom: 1, in: container)
        XCTAssertEqual(cropped.visible, CGRect(x: 0, y: 0, width: 1024, height: 768))
        XCTAssertEqual(cropped.surface.height, 768, accuracy: 0.01)
        XCTAssertEqual(cropped.surface.width, 1920 * 768 / 1080, accuracy: 0.01)
        XCTAssertEqual(cropped.surface.midX, 512, accuracy: 0.01, "the surface stays centered so the bars fall off both edges equally")
        XCTAssertTrue(cropped.surface.contains(cropped.visible))
        XCTAssertLessThan(cropped.surface.minX, 0)

        let zoomed = PictureLayout.fit(frame: canvas, crop: .full, zoom: 1.25, in: container)
        XCTAssertEqual(zoomed.surface.width, 1024 * 1.25, accuracy: 0.01)
        XCTAssertEqual(zoomed.visible.width, 1024, accuracy: 0.01)
        XCTAssertEqual(zoomed.surface.midX, zoomed.visible.midX, accuracy: 0.01)
        XCTAssertEqual(PictureLayout.fit(frame: .zero, crop: .full, zoom: 1, in: container).visible, CGRect(origin: .zero, size: container))
    }

    func testZoomShrinksAroundTheCenterAndIgnoresValuesBelowOne() {
        let crop = PictureCrop.aspect(4.0 / 3.0, frame: canvas).zoomed(1.5)
        XCTAssertEqual(crop.width, 0.5, accuracy: 1e-9); XCTAssertEqual(crop.height, 2.0 / 3.0, accuracy: 1e-9)
        XCTAssertEqual(crop.x + crop.width / 2, 0.5, accuracy: 1e-9); XCTAssertEqual(crop.y + crop.height / 2, 0.5, accuracy: 1e-9)
        XCTAssertEqual(PictureCrop.full.zoomed(0.5), .full)
        XCTAssertEqual(PictureCrop.full.zoomed(.nan), .full)
    }

    func testIPadSubtitlesUseBottomLetterboxWithoutMovingOrWideningPicture() {
        for container in [CGSize(width: 1366, height: 1024), CGSize(width: 1024, height: 1366)] {
            let layout = PictureLayout.fit(frame: canvas, crop: .full, zoom: 1, in: container)
            let original = layout
            let text = layout.subtitleBounds(in: container, includeBottomMargin: true)
            XCTAssertGreaterThan(text.maxY, layout.visible.maxY)
            XCTAssertEqual(text.maxY, container.height, accuracy: 0.01)
            XCTAssertEqual(text.midX, layout.visible.midX)
            XCTAssertEqual(text.width, layout.visible.width)
            XCTAssertTrue(CGRect(origin: .zero, size: container).contains(text))
            XCTAssertEqual(layout, original, "Subtitles must not resize or move the video")
        }
        let container = CGSize(width: 1366, height: 800)
        let cropped = PictureLayout.fit(frame: canvas, crop: .aspect(4.0 / 3, frame: canvas), zoom: 1.3, in: container)
        XCTAssertEqual(cropped.subtitleBounds(in: container, includeBottomMargin: true), cropped.visible,
                       "A height-filling picture has no bottom margin to use")
    }

    func testPortraitVideoUsesSideMarginsForSubtitlesAcrossFoldAndRotation() {
        let portrait = CGSize(width: 720, height: 1280)
        for size in [CGSize(width: 320, height: 480), CGSize(width: 678, height: 240),
                     CGSize(width: 951, height: 460), CGSize(width: 669, height: 750)] {
            let layout = PictureLayout.fit(frame: portrait, crop: .full, zoom: 1, in: size)
            let text = layout.subtitleBounds(in: size, includeBottomMargin: true, minimumWidth: 400)
            XCTAssertEqual(text.width, min(size.width, max(layout.visible.width, 400)), accuracy: 0.01)
            XCTAssertEqual(text.midX, layout.visible.midX, accuracy: 0.01)
            XCTAssertEqual(text.maxY, size.height, accuracy: 0.01)
            XCTAssertGreaterThanOrEqual(text.minX, 0)
            XCTAssertLessThanOrEqual(text.maxX, size.width)
            XCTAssertEqual(layout.visible.width / layout.visible.height, 9.0 / 16, accuracy: 0.001)
        }
    }

    func testDetectFindsEncodedPillarsAndIgnoresPaddingOrBlankFrames() {
        // 192x108 canvas with 24px black pillars around a lit 144x108 picture, even in a dark scene.
        let pillars = PictureCrop.detect(width: 192, height: 108) { x, _ in (24..<168).contains(x) ? 30 : 3 }
        XCTAssertEqual(pillars?.x ?? -1, 0.125, accuracy: 1e-9); XCTAssertEqual(pillars?.width ?? -1, 0.75, accuracy: 1e-9)
        XCTAssertEqual(pillars?.height, 1)
        let letterbox = PictureCrop.detect(width: 192, height: 108) { _, y in (13..<95).contains(y) ? 200 : 0 }
        XCTAssertEqual(letterbox?.y ?? -1, 13.0 / 108, accuracy: 1e-9); XCTAssertEqual(letterbox?.width, 1)
        XCTAssertNil(PictureCrop.detect(width: 192, height: 108) { _, _ in 0 }, "a blank frame proves nothing")
        XCTAssertNil(PictureCrop.detect(width: 192, height: 108) { x, _ in x == 0 ? 0 : 120 }, "one-pixel padding is not a bar")
        XCTAssertNil(PictureCrop.detect(width: 0, height: 0) { _, _ in 0 })
    }

    func testScanSeparatesBlankFramesAndBarsAreTheUnionOfLitRegions() {
        let pillars: (Int, Int) -> Int = { x, _ in (24..<168).contains(x) ? 30 : 3 }
        guard case .picture(let lit) = PictureCrop.scan(width: 192, height: 108, luma: pillars) else { return XCTFail("pillars are lit") }
        XCTAssertEqual(lit.x, 0.125, accuracy: 1e-9); XCTAssertEqual(lit.width, 0.75, accuracy: 1e-9)
        XCTAssertEqual(PictureCrop.scan(width: 192, height: 108) { _, _ in 0 }, .blank)
        XCTAssertEqual(PictureCrop.scan(width: 0, height: 0) { _, _ in 0 }, .blank)
        // A dark scene lit only in its middle must not shrink the picture below what a bright frame showed.
        let darkScene = PictureCrop(x: 0.3, y: 0.2, width: 0.3, height: 0.5)
        let agreed = PictureCrop.bars(across: [darkScene, lit, darkScene])
        XCTAssertEqual(agreed?.x ?? -1, 0.125, accuracy: 1e-9); XCTAssertEqual(agreed?.width ?? -1, 0.75, accuracy: 1e-9)
        XCTAssertEqual(agreed?.y, 0); XCTAssertEqual(agreed?.height, 1)
        XCTAssertNil(PictureCrop.bars(across: [darkScene, lit, .full]), "one frame lit to the edges means there are no bars")
        XCTAssertNil(PictureCrop.bars(across: [PictureCrop(x: 1.0 / 192, y: 0, width: 191.0 / 192, height: 1)]), "one-pixel padding is not a bar")
        XCTAssertNil(PictureCrop.bars(across: []), "no lit frame decides nothing")
        XCTAssertEqual(PictureCrop.bars(across: [lit]), PictureCrop.detect(width: 192, height: 108, luma: pillars))
        // Tiny centered credits must not shrink the crop below a sensible minimum extent.
        XCTAssertNil(PictureCrop.bars(across: [PictureCrop(x: 0.4, y: 0.4, width: 0.2, height: 0.2)]))
        // Non-finite crops never produce NaN frames.
        let badCrop = PictureCrop(x: .nan, y: 0, width: 1, height: 1)
        XCTAssertEqual(PictureLayout.fit(frame: canvas, crop: badCrop, zoom: 1, in: CGSize(width: 400, height: 300)).visible, CGRect(x: 0, y: 0, width: 400, height: 300))
    }

    func testPictureNeverChosenUntilAnyDeviceStampsACrop() throws {
        var state = MovieState(id: "m", title: "T")
        XCTAssertTrue(state.pictureNeverChosen, "a fresh record has only the placeholder stamp")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as? [String: Any])
        json.removeValue(forKey: "crop")
        let legacy = try JSONDecoder().decode(MovieState.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertTrue(legacy.pictureNeverChosen, "a record from before crops existed was never chosen either")
        XCTAssertTrue(state.merged(with: legacy).pictureNeverChosen)
        state.crop = Versioned(.full, date: Date(timeIntervalSince1970: 10), writer: "ipad")
        XCTAssertFalse(state.pictureNeverChosen, "choosing the encoded frame is still a choice")
        XCTAssertFalse(legacy.merged(with: state).pictureNeverChosen, "a choice synced from another device counts")
        XCTAssertFalse(try JSONDecoder().decode(MovieState.self, from: JSONEncoder().encode(state)).pictureNeverChosen)
    }

    func testAutomaticCropCountsAsChosenButNeverOutranksAPersonsChoice() {
        let detected = PictureCrop.aspect(4.0 / 3.0, frame: canvas)
        var automatic = MovieState(id: "m", title: "T")
        automatic.crop = Versioned(detected, date: MovieState.automaticChoiceDate, writer: "ipad")
        XCTAssertFalse(automatic.pictureNeverChosen, "a detection must not run again")
        var chosen = MovieState(id: "m", title: "T")
        chosen.crop = Versioned(.full, date: Date(timeIntervalSince1970: 10), writer: "mac")
        XCTAssertEqual(automatic.merged(with: chosen).crop?.value, .full, "an earlier choice elsewhere wins over a later detection")
        XCTAssertEqual(chosen.merged(with: automatic).crop?.value, .full)
        var other = MovieState(id: "m", title: "T")
        other.crop = Versioned(.aspect(16.0 / 9.0, frame: canvas), date: MovieState.automaticChoiceDate, writer: "mac")
        XCTAssertEqual(automatic.merged(with: other).crop, other.merged(with: automatic).crop, "two detections converge the same way on both devices")
        XCTAssertGreaterThan(MovieState.automaticChoiceDate, Date.distantPast)
    }

    func testMovieStateCarriesCropAndZoomAndMergesLegacyRecords() throws {
        var state = MovieState(id: "m", title: "T")
        state.crop = Versioned(.aspect(4.0 / 3.0, frame: canvas), date: Date(timeIntervalSince1970: 10), writer: "ipad")
        state.zoom = Versioned(1.2, date: Date(timeIntervalSince1970: 10), writer: "ipad")
        state.subtitleOpacity = Versioned(0.2, date: Date(timeIntervalSince1970: 10), writer: "ipad")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as? [String: Any])
        json.removeValue(forKey: "crop"); json.removeValue(forKey: "zoom"); json.removeValue(forKey: "subtitleOpacity")
        let legacy = try JSONDecoder().decode(MovieState.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(legacy.crop); XCTAssertNil(legacy.zoom); XCTAssertNil(legacy.subtitleOpacity)
        XCTAssertEqual(legacy.merged(with: state).crop?.value, state.crop?.value)
        XCTAssertEqual(legacy.merged(with: state).zoom?.value, 1.2)
        XCTAssertEqual(legacy.merged(with: state).subtitleOpacity?.value, 0.2)
        XCTAssertEqual(MovieState(id: "m", title: "T").merged(with: legacy).subtitleOpacity?.value, 0.58, "missing on both sides falls back to the default")
        XCTAssertEqual(state.merged(with: legacy).crop?.value, state.crop?.value, "a missing field never overrides a real one")
        XCTAssertEqual(try JSONDecoder().decode(MovieState.self, from: JSONEncoder().encode(state)), state)
    }
}
