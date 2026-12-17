import Foundation

enum VocabRating: String, Codable, CaseIterable {
    case again, hard, good, easy
}

struct VocabSRS: Codable, Equatable {
    var ease = 2.5
    var intervalDays = 0
    var due: Date
    var reps = 0
    var lapses = 0

    func rated(_ rating: VocabRating, at now: Date, calendar: Calendar) -> Self {
        var next = self
        if rating == .again {
            next.ease = max(1.3, ease - 0.2)
            next.intervalDays = 0
            next.due = now.addingTimeInterval(600)
            next.reps = 0
            next.lapses += 1
            return next
        }
        let old = Double(intervalDays)
        let good = reps == 0 ? 1 : reps == 1 ? 6 : max(1, (old * ease).rounded())
        let days: Double
        switch rating {
        case .hard:
            days = min(good, max(1, (old * 1.2).rounded()))
            next.ease = max(1.3, ease - 0.15)
        case .easy:
            days = reps == 0 ? 4 : max(good, (old * ease * 1.3).rounded())
            next.ease += 0.15
        case .good, .again:
            days = good
        }
        next.reps += 1
        next.intervalDays = Int(min(days, Double(Int32.max)))
        next.due = calendar.date(byAdding: .day, value: next.intervalDays, to: now) ?? .distantFuture
        return next
    }
}
