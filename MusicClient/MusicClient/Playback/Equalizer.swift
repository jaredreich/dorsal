import AVFoundation
import Foundation
import Observation

@MainActor
@Observable
final class Equalizer {
    var isEnabled: Bool {
        didSet {
            settings.isEqualizerEnabled = isEnabled
            applyGains()
        }
    }
    private(set) var selectedPreset: EqualizerPreset
    private(set) var gains: [Float]

    @ObservationIgnored let node: AVAudioUnitEQ

    @ObservationIgnored private let settings: AppSettings

    static let bandCount = EqualizerPreset.bandFrequencies.count

    init(settings: AppSettings) {
        self.settings = settings
        node = Self.makeNode()

        // Set preset and gains before isEnabled; its didSet reads them under @Observable.
        if let presetID = settings.equalizerPresetID,
           let preset = EqualizerPreset.allPresets.first(where: { $0.id == presetID }) {
            selectedPreset = preset
            if preset == .custom, let saved = settings.customEqualizerGains, saved.count == Self.bandCount {
                gains = saved
            } else {
                gains = preset.gains
            }
        } else {
            selectedPreset = .custom
            gains = EqualizerPreset.custom.gains
        }
        isEnabled = settings.isEqualizerEnabled
        applyGains()
    }

    func setGain(band: Int, gain: Float) {
        guard gains.indices.contains(band) else { return }
        gains[band] = gain
        saveCustomGains()
        if isEnabled, node.bands.indices.contains(band) {
            node.bands[band].gain = gain
        }
    }

    func applyPreset(_ preset: EqualizerPreset) {
        selectedPreset = preset
        settings.equalizerPresetID = preset.id
        if preset == .custom {
            if let saved = settings.customEqualizerGains, saved.count == Self.bandCount {
                gains = saved
            }
        } else {
            gains = preset.gains
        }
        applyGains()
    }

    func resetCustom() {
        gains = EqualizerPreset.custom.gains
        applyGains()
        saveCustomGains()
    }

    private func saveCustomGains() {
        guard selectedPreset == .custom else { return }
        settings.customEqualizerGains = gains
    }

    private func applyGains() {
        for (index, band) in node.bands.enumerated() where gains.indices.contains(index) {
            band.gain = isEnabled ? gains[index] : 0
        }
    }

    private static func makeNode() -> AVAudioUnitEQ {
        let node = AVAudioUnitEQ(numberOfBands: EqualizerPreset.bandFrequencies.count)
        for (index, frequency) in EqualizerPreset.bandFrequencies.enumerated() where index < node.bands.count {
            let band = node.bands[index]
            band.filterType = .parametric
            band.frequency = frequency
            band.bandwidth = 1.0
            band.bypass = false
        }
        return node
    }
}
