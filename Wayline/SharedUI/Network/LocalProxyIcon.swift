import SwiftUI

extension WaylineSymbolTile {
    static var localProxy: Self {
        Self(symbol: "powerplug.fill", color: .mint.mix(with: .green, by: 0.5),
             compact: true, rotation: .degrees(-90))
    }
}
