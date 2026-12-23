import SwiftUI

// Select the property wrapper even when the SDK also declares a State macro.
// Standalone Command Line Tools may ship without the SwiftUIMacros plugin.
typealias ViewState<Value> = SwiftUI.State<Value>
