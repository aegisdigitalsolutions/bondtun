import SwiftUI

extension Color {
    static let btAccent = Color(red: 0.16, green: 0.52, blue: 0.98)
    static let btGood = Color(red: 0.20, green: 0.75, blue: 0.40)
    static let btWarn = Color.orange
    static let btBad = Color.red
}

/// Small colored capsule with a word in it ("Active", "Standby"...).
struct Pill: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.18))
            .foregroundColor(color)
            .clipShape(Capsule())
    }
}

enum PathStatus {
    static func label(_ raw: Int32, shared: Bool = false) -> (String, Color) {
        let name = LineStatusName.of(raw, shared: shared)
        switch raw {
        case 1: return (name, .btGood)
        case 3: return (name, .btAccent)
        case 2: return (name, .btWarn)
        case 0: return (name, .secondary)
        default: return (name, .btBad)
        }
    }
}

/// One line on the dashboard: icon, name, status, delay, speeds.
struct LineRow: View {
    let line: LineRate
    let share: Double

    private var icon: String {
        switch line.kind {
        case "wifi": return "wifi"
        case "cellular": return "antenna.radiowaves.left.and.right"
        default: return "point.3.connected.trianglepath.dotted"
        }
    }

    var body: some View {
        let st = PathStatus.label(line.status, shared: line.kind == "shared")
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundColor(.btAccent).frame(width: 22)
                Text(line.name).font(.body.weight(.medium)).lineLimit(1)
                Pill(text: st.0, color: st.1)
                Spacer()
                if line.srttMs > 0 {
                    Text("\(line.srttMs) ms").font(.caption.monospacedDigit()).foregroundColor(.secondary)
                }
            }
            ProgressView(value: min(max(share, 0), 1))
                .tint(.btAccent)
            HStack {
                Label(String(format: "%.1f", line.downMbps), systemImage: "arrow.down")
                Label(String(format: "%.1f", line.upMbps), systemImage: "arrow.up")
                Text("Mb/s").foregroundColor(.secondary)
                Spacer()
                Text(String(format: "%.0f MB ↓  %.0f MB ↑", line.downMB, line.upMB)).foregroundColor(.secondary)
            }
            .font(.caption.monospacedDigit())
        }
        .padding(.vertical, 4)
    }
}

/// Big number with a caption, for the totals strip.
struct Stat: View {
    let title: String
    let value: String
    let unit: String
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundColor(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value).font(.title3.weight(.semibold).monospacedDigit())
                Text(unit).font(.caption2).foregroundColor(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A gray explanation under a setting.
struct Hint: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.footnote).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
