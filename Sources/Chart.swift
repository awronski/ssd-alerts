import SwiftUI

struct WriteChart: View {
    let period: Period
    let buckets: [Bucket]
    let alert: Bool
    @State private var hovered: Int?

    private var scale: Double {
        let peak = gigabytes(buckets.map(\.bytes).max() ?? 0)
        if peak == 0 { return 1 }
        let unit = pow(10.0, floor(log10(peak)))
        return ceil(peak / unit * 2) * unit / 2
    }

    private func quantity(_ gb: Double) -> String {
        if gb == 0 { return "0" }
        if gb < 0.001 { return "\(formatGB(gb * 1_000_000)) KB" }
        if gb < 1 { return "\(formatGB(gb * 1000)) MB" }
        return "\(formatGB(gb)) GB"
    }

    private func stamp(_ seconds: Int, detail: Bool = false) -> String {
        let date = Date(timeIntervalSince1970: Double(seconds))
        if period == .week {
            return detail ? date.formatted(.dateTime.weekday().hour().minute()) : date.formatted(.dateTime.weekday())
        }
        return date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
    }

    private func label(_ bin: Bucket) -> String {
        let range = stamp(bin.start, detail: true) + "–" + stamp(bin.end, detail: true)
        return range + " · " + (bin.known ? quantity(gigabytes(bin.bytes)) : "Incomplete")
    }

    var body: some View {
        let maxGB = scale
        let shade: Color = alert ? .orange : .blue
        VStack(spacing: 5) {
            HStack(alignment: .top, spacing: 6) {
                VStack(spacing: 6) {
                    GeometryReader { geo in
                        let w = geo.size.width
                        let h = geo.size.height
                        let step = w / CGFloat(max(buckets.count, 1))
                        let width = step * (period == .hour ? 0.72 : 0.76)
                        ZStack(alignment: .bottomLeading) {
                            ForEach(0..<3, id: \.self) { i in
                                Rectangle().fill(.secondary.opacity(0.22))
                                    .frame(width: w, height: 0.6).offset(y: -h * CGFloat(i) / 2)
                            }
                            ForEach(buckets) { bin in
                                let height = CGFloat(gigabytes(bin.bytes) / maxGB) * h
                                let selected = hovered == bin.id
                                let color = bin.known ? shade : Color.secondary.opacity(0.3)
                                UnevenRoundedRectangle(topLeadingRadius: min(4, width / 4),
                                                       topTrailingRadius: min(4, width / 4))
                                    .fill(color.gradient)
                                    .frame(width: width, height: bin.known ? (height > 0 ? max(height, 1.5) : 0) : 1.5)
                                    .opacity(hovered == nil || selected ? 1 : 0.55)
                                    .offset(x: step * (CGFloat(bin.id) + 0.5) - width / 2)
                                    .accessibilityLabel(label(bin))
                            }
                        }
                        .frame(width: w, height: h, alignment: .bottomLeading)
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let point): hovered = min(buckets.count - 1, max(0, Int(point.x / step)))
                            case .ended: hovered = nil
                            }
                        }
                    }.frame(height: 98)

                    HStack(spacing: 0) {
                        if period == .week {
                            ForEach(buckets) { bin in
                                Text(stamp(bin.end)).frame(maxWidth: .infinity)
                            }
                        } else if let first = buckets.first {
                            ForEach(0..<5, id: \.self) { index in
                                if index != 0 { Spacer(minLength: 0) }
                                Text(index == 4 ? "Now" : stamp(first.start + period.rawValue * index / 4))
                            }
                        }
                    }
                    .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text(quantity(maxGB))
                    Spacer()
                    Text(quantity(maxGB / 2))
                    Spacer()
                    Text("0")
                }
                .frame(width: 59, height: 110, alignment: .leading)
                .offset(y: -6)
                .foregroundStyle(.secondary)
                .minimumScaleFactor(0.75)
            }
            .font(.system(size: 11).monospacedDigit())
            .lineLimit(1)

            Group {
                if let hovered, buckets.indices.contains(hovered) {
                    Text(label(buckets[hovered])).foregroundStyle(.primary)
                } else {
                    Text(period == .hour ? "Per minute" : (period == .day ? "Per hour" : "Per 24 hours"))
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption.monospacedDigit())
            .frame(height: 15)
        }
    }
}
