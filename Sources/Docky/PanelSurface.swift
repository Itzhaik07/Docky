import SwiftUI

/// The background every Docky panel sits on: Liquid Glass where macOS has it,
/// the classic blurred material before that.
struct PanelSurface: ViewModifier {
    let radius: CGFloat
    var opacity: Double = 1

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content.background {
            if #available(macOS 26, *) {
                Color.clear.glassEffect(.regular, in: shape).opacity(opacity)
            } else {
                shape.fill(.regularMaterial).opacity(opacity)
            }
        }
    }
}

extension View {
    func panelSurface(radius: CGFloat, opacity: Double = 1) -> some View {
        modifier(PanelSurface(radius: radius, opacity: opacity))
    }
}
