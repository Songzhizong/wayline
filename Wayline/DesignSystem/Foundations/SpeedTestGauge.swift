import SwiftUI

/// Static artwork for a test destination. The needle does not encode a measurement.
struct SpeedTestGauge: View {
    let size: CGFloat

    var body: some View {
        ZStack {
            Circle()
                .fill(.linearGradient(colors: [Color(red: 0.14, green: 0.21, blue: 0.43),
                                               Color(red: 0.025, green: 0.05, blue: 0.14)],
                                      startPoint: .top, endPoint: .bottom))
            Circle().strokeBorder(.white.opacity(0.24), lineWidth: 0.6)
            Circle().trim(from: 0, to: 0.75)
                .stroke(AngularGradient(colors: [.cyan, Color(red: 0.11, green: 1, blue: 0.75), .yellow,
                                                 .orange, Color(red: 1, green: 0.22, blue: 0.32)],
                                        center: .center, startAngle: .zero, endAngle: .degrees(270)),
                        style: StrokeStyle(lineWidth: 3.4, lineCap: .round))
                .rotationEffect(.degrees(135))
                .padding(5)
            Path { needle in
                needle.move(to: CGPoint(x: 17.9, y: 18.3))
                needle.addLine(to: CGPoint(x: 28.8, y: 11.5))
                needle.addLine(to: CGPoint(x: 20.9, y: 21.3))
                needle.closeSubpath()
            }.fill(.white)
            Circle().fill(.white).frame(width: 5.4, height: 5.4)
            Capsule().fill(.white.opacity(0.78)).frame(width: 8, height: 1.8).offset(y: 12)
        }
        .frame(width: 39, height: 39)
        .scaleEffect(size / 39)
        .frame(width: size, height: size)
    }
}
