import Foundation

extension CalibrationEditor {
    static func fits(_ columns: Int, _ rows: Int) -> Bool { columns >= 56 && rows >= 14 }

    @inline(never) func lines(columns: Int, rows height: Int) -> [String] {
        guard Self.fits(columns, height) else {
            return ["Resize to 56 x 14", "Q cancels"].prefix(max(0, height)).map { String($0.prefix(max(0, columns - 1))) }
        }
        let width = min(columns - 4, maxScreenWidth)
        let cell = min(9, (width - 20) / 5)
        let label = width - 5 * cell
        let rule = "  \u{1B}[2m\(fill(dashes, width))\u{1B}[0m"
        let points = Self.points
        let point = points[column]
        let selected = sheet.rows[row]
        let (value, bounds) = selection
        let valueText = number(value)
        let compact = width < 66
        let title = "LumaBridge  /  Desk calibration"
        let mode = live ? "LIVE · \(point)" : "Preview off"
        let edited = dirty ? "  *" : ""
        let count = sheet.rows.count
        let visible = min(count, height - 12)
        var lines: [String] = []
        lines.reserveCapacity(visible + 12)
        let titleGap = blanks(width - title.utf8.count - edited.utf8.count - mode.count)
        let modeStyle = live ? "\u{1B}[1;7m" : "\u{1B}[2m"
        lines.append("  \u{1B}[1m\(title)\(edited)\u{1B}[0m\(titleGap)\(modeStyle)\(mode)\u{1B}[0m")
        lines.append(live ? "  Match the gray cards by eye, not the numbers."
                     : "  Space previews \(point) on all displays with gray cards.")
        let first = min(max(1, row - visible + 2), count - visible + 1)
        let heading = count > visible ? "Display \(row + 1)/\(count)" : "Display   Shared →"
        var header = "  "
        header.reserveCapacity(width + 56)
        header += heading
        header += blanks(label - heading.count)
        for index in 0...4 {
            header += index == column ? "\u{1B}[1;36m" : "\u{1B}[2m"
            appendPadded(points[index], to: &header, width: cell)
            header += "\u{1B}[0m"
        }
        lines.append("  ")
        lines.append(header)
        lines.append(rule)
        for slot in 0..<visible {
            let index = slot == 0 ? 0 : first + slot - 1
            let item = sheet.rows[index]
            let values = values(in: index)
            let isSelected = index == row
            let id = String(item.id)
            let suffix = (item.main ? " Main" : "") + (changed(index) ? " *" : "  ")
            var line = isSelected ? "  \u{1B}[1m› " : "    "
            line.reserveCapacity(width + 32)
            line += id
            line += " "
            appendDisplayName(item.name, to: &line, width: label - id.utf8.count - 3 - suffix.utf8.count)
            line += suffix
            if isSelected { line += "\u{1B}[0m" }
            for i in 0...4 {
                if i == column { line += isSelected ? "\u{1B}[1;7m" : "\u{1B}[1;36m" }
                appendPadded(i == column && isSelected ? valueText : number(values[i]), to: &line, width: cell)
                if i == column { line += "\u{1B}[0m" }
            }
            lines.append(line)
        }
        let labelText = (compact ? "#" : "Display ") + "\(selected.id) · \(selected.backend.displayLabel)"
        let detail = "\(point) shared → \(valueText)%"
        lines.append(rule)
        let detailGap = blanks(width - labelText.count - detail.count)
        lines.append("  \(labelText)\(detailGap)\u{1B}[1m\(detail)\u{1B}[0m")
        let filled = Int((Double(width) * abs(value) / 100).rounded())
        let bar = blanks(filled)
        let rest = fill(dashes, width - filled)
        lines.append(value < 0 ? "  \u{1B}[2m\(rest)\u{1B}[0m\u{1B}[7;35m\(bar)\u{1B}[0m"
                     : "  \u{1B}[7;36m\(bar)\u{1B}[0m\u{1B}[2m\(rest)\u{1B}[0m")
        if !notice.isEmpty {
            lines.append("  \u{1B}[1m\(notice)\u{1B}[0m")
        } else if value < 0 {
            lines.append("  Below hardware minimum · software dimming")
        } else if column == 0 && selected.minimum < 0 {
            lines.append("  Below 0% adds software dimming, down to −85%.")
        } else {
            lines.append("  \u{1B}[2mOutput range: \(number(bounds.lowerBound)) to \(number(bounds.upperBound))%\u{1B}[0m")
        }
        let gap = compact ? "  " : "    "
        lines.append("  ")
        lines.append("  ↑↓ Display\(gap)←→ Point\(gap)−/+ 1%\(gap)[ ] 5%")
        lines.append("  \(live ? "Space Pause" : "Space Live")\(gap)R Undo row\(gap)S Save+apply\(gap)Q Cancel")
        return lines
    }

    private static let points = ["0%", "25%", "50%", "75%", "100%"]
}

private let maxScreenWidth = 80
private let spaces = String(repeating: " ", count: maxScreenWidth)
private let dashes = String(repeating: "-", count: maxScreenWidth)

private func fill(_ ascii: String, _ count: Int) -> Substring {
    ascii[..<ascii.utf8.index(ascii.startIndex, offsetBy: max(0, count))]
}

private func blanks(_ count: Int) -> Substring { fill(spaces, count) }

private func appendPadded(_ text: String, to line: inout String, width: Int) {
    line += blanks(width - text.utf8.count - 1)
    line += text
    line += " "
}
// Monitor names are untrusted terminal input. Reject escapes and direction controls.
private func appendDisplayName(_ name: String, to line: inout String, width: Int) {
    var space = width
    for scalar in name.unicodeScalars {
        let cells = wcwidth(wchar_t(scalar.value))
        guard cells > 0 else { continue }
        guard cells <= space else { break }
        line.unicodeScalars.append(scalar)
        space -= Int(cells)
    }
    line += blanks(space)
}
