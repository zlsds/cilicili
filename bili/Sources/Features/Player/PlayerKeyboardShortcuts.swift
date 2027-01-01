import Foundation

nonisolated enum PlayerPlaybackRateStepper {
    static let supportedRates: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
    static let minRate: Double = 0.5
    static let maxRate: Double = 2.0

    static func stepUp(from currentRate: Double) -> Double {
        supportedRates.first(where: { $0 > currentRate + 0.0001 }) ?? maxRate
    }

    static func stepDown(from currentRate: Double) -> Double {
        supportedRates.last(where: { $0 < currentRate - 0.0001 }) ?? minRate
    }

    static func step(from currentRate: Double, direction: Int) -> Double {
        if direction > 0 { return stepUp(from: currentRate) }
        if direction < 0 { return stepDown(from: currentRate) }
        return min(max(currentRate, minRate), maxRate)
    }
}
