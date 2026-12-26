import SwiftUI

private enum StatsStyle {
    static let purple = Color(red: 0.44, green: 0.39, blue: 1)
    static let heart = Color(red: 1, green: 0.4, blue: 0.63)
    static let muted = Color.white.opacity(0.65)
    static let background = LinearGradient(colors: [
        Color(red: 0.26, green: 0.18, blue: 0.22),
        Color(red: 0.24, green: 0.21, blue: 0.32),
        Color(red: 0.15, green: 0.17, blue: 0.26)
    ], startPoint: .topLeading, endPoint: .bottomTrailing)
}

private extension View {
    func statsCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        return self.frame(maxWidth: .infinity, alignment: .leading)
            .background(.black.opacity(0.39), in: shape)
            .overlay(shape.strokeBorder(.white.opacity(0.16), lineWidth: 0.8))
    }
}

struct ViewingPreview: View {
    @Environment(BeachSession.self) private var session
    @State private var seconds: Double?
    @State private var marks = 0
    @State private var films = 0

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "chart.bar.xaxis")
                .font(.title3.weight(.semibold)).foregroundStyle(.white)
                .frame(width: 40, height: 40).background(StatsStyle.purple.gradient, in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text("观影统计").font(.headline).foregroundStyle(.primary)
                if let seconds {
                    Text("今日 \(ViewingReport.duration(seconds)) · \(films) 部")
                        .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            Spacer(minLength: 2)
            if marks > 0 {
                Label("\(marks)", systemImage: "heart.fill").labelStyle(.titleAndIcon)
                    .font(.subheadline.weight(.semibold)).foregroundStyle(StatsStyle.heart)
                    .accessibilityLabel("今天记录 \(marks) 次")
            }
        }
        .padding(.vertical, 5)
        .task(id: session.viewingRevision) {
            guard let day = try? await session.viewing.daySummary(on: .now), !Task.isCancelled else { return }
            films = day.films
            seconds = day.seconds
            marks = day.marks
        }
    }
}

struct ViewingStatistics: View {
    @Environment(BeachSession.self) private var session
    @State private var selected = Calendar.current.startOfDay(for: .now)
    @State private var snapshot: ViewingSnapshot?
    @State private var report: ViewingReport?
    @State private var failure: String?
    @State private var calendarOpen = false
    @State private var modulesOpen = false
    @State private var expanded = false
    @AppStorage("beach.statistics.heat") private var heat = true
    @AppStorage("beach.statistics.collections") private var collections = true
    @AppStorage("beach.statistics.month") private var month = true
    @AppStorage("beach.statistics.genres") private var genres = true
    @AppStorage("beach.statistics.trends") private var trends = true

    private func load() async {
        do {
            let value = try await session.viewing.snapshot()
            try Task.checkCancellation()
            snapshot = value
            report = ViewingReport(snapshot: value, selected: selected)
            failure = nil
        } catch {
            if !Task.isCancelled { failure = "未能读取本机观影统计" }
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    if let failure {
                        RetryStrip(message: failure, retry: load)
                    }
                    if let report {
                        weekRail(report).id("dates")
                        dayDetail(report)
                        ViewingPages(report: report)
                        if heat {
                            ViewingHeatmap(report: report) { date in
                                selected = date
                                withAnimation { proxy.scrollTo("dates", anchor: .top) }
                            }
                        }
                        if collections { ViewingCollections() }
                        if month {
                            ViewingMonth(report: report) { day in
                                selected = day
                                withAnimation { proxy.scrollTo("dates", anchor: .top) }
                            }
                        }
                        if genres { ViewingGenres(report: report) }
                        if trends && !report.genres.isEmpty {
                            ViewingTrends(report: report)
                        }
                        Button("管理模块", systemImage: "slider.horizontal.3") { modulesOpen = true }
                            .buttonStyle(.bordered).buttonBorderShape(.capsule)
                            .frame(maxWidth: .infinity)
                    } else if failure == nil {
                        ProgressView().tint(.white).frame(maxWidth: .infinity, minHeight: 160)
                    }
                }.padding(.horizontal, 16).padding(.vertical, 14)
            }
            .refreshable { await load() }
        }
        .foregroundStyle(.white)
        .tint(.white)
        .background(StatsStyle.background.ignoresSafeArea())
        .navigationTitle("观影统计").navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("编辑") { modulesOpen = true }
            }
        }
        .task(id: session.viewingRevision) { await load() }
        .onChange(of: selected) { _, newValue in
            expanded = false
            if let snapshot { report = ViewingReport(snapshot: snapshot, selected: newValue) }
        }
        .sheet(isPresented: $calendarOpen) {
            NavigationStack {
                DatePicker("选择日期", selection: $selected, in: ...Date.now, displayedComponents: .date)
                    .datePickerStyle(.graphical).padding().navigationTitle("观影日历")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("今天") { selected = Calendar.current.startOfDay(for: .now); calendarOpen = false }
                        }
                        ToolbarItem(placement: .confirmationAction) { Button("完成") { calendarOpen = false } }
                    }
            }.presentationDetents([.medium, .large]).tint(Color.beachAccent)
        }
        .sheet(isPresented: $modulesOpen) { moduleList }
    }

    private var moduleList: some View {
        NavigationStack {
            Form {
                Toggle("历史观看", isOn: $heat)
                Toggle("个人片库", isOn: $collections)
                Toggle("月度观看与排行", isOn: $month)
                Toggle("类型分布", isOn: $genres)
                Toggle("类型趋势", isOn: $trends)
            }
            .navigationTitle("管理模块").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { modulesOpen = false } }
        }.presentationDetents([.medium, .large]).tint(Color.beachAccent)
    }

    private func weekRail(_ value: ViewingReport) -> some View {
        HStack(spacing: 3) {
            ForEach(value.weekDates, id: \.self) { date in
                let active = date == value.selected
                Button {
                    selected = date
                } label: {
                    VStack(spacing: 4) {
                        Text("\(Calendar.current.component(.day, from: date))")
                            .font(.headline.monospacedDigit())
                        Text(date.formatted(.dateTime.weekday(.abbreviated).locale(Locale(identifier: "zh_CN"))))
                            .font(.caption).foregroundStyle(active ? StatsStyle.heart : .white)
                    }
                    .lineLimit(1).minimumScaleFactor(0.65)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(active ? Color.black.opacity(0.42) : .clear, in: RoundedRectangle(cornerRadius: 12))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(date > Date.now)
                .accessibilityLabel(date.formatted(date: .complete, time: .omitted))
                .accessibilityAddTraits(active ? .isSelected : [])
            }
            Button("观影日历", systemImage: "calendar") { calendarOpen = true }
                .labelStyle(.iconOnly).font(.title2.weight(.medium)).frame(width: 40, height: 50)
        }
    }

    @ViewBuilder private func dayDetail(_ value: ViewingReport) -> some View {
        let ranked = value.today.ranked
        if ranked.isEmpty && value.dayMarks.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "tv").font(.title).foregroundStyle(StatsStyle.muted)
                Text("当天没有观影记录").font(.subheadline.weight(.semibold))
                if let latest = value.days.last(where: { $0.seconds > 0 || $0.marks > 0 }) {
                    Button("查看最近观看") { selected = latest.id }.font(.footnote).foregroundStyle(StatsStyle.muted)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 118)
            .background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 24))
        } else {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(ranked.prefix(expanded ? ranked.count : 3))) { film in
                    NavigationLink {
                        ViewingFilmDetail(id: film.id)
                    } label: {
                        HStack {
                            Image(systemName: "film").foregroundStyle(StatsStyle.muted)
                            Text(film.title).lineLimit(1)
                            Spacer(minLength: 5)
                            Text(ViewingReport.duration(film.seconds)).font(.caption.monospacedDigit())
                            Image(systemName: "chevron.right").font(.caption2)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                if ranked.count > 3 {
                    Button(expanded ? "收起" : "全部 \(ranked.count) 部") { expanded.toggle() }
                        .font(.footnote).foregroundStyle(StatsStyle.muted)
                }
                if !value.dayMarks.isEmpty {
                    NavigationLink {
                        ViewingMarksList(marks: value.dayMarks)
                    } label: {
                        Label("当天记录 \(value.dayMarks.count) 次", systemImage: "heart.fill")
                            .foregroundStyle(StatsStyle.heart)
                    }
                }
            }.font(.subheadline).padding(18).statsCard()
        }
        if let snapshot, value.markCount > 0 {
            NavigationLink {
                ViewingMarksList(marks: snapshot.marks)
            } label: {
                HStack {
                    Image(systemName: "heart.fill").foregroundStyle(StatsStyle.heart)
                    Text("全部爱心记录").font(.headline)
                    Spacer()
                    Text("\(value.markCount)").monospacedDigit()
                    Image(systemName: "chevron.right").font(.caption)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
    }
}

private struct ViewingPages: View {
    let report: ViewingReport
    @State private var selection = 0
    @ScaledMetric private var height: CGFloat = 178

    var body: some View {
        VStack(spacing: 10) {
            TabView(selection: $selection) {
                page(report.today, label: Calendar.current.isDateInToday(report.selected) ? "今天" : "当天",
                     axis: ["00:00", "12:00", "24:00"]).tag(0)
                page(report.week, label: "一周观看",
                     axis: report.weekDates.map { $0.formatted(.dateTime.weekday(.narrow).locale(Locale(identifier: "zh_CN"))) }).tag(1)
                page(report.month, label: "月度观看", axis: ["1", "15", "\(report.month.bins.count)"]).tag(2)
            }.tabViewStyle(.page(indexDisplayMode: .never)).frame(height: height)
            HStack(spacing: 7) {
                ForEach(0..<3, id: \.self) { index in
                    Button { withAnimation { selection = index } } label: {
                        Circle().fill(.white.opacity(index == selection ? 1 : 0.24)).frame(width: 8, height: 8)
                            .padding(.vertical, 5).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel(["按天", "按周", "按月"][index])
                }
            }
        }
    }

    private func page(_ data: ViewingReport.Period, label: String, axis: [String]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(label)
                Spacer()
                Text(report.selected.formatted(.dateTime.year().month().day().locale(Locale(identifier: "zh_CN"))))
            }.font(.subheadline)
            Spacer(minLength: 2)
            HStack(alignment: .bottom, spacing: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(ViewingReport.duration(data.seconds)).font(.title2.bold())
                    Text("\(data.films.count) 部电影").font(.headline)
                    Label("\(data.marks) 次", systemImage: "heart.fill")
                        .font(.headline).foregroundStyle(StatsStyle.heart)
                }
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.67)
                VStack {
                    ViewingBars(bins: data.bins)
                    HStack(spacing: 0) {
                        ForEach(axis.indices, id: \.self) { i in
                            if i > 0 { Spacer(minLength: 0) }
                            Text(axis[i])
                        }
                    }.font(.caption2).foregroundStyle(StatsStyle.muted)
                }.frame(maxWidth: .infinity)
            }
        }.padding(19).statsCard()
    }
}

private struct ViewingBars: View {
    let bins: [Double]
    var highlight: Int? = nil
    var onSelect: ((Int) -> Void)? = nil

    var body: some View {
        GeometryReader { box in
            let peak = max(1, bins.max() ?? 1)
            let width = box.size.width / CGFloat(max(1, bins.count))
            let barWidth = min(width * 0.72, 14)
            HStack(alignment: .bottom, spacing: 0) {
                ForEach(bins.indices, id: \.self) { index in
                    let amount = bins[index]
                    let barHeight = max(barWidth, box.size.height * CGFloat(amount / peak))
                    Capsule()
                        .fill(amount > 0 ? StatsStyle.purple : Color.white.opacity(0.18))
                        .frame(width: barWidth, height: barHeight)
                        .overlay(Capsule().strokeBorder(.white, lineWidth: highlight == index ? 1 : 0))
                        .frame(width: width, height: box.size.height, alignment: .bottom)
                        .contentShape(Rectangle())
                        .onTapGesture { onSelect?(index) }
                        .accessibilityLabel(ViewingReport.duration(amount))
                }
            }
        }
    }
}

private struct ViewingHeatmap: View {
    let report: ViewingReport
    let select: (Date) -> Void
    private var peak: Double { max(1, report.days.map(\.seconds).max() ?? 0) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("历史观看").font(.subheadline)
                Spacer()
                if let first = report.days.first, let last = report.days.last {
                    Text(first.id.formatted(.dateTime.month(.twoDigits).day()) + " – " +
                         last.id.formatted(.dateTime.month(.twoDigits).day()))
                        .font(.caption).foregroundStyle(StatsStyle.muted)
                }
            }
            let maxTime = peak
            LazyVGrid(columns: .init(repeating: GridItem(.flexible(), spacing: 3), count: 14), spacing: 3) {
                ForEach(report.days) { day in
                    let intensity = day.seconds == 0 ? 0 : 0.26 + 0.74 * sqrt(day.seconds / maxTime)
                    Button { select(day.id) } label: {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(.white.opacity(0.09))
                            .overlay(RoundedRectangle(cornerRadius: 4).fill(StatsStyle.purple.opacity(intensity)))
                            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.white, lineWidth: day.id == report.selected ? 1.4 : 0))
                            .overlay {
                                if day.marks > 0 {
                                    Image(systemName: "heart.fill").font(.system(size: 8)).foregroundStyle(StatsStyle.heart)
                                }
                            }
                            .aspectRatio(1, contentMode: .fit)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(day.id.formatted(date: .abbreviated, time: .omitted))，\(ViewingReport.duration(day.seconds))，爱心 \(day.marks) 次")
                }
            }
        }.padding(18).statsCard()
    }
}

private struct ViewingMonth: View {
    let report: ViewingReport
    let select: (Date) -> Void

    var body: some View {
        let month = Calendar.current.component(.month, from: report.selected)
        let day = Calendar.current.component(.day, from: report.selected)
        let change = report.month.seconds - report.previousMonth
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text("月度观看")
                Spacer()
                Text("\(month) 月")
            }.font(.subheadline)
            HStack(alignment: .firstTextBaseline) {
                Text(ViewingReport.duration(report.month.seconds)).font(.title.bold())
                if abs(change) >= 1 {
                    Text((change > 0 ? "↑ " : "↓ ") + ViewingReport.duration(abs(change)))
                        .font(.callout).foregroundStyle(change > 0 ? .green : StatsStyle.heart)
                }
            }.lineLimit(1).minimumScaleFactor(0.64).monospacedDigit()
            HStack(spacing: 6) {
                Circle().fill(StatsStyle.purple).frame(width: 11, height: 11)
                Text("\(report.month.films.count) 部电影")
                Spacer()
                Label("\(report.month.marks) 次", systemImage: "heart.fill").foregroundStyle(StatsStyle.heart)
            }.font(.caption)
            VStack(spacing: 6) {
                ViewingBars(bins: report.month.bins, highlight: day - 1) { index in
                    if let date = Calendar.current.date(byAdding: .day, value: index, to: report.monthStart),
                       date <= Date.now { select(date) }
                }.frame(height: 90)
                HStack {
                    Text("\(month)/1")
                    Spacer()
                    Text("\(month)/15")
                    Spacer()
                    Text("\(month)/\(report.month.bins.count)")
                }.font(.caption2).foregroundStyle(StatsStyle.muted)
            }
            let top = Array(report.month.ranked.prefix(3))
            Text("观影时长 TOP 3").font(.subheadline).padding(.top, 6)
            if top.isEmpty {
                Text("当月暂无观影记录").foregroundStyle(StatsStyle.muted).font(.subheadline)
            }
            ForEach(top) { film in
                NavigationLink {
                    ViewingFilmDetail(id: film.id)
                } label: {
                    HStack(spacing: 10) {
                        Text(film.title).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        GeometryReader { box in
                            let ratio = film.seconds / max(1, top.first?.seconds ?? 1)
                            Capsule().fill(StatsStyle.purple).frame(width: max(5, box.size.width * CGFloat(ratio)))
                        }.frame(height: 11).frame(maxWidth: .infinity)
                        Text(ViewingReport.duration(film.seconds, compact: true)).monospacedDigit()
                            .frame(minWidth: 44, alignment: .trailing)
                    }.font(.subheadline).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }.padding(19).statsCard()
    }
}

private struct ViewingGenres: View {
    let report: ViewingReport
    private var values: [(name: String, ratio: Double)] {
        guard report.total > 0 else { return [] }
        var result = report.genres.prefix(3).map { (name: $0.id, ratio: $0.seconds / report.total) }
        if report.genres.count > 3 { result.append(("其他", max(0, 1 - result.reduce(0) { $0 + $1.ratio }))) }
        return result
    }

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                Text("类型分布").font(.subheadline)
                Spacer(minLength: 18)
                Text(ViewingReport.duration(report.total, compact: true)).font(.largeTitle.bold())
                    .lineLimit(1).minimumScaleFactor(0.62)
                Text("累计 \(report.filmCount) 部电影").font(.caption).foregroundStyle(StatsStyle.muted)
            }.frame(maxWidth: .infinity, alignment: .leading)
            let groups = values
            if let first = groups.first {
                VStack(alignment: .leading, spacing: 9) {
                    Text(first.name).font(.title3.bold()).lineLimit(1)
                    GeometryReader { box in
                        HStack(spacing: 2) {
                            ForEach(groups.indices, id: \.self) { i in
                                let available = max(1, box.size.width - 2 * CGFloat(groups.count - 1))
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(StatsStyle.purple.opacity(1 - Double(i) * 0.24))
                                    .frame(width: available * CGFloat(groups[i].ratio))
                            }
                        }
                    }.frame(height: 10)
                    ForEach(groups.indices, id: \.self) { i in
                        HStack {
                            RoundedRectangle(cornerRadius: 3).fill(StatsStyle.purple.opacity(1 - Double(i) * 0.24))
                                .frame(width: 12, height: 12)
                            Text(groups[i].name).lineLimit(1)
                            Spacer(minLength: 2)
                            Text(groups[i].ratio.formatted(.percent.precision(.fractionLength(0))))
                        }.font(.caption)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("暂无类型数据").font(.caption).foregroundStyle(StatsStyle.muted)
            }
        }.frame(minHeight: 124).padding(18).statsCard()
    }
}

private struct ViewingTrends: View {
    let report: ViewingReport

    var body: some View {
        LazyVGrid(columns: [.init(.flexible()), .init(.flexible())], spacing: 12) {
            ForEach(report.genres.prefix(2)) { item in
                VStack(alignment: .leading, spacing: 6) {
                    Text(item.id).lineLimit(1).font(.headline)
                    Text(ViewingReport.duration(item.months.last ?? 0))
                        .lineLimit(1).minimumScaleFactor(0.7).font(.subheadline)
                    Text("近六个月").font(.caption).foregroundStyle(StatsStyle.muted)
                    GeometryReader { box in
                        let path = chart(item.months, size: box.size)
                        path.stroke(StatsStyle.purple, style: StrokeStyle(lineWidth: 2.5, lineJoin: .round))
                        if let end = path.currentPoint {
                            Circle().fill(.white).overlay(Circle().stroke(StatsStyle.purple, lineWidth: 2))
                                .frame(width: 10, height: 10).position(end)
                        }
                    }.frame(height: 56).padding(.top, 7)
                }.padding(17).statsCard()
            }
        }
    }

    private func chart(_ values: [Double], size: CGSize) -> Path {
        let peak = max(1, values.max() ?? 1)
        let gap = size.width / CGFloat(max(1, values.count - 1))
        return Path { path in
            for index in values.indices {
                let point = CGPoint(x: CGFloat(index) * gap, y: size.height * CGFloat(1 - values[index] / peak))
                if index == 0 { path.move(to: point) }
                else { path.addLine(to: point) }
            }
        }
    }
}

private struct ViewingFilmDetail: View {
    @Environment(BeachSession.self) private var session
    let id: Int
    @State private var film: Film?
    @State private var failed = false

    var body: some View {
        Group {
            if let film { FilmDetail(initial: film) }
            else if failed { ContentUnavailableView("当前媒体库中未找到影片", systemImage: "film") }
            else { ProgressView() }
        }
        .task {
            do { film = try await session.client.item(id: id) }
            catch { failed = true }
        }
    }
}
