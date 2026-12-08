@testable import OceanEnvironment
import Testing

@MainActor
struct OceanRuntimePreparationTests {
    @Test("calibration cache shares concurrent opens, ignores unrelated changes, and foam schedule respects diagnostics flag")
    func calibrationCacheReuseAndFoamSchedule() async throws {
        let cache = SwellSpectrumCalibrationCache()
        let params = try OceanProbeParameters(OceanEnvironmentScene.authoredSimulation)
        #expect(cache.readyValue(for: params) == nil)
        async let first = cache.value(for: params)
        async let second = cache.value(for: params)
        for v in await [first, second] {
            #expect(abs(v.peakWaveNumber - 0.05235988) < 1e-7 && abs(v.discreteVariance - 0.01) < 1e-7)
        }
        #expect(abs(try #require(cache.readyValue(for: params)).energyScale - 0.010000065) < 1e-7)

        var comp = OceanEnvironmentScene.authoredSimulation
        comp.windSpeed = 20; comp.foamAmount = 0.5; comp.amplitude = 2; comp.iblIntensityExponent = -2
        #expect(abs(try #require(cache.readyValue(for: try OceanProbeParameters(comp))).energyScale - 0.010000065) < 1e-7)

        var off = FoamEvidenceSchedule(environment: [:]); off.parametersDidChange(after: 240)
        #expect((1...500).filter { off.take(frame: $0) } == [])
        var on = FoamEvidenceSchedule(environment: ["ENCHRON_OCEAN_FOAM_DIAGNOSTICS": "1"]); on.parametersDidChange(after: 240)
        #expect((1...500).filter { on.take(frame: $0) } == [1, 120, 240, 360] && !on.take(frame: 120))
    }

    @Test("all swell and grid inputs invalidate calibration", arguments: ["wavelength", "height", "bandwidth", "spread", "direction", "depth", "lengthScales", "resolution"])
    func changedInputs(input: String) async throws {
        let cache = SwellSpectrumCalibrationCache()
        var comp = OceanEnvironmentScene.authoredSimulation
        _ = await cache.value(for: try OceanProbeParameters(comp))
        var resolution = 512
        switch input {
        case "wavelength": comp.swellWavelength = 100
        case "height": comp.swellHeight = 0.8
        case "bandwidth": comp.swellBandwidth = 0.3
        case "spread": comp.swellSpread = 30
        case "direction": comp.swellDirectionDegrees = 90
        case "depth": comp.waterDepth = 20
        case "lengthScales": comp.lengthScale0 = 800
        case "resolution": resolution = 256
        default: Issue.record("Unknown calibration input"); return
        }
        let params = try OceanProbeParameters(comp, resolution: resolution)
        #expect(cache.readyValue(for: params) == nil)
        let cal = await cache.value(for: params)
        #expect(abs(cal.discreteVariance - (input == "height" ? 0.04 : 0.01)) < 1e-7)
        #expect(abs(cal.peakWaveNumber - (input == "wavelength" ? 0.06283185 : 0.05235988)) < 1e-7)
    }
}
