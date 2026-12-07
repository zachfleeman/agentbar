import Foundation

/// Drag-to-reorder math (§6.5, upstream elsewhen/Model.js).
enum Drag {
    static let hysteresis = 0.6

    /// Fractional rows passed, by each row's own pitch.
    static func rowsPassed(from: Int, offset: Double, rowPitch: Double, pitches: [Double]) -> Double {
        let step: Double = offset < 0 ? -1 : (offset > 0 ? 1 : 0)
        guard step != 0, rowPitch > 0 else { return 0 }
        var left = abs(offset), passed = 0.0
        var i = from + Int(step)
        while i >= 0 && i < pitches.count {
            let p = pitches[i] > 0 ? pitches[i] : rowPitch
            if left < p { return step * (passed + left / p) }
            left -= p
            passed += 1
            i += Int(step)
        }
        return step * (passed + left / rowPitch)
    }

    static func targetFor(from: Int, offset: Double, rowPitch: Double, heldTarget: Int, count: Int, pitches: [Double]) -> Int {
        let raw = rowsPassed(from: from, offset: offset, rowPitch: rowPitch, pitches: pitches)
        let held = heldTarget < 0 ? 0 : heldTarget - from
        let next = abs(raw - Double(held)) >= hysteresis ? Int(raw.rounded()) : held
        return min(max(from + next, 0), max(0, count - 1))
    }

    static func rowShift(index: Int, from: Int, target: Int, offset: Double, rowPitch: Double) -> Double {
        if index == from { return offset }
        if from < target && from < index && index <= target { return -rowPitch }
        if from > target && target <= index && index < from { return rowPitch }
        return 0
    }

    static func dropOffset(from: Int, target: Int, rowPitch: Double, pitches: [Double]) -> Double {
        guard target != from else { return 0 }
        let step = target > from ? 1 : -1
        var sum = 0.0
        var row = from + step
        while true {
            let p = row >= 0 && row < pitches.count && pitches[row] > 0 ? pitches[row] : rowPitch
            sum += Double(step) * p
            if row == target { break }
            row += step
        }
        return sum
    }
}
