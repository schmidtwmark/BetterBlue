//
//  SeatHeatControl.swift
//  BetterBlue
//
//  Created by Mark Schmidt on 8/25/25.
//

import SwiftUI

struct SeatHeatControl: View {
    @Binding var level: Int
    @Binding var cooling: Bool
    let position: String

    private enum Mode: Hashable {
        case off
        case heat
        case cool
    }

    private var modeBinding: Binding<Mode> {
        Binding(
            get: {
                guard level > 0 else { return .off }
                return cooling ? .cool : .heat
            },
            set: { newMode in
                switch newMode {
                case .off:
                    level = 0
                case .heat:
                    cooling = false
                    if level == 0 { level = 1 }
                case .cool:
                    cooling = true
                    if level == 0 { level = 1 }
                }
            }
        )
    }

    private var levelLabel: String {
        switch level {
        case 1: "Low"
        case 2: "Med"
        case 3: "High"
        default: "Off"
        }
    }

    private var activeColor: Color {
        cooling ? .blue : .orange
    }

    private var iconName: String {
        if level > 0 {
            if cooling {
                return "carseat.\(position).fan"
            } else {
                return "carseat.\(position).and.heat.waves"
            }
        }
        return "carseat.\(position)"
    }

    var body: some View {
        VStack(spacing: 8) {
            Button {
                level = (level + 1) % 4
            } label: {
                HStack(spacing: 16) {
                    Spacer()

                    Image(systemName: iconName)
                        .font(.title)
                        .foregroundColor(level > 0 ? activeColor : .secondary)
                        .frame(width: 24)

                    VStack(spacing: 4) {
                        Text(position.capitalized)
                            .font(.subheadline)
                            .fontWeight(.medium)
                            .foregroundColor(.primary)
                        HStack(spacing: 4) {
                            ForEach(0..<3) { index in
                                Rectangle()
                                    .fill(level > index ? activeColor : Color.gray.opacity(0.3))
                                    .frame(width: 5, height: 12)
                                    .cornerRadius(1.5)
                            }
                            Text(levelLabel)
                                .font(.caption2)
                                .fontWeight(.medium)
                                .foregroundColor(level > 0 ? activeColor : .secondary)
                        }
                    }

                    Spacer()
                }
                // The whole strip cycles the level, not just the icon
                // and the text between the spacers.
                .expandedTapTarget()
            }
            .buttonStyle(.plain)
            .animation(.easeInOut(duration: 0.2), value: level)
            .animation(.easeInOut(duration: 0.2), value: cooling)

            // Explicit Off / Heat / Cool mode selector so an off seat
            // (`level == 0`) never appears to have Heat selected (BetterBlue#135).
            Picker("Mode", selection: modeBinding) {
                Text("Off").tag(Mode.off)
                Text("Heat").tag(Mode.heat)
                Text("Cool").tag(Mode.cool)
            }
            .pickerStyle(.segmented)
            .tint(level > 0 ? activeColor : .secondary)

        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
        .background(
            level > 0 ? activeColor.opacity(0.1) : Color.clear
        )
    }
}

#Preview("Seat Heat Control Variants", traits: .sizeThatFitsLayout) {
    StatefulPreviewWrapper((leftLevel: 1, leftCool: false, rightLevel: 2, rightCool: true)) { state in
        HStack(spacing: 16) {
            SeatHeatControl(
                level: state.binding(\.leftLevel),
                cooling: state.binding(\.leftCool),
                position: "left"
            )

            SeatHeatControl(
                level: state.binding(\.rightLevel),
                cooling: state.binding(\.rightCool),
                position: "right"
            )
        }
        .padding()
    }
}

private struct StatefulPreviewWrapper<Value, Content: View>: View {
    @State private var value: Value
    private let content: (Binding<Value>) -> Content

    init(_ initialValue: Value, @ViewBuilder content: @escaping (Binding<Value>) -> Content) {
        _value = State(initialValue: initialValue)
        self.content = content
    }

    var body: some View { content($value) }
}

@MainActor
private extension Binding {
    func binding<T>(_ keyPath: WritableKeyPath<Value, T>) -> Binding<T> {
        Binding<T>(
            get: { [self, keyPath] in
                self.wrappedValue[keyPath: keyPath]
            },
            set: { [self, keyPath] newValue in
                self.wrappedValue[keyPath: keyPath] = newValue
            }
        )
    }
}
