import SwiftUI

/// A four-part IPv4 editor for watches without a keyboard.
struct AddressEntry: View {
    let current: String
    let submit: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var parts: [String]
    @State private var selected = 3
    @State private var replace = true
    @State private var outOfRange = false
    private let mint = Color(red: 0.33, green: 1, blue: 0.8)

    init(current: String, submit: @escaping (String) -> Void) {
        self.current = current
        self.submit = submit
        let octets = current.components(separatedBy: ".")
        _parts = State(initialValue: Self.address(octets) == nil ? ["192", "168", "1", ""] : octets)
    }

    private static func address(_ parts: [String]) -> String? {
        guard parts.count == 4 else { return nil }
        let bytes = parts.compactMap { UInt8($0) }
        guard bytes.count == 4, bytes.map({ String($0) }) == parts else { return nil }
        guard bytes[0] == 10 ||
            (bytes[0] == 192 && bytes[1] == 168) ||
            (bytes[0] == 172 && (16...31).contains(bytes[1])) ||
            (bytes[0] == 169 && bytes[1] == 254) else { return nil }
        return parts.joined(separator: ".")
    }

    private func select(_ index: Int) {
        selected = index
        replace = true
        outOfRange = false
    }

    private func enter(_ key: String) {
        if key == "→" {
            select((selected + 1) % 4)
        } else if key == "⌫" {
            if parts[selected].isEmpty && selected > 0 { select(selected - 1) }
            parts[selected] = String(parts[selected].dropLast())
            replace = false
            outOfRange = false
        } else {
            let old = parts[selected]
            let value = (replace || old == "0" ? "" : old) + key
            guard UInt8(value) != nil else { outOfRange = true; return }
            parts[selected] = value
            replace = false
            outOfRange = false
            if value.count == 3 && selected < 3 { select(selected + 1) }
        }
    }

    var body: some View {
        let host = Self.address(parts)
        VStack(spacing: 3) {
            Text(outOfRange ? "每段为 0–255" :
                    host == nil && !parts.contains("") ? "仅限局域网地址" : "iPhone 的 Wi-Fi 地址")
                .font(.system(size: 11)).lineLimit(1).minimumScaleFactor(0.75)
                .foregroundStyle(outOfRange || (host == nil && !parts.contains("")) ? Color.orange : .secondary)
            HStack(spacing: 1) {
                ForEach(0..<4, id: \.self) { index in
                    if index > 0 { Text(".") }
                    Button { select(index) } label: {
                        Text(parts[index].isEmpty ? "_" : parts[index])
                            .font(.system(size: 14, weight: .medium, design: .monospaced))
                            .minimumScaleFactor(0.75)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .foregroundStyle(selected == index ? .black : .white)
                            .background(selected == index ? mint : .white.opacity(0.11),
                                        in: RoundedRectangle(cornerRadius: 6))
                    }.accessibilityLabel("第\\(index+1)段，\\(parts[index])")
                }
            }
            ForEach([["1","2","3","⌫"],["4","5","6","→"],["7","8","9","0"]], id: \.self) { row in
                HStack(spacing: 3) {
                    ForEach(row, id: \.self) { key in
                        Button { enter(key) } label: {
                            Text(key).font(.system(size: 17, weight: .medium))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 7))
                        }.accessibilityLabel(key == "⌫" ? "删除" : key == "→" ? "下一段" : key)
                    }
                }
            }
            HStack(spacing: 5) {
                Button { dismiss() } label: {
                    Text("取消").frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.white.opacity(0.15), in: Capsule())
                }
                Button {
                    guard let host, !outOfRange else { return }
                    submit(host)
                    dismiss()
                } label: {
                    Text("连接").foregroundStyle(.black)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(mint, in: Capsule())
                }.disabled(host == nil || outOfRange).opacity(host == nil || outOfRange ? 0.38 : 1)
            }.font(.system(size: 13, weight: .semibold))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 1)
    }
}
