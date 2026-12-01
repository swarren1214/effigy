import AppKit
import CoreText
import EffigyKit
import Foundation
import Observation
import simd

/// The three calibration steps: floor marker, walk refinement, T-pose.
@MainActor
@Observable
final class CalibrationController {
    enum Step: Int, CaseIterable { case marker = 1, walk, tpose }

    struct DeviceRow: Identifiable {
        var id: String
        var sightings: Int
        var jitterCM: Float?
        var walkFitCM: Float?
        var done: Bool
    }

    @ObservationIgnored weak var model: AppModel?

    var step: Step = .marker
    var markerActive = false
    var walkActive = false
    var tposeActive = false
    var progress: Double = 0
    var message: String?
    /// How the message should look: progress, a result, or something to fix.
    var messageKind: Notice.Kind = .info
    var markerDone = false
    var walkDone = false
    var tposeDone = false
    /// Hip path in shared space recorded during the walk, for the room map.
    var walkPath: [Vec3] = []

    private var sightings: [String: [simd_float4x4]] = [:]
    @ObservationIgnored private var timer: Timer?

    var rows: [DeviceRow] {
        guard let model else { return [] }
        return model.connectedCameras.map { c in
            let cal = model.calibrations[c.id]
            return DeviceRow(id: c.id, sightings: sightings[c.id]?.count ?? 0,
                             jitterCM: cal?.markerSeenAt != nil ? cal?.markerJitterCM : nil,
                             walkFitCM: cal?.walkFitCM, done: cal?.markerSeenAt != nil)
        }
    }

    // MARK: Step 1 — floor marker

    func startMarker() {
        sightings.removeAll()
        markerActive = true
        markerDone = false
        message = "Point every camera at the floor marker."
        messageKind = .info
        model?.sendToCameras(.calibrateMarker(on: true))
    }

    func markerSighting(_ m: simd_float4x4, device: String) {
        guard markerActive, let model else { return }
        sightings[device, default: []].append(m)
        if sightings[device]!.count > 40 { sightings[device]!.removeFirst() }
        let needed = model.connectedCameras.map(\.id)
        if needed.allSatisfy({ (sightings[$0]?.count ?? 0) >= 15 }) { finishMarker() }
    }

    func finishMarker() {
        guard let model else { return }
        markerActive = false
        model.sendToCameras(.calibrateMarker(on: false))
        var cals = model.calibrations
        var missing: [String] = []
        for c in model.connectedCameras {
            if let s = sightings[c.id], let r = Calibration.fromMarker(sightings: s) {
                cals[c.id] = DeviceCalibration(deviceID: c.id, worldToShared: r.worldToShared, markerSeenAt: Date(),
                                               markerJitterCM: r.jitterCM, walkFitCM: nil)
            } else {
                missing.append(c.name)
            }
        }
        model.setCalibrations(cals)
        markerDone = missing.isEmpty
        message = missing.isEmpty ? "All cameras share the floor." : "\(missing.joined(separator: ", ")) didn't see the marker. Turn them toward it and run step 1 again."
        messageKind = missing.isEmpty ? .success : .warning
        if missing.isEmpty { model.notify(.success, "Floor marker done", "Next, walk a slow loop around the marker.") }
        if markerDone { step = .walk }
    }

    // MARK: Step 2 — walk refinement

    func startWalk() {
        guard let model else { return }
        walkActive = true
        walkDone = false
        walkPath = []
        progress = 0
        message = "Walk a slow loop around the marker."
        messageKind = .info
        model.engine.startCollecting()
        countdown(seconds: 10) { [weak self] in self?.finishWalk() }
    }

    private func finishWalk() {
        guard let model else { return }
        let cals = model.calibrations
        model.engine.stopCollecting { samples, fused in
            let refined = Self.refine(samples: samples, calibrations: cals)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.walkActive = false
                self.walkPath = fused.map { $0[.hips] }
                guard let refined else {
                    self.message = "Not enough of the walk was seen by two cameras at once. Stay where at least two cameras can see you and try again."
                    self.messageKind = .warning
                    return
                }
                model.setCalibrations(refined)
                self.walkDone = true
                self.step = .tpose
                let worst = refined.values.compactMap(\.walkFitCM).max() ?? 0
                self.message = String(format: "Cameras agree to within %.1f cm.", worst)
                self.messageKind = worst > 3 ? .warning : .success
                model.notify(worst > 3 ? .warning : .success, "Walk calibration done",
                             worst > 3 ? String(format: "Cameras disagree by up to %.1f cm. Check none moved, then run it again.", worst)
                                       : "Next, hold a T-pose to measure bone lengths.")
            }
        }
    }

    /// Fits each camera's hip path onto the reference camera's (the steadiest marker reading).
    nonisolated static func refine(samples: [String: [LiveEngine.Sample]], calibrations: [String: DeviceCalibration]) -> [String: DeviceCalibration]? {
        let ids = samples.keys.filter { (samples[$0]?.count ?? 0) > 60 && calibrations[$0] != nil }
        guard ids.count >= 2 else { return nil }
        let refID = ids.min { (calibrations[$0]!.markerJitterCM) < (calibrations[$1]!.markerJitterCM) }!
        let ref = samples[refID]!
        let refM = calibrations[refID]!.worldToShared
        var out = calibrations
        out[refID]?.walkFitCM = 0
        for id in ids where id != refID {
            let m = calibrations[id]!.worldToShared
            let s = samples[id]!
            var a: [Vec3] = [], b: [Vec3] = []
            var j = 0
            for r in ref {
                while j + 1 < s.count && s[j + 1].macTime < r.macTime { j += 1 }
                guard j + 1 < s.count, s[j].macTime <= r.macTime else { continue }
                let span = s[j + 1].macTime - s[j].macTime
                guard span > 0, span < 0.1 else { continue }
                let w = Float((r.macTime - s[j].macTime) / span)
                let hip = simd_mix(s[j].pose[.hips], s[j + 1].pose[.hips], Vec3(repeating: w))
                a.append(refM.transformPoint(r.pose[.hips]))
                b.append(m.transformPoint(hip))
            }
            guard let fit = Calibration.fitYawTranslation(reference: a, moving: b) else { continue }
            out[id]?.worldToShared = fit.correction * m
            out[id]?.walkFitCM = fit.rmsCM
        }
        return out
    }

    // MARK: Step 3 — T-pose

    func startTPose() {
        guard let model else { return }
        tposeActive = true
        tposeDone = false
        progress = 0
        message = "Hold a T-pose: arms straight out, feet apart."
        messageKind = .info
        model.engine.startCollecting()
        countdown(seconds: 2.5) { [weak self] in self?.finishTPose() }
    }

    private func finishTPose() {
        guard let model else { return }
        model.engine.stopCollecting { _, fused in
            let poses = Array(fused.dropFirst(fused.count / 5))   // skip the settle-in
            let rest = poses.count > 20 ? SkeletonSolver.measureRest(from: poses) : nil
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.tposeActive = false
                guard let rest else {
                    self.message = "Couldn't see the whole body. Step back so every camera sees you head to toe, and try again."
                    self.messageKind = .warning
                    return
                }
                model.setPerformer(rest)
                self.tposeDone = true
                self.message = String(format: "Bone lengths saved. Pelvis height %.0f cm.", rest.pelvisHeight * 100)
                self.messageKind = .success
                model.notify(.success, "Calibration complete", "Cameras are lined up and bone lengths are saved. You're ready to record.")
            }
        }
    }

    // MARK: Helpers

    private func countdown(seconds: Double, then: @escaping @MainActor () -> Void) {
        timer?.invalidate()
        let start = Date()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] t in
            Task { @MainActor in
                guard let self else { t.invalidate(); return }
                self.progress = min(1, Date().timeIntervalSince(start) / seconds)
                if self.progress >= 1 {
                    t.invalidate()
                    then()
                }
            }
        }
    }

    func reset() {
        timer?.invalidate()
        markerActive = false
        walkActive = false
        tposeActive = false
        step = .marker
        message = nil
        messageKind = .info
        model?.sendToCameras(.calibrateMarker(on: false))
    }

    /// A printable PDF of the floor marker at its real size (20 cm), opened in Preview.
    func printMarker() {
        guard let image = FloorMarker.makeImage() else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Effigy Floor Marker.pdf")
        var page = CGRect(x: 0, y: 0, width: 612, height: 792)          // US Letter, points
        guard let ctx = CGContext(url as CFURL, mediaBox: &page, nil) else { return }
        ctx.beginPDFPage(nil)
        let side = CGFloat(Calibration.markerSize) / 0.0254 * 72         // metres → points
        let rect = CGRect(x: (page.width - side) / 2, y: (page.height - side) / 2 + 40, width: side, height: side)
        ctx.draw(image, in: rect)
        let text = "Effigy floor marker — print at 100% (actual size). The square must measure 20 cm."
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.black]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        ctx.textPosition = CGPoint(x: 72, y: rect.minY - 30)
        CTLineDraw(line, ctx)
        ctx.endPDFPage()
        ctx.closePDF()
        NSWorkspace.shared.open(url)
    }
}
