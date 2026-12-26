import SwiftUI

struct WaylineLaptop: View {
    let size: CGFloat

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 3.3)
                .fill(.linearGradient(colors: [Color(white: 0.88), Color(white: 0.51)],
                                      startPoint: .top, endPoint: .bottom))
                .frame(width: 39, height: 27)
                .shadow(color: .black.opacity(0.3), radius: 1, y: 1)
            RoundedRectangle(cornerRadius: 2.7)
                .fill(Color(white: 0.065))
                .frame(width: 37.8, height: 25.8)
            LinearGradient(colors: [Color(red: 0.13, green: 0.71, blue: 1),
                                    Color(red: 0.02, green: 0.36, blue: 0.96),
                                    Color(red: 0.05, green: 0.19, blue: 0.78)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .frame(width: 35.4, height: 22.8)
                .clipShape(RoundedRectangle(cornerRadius: 1.65))
                .overlay {
                    Canvas { context, screen in
                        context.withCGContext { cg in
                            cg.translateBy(x: screen.width / 2, y: screen.height / 2)
                            cg.scaleBy(x: 1, y: -1)
                            WaylineCat.draw(in: cg, center: .zero, height: 16, color: .white)
                        }
                    }
                }
            UnevenRoundedRectangle(bottomLeadingRadius: 2.7, bottomTrailingRadius: 2.7)
                .fill(.linearGradient(colors: [Color(white: 0.99), Color(white: 0.63), Color(white: 0.44)],
                                      startPoint: .top, endPoint: .bottom))
                .frame(width: 46, height: 3)
                .offset(y: 13.5)
            UnevenRoundedRectangle(bottomLeadingRadius: 1.5, bottomTrailingRadius: 1.5)
                .fill(Color(white: 0.53))
                .frame(width: 8, height: 1.3)
                .offset(y: 12.65)
        }
        .scaleEffect(size / 39)
        .frame(width: size * 46 / 39, height: size)
        .accessibilityHidden(true)
    }
}
