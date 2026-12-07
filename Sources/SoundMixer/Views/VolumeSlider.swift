import SwiftUI

/// Control Center–style slider whose track also shows the app's live output level.
struct VolumeSlider: View {
    /// 0...100
    let value: Double
    /// Live level in slider units, 0...1.
    let level: Double
    let isMuted: Bool
    let onChange: (Double) -> Void

    private let height: CGFloat = 18

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let travel = max(width - height, 1)
            let fraction = CGFloat(value / 100)
            let knobX = travel * fraction

            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))

                // Volume fill up to the knob.
                Rectangle()
                    .fill(Color.primary.opacity(isMuted ? 0.06 : 0.14))
                    .frame(width: knobX + height / 2)

                // Live level, never wider than the volume itself.
                Rectangle()
                    .fill(Color.accentColor.opacity(isMuted ? 0 : 0.9))
                    .frame(width: (knobX + height / 2) * min(CGFloat(level) / max(fraction, 0.0001), 1))
                    .animation(.linear(duration: 1.0 / 30), value: level)

                Circle()
                    .fill(.white)
                    .shadow(color: .black.opacity(0.25), radius: 1.5, y: 0.5)
                    .frame(width: height, height: height)
                    .offset(x: knobX)
            }
            .clipShape(Capsule())
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        let position = (drag.location.x - height / 2) / travel
                        onChange(Double(min(max(position, 0), 1)) * 100)
                    }
            )
        }
        .frame(height: height)
        .accessibilityElement()
        .accessibilityLabel("Volume")
        .accessibilityValue("\(Int(value)) percent")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: onChange(value + 5)
            case .decrement: onChange(value - 5)
            @unknown default: break
            }
        }
    }
}
