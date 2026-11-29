// SPDX-License-Identifier: GPL-3.0-or-later
import AVKit
import SwiftUI
import UIKit

/// Wraps `AVRoutePickerView` and notifies the model when the route sheet opens so PTT is disarmed.
struct AudioOutputPicker: UIViewRepresentable {
    var onOpen: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onOpen: onOpen)
    }

    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.delegate = context.coordinator
        view.prioritizesVideoDevices = false
        view.tintColor = UIColor.label
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        context.coordinator.onOpen = onOpen
    }

    @MainActor
    final class Coordinator: NSObject, AVRoutePickerViewDelegate {
        var onOpen: () -> Void

        init(onOpen: @escaping () -> Void) {
            self.onOpen = onOpen
        }

        nonisolated func routePickerViewWillBeginPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            Task { @MainActor [weak self] in
                self?.onOpen()
            }
        }
    }
}
