import Foundation

struct ViewingReport {
    struct FilmTime: Identifiable {
        let id: Int
        let title: String
        var seconds: Double = 0
    }

    struct Period {
        var seconds: Double = 0
        var films: [Int: FilmTime] = [:]
        var marks = 0
        var bins: [Double]
        var ranked: [FilmTime] {
            films.values.sorted { $0.seconds == $1.seconds ? $0.id < $1.id : $0.seconds > $1.seconds }
        }

        mutating func add(_ hour: ViewingHour, index: Int) {
            seconds += hour.seconds
            films[hour.filmID, default: FilmTime(id: hour.filmID, title: hour.title)].seconds += hour.seconds
            if bins.indices.contains(index) { bins[index] += hour.seconds }
        }
    }

    struct Day: Identifiable {
        let id: Date
        let seconds: Double
        let marks: Int
    }

    struct Genre: Identifiable {
        let id: String
        let seconds: Double
        let months: [Double]
    }

    let selected: Date
    let weekDates: [Date]
    let monthStart: Date
    let days: [Day]
    let today: Period
    let week: Period
    let month: Period
    let previousMonth: Double
    let total: Double
    let filmCount: Int
    let markCount: Int
    let genres: [Genre]
    let dayMarks: [ViewingMark]

    init(snapshot: ViewingSnapshot, selected: Date, now: Date = .now, calendar: Calendar = .current) {
        let date = calendar.startOfDay(for: selected)
        let weekStart = calendar.dateInterval(of: .weekOfYear, for: date)?.start ?? date
        let monthStart = calendar.dateInterval(of: .month, for: date)?.start ?? date
        let weekDates = (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: weekStart) }
        let monthLength = calendar.range(of: .day, in: .month, for: date)?.count ?? 31
        // Show the last 70 days through the end of the selected month, capped at today.
        let lastDay = min(calendar.startOfDay(for: now),
                          calendar.date(byAdding: .day, value: monthLength - 1, to: monthStart) ?? date)
        let weekMap = Dictionary(uniqueKeysWithValues: weekDates.enumerated().map { ($0.element, $0.offset) })
        let months = (-5...0).compactMap { calendar.date(byAdding: .month, value: $0, to: monthStart) }
        let monthMap = Dictionary(uniqueKeysWithValues: months.enumerated().map { ($0.element, $0.offset) })

        var today = Period(bins: .init(repeating: 0, count: 24))
        var week = Period(bins: .init(repeating: 0, count: weekDates.count))
        var month = Period(bins: .init(repeating: 0, count: monthLength))
        var previousMonth = 0.0
        var total = 0.0
        var films = Set<Int>()
        var byDay: [Date: Double] = [:]
        var byGenre: [String: Double] = [:]
        var trends: [String: [Double]] = [:]
        for hour in snapshot.hours where hour.seconds.isFinite && hour.seconds > 0 {
            let day = calendar.startOfDay(for: hour.date)
            let first = calendar.dateInterval(of: .month, for: day)?.start ?? day
            total += hour.seconds
            films.insert(hour.filmID)
            byDay[day, default: 0] += hour.seconds
            if day == date { today.add(hour, index: calendar.component(.hour, from: hour.date)) }
            if let i = weekMap[day] { week.add(hour, index: i) }
            if first == monthStart { month.add(hour, index: calendar.component(.day, from: day) - 1) }
            if monthMap[first] == 4 { previousMonth += hour.seconds }
            var labels = Set(hour.tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            labels.remove("")
            if labels.isEmpty { labels.insert("未分类") }
            // Allocate watch time once even if the movie has several tags.
            let seconds = hour.seconds / Double(labels.count)
            for label in labels {
                byGenre[label, default: 0] += seconds
                if let i = monthMap[first] {
                    trends[label, default: Array(repeating: 0, count: months.count)][i] += seconds
                }
            }
        }
        var dayMarks: [ViewingMark] = []
        var marksByDay: [Date: Int] = [:]
        for mark in snapshot.marks {
            let day = calendar.startOfDay(for: mark.date)
            marksByDay[day, default: 0] += 1
            if day == date { dayMarks.append(mark) }
            if weekMap[day] != nil { week.marks += 1 }
            if calendar.isDate(day, equalTo: date, toGranularity: .month) { month.marks += 1 }
        }
        today.marks = dayMarks.count
        self.selected = date
        self.weekDates = weekDates
        self.monthStart = monthStart
        self.days = (-69...0).compactMap { offset -> Day? in
            guard let key = calendar.date(byAdding: .day, value: offset, to: lastDay) else { return nil }
            return Day(id: key, seconds: byDay[key, default: 0], marks: marksByDay[key, default: 0])
        }
        self.today = today
        self.week = week
        self.month = month
        self.previousMonth = previousMonth
        self.total = total
        self.filmCount = films.count
        self.markCount = snapshot.marks.count
        self.genres = byGenre.map { name, seconds in
            Genre(id: name, seconds: seconds, months: trends[name] ?? Array(repeating: 0, count: months.count))
        }.sorted { $0.seconds == $1.seconds ? $0.id < $1.id : $0.seconds > $1.seconds }
        self.dayMarks = dayMarks.sorted { $0.date > $1.date }
    }

    static func duration(_ seconds: Double, compact: Bool = false) -> String {
        let space = compact ? "" : " "
        if seconds <= 0 { return compact ? "0h" : "0.0 小时" }
        if seconds < 60 { return "\(max(1, Int(seconds)))\(space)" + (compact ? "s" : "秒") }
        if seconds < 3600 { return "\(Int(seconds / 60))\(space)" + (compact ? "m" : "分钟") }
        return String(format: "%.1f", seconds / 3600) + space + (compact ? "h" : "小时")
    }
}
